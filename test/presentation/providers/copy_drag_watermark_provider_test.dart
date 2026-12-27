import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/core/utils/image_share_sanitizer.dart';
import 'package:lfn_launcher/core/derivatives/derivative_render.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_settings.dart';
import 'package:lfn_launcher/data/services/metadata/unified_metadata_parser.dart';
import 'package:lfn_launcher/presentation/providers/copy_drag_watermark_provider.dart';
import 'package:lfn_launcher/presentation/providers/share_image_settings_provider.dart';
import 'package:lfn_launcher/presentation/providers/watermark_settings_provider.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/watermark/watermark_render_service.dart';
import 'package:lfn_launcher/data/services/lfn/artifacts/lfn_clean_copy.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';

import '../../helpers/exif_orientation_fixture.dart' show orientedMarkedWebp;
import '../../helpers/riff_webp_builder.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late LocalStorageService storage;

  setUpAll(() async {
    await Directory('tool/.tmp').create(recursive: true);
    directory = await Directory('tool/.tmp').createTemp('copy-drag-settings-');
    Hive.init(directory.path);
    await Hive.openBox<dynamic>(StorageKeys.settingsBox);
    storage = LocalStorageService();
  });
  setUp(() async => Hive.box<dynamic>(StorageKeys.settingsBox).clear());
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  ProviderContainer container() {
    final result = ProviderContainer(
      overrides: [localStorageServiceProvider.overrideWithValue(storage)],
    );
    addTearDown(result.dispose);
    return result;
  }

  test(
    'watermark defaults off and persists independently of protection',
    () async {
      final c = container();
      expect(
        c.read(shareImageSettingsProvider).watermarkForCopyAndDrag,
        isFalse,
      );
      expect(c.read(copyDragWatermarkProvider), isNull);
      final settings = c.read(shareImageSettingsProvider.notifier);
      await settings.setWatermarkForCopyAndDrag(true);
      expect(c.read(shareImageSettingsProvider).protectionMode, isFalse);
      expect(
        c.read(shareImageSettingsProvider).effectiveStripMetadataForCopyAndDrag,
        isFalse,
      );
      expect(c.read(copyDragWatermarkProvider), isNotNull);
      expect(
        container().read(shareImageSettingsProvider).watermarkForCopyAndDrag,
        isTrue,
      );
      await settings.setStripMetadataForCopyAndDrag(false);
      await settings.setProtectionMode(true);
      expect(
        c.read(shareImageSettingsProvider).watermarkForCopyAndDrag,
        isTrue,
      );
      await settings.setWatermarkForCopyAndDrag(false);
      expect(
        c.read(shareImageSettingsProvider).stripMetadataForCopyAndDrag,
        isFalse,
      );
      expect(c.read(copyDragWatermarkProvider), isNull);
      expect(
        container().read(shareImageSettingsProvider).watermarkForCopyAndDrag,
        isFalse,
      );
    },
  );

  for (final strip in [false, true]) {
    for (final watermark in [false, true]) {
      test('real PNG: strip=$strip watermark=$watermark', () async {
        final c = container();
        final settings = c.read(shareImageSettingsProvider.notifier);
        await settings.setProtectionMode(true);
        await settings.setStripMetadataForCopyAndDrag(strip);
        await settings.setWatermarkForCopyAndDrag(watermark);
        // Deliberately oppose the copy/drag privacy policy in the editor.
        await c
            .read(watermarkSettingsProvider.notifier)
            .saveDefaults(
              WatermarkSettings(
                enabled: false,
                preserveMetadata: strip,
                textStyle: const WatermarkTextStyle(text: 'MY ART'),
              ),
            );
        final source = _sourcePng();
        final before = Uint8List.fromList(source);
        final result =
            await ImageShareSanitizer.prepareForCopyOrDragInBackground(
              source,
              fileName: 'source.png',
              stripMetadata: c
                  .read(shareImageSettingsProvider)
                  .effectiveStripMetadataForCopyAndDrag,
              transform: c.read(copyDragWatermarkProvider),
            );
        expect(source, orderedEquals(before));
        final text = UnifiedMetadataParser.extractPngTextData(result.bytes);
        if (strip) {
          expect(text, isEmpty);
          expect(
            UnifiedMetadataParser.parseFromImage(result.bytes).success,
            isFalse,
          );
        } else {
          expect(text['Comment'], contains('private prompt'));
          expect(text['Software'], 'NovelAI');
          expect(text['XML:com.adobe.xmp'], '<xmp>private attribution</xmp>');
        }
        final rendered = img.decodePng(result.bytes)!;
        expect(rendered.width, 160);
        expect(rendered.height, 100);
        final changed = rendered
            .where((p) => p.r != 32 || p.g != 64 || p.b != 96)
            .length;
        expect(changed, watermark ? greaterThan(20) : 0);
        expect(
          result.fileName,
          watermark ? 'source_watermarked.png' : 'source.png',
        );
        if (!strip && !watermark) expect(result.bytes, orderedEquals(source));
      });
    }
  }

  test(
    'stealth-only NovelAI metadata remains readable with watermark only',
    () async {
      final c = container();
      await c
          .read(shareImageSettingsProvider.notifier)
          .setWatermarkForCopyAndDrag(true);
      final plain = img.Image(width: 160, height: 100, numChannels: 4);
      img.fill(plain, color: img.ColorRgba8(32, 64, 96, 255));
      final source = _stealthPng(plain);
      expect(UnifiedMetadataParser.extractPngTextData(source), isEmpty);
      expect(UnifiedMetadataParser.parseFromImage(source).success, isTrue);
      final result = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
        source,
        fileName: 'stealth.png',
        stripMetadata: false,
        transform: c.read(copyDragWatermarkProvider),
      );
      final parsed = UnifiedMetadataParser.parseFromImage(result.bytes);
      expect(parsed.success, isTrue);
      expect(parsed.metadata!.prompt, 'private prompt');
      expect(parsed.metadata!.seed, 42);
    },
  );

  test('marked copy/drag preheats offline and strips the final PNG once', () async {
    final c = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        lfnSessionProvider.overrideWith((_) => fail('Unexpected session read')),
      ],
    );
    addTearDown(c.dispose);
    await c
        .read(shareImageSettingsProvider.notifier)
        .setWatermarkForCopyAndDrag(true);
    final transform = c.read(copyDragWatermarkProvider)!;
    final source = UnifiedMetadataParser.embedTextChunkOnly(
      _sourcePng(),
      'LFN-Watermark',
      'source-mark',
    );
    final cache = ShareImageTransferCache(
      imageBytes: source,
      fileName: 'source.png',
    );
    addTearDown(cache.dispose);
    for (final strip in [true, false]) {
      final local = await cache.prepareImage(
        stripMetadata: strip,
        transform: transform,
      );
      expect(LfnImageContainer.inspect(local.bytes), LfnImageContainer.carrier);
      final text = UnifiedMetadataParser.extractPngTextData(local.bytes);
      expect(text['LFN-Watermark'], 'source-mark');
      expect(text.containsKey('Comment'), !strip);
      expect(text.containsKey('XML:com.adobe.xmp'), !strip);
      expect(local.fileName, 'source_watermarked.png');
    }

    var calls = 0;
    final result = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
      source,
      fileName: 'source.png',
      stripMetadata: true,
      transform: transform,
      stripImage: (png) async {
        calls++;
        expect(UnifiedMetadataParser.extractPngTextData(png), {
          'LFN-Watermark': 'source-mark',
        });
        expect(img.decodePng(png)!.any((pixel) => pixel.r != 32), isTrue);
        return LfnCleanCopy.create(png);
      },
    );
    expect(calls, 1);
    expect(result.fileName, 'source_watermarked.png');
    expect(LfnImageContainer.inspect(result.bytes), LfnImageContainer.carrier);
    expect(UnifiedMetadataParser.extractPngTextData(result.bytes), {
      'LFN-Watermark': 'source-mark',
    });
  });

  test('real watermark: only a final strip replaces suspect carriers', () async {
    final c = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        lfnSessionProvider.overrideWith((_) => fail('Unexpected session read')),
      ],
    );
    addTearDown(c.dispose);
    final settings = c.read(shareImageSettingsProvider.notifier);
    await settings.setProtectionMode(true);
    await settings.setStripMetadataForCopyAndDrag(true);
    await settings.setWatermarkForCopyAndDrag(true);
    await c
        .read(watermarkSettingsProvider.notifier)
        .saveDefaults(
          const WatermarkSettings(
            preserveMetadata: true,
            textStyle: WatermarkTextStyle(text: 'MY ART'),
          ),
        );
    final transform = c.read(copyDragWatermarkProvider)!;
    final strip = c
        .read(shareImageSettingsProvider)
        .effectiveStripMetadataForCopyAndDrag;
    expect(strip, isTrue);
    for (final (name, source) in _ambiguousImages()) {
      final before = Uint8List.fromList(source);
      expect(LfnImageContainer.inspect(source), LfnImageContainer.suspect);
      expect(LfnImageContainer.canStripMetadata(source), isTrue);
      final preview = await WatermarkRenderService.decodePreview(
        source,
        requireStatic: true,
      );
      addTearDown(preview.dispose);
      expect((preview.width, preview.height), (160, 100));
      final original = (await preview.toByteData())!;
      final cache = ShareImageTransferCache(imageBytes: source, fileName: name);
      addTearDown(cache.dispose);
      await expectLater(
        cache.prepareImage(stripMetadata: strip, transform: transform),
        throwsA(isA<ImageSanitizeException>()),
      );
      await expectLater(
        ImageShareSanitizer.prepareForCopyOrDrag(
          source,
          fileName: name,
          stripMetadata: false,
          transform: transform,
          stripImage: (_) => fail('Unexpected strip with privacy disabled'),
        ),
        throwsA(isA<ImageSanitizeException>()),
      );

      var calls = 0;
      late Uint8List issued;
      final result = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
        source,
        fileName: name,
        stripMetadata: strip,
        transform: transform,
        stripImage: (png) async {
          calls++;
          expect(LfnImageContainer.inspect(png), LfnImageContainer.ordinary);
          expect(UnifiedMetadataParser.extractPngTextData(png), isEmpty);
          final rendered = img.decodePng(png)!;
          expect((rendered.width, rendered.height), (160, 100));
          final changed = rendered.where((p) {
            final offset = (p.y * rendered.width + p.x) * 4;
            return p.r != original.getUint8(offset) ||
                p.g != original.getUint8(offset + 1) ||
                p.b != original.getUint8(offset + 2);
          });
          expect(changed.length, greaterThan(20), reason: name);
          issued = UnifiedMetadataParser.embedTextChunkOnly(
            png,
            'LFN-Watermark',
            'renewed',
          );
          return issued;
        },
      );
      expect(calls, 1, reason: name);
      expect(result.bytes, same(issued));
      expect(result.mimeType, 'image/png');
      expect(result.fileName, 'source_watermarked.png');
      expect(UnifiedMetadataParser.extractPngTextData(result.bytes), {
        'LFN-Watermark': 'renewed',
      });
      expect(source, orderedEquals(before));
    }
  });

  test('real watermark never falls back to an unmarked intermediate', () async {
    final c = container();
    await c
        .read(shareImageSettingsProvider.notifier)
        .setWatermarkForCopyAndDrag(true);
    final transform = c.read(copyDragWatermarkProvider)!;
    final (name, source) = _ambiguousImages().first;
    final before = Uint8List.fromList(source);
    final wrongSize = UnifiedMetadataParser.embedTextChunkOnly(
      img.encodePng(img.Image(width: 1, height: 1)),
      'LFN-Watermark',
      'wrong-size',
    );
    var calls = 0;
    Future<SanitizedShareImage> prepare(Uint8List input, Uint8List? response) =>
        ImageShareSanitizer.prepareForCopyOrDrag(
          input,
          fileName: name,
          stripMetadata: true,
          transform: transform,
          stripImage: (png) async {
            calls++;
            return response ?? png;
          },
        );
    for (final invalid in [
      source.sublist(0, source.length - 1),
      Uint8List.fromList([...source, 42]),
    ]) {
      await expectLater(
        prepare(invalid, null),
        throwsA(isA<ImageSanitizeException>()),
      );
      expect(calls, 0);
    }
    // Complete PNG framing and readable dimensions, but no decodable raster.
    final damaged = Uint8List.fromList(source)..[25] = 7; // Invalid color type.
    expect(LfnImageContainer.canStripMetadata(damaged), isTrue);
    await expectLater(
      prepare(damaged, null),
      throwsA(isA<WatermarkRenderException>()),
    );
    expect(calls, 0);
    final marked = UnifiedMetadataParser.embedTextChunkOnly(
      _sourcePng(),
      'LFN-Watermark',
      'issued',
    );
    for (final response in [
      null,
      source,
      Uint8List(0),
      wrongSize,
      Uint8List.fromList(marked)..[25] = 7, // Valid carrier, invalid pixels.
      Uint8List.fromList([...marked, 42]),
    ]) {
      calls = 0;
      await expectLater(
        prepare(source, response),
        throwsA(isA<ImageSanitizeException>()),
      );
      expect(calls, 1);
    }
    calls = 0;
    final failure = StateError('strip failed');
    await expectLater(
      ImageShareSanitizer.prepareForCopyOrDragInBackground(
        source,
        fileName: name,
        stripMetadata: true,
        transform: transform,
        stripImage: (_) async {
          calls++;
          throw failure;
        },
      ),
      throwsA(same(failure)),
    );
    expect(calls, 1);
    // A standalone transform has the same settings but no final strip.
    await expectLater(
      transform.apply(
        SanitizedShareImage(bytes: source, fileName: name, mimeType: 'image/png'),
        stripMetadata: true,
      ),
      throwsA(isA<WatermarkRenderException>()),
    );
    expect(source, orderedEquals(before));
  });

  test('saved default changes produce a different cache variant', () async {
    final c = container();
    await c
        .read(shareImageSettingsProvider.notifier)
        .setWatermarkForCopyAndDrag(true);
    final first = c.read(copyDragWatermarkProvider)!;
    await c
        .read(watermarkSettingsProvider.notifier)
        .saveDefaults(
          const WatermarkSettings(
            textStyle: WatermarkTextStyle(text: 'NEW SIGNATURE'),
          ),
        );
    expect(c.read(copyDragWatermarkProvider)!.cacheKey, isNot(first.cacheKey));
    await c
        .read(watermarkSettingsProvider.notifier)
        .updateLocalLogoPath('new-logo.png');
    final withLogo = c.read(copyDragWatermarkProvider)!.cacheKey;
    expect(withLogo, isNot(first.cacheKey));
  });

  test(
    'broken settings and missing logos fail instead of exporting original',
    () async {
      await storage.setSetting(StorageKeys.watermarkConfigV1, '{broken');
      final c = container();
      await c
          .read(shareImageSettingsProvider.notifier)
          .setWatermarkForCopyAndDrag(true);
      await expectLater(
        ImageShareSanitizer.prepareForCopyOrDragInBackground(
          _sourcePng(),
          fileName: 'source.png',
          stripMetadata: false,
          transform: c.read(copyDragWatermarkProvider),
        ),
        throwsA(isA<DerivativeRenderException>()),
      );
      await c
          .read(watermarkSettingsProvider.notifier)
          .saveDefaults(
            const WatermarkSettings(
              logoStyle: WatermarkLogoStyle(enabled: true),
            ),
          );
      await expectLater(
        ImageShareSanitizer.prepareForCopyOrDragInBackground(
          _sourcePng(),
          fileName: 'source.png',
          stripMetadata: false,
          transform: c.read(copyDragWatermarkProvider),
        ),
        throwsException,
      );
    },
  );
}

