import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_image_carrier.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/data/services/lfn/artifacts/lfn_clean_copy.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_container_codec.dart';

import '../../helpers/exif_orientation_fixture.dart';
import '../../helpers/riff_webp_builder.dart';
import 'artifact_fixtures.dart';

class _StripClient extends Fake implements LfnClient {
  @override
  String origin = 'https://images.invalid';
  final requests = <({Uint8List bytes, String mimeType})>[];
  final losslessRequests =
      <({String path, Uint8List bytes, String mimeType, Map<String, String>? headers})>[];
  Uint8List output = signedPng('renewed');
  String outputType = 'image/png';
  void Function()? onPost;

  @override
  Future<({Uint8List bytes, String mimeType})> postImage(
    String path, {
    required Uint8List data,
    required String mimeType,
    int maxBytes = 0,
    CancelToken? cancelToken,
  }) async {
    expect(path, '/api/images/metadata-strip');
    expect(maxBytes, LfnCleanCopy.maxBytes);
    requests.add((bytes: data, mimeType: mimeType));
    onPost?.call();
    return (bytes: output, mimeType: outputType);
  }

  @override
  Future<({Uint8List bytes, String mimeType})> postImageWithHeaders(
    String path, {
    required Uint8List data,
    required String mimeType,
    Map<String, String>? headers,
    int maxBytes = 0,
    CancelToken? cancelToken,
  }) async {
    expect(path, '/api/images/editor-export');
    expect(maxBytes, LfnCleanCopy.maxLosslessBytes);
    losslessRequests.add((
      path: path,
      bytes: data,
      mimeType: mimeType,
      headers: headers,
    ));
    onPost?.call();
    return (bytes: output, mimeType: outputType);
  }
}

class _StripSession extends Fake implements LfnSession {
  @override
  _StripClient client = _StripClient();
  @override
  String get origin => client.origin;
  @override
  String accountId = 'first';
  @override
  String ownerId = '7';
  @override
  int epoch = 1;
  @override
  bool isCurrent = true;
  @override
  void checkCurrent() {
    if (!isCurrent) throw const LfnException('session_changed');
  }
}

Uint8List _markedWebp() {
  final camera = orientedCameraWebp(orientation: 8);
  return riffWebp([
    ...camera.skip(12),
    ...riffChunk('LFNW', ascii.encode('LFN-Watermark\x00odd')),
  ]);
}

Uint8List _markedJpeg() {
  final camera = orientedCameraJpeg(orientation: 6);
  final data = ascii.encode('LFN-Watermark\x00jpeg-camera');
  return Uint8List.fromList([
    ...camera.take(2),
    0xff,
    0xef,
    0,
    data.length + 2,
    ...data,
    ...camera.skip(2),
  ]);
}

void _expectCarrier(Uint8List png, String proof) {
  expect(LfnImageContainer.inspect(png), LfnImageContainer.carrier);
  const start = 33; // PNG signature + IHDR
  final view = ByteData.sublistView(png);
  final end = start + 8 + view.getUint32(start);
  expect(latin1.decode(png.sublist(start + 4, end)), 'tEXtLFN-Watermark\x00$proof');
  expect(view.getUint32(end), getCrc32(png.sublist(start + 4, end)));
}

