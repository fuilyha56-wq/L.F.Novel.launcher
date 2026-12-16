import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/services/lfn/artifacts/lfn_clean_copy.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';

import '../../helpers/exif_orientation_fixture.dart';
import '../../helpers/riff_webp_builder.dart';
import '../artifacts/artifact_fixtures.dart';

const _stripPath = '/api/images/metadata-strip';

class _ImageAdapter implements HttpClientAdapter {
  final requests = <({RequestOptions options, Uint8List bytes})>[];
  final received = Completer<void>();
  late Future<ResponseBody> Function() respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == '/api/auth/login') {
      return ResponseBody.fromString('{}', 200, headers: {
        'set-cookie': ['lfn_session=fixture; Max-Age=600; Path=/; Secure'],
      });
    }
    final body = BytesBuilder();
    await requestStream?.forEach(body.add);
    requests.add((options: options, bytes: body.takeBytes()));
    if (!received.isCompleted) received.complete();
    return respond();
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _image(Uint8List data, List<String> types) => ResponseBody.fromBytes(
  data,
  200,
  headers: {
    if (types.isNotEmpty) Headers.contentTypeHeader: types,
    'x-lfn-image-metadata': ['stripped'],
  },
);

void main() {
  late _ImageAdapter site;
  late LfnSession session;
  setUp(() async {
    site = _ImageAdapter();
    final client = LfnClient('https://images.invalid', adapter: site);
    addTearDown(client.close);
    await client.post('/api/auth/login');
    session = LfnSession(
      accountId: 'fixture',
      ownerId: '7',
      displayName: 'Test',
      epoch: 1,
      client: client,
      onExpired: () {},
    );
  });

  test('strip posts an immutable snapshot using the active image session', () async {
    final markedWebp = riffWebp([
      ...plainWebp.skip(12),
      ...riffChunk('LFNW', ascii.encode('LFN-Watermark\x00renewed')),
    ]);
    for (final (input, type, output, outputType, extension) in [
      (signedPng('source'), 'image/png', jpeg(), 'image/jpeg', 'jpg'),
      (jpeg(), 'image/jpeg', signedPng('renewed'), 'image/png', 'png'),
      (Uint8List.fromList(plainWebp), 'image/webp', markedWebp, 'image/webp', 'webp'),
    ]) {
      site.respond = () async => _image(output, ['$outputType; charset=binary']);
      final before = Uint8List.fromList(input);
      final pending = LfnCleanCopy.create(input, session: session);
      expect(input, orderedEquals(before));
      input[0] ^= 1;
      final clean = await pending;
      final call = site.requests.last;
      expect(call.options.method, 'POST');
      expect(call.options.uri.path, _stripPath);
      expect(call.options.contentType, type);
      expect(call.options.followRedirects, isFalse);
      expect(call.options.headers['X-LFN-Expected-Owner'], '7');
      expect(call.bytes, orderedEquals(before));
      expect(clean, orderedEquals(output));
      expect(LfnCleanCopy.formatOf(clean), (extension: extension, mimeType: outputType));
    }
    expect(site.requests, hasLength(3));
  });

  test('only the strip service requires a carrier on the WebP reply', () async {
    site.respond = () async => _image(plainWebp, ['image/webp']);
    final raw = await session.client.postImage(
      _stripPath,
      data: plainWebp,
      mimeType: 'image/webp',
    );
    expect(raw.mimeType, 'image/webp');
    expect(raw.bytes, orderedEquals(plainWebp));
    await expectLater(
      LfnCleanCopy.create(plainWebp, session: session),
      throwsFormatException,
    );
    expect(site.requests, hasLength(2));
  });

  test('invalid response headers or containers never return a fallback', () async {
    final source = signedPng('source');
    final before = Uint8List.fromList(source);
    for (final types in <List<String>>[
      [],
      ['text/html'],
      ['image/png', 'image/jpeg'],
    ]) {
      site.respond = () async => _image(signedPng(), types);
      await expectLater(
        LfnCleanCopy.create(source, session: session),
        throwsA(isA<LfnException>()),
      );
    }
    for (final output in [
      jpeg(), // Wrong content type.
      ordinaryPng(), // Would drop the original carrier.
      Uint8List(0),
      ordinaryPng().sublist(0, 15),
    ]) {
      site.respond = () async => _image(output, ['image/png']);
      await expectLater(
        LfnCleanCopy.create(source, session: session),
        throwsFormatException,
      );
    }
    expect(source, orderedEquals(before));
    expect(site.requests, hasLength(7));
  });

  test('closing the session drops the response and prevents further posts', () async {
    final pending = Completer<ResponseBody>();
    site.respond = () => pending.future;
    final source = ordinaryPng();
    final done = expectLater(
      LfnCleanCopy.create(source, session: session),
      throwsA(isA<LfnException>().having((e) => e.code, 'code', 'session_changed')),
    );
    await site.received.future;
    session.close();
    pending.complete(_image(ordinaryPng(), ['image/png']));
    await done;
    await expectLater(
      LfnCleanCopy.create(source, session: session),
      throwsA(isA<LfnException>()),
    );
    expect(site.requests, hasLength(1));
  });

  test('image response limit does not change other binary posts', () async {
    final bytes = ordinaryPng();
    site.respond = () async => _image(bytes, ['image/png']);
    await expectLater(
      session.client.postImage(
        _stripPath,
        data: bytes,
        mimeType: 'image/png',
        maxBytes: bytes.length - 1,
      ),
      throwsA(isA<LfnException>().having((e) => e.code, 'code', 'response_too_large')),
    );
    final raw = await session.client.postBytes('/api/binary', data: bytes);
    expect(site.requests.last.options.contentType, 'application/octet-stream');
    expect(raw, orderedEquals(bytes));
  });
}
