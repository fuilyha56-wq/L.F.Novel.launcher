import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/utils/image_save_utils.dart';
import 'package:lfn_launcher/core/utils/image_share_sanitizer.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_container_codec.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../../helpers/exif_orientation_fixture.dart';
import '../../helpers/riff_webp_builder.dart';

const _secret = 'PRIVATE_METADATA_295_\u4e2d\u6587';

void main() {
  test('local stripping preserves only the original opaque carrier', () async {
    final payload = ascii.encode('LFN-Watermark\x00old-proof');
    final jpeg = orientedCameraJpeg(orientation: 6);
    final markedJpeg = Uint8List.fromList([
      ...jpeg.take(2),
      0xff, 0xef, 0, payload.length + 2,
      ...payload,
      ...jpeg.skip(2),
    ]);
    final markedWebp = riffWebp([
      ...orientedCameraWebp(orientation: 6).skip(12),
      ...riffChunk('LFNW', payload),
    ]);
    for (final (bytes, width, height) in [
      (_markedPng(), 128, 128),
      (markedJpeg, 4, 6),
      (markedWebp, 14, 20),
    ]) {
      final original = Uint8List.fromList(bytes);
      final result = await ImageShareSanitizer.sanitizeForShare(
        bytes,
        fileName: 'folder/photo.bin',
      );
      expect(result.mimeType, 'image/png');
      expect(result.fileName, 'photo.png');
      expect(bytes, orderedEquals(original));
      _expectCarrierOnly(result.bytes);
      final decoded = img.decodePng(result.bytes)!;
      expect((decoded.width, decoded.height), (width, height));
      expect(pngExifPayload(result.bytes), isNull);
      expect(latin1.decode(result.bytes), isNot(contains('LFN Camera')));
    }
  });

  for (final rgb in [true, false]) {
    for (final columns in [true, false]) {
      for (final compressed in [true, false]) {
        final channel = rgb ? 'rgb' : 'png';
        final header = 'stealth_$channel${compressed ? 'comp' : 'info'}';
        test('scrubs $header and payload (columns=$columns)', () async {
          final source = _stealthPng(header, rgb: rgb, columns: columns);
          final result = await ImageShareSanitizer.sanitizeForShare(
            source,
            fileName: 'stealth.png',
          );
          _expectCarrierOnly(result.bytes);
          final image = img.decodePng(result.bytes)!;
          expect(image.every((p) => p.a == 254), isTrue);
          expect(
            image.every((p) =>
                p.r == (rgb ? 30 : 31) &&
                p.g == (rgb ? 60 : 61) &&
                p.b == (rgb ? 90 : 91)),
            isTrue,
          );
        });
      }
    }
  }

  test('rotated RGB stealth is scrubbed after orientation baking', () async {
    final source = _stealthPng('stealth_rgbinfo', rgb: true, columns: true);
    final rotated = img.copyRotate(img.decodePng(source)!, angle: 90);
    final result = await ImageShareSanitizer.sanitizeForShare(
      img.encodePng(rotated),
      fileName: 'rotated.png',
    );
    final image = img.decodePng(result.bytes)!;
    expect((image.width, image.height), (32, 48));
    expect(image.every((p) => p.r == 30 && p.g == 60 && p.b == 90), isTrue);
  });

  test('marked originals, transforms and strips cache separately', () async {
    final root = await Directory('tool/.tmp').create(recursive: true);
    final dir = await root.createTemp('marked-share-');
    addTearDown(() => dir.delete(recursive: true));
    final platform = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPathProvider(dir.absolute.path);
    addTearDown(() => PathProviderPlatform.instance = platform);
    final bytes = _markedPng();
    final source = await File('${dir.path}/original.png').writeAsBytes(bytes);
    final preview = img.encodePng(img.Image(width: 1, height: 1));
    final transfer = ShareImageTransferCache(
      imageBytes: preview,
      sourceFilePath: source.path,
      fileName: 'original.png',
    );
    addTearDown(transfer.dispose);
    final service = ShareImagePreparationService();
    addTearDown(service.dispose);
    addTearDown(service.clearAll);
    var renders = 0;
    final transform = ShareImageTransform(
      cacheKey: 'mark',
      apply: (image, {required stripMetadata}) async {
        renders++;
        expect(stripMetadata, isTrue);
        _expectCarrierOnly(image.bytes);
        return SanitizedShareImage(
          bytes: img.encodePng(img.Image(width: 12, height: 10)),
          fileName: 'marked.png',
          mimeType: 'image/png',
        );
      },
    );
    expect((await transfer.prepareImage(stripMetadata: false)).bytes, bytes);
    final raw = await transfer.prepareFile(stripMetadata: false);
    expect(raw.path, source.path);
    transfer.warmUp(stripMetadata: true, transform: transform);
    Future<File> prepareMarked() => transfer.prepareFile(
      stripMetadata: true,
      transform: transform,
    );
    final marked = await prepareMarked();
    _expectCarrierOnly(await marked.readAsBytes());
    expect(await prepareMarked(), same(marked));
    final unmarked = await transfer.prepareFile(stripMetadata: true);
    expect(unmarked.path, isNot(marked.path));
    _expectCarrierOnly(await unmarked.readAsBytes());
    for (final strip in [false, true]) {
      final mark = strip ? transform : null;
      for (var i = 0; i < 2; i++) {
        service.enqueue(
          imageId: 'original',
          imageBytes: preview,
          sourceFilePath: source.path,
          fileName: 'original.png',
          stripMetadata: strip,
          transform: mark,
        );
      }
      final file = (await service.waitUntilReady(
        'original',
        stripMetadata: strip,
        transform: mark,
      ))!;
      if (strip) {
        expect(file.path, isNot(source.path));
        _expectCarrierOnly(await file.readAsBytes());
      } else {
        expect(file.path, source.path);
      }
    }
    expect(renders, 2);
    await transfer.dispose();
    await service.clearAll();
    expect(await marked.exists(), isFalse);
    expect(await unmarked.exists(), isFalse);
    expect(await source.readAsBytes(), orderedEquals(bytes));
  });

  test('changing the source invalidates the pending local variant', () async {
    final root = await Directory('tool/.tmp').create(recursive: true);
    final dir = await root.createTemp('replaced-share-');
    addTearDown(() => dir.delete(recursive: true));
    final gate = Completer<void>();
    final first = _privatePng();
    final replacement = _markedPng();
    final service = ShareImagePreparationService(
      prepareImage: (bytes, {required fileName, required stripMetadata}) async {
        if (identical(bytes, first)) await gate.future;
        return ImageShareSanitizer.sanitizeForShare(bytes, fileName: fileName);
      },
      writePreparedFile: (key, image) =>
          File('${dir.path}/$key.png').writeAsBytes(image.bytes),
    );
    addTearDown(service.dispose);
    addTearDown(service.clearAll);
    void enqueue(Uint8List bytes) => service.enqueue(
      imageId: 'same',
      imageBytes: bytes,
      fileName: 'same.png',
      stripMetadata: true,
    );
    enqueue(first);
    final old = service.waitUntilReady('same', stripMetadata: true);
    enqueue(replacement);
    final pending = service.waitUntilReady('same', stripMetadata: true);
    gate.complete();
    expect(await old, isNull);
    final file = await pending;
    _expectCarrierOnly(await file!.readAsBytes());
    expect(await dir.list().toList(), hasLength(1));
  });

  test('disposing during preheat cleans up its pending file', () async {
    final root = await Directory('tool/.tmp').create(recursive: true);
    final dir = await root.createTemp('pending-share-');
    addTearDown(() => dir.delete(recursive: true));
    final gate = Completer<void>();
    final temp = File('${dir.path}/temporary.png');
    final transfer = ShareImageTransferCache(
      imageBytes: _markedPng(),
      fileName: 'image.png',
      writeTempFile: (image) async {
        await gate.future;
        return temp.writeAsBytes(image.bytes);
      },
    );
    transfer.warmUp(stripMetadata: false);
    final pending = transfer.prepareFile(stripMetadata: false);
    final disposed = transfer.dispose();
    gate.complete();
    expect((await pending).path, temp.path);
    await disposed;
    expect(await temp.exists(), isFalse);
  });

  for (final useStealth in [false, true]) {
    test('saved metadata stays stripped across share caches '
        '(stealth=$useStealth)', () async {
      final parent = Directory('tool/.tmp/metadata-share-privacy-tests');
      await parent.create(recursive: true);
      final root = await parent.createTemp('case-');
      addTearDown(() => root.delete(recursive: true));
      final original = await ImageSaveUtils.rebuildImageBytesWithMetadata(
        imageBytes: _privatePng(),
        params: const ImageParams(prompt: _secret, seed: 295),
        actualSeed: 295,
        useStealth: useStealth,
      );
      expect(
        ImageMetadataContainerCodec.extractPngTextData(original)['Comment'],
        contains(_secret),
      );
      if (useStealth) {
        expect(
          ImageMetadataContainerCodec.extractStealthMetadataText(original),
          contains(_secret),
        );
      }
      final source = await File(
        '${root.path}/original.png',
      ).writeAsBytes(original);
      final cache = ShareImageTransferCache(
        imageBytes: original,
        fileName: 'original.png',
        sourceFilePath: source.path,
        writeTempFile: (image) =>
            File('${root.path}/transfer.png').writeAsBytes(image.bytes),
      );
      addTearDown(cache.dispose);
      expect((await cache.prepareFile(stripMetadata: false)).path, source.path);
      final strippedFile = await cache.prepareFile(stripMetadata: true);
      expect(strippedFile.path, isNot(source.path));
      _expectStripped(await strippedFile.readAsBytes());
      _expectStripped((await cache.prepareImage(stripMetadata: true)).bytes);

      final service = ShareImagePreparationService(
        writePreparedFile: (key, image) =>
            File('${root.path}/$key.png').writeAsBytes(image.bytes),
      );
      addTearDown(service.dispose);
      addTearDown(service.clearAll);
      for (final strip in [false, true]) {
        service.enqueue(
          imageId: 'saved-image',
          imageBytes: original,
          fileName: 'original.png',
          sourceFilePath: source.path,
          stripMetadata: strip,
        );
        final file = await service.waitUntilReady(
          'saved-image',
          stripMetadata: strip,
        );
        expect(file, isNotNull);
        if (strip) {
          expect(file!.path, isNot(source.path));
          _expectStripped(await file.readAsBytes());
        } else {
          expect(file!.path, source.path);
        }
      }
      expect(
        service.readyFileFor('saved-image', stripMetadata: false)?.path,
        source.path,
      );
      expect(await source.readAsBytes(), orderedEquals(original));
    });
  }
}

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.path);
  final String path;

  @override
  Future<String?> getTemporaryPath() async => path;
}