void main() {
  test('only online strip inputs may have ambiguous carriers', () async {
    final ambiguousWebp = riffWebp([
      ...plainWebp.skip(12),
      ...riffChunk('LFNW', ascii.encode('damaged')),
    ]);
    final duplicateWebp = riffWebp([
      ..._markedWebp().skip(12),
      ...riffChunk('LFNW', ascii.encode('LFN-Watermark\x00second')),
    ]);
    for (final (source, mime) in [
      (signedPng(''), 'image/png'),
      (jpeg(markers: 2), 'image/jpeg'),
      (ambiguousWebp, 'image/webp'),
      (duplicateWebp, 'image/webp'),
    ]) {
      final before = Uint8List.fromList(source);
      expect(LfnImageContainer.inspect(source), LfnImageContainer.suspect);
      expect(LfnImageContainer.canStripMetadata(source), isTrue);
      expect(
        () => LfnImageContainer.guardLegacyOutput(source),
        throwsA(isA<LfnProtectedImageException>()),
      );
      final session = _StripSession();
      final client = session.client;
      final result = await LfnCleanCopy.create(source, session: session);
      expect(result, same(client.output));
      expect(client.requests.single.mimeType, mime);
      expect(client.requests.single.bytes, orderedEquals(before));
      expect(source, orderedEquals(before));

      // Exactly the same bytes are not an acceptable server response.
      client.output = source;
      client.outputType = mime;
      await expectLater(
        LfnCleanCopy.create(ordinaryPng(), session: session),
        throwsFormatException,
      );
      expect(client.requests, hasLength(2));
    }
  });

  test('incomplete images and appended bytes fail on both sides', () async {
    for (final source in [signedPng(), jpeg(), _markedWebp()]) {
      final mime = LfnCleanCopy.formatOf(source).mimeType;
      for (final invalid in [
        source.sublist(0, source.length - 1),
        Uint8List.fromList([...source, ...ascii.encode('private-trailer')]),
        Uint8List.fromList([...source, ...ascii.encode('LFN-Watermark')]),
      ]) {
        final session = _StripSession();
        expect(LfnImageContainer.canStripMetadata(invalid), isFalse);
        await expectLater(
          LfnCleanCopy.create(invalid, session: session),
          throwsFormatException,
        );
        expect(session.client.requests, isEmpty);
        session.client.output = invalid;
        session.client.outputType = mime;
        await expectLater(
          LfnCleanCopy.create(source, session: session),
          throwsFormatException,
        );
        expect(session.client.requests, hasLength(1));
      }
    }
  });

  test('marker text alone, non-images and empty frames never post', () async {
    final session = _StripSession();
    for (final source in [
      Uint8List.fromList(ascii.encode('LFN-Watermark\x00not-an-image')),
      Uint8List.fromList([0xff, 0xd8, 0xff, 0xda, 0, 2, 0xff, 0xd9]),
      riffWebp([
        ...riffChunk('VP8L', []),
        ...riffChunk('LFNW', ascii.encode('LFN-Watermark\x00proof')),
      ]),
      riffWebp(riffChunk('LFNW', [])),
      img.encodeGif(img.Image(width: 1, height: 1)),
    ]) {
      expect(LfnImageContainer.canStripMetadata(source), isFalse);
      await expectLater(
        LfnCleanCopy.create(source, session: session),
        throwsFormatException,
      );
    }
    expect(session.client.requests, isEmpty);
  });

  test('an account change discards a renewed response without retry', () async {
    for (final change in <void Function(_StripSession)>[
      (s) => s.accountId = 'second',
      (s) => s.ownerId = '8',
      (s) => s.epoch++,
      (s) => s.client.origin = 'https://other.invalid',
      (s) => s.client = _StripClient(),
      (s) => s.isCurrent = false,
    ]) {
      final session = _StripSession();
      final original = session.client;
      original.onPost = () => change(session);
      await expectLater(
        LfnCleanCopy.create(signedPng(''), session: session),
        throwsA(isA<LfnException>().having((e) => e.code, 'code', 'session_changed')),
      );
      expect(original.requests, hasLength(1));
      if (!identical(session.client, original)) {
        expect(session.client.requests, isEmpty);
      }
    }
  });

  test('preserve transfers only a framed carrier and keeps both inputs intact', () {
    for (final (source, proof) in [
      (signedPng('lfn-watermark-v2.fake'), 'lfn-watermark-v2.fake'),
      (jpeg(), 'jpeg-proof'),
      (_markedWebp(), 'odd'),
    ]) {
      final before = Uint8List.fromList(source);
      final png = ordinaryPng();
      final result = LfnImageCarrier.preserve(source, png);
      _expectCarrier(result, proof);
      expect(source, orderedEquals(before));
      expect(png, orderedEquals(ordinaryPng()));
      expect(LfnImageCarrier.preserve(source, result), same(result));
      final newer = signedPng('new-proof');
      expect(LfnImageCarrier.preserve(source, newer), same(newer));
    }
  });

  test('incomplete and ambiguous containers report no carrier range', () {
    final signed = signedPng();
    final padded = _markedWebp();
    for (final bytes in [
      signed.sublist(0, signed.length - 1),
      jpeg(markers: 2),
      webp(markers: 2),
      padded.sublist(0, padded.length - 1),
      signedPng(''),
    ]) {
      expect(
        LfnImageContainer.inspect(
          bytes,
          onCarrier: (_, _) => fail('premature carrier callback'),
        ),
        LfnImageContainer.suspect,
      );
      expect(
        () => LfnImageCarrier.preserve(bytes, ordinaryPng()),
        throwsFormatException,
      );
    }
    final png = ordinaryPng();
    expect(LfnImageCarrier.preserve(jpeg(markers: 0), png), same(png));
    expect(
      () => LfnImageCarrier.preserve(signed, jpeg(markers: 0)),
      throwsFormatException,
    );
  });

  test('offline PNG clears metadata, trailers and every RGB/alpha LSB', () async {
    final source = Uint8List.fromList([
      ...ImageMetadataContainerCodec.embedTextChunks(ordinaryPng(), {
        'Comment': 'private-prompt',
        'Software': 'private-app',
        'LFN-Watermark': 'offline-proof',
      }),
      ...ascii.encode('private-trailer'),
    ]);
    final before = Uint8List.fromList(source);
    final clean = await LfnCleanCopy.create(source);
    expect(source, orderedEquals(before));
    _expectCarrier(clean, 'offline-proof');
    expect(latin1.decode(clean), isNot(contains('private-')));
    final raster = img.decodePng(clean)!;
    expect(raster.getBytes(order: img.ChannelOrder.rgba), [
      12, 18, 30, 255, 10, 10, 12, 255,
    ]);
  });

  test('offline JPEG and padded WebP become upright PNGs without EXIF', () async {
    for (final (source, proof, size) in [
      (_markedJpeg(), 'jpeg-camera', (4, 6)),
      (_markedWebp(), 'odd', (14, 20)),
    ]) {
      final before = Uint8List.fromList(source);
      final clean = await LfnCleanCopy.create(source);
      expect(source, orderedEquals(before));
      _expectCarrier(clean, proof);
      final raster = img.decodePng(clean)!;
      expect((raster.width, raster.height), size);
      expect(latin1.decode(clean), isNot(contains('LFN Camera')));
      expect(LfnCleanCopy.formatOf(clean).extension, 'png');
    }
  });

  test('signLossless posts to editor-export with editor header and verifies carrier', () async {
    final session = _StripSession();
    final source = ImageMetadataContainerCodec.embedTextChunks(ordinaryPng(), {
      'Comment': '{"prompt":"sky"}',
      'Software': 'NovelAI',
    });
    final expectedSigned = ImageMetadataContainerCodec.embedTextChunks(
      source,
      {'LFN-Watermark': 'lfn-watermark-v2.signed'},
    );
    session.client.output = expectedSigned;
    final signed = await LfnCleanCopy.signLossless(source, session: session);
    expect(signed, same(expectedSigned));
    final req = session.client.losslessRequests.single;
    expect(req.path, '/api/images/editor-export');
    expect(req.mimeType, 'image/png');
    expect(req.headers, {'X-LFN-Export-Source': 'editor'});
    expect(req.bytes, orderedEquals(source));

    // Unsigned server response must fail closed.
    session.client.output = ordinaryPng();
    await expectLater(
      LfnCleanCopy.signLossless(source, session: session),
      throwsFormatException,
    );

    // Session change mid-request must discard response.
    session.client.output = expectedSigned;
    session.client.onPost = () => session.isCurrent = false;
    await expectLater(
      LfnCleanCopy.signLossless(source, session: session),
      throwsA(
        isA<LfnException>().having((e) => e.code, 'code', 'session_changed'),
      ),
    );
  });
}
