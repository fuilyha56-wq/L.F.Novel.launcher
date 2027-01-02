import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/data/models/gallery/nai_image_metadata.dart';
import 'package:lfn_launcher/data/services/lfn/artifacts/lfn_artifacts.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_editor_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/screens/metadata_inspector/metadata_inspector_screen.dart';

Uint8List _tinyPngBytes() {
  final canvas = img.Image(width: 4, height: 4, numChannels: 4);
  for (final pixel in canvas) {
    pixel
      ..r = 220
      ..g = 110
      ..b = 140
      ..a = 255;
  }
  return Uint8List.fromList(img.encodePng(canvas));
}

Future<void> _pumpInspector(
  WidgetTester tester, {
  required List<InspectedImageMetadata> items,
  required Future<LfnWatermarkVerification> Function(Uint8List bytes) verifier,
  Size size = const Size(1280, 900),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
          ),
          child: MetadataInspectorScreen(
            initialItems: items,
            watermarkVerifier: verifier,
            debugDisableDropRegion: true,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final pngBytes = _tinyPngBytes();

  testWidgets(
    'non-watermarked image hides watermark blocks and skips auto-verification',
    (tester) async {
      var verifyCalls = 0;
      const plainMeta = NaiImageMetadata(
        prompt: '1girl, blue hair',
        negativePrompt: 'lowres',
        model: 'nai-diffusion-4-5-full',
        seed: 12345,
        steps: 28,
        scale: 5.0,
        sampler: 'k_euler_ancestral',
        software: 'NovelAI',
      );
      final plainItem = InspectedImageMetadata(
        fileName: 'plain.png',
        bytes: pngBytes,
        extension: '.png',
        isPng: true,
        width: 832,
        height: 1216,
        parsed: plainMeta,
        outerParsed: plainMeta,
        rawTextChunks: const {'Comment': '{}'},
        hasTextMetadata: true,
        hasStealthMetadata: false,
        hasExifMetadata: false,
        hasProtectedLfnCarrier: false,
      );

      await _pumpInspector(
        tester,
        items: [plainItem],
        verifier: (_) async {
          verifyCalls++;
          return const LfnWatermarkVerification(valid: false, shaMatch: false);
        },
      );

      expect(verifyCalls, 0);
      expect(
        find.byKey(const ValueKey('metadataInspector_plainPromptCard')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_plainNegativeCard')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_plainParamsCard')),
        findsOneWidget,
      );
      expect(find.text('明文参数'), findsNothing);
      expect(find.text('生成参数'), findsNothing);
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkPromptCard')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkNegativeCard')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkParamsCard')),
        findsNothing,
      );
      expect(find.text('校验 LFN 水印与溯源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'LFN-watermarked image auto-verifies and displays all 3 watermark blocks with short tags',
    (tester) async {
      var verifyCalls = 0;
      const outerMeta = NaiImageMetadata(
        prompt: 'edited outer prompt',
        negativePrompt: 'edited outer uc',
        model: 'nai-diffusion-4-full',
        seed: 1001,
        steps: 20,
        scale: 6.0,
        sampler: 'k_dpmpp_2m',
        software: 'NovelAI',
      );
      const wmMeta = NaiImageMetadata(
        prompt: 'keqing_(genshin_impact), masterpiece',
        negativePrompt: 'lowres, bad anatomy',
        model: 'nai-diffusion-4-full',
        seed: 4234708664,
        steps: 14,
        scale: 5.0,
        sampler: 'k_euler_ancestral',
        width: 1024,
        height: 1024,
        software: 'LFN (NovelAI compatible)',
      );
      final lfnItem = InspectedImageMetadata(
        fileName: 'lfn_sample.png',
        bytes: pngBytes,
        extension: '.png',
        isPng: true,
        width: 1024,
        height: 1024,
        parsed: outerMeta,
        outerParsed: outerMeta,
        lfnWatermarkMetadata: wmMeta,
        rawTextChunks: const {'Comment': '{}', 'LFN-Watermark': 'v2...'},
        hasTextMetadata: true,
        hasStealthMetadata: true,
        hasExifMetadata: false,
        hasProtectedLfnCarrier: true,
        hasLfnAlphaWatermark: true,
        lfnAlphaKind: 'generated',
        lfnAlphaHasFec: true,
      );

      await _pumpInspector(
        tester,
        items: [lfnItem],
        verifier: (_) async {
          verifyCalls++;
          return const LfnWatermarkVerification(
            valid: true,
            shaMatch: true,
            encrypted: true,
            kind: LfnImageProvenance.generated,
            alphaEmbedded: true,
          );
        },
      );

      expect(verifyCalls, 1);
      expect(find.text('LFN 水印完整有效'), findsOneWidget);
      expect(find.text('重新校验 LFN 水印'), findsOneWidget);

      expect(find.text('明文正向'), findsOneWidget);
      expect(find.text('明文负向'), findsOneWidget);
      expect(find.text('明文参数'), findsOneWidget);

      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkPromptCard')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkNegativeCard')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkParamsCard')),
        findsOneWidget,
      );
      expect(find.text('水印正面提示词'), findsOneWidget);
      expect(find.text('水印负面提示词'), findsOneWidget);
      expect(find.text('生成参数'), findsNothing);
      expect(find.text('水印参数'), findsNothing);
      expect(find.text('LFN 正向'), findsOneWidget);
      expect(find.text('LFN 负向'), findsOneWidget);
      expect(find.text('LFN 参数'), findsOneWidget);
      expect(find.text('与明文不一致'), findsNWidgets(3));
      expect(find.text('keqing_(genshin_impact), masterpiece'), findsOneWidget);
      expect(find.text('lowres, bad anatomy'), findsOneWidget);
      expect(find.text('4234708664'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'LFN-watermarked image without embedded prompts still shows provenance and stays overflow-free at 320px 3x text',
    (tester) async {
      var verifyCalls = 0;
      final strippedLfnItem = InspectedImageMetadata(
        fileName: 'stripped_lfn.png',
        bytes: pngBytes,
        extension: '.png',
        isPng: true,
        width: 1024,
        height: 1024,
        rawTextChunks: const {'LFN-Watermark': 'v2...'},
        hasTextMetadata: false,
        hasStealthMetadata: false,
        hasExifMetadata: false,
        hasProtectedLfnCarrier: true,
        hasLfnAlphaWatermark: false,
      );

      await _pumpInspector(
        tester,
        items: [strippedLfnItem],
        size: const Size(320, 840),
        textScale: 3.0,
        verifier: (_) async {
          verifyCalls++;
          return const LfnWatermarkVerification(
            valid: true,
            shaMatch: true,
            encrypted: true,
            kind: LfnImageProvenance.shared,
          );
        },
      );

      expect(verifyCalls, 1);
      expect(
        find.byKey(const ValueKey('metadataInspector_plainPromptCard')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkPromptCard')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkNegativeCard')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('metadataInspector_watermarkParamsCard')),
        findsOneWidget,
      );
      expect(find.text('水印未内嵌正面提示词'), findsOneWidget);
      expect(find.text('水印未内嵌负面提示词'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'switching thumbnails caches verification result and auto-verifies newly selected LFN image',
    (tester) async {
      final verifiedLengths = <int>[];
      final pngA = _tinyPngBytes();
      final pngB = Uint8List.fromList([...pngA, 0]);

      final itemA = InspectedImageMetadata(
        fileName: 'first_lfn.png',
        bytes: pngA,
        extension: '.png',
        isPng: true,
        width: 4,
        height: 4,
        rawTextChunks: const {'LFN-Watermark': 'v2-a'},
        hasTextMetadata: false,
        hasStealthMetadata: false,
        hasExifMetadata: false,
        hasProtectedLfnCarrier: true,
      );
      final itemB = InspectedImageMetadata(
        fileName: 'second_lfn.png',
        bytes: pngB,
        extension: '.png',
        isPng: true,
        width: 4,
        height: 4,
        rawTextChunks: const {'LFN-Watermark': 'v2-b'},
        hasTextMetadata: false,
        hasStealthMetadata: false,
        hasExifMetadata: false,
        hasProtectedLfnCarrier: true,
      );

      await _pumpInspector(
        tester,
        items: [itemA, itemB],
        verifier: (bytes) async {
          verifiedLengths.add(bytes.length);
          return const LfnWatermarkVerification(
            valid: true,
            shaMatch: true,
            encrypted: true,
            kind: LfnImageProvenance.generated,
          );
        },
      );

      expect(verifiedLengths, [pngA.length]);
      expect(find.text('first_lfn.png'), findsOneWidget);

      // Tap the second thumbnail in the horizontal batch list.
      final thumbnails = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(GestureDetector),
      );
      expect(thumbnails, findsNWidgets(2));
      await tester.tap(thumbnails.at(1));
      await tester.pumpAndSettle();

      expect(find.text('second_lfn.png'), findsOneWidget);
      expect(verifiedLengths, [pngA.length, pngB.length]);

      // Switching back to the first thumbnail reuses cached result without re-verifying.
      await tester.tap(thumbnails.at(0));
      await tester.pumpAndSettle();

      expect(find.text('first_lfn.png'), findsOneWidget);
      expect(verifiedLengths, [pngA.length, pngB.length]);
      expect(tester.takeException(), isNull);
    },
  );
}