Uint8List _markedPng([Uint8List? png]) =>
    ImageMetadataContainerCodec.embedTextChunkOnly(
      png ?? _privatePng(),
      'LFN-Watermark',
      'old-proof',
    );

void _expectCarrierOnly(Uint8List bytes) {
  expect(ImageMetadataContainerCodec.extractPngTextData(bytes), {
    'LFN-Watermark': 'old-proof',
  });
  expect(ImageMetadataContainerCodec.extractStealthMetadataText(bytes), isNull);
  expect(img.decodePng(bytes)!.iccProfile, isNull);
  expect(latin1.decode(bytes), isNot(contains('PRIVATE_')));
}

Uint8List _stealthPng(
  String header, {
  required bool rgb,
  required bool columns,
}) {
  final raw = utf8.encode(_secret);
  final payload = header.endsWith('comp') ? gzip.encode(raw) : raw;
  final length = Uint8List(4);
  ByteData.sublistView(length).setUint32(0, payload.length * 8);
  final data = [...ascii.encode(header), ...length, ...payload];
  final image = img.Image(width: 48, height: 32, numChannels: 4)
    ..clear(img.ColorRgba8(31, 61, 91, 255));
  for (var i = 0; i < data.length * 8; i++) {
    final index = rgb ? i ~/ 3 : i;
    final pixel = columns
        ? image.getPixel(index ~/ image.height, index % image.height)
        : image.getPixel(index % image.width, index ~/ image.width);
    final bit = (data[i ~/ 8] >> (7 - i % 8)) & 1;
    final channel = rgb ? i % 3 : 3;
    pixel[channel] = (pixel[channel].toInt() & 0xfe) | bit;
  }
  return _markedPng(img.encodePng(image));
}

