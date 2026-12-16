import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_container_codec.dart';

import '../../../lfn/artifacts/artifact_fixtures.dart' as fixtures;

void main() {
  test('ordinary edits keep one carrier without modifying the source', () async {
    final plain = img.encodePng(img.Image(width: 64, height: 64, numChannels: 4));
    final marked = ImageMetadataContainerCodec.embedTextChunkOnly(
      plain,
      'LFN-Watermark',
      'source-proof',
    );
    final before = Uint8List.fromList(marked);
    for (final useStealth in [false, true]) {
      final edited = await ImageMetadataContainerCodec.embedMetadata(
        marked,
        '{"seed":42}',
        useStealth: useStealth,
      );
      expect(LfnImageContainer.inspect(edited), LfnImageContainer.carrier);
      expect(ImageMetadataContainerCodec.extractPngTextData(edited), {
        'LFN-Watermark': 'source-proof',
        'Comment': '{"seed":42}',
      });
      if (useStealth) {
        expect(
          ImageMetadataContainerCodec.extractStealthMetadataText(edited),
          '{"seed":42}',
        );
      }
      final updated = ImageMetadataContainerCodec.embedTextChunks(edited, {
        'Comment': null,
        'Description': '本地编辑',
      });
      expect(LfnImageContainer.inspect(updated), LfnImageContainer.carrier);
      expect(ImageMetadataContainerCodec.extractPngTextData(updated), {
        'LFN-Watermark': 'source-proof',
        'Description': '本地编辑',
      });
    }
    expect(marked, orderedEquals(before));
  });

  test('existing carrier cannot be replaced or removed as ordinary text', () {
    final marked = fixtures.signedPng('source-proof');
    expect(
      () => ImageMetadataContainerCodec.embedTextChunkOnly(
        marked,
        'LFN-Watermark',
        'replacement',
      ),
      throwsA(isA<LfnProtectedImageException>()),
    );
    expect(
      () => ImageMetadataContainerCodec.embedTextChunks(marked, {
        'LFN-Watermark': null,
      }),
      throwsA(isA<LfnProtectedImageException>()),
    );
  });

  test('copy transfers ordinary metadata but the target carrier wins', () {
    for (final withSource in [false, true]) {
      final source = ImageMetadataContainerCodec.embedTextChunkOnly(
        withSource ? fixtures.signedPng('old-proof') : fixtures.ordinaryPng(),
        'Comment',
        'source text',
      );
      final target = ImageMetadataContainerCodec.embedTextChunkOnly(
        fixtures.signedPng('new-proof'),
        'Comment',
        'old text',
      );
      final before = Uint8List.fromList(target);
      final result = ImageMetadataContainerCodec.copySupportedMetadata(
        source: source,
        targetPng: target,
      );
      expect(target, orderedEquals(before));
      expect(LfnImageContainer.inspect(result), LfnImageContainer.carrier);
      expect(ImageMetadataContainerCodec.extractPngTextData(result), {
        'Comment': 'source text',
        'LFN-Watermark': 'new-proof',
      });
      expect(latin1.decode(result), isNot(contains('old-proof')));
    }
  });

  test('copy preserves provenance even without descriptive metadata', () {
    for (final (source, proof) in [
      (fixtures.signedPng(), 'fake-proof'),
      (fixtures.jpeg(), 'jpeg-proof'),
      (fixtures.webp(), 'webp-proof'),
    ]) {
      final result = ImageMetadataContainerCodec.copySupportedMetadata(
        source: source,
        targetPng: img.encodePng(img.Image(width: 8, height: 4)),
      );
      expect(LfnImageContainer.inspect(result), LfnImageContainer.carrier);
      expect(ImageMetadataContainerCodec.extractPngTextData(result), {
        'LFN-Watermark': proof,
      });
      expect(img.decodePng(result)!.width, 8);
    }
  });

  test('copies a valid JPEG EXIF payload into a re-encoded PNG', () {
    final jpeg = Uint8List.fromList(
      img.encodeJpg(img.Image(width: 4, height: 4)),
    );
    final source = _insertExif(jpeg, _minimalTiff());
    final target = Uint8List.fromList(
      img.encodePng(img.Image(width: 4, height: 4)),
    );

    final result = ImageMetadataContainerCodec.copySupportedMetadata(
      source: source,
      targetPng: target,
    );

    expect(latin1.decode(result, allowInvalid: true), contains('eXIf'));
  });

  test('rejects malformed EXIF instead of silently claiming preservation', () {
    final jpeg = Uint8List.fromList(
      img.encodeJpg(img.Image(width: 4, height: 4)),
    );
    final source = _insertExif(jpeg, Uint8List.fromList(List.filled(10, 1)));
    final target = Uint8List.fromList(
      img.encodePng(img.Image(width: 4, height: 4)),
    );

    expect(
      () => ImageMetadataContainerCodec.copySupportedMetadata(
        source: source,
        targetPng: target,
      ),
      throwsFormatException,
    );
  });
}

Uint8List _insertExif(Uint8List jpeg, Uint8List tiff) {
  final payload = <int>[...ascii.encode('Exif\u0000\u0000'), ...tiff];
  final length = payload.length + 2;
  return Uint8List.fromList([
    ...jpeg.take(2),
    0xFF,
    0xE1,
    length >> 8,
    length & 0xFF,
    ...payload,
    ...jpeg.skip(2),
  ]);
}

Uint8List _minimalTiff() =>
    Uint8List.fromList([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0, 0, 0]);