Iterable<(String, Uint8List)> _ambiguousImages() sync* {
  yield (
    'source.png',
    UnifiedMetadataParser.embedTextChunkOnly(_sourcePng(), 'LFN-Watermark', ''),
  );
  final jpeg = img.encodeJpg(img.decodePng(_sourcePng())!);
  final payload = ascii.encode('LFN-Watermark\x00proof');
  yield (
    'source.jpg',
    Uint8List.fromList([
      ...jpeg.take(2),
      for (var i = 0; i < 2; i++) ...[
        0xff, 0xef, 0, payload.length + 2, ...payload,
      ],
      ...jpeg.skip(2),
    ]),
  );
  final webp = orientedMarkedWebp(width: 160, height: 100, orientation: 1);
  yield (
    'source.webp',
    riffWebp([
      ...webp.skip(12),
      ...riffChunk('LFNW', ascii.encode('damaged')),
    ]),
  );
}

Uint8List _sourcePng() {
  final image = img.Image(width: 160, height: 100, numChannels: 4);
  img.fill(image, color: img.ColorRgba8(32, 64, 96, 255));
  var bytes = Uint8List.fromList(img.encodePng(image));
  for (final entry in {
    'Comment': '{"prompt":"private prompt","seed":42,"width":160,"height":100}',
    'Software': 'NovelAI',
    'XML:com.adobe.xmp': '<xmp>private attribution</xmp>',
  }.entries) {
    bytes = UnifiedMetadataParser.embedTextChunkOnly(
      bytes,
      entry.key,
      entry.value,
    );
  }
  return bytes;
}

Uint8List _stealthPng(img.Image image) {
  final payload = gzip.encode(
    utf8.encode(
      jsonEncode({
        'Software': 'NovelAI',
        'Comment':
            '{"prompt":"private prompt","seed":42,"width":160,"height":100}',
      }),
    ),
  );
  final size = ByteData(4)..setUint32(0, payload.length * 8, Endian.big);
  final data = [
    ...ascii.encode('stealth_pngcomp'),
    ...size.buffer.asUint8List(),
    ...payload,
  ];
  var index = 0;
  for (final byte in data) {
    for (var bit = 7; bit >= 0; bit--) {
      final pixel = image.getPixel(index ~/ image.height, index % image.height);
      pixel.a = (pixel.a.toInt() & 0xfe) | ((byte >> bit) & 1);
      index++;
    }
  }
  return Uint8List.fromList(img.encodePng(image));
}