Uint8List _privatePng() {
  final image = img.Image(width: 128, height: 128, numChannels: 4)
    ..iccProfile = img.IccProfile(
      'private-profile',
      img.IccProfileCompression.none,
      Uint8List.fromList(utf8.encode(_secret)),
    );
  final png = Uint8List.fromList(img.encodePng(image));
  final exifText = utf8.encode('PRIVATE_EXIF_295');
  final exif = Uint8List(27 + exifText.length)
    ..setAll(0, [73, 73, 42, 0, 8, 0, 0, 0])
    ..setAll(26, exifText);
  ByteData.sublistView(exif)
    ..setUint16(8, 1, Endian.little)
    ..setUint16(10, 0x010e, Endian.little)
    ..setUint16(12, 2, Endian.little)
    ..setUint32(14, exifText.length + 1, Endian.little)
    ..setUint32(18, 26, Endian.little);
  return (BytesBuilder()
        ..add(Uint8List.sublistView(png, 0, png.length - 12))
        ..add(_chunk('eXIf', exif))
        ..add(_chunk('tIME', [7, 234, 9, 15, 12, 30, 0]))
        ..add(_chunk('aaAa', utf8.encode(_secret)))
        ..add(
          _chunk('zTXt', [
            ...latin1.encode('PrivateCompressed'),
            0,
            0,
            ...ZLibCodec().encode(latin1.encode('PRIVATE_COMPRESSED_295')),
          ]),
        )
        ..add(Uint8List.sublistView(png, png.length - 12)))
      .takeBytes();
}

Uint8List _chunk(String type, List<int> payload) {
  final bytes = Uint8List(payload.length + 12)
    ..setAll(4, latin1.encode(type))
    ..setAll(8, payload);
  ByteData.sublistView(bytes)
    ..setUint32(0, payload.length)
    ..setUint32(
      bytes.length - 4,
      getCrc32(Uint8List.sublistView(bytes, 4, bytes.length - 4)),
    );
  return bytes;
}

void _expectStripped(Uint8List bytes) {
  expect(ImageMetadataContainerCodec.extractPngTextData(bytes), isEmpty);
  expect(ImageMetadataContainerCodec.extractStealthMetadataText(bytes), isNull);
  final decoded = img.decodePng(bytes);
  expect(decoded, isNotNull);
  expect(decoded!.iccProfile, isNull);
  final view = ByteData.sublistView(bytes);
  const forbidden = {'tEXt', 'iTXt', 'zTXt', 'eXIf', 'tIME', 'iCCP', 'aaAa'};
  for (var offset = 8; offset < bytes.length;) {
    final type = latin1.decode(bytes.sublist(offset + 4, offset + 8));
    expect(forbidden, isNot(contains(type)));
    offset += view.getUint32(offset) + 12;
  }
}
