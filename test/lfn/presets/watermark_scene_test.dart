import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/lfn/lfn_original_store.dart';
import 'package:lfn_launcher/core/watermark/watermark_auto_placement.dart';
import 'package:lfn_launcher/core/watermark/watermark_logo_service.dart';
import 'package:lfn_launcher/core/watermark/watermark_render_service.dart';
import 'package:lfn_launcher/core/watermark/watermark_scene.dart';
import 'package:lfn_launcher/data/models/mosaic/mosaic_settings.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_library.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_preset.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_settings.dart';
import 'package:lfn_launcher/data/services/metadata/unified_metadata_parser.dart';
import 'package:lfn_launcher/data/services/watermark/watermark_assets.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_editor_session.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_editor_state.dart';

import '../../helpers/watermark_analysis_fixture.dart';

const _size = ui.Size(240, 160);
const _kind = WatermarkLayoutKind.universal;

WatermarkSceneResult _paint(WatermarkPreset preset) {
  final recorder = ui.PictureRecorder();
  try {
    return WatermarkScene.paintPreset(
      canvas: ui.Canvas(recorder),
      canvasSize: _size,
      preset: preset,
      logos: const {},
    );
  } finally {
    if (recorder.isRecording) recorder.endRecording().dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const base = WatermarkSettings(
    textStyle: WatermarkTextStyle(text: 'abc', autoTone: true),
  );

  test(
    'one mirrored drag is one undo and only affects its group and orientation',
    () {
      final library = WatermarkLibraryV2.migrate(
        base.copyWith(
          rememberLayoutsByOrientation: true,
          composition: const WatermarkComposition(
            arrangement: WatermarkLayerArrangement.horizontal,
          ),
        ),
      );
      final session = DerivativeEditorSession(
        DerivativeEditorState(
          mosaic: const MosaicSettings(),
          watermarkPreset: library.active,
          addsWatermark: true,
          preservesMetadata: false,
          images: const [DerivativeImageEdits()],
        ),
        tool: DerivativeEditorTool.watermark,
        library: library,
      );
      addTearDown(session.dispose);
      session.selectWatermarkLayer('logo');
      session.beginDrag(mirror: WatermarkMirror.horizontal);
      var offset = session.watermarkOffset(WatermarkLayoutKind.square);
      for (var i = 0; i < 5; i++) {
        offset += session.dragMirror!.delta(const ui.Offset(0.002, -0.002));
        session.moveWatermark(
          WatermarkLayoutKind.square,
          offset,
          snaps: false,
        );
      }
      session.endDrag();
      expect(session.isPresetDirty, isTrue);
      expect(
        session.placementFor(WatermarkLayoutKind.square).offsetXRatio,
        closeTo(-0.01, 1e-6),
      );
      expect(
        session.placementFor(WatermarkLayoutKind.square).offsetYRatio,
        closeTo(-0.01, 1e-6),
      );
      expect(
        session
            .selectedWatermarkLayer
            .placements[WatermarkLayoutKind.square]!
            .offsetXRatio,
        0,
      );
      expect(
        session.placementFor(WatermarkLayoutKind.portrait).offsetXRatio,
        0,
      );
      session.undo();
      expect(session.canUndo, isFalse);
      expect(session.isPresetDirty, isFalse);
      session.redo();
      expect(session.selectedWatermarkLayer.id, 'logo');
      expect(
        session.watermarkPreset
            .layer('text')
            .placements[WatermarkLayoutKind.square]!
            .offsetXRatio,
        closeTo(-0.01, 1e-6),
      );
      expect(
        library.active
            .layer('text')
            .placements[WatermarkLayoutKind.square]!
            .offsetXRatio,
        0,
      );
    },
  );

  test(
    'stable tie order, inverse hit test and per-ID tones for two text layers',
    () {
      var p = WatermarkPreset.fromV1(base).remove('logo');
      p = p.add(WatermarkLayerKind.text, source: p.layers.first);
      final second = p.layers.last.id;
      p = p.place(second, _kind, p.layers.first.placements[_kind]!);
      final before = _paint(p);
      expect(before.layers.map((l) => l.id), ['text', second]);
      final center = before.boundsById(second)!.center;
      expect(before.hitTest(center), second);
      final after = _paint(p.move(_kind, 1, 0));
      expect(after.hitTest(center), 'text');
      expect(
        _paint(p.replace(p.layer(second).toggle())).boundsById(second),
        isNull,
      );
      final decision = WatermarkScene.decidePreset(
        canvasSize: _size,
        preset: p,
        fixedMirror: WatermarkMirror.horizontal,
        analysis: watermarkAnalysisOf(30, 20, (x, y) => (32, 64, 96, 255)),
        logos: const {},
        luminance: const {},
      );
      expect(decision.mirror, WatermarkMirror.horizontal);
      expect(decision.tones.keys, unorderedEquals(['text', second]));
      const composition = WatermarkComposition(
        arrangement: WatermarkLayerArrangement.vertical,
      );
      final grouped = p.group(second, ['text', second], composition);
      final a = _paint(grouped);
      final b = _paint(grouped.move(_kind, 1, 0));
      expect(a.boundsById('text'), b.boundsById('text'));
      expect(
        a.boundsById('text')!.bottom,
        lessThanOrEqualTo(a.boundsById(second)!.top),
      );
      expect(grouped.remove(second).groups, isEmpty);
    },
  );

  test(
    'migrated composition matches V1 output after persistence in every layout',
    () async {
      final logo = img.encodePng(
        img.fill(
          img.Image(width: 5, height: 4),
          color: img.ColorRgb8(235, 105, 23),
        ),
      );
      final id = WatermarkAssets.identify(logo);
      for (final kind in WatermarkLayoutKind.values) {
        final (width, height) = switch (kind) {
          WatermarkLayoutKind.portrait => (96, 144),
          WatermarkLayoutKind.square => (112, 112),
          _ => (144, 96),
        };
        final source = img.encodePng(img.Image(width: width, height: height));
        final settings = WatermarkScene.updateLayout(
          WatermarkSettings(
            rememberLayoutsByOrientation: kind != WatermarkLayoutKind.universal,
            logoStyle: const WatermarkLogoStyle(enabled: true),
            composition: const WatermarkComposition(
              arrangement: WatermarkLayerArrangement.horizontal,
            ),
          ),
          kind,
          WatermarkSettings.defaultLayout.copyWith(
            textPlacement: WatermarkSettings.defaultTextPlacement.copyWith(
              anchor: WatermarkAnchor.topCenter,
            ),
          ),
        );
        final library = WatermarkLibraryV2.decode(
          WatermarkLibraryV2.migrate(settings, assetId: id).encode(),
        );
        final original = await WatermarkRenderService.render(
          WatermarkRenderRequest(
            sourceBytes: source,
            settings: settings,
            preserveMetadata: false,
            logoBytes: logo,
          ),
        );
        final migrated = await WatermarkRenderService.render(
          WatermarkRenderRequest(
            sourceBytes: source,
            settings: const WatermarkSettings(),
            preserveMetadata: false,
            preset: library.active,
            assets: {id: logo},
          ),
        );
        expect(
          img.decodePng(migrated.bytes)!.getBytes(),
          orderedEquals(img.decodePng(original.bytes)!.getBytes()),
          reason: kind.name,
        );
      }
    },
  );

  test(
    'full-resolution export paints duplicate logos in distinct positions and fails if missing',
    () async {
      final source = img.encodePng(img.Image(width: 240, height: 160));
      final original = Uint8List.fromList(source);
      final logo = img.encodePng(
        img.fill(
          img.Image(width: 8, height: 8),
          color: img.ColorRgb8(253, 24, 54),
        ),
      );
      final id = WatermarkAssets.identify(logo);
      var preset = WatermarkPreset.fromV1(
        const WatermarkSettings(
          logoStyle: WatermarkLogoStyle(enabled: true, opacity: 1),
        ),
        assetId: id,
      ).remove('text');
      preset = preset.add(WatermarkLayerKind.logo, source: preset.layers.first);
      final right = preset.layers.last;
      preset = preset.place(
        right.id,
        _kind,
        right.placements[_kind]!.copyWith(anchor: WatermarkAnchor.bottomRight),
      );
      WatermarkRenderRequest request(Map<String, Uint8List> assets) =>
          WatermarkRenderRequest(
            sourceBytes: source,
            settings: base,
            preset: preset,
            assets: assets,
            preserveMetadata: false,
          );
      await expectLater(
        WatermarkRenderService.render(request(const {})),
        throwsA(isA<WatermarkRenderException>()),
      );
      final result = await WatermarkRenderService.render(request({id: logo}));
      expect(source, orderedEquals(original));
      final decoded = img.decodePng(result.bytes)!;
      expect(decoded.width, 240);
      expect(decoded.height, 160);
      expect(decoded.getPixel(16, 144).r, greaterThan(200));
      expect(decoded.getPixel(224, 144).r, greaterThan(200));
      expect(decoded.getPixel(120, 144).r, 0);
    },
  );

  test(
    'local edits retain the source carrier without signing the new pixels',
    () async {
      final png = img.encodePng(img.Image(width: 240, height: 160));
      final marked = UnifiedMetadataParser.embedTextChunkOnly(
        UnifiedMetadataParser.embedTextChunkOnly(png, 'Author', 'local'),
        'LFN-Watermark',
        'fixture',
      );
      final before = Uint8List.fromList(marked);
      await expectLater(
        const WatermarkLogoService().validate(marked, expectedExtension: 'png'),
        completes,
      );
      for (final keep in [true, false]) {
        final result = await WatermarkRenderService.render(
          WatermarkRenderRequest(
            sourceBytes: marked,
            settings: base,
            preserveMetadata: keep,
          ),
        );
        final image = img.decodePng(result.bytes)!;
        expect((image.width, image.height), (240, 160));
        expect(image.any((pixel) => pixel.r > 0), isTrue);
        expect(result.metadataPreserved, keep);
        final text = UnifiedMetadataParser.extractPngTextData(result.bytes);
        expect(text['Author'], keep ? 'local' : null);
        expect(text['LFN-Watermark'], 'fixture');
        expect(LfnImageContainer.inspect(result.bytes), LfnImageContainer.carrier);
        await expectLater(
          LfnOriginalLease.require(result.bytes),
          throwsA(isA<LfnProtectedImageException>()),
        );
        expect(marked, orderedEquals(before));
      }
    },
  );

  test('a marked logo does not give an ordinary image a carrier', () async {
    final logo = UnifiedMetadataParser.embedTextChunkOnly(
      img.encodePng(
        img.fill(
          img.Image(width: 8, height: 8),
          color: img.ColorRgb8(253, 24, 54),
        ),
      ),
      'LFN-Watermark',
      'logo-only',
    );
    final result = await WatermarkRenderService.render(
      WatermarkRenderRequest(
        sourceBytes: img.encodePng(img.Image(width: 240, height: 160)),
        settings: const WatermarkSettings(
          textStyle: WatermarkTextStyle(enabled: false),
          logoStyle: WatermarkLogoStyle(enabled: true, opacity: 1),
        ),
        logoBytes: logo,
        preserveMetadata: true,
      ),
    );
    expect(img.decodePng(result.bytes)!.getPixel(16, 144).r, greaterThan(200));
    expect(LfnImageContainer.inspect(result.bytes), LfnImageContainer.ordinary);
  });

  test(
    'non-image bytes still fail decoding and logo format validation',
    () async {
      final source = Uint8List.fromList([1, 2, 3]);
      final before = Uint8List.fromList(source);
      for (final keep in [true, false]) {
        await expectLater(
          WatermarkRenderService.render(
            WatermarkRenderRequest(
              sourceBytes: source,
              settings: base,
              preserveMetadata: keep,
            ),
          ),
          throwsA(
            isA<WatermarkRenderException>()
                .having((e) => e.message, 'reason', contains('could not be decoded'))
                .having((e) => e.cause, 'decoder error', isNotNull),
          ),
        );
      }
      await expectLater(
        const WatermarkLogoService().validate(source),
        throwsA(
          isA<WatermarkLogoException>().having(
            (e) => e.message,
            'reason',
            contains('supported image format'),
          ),
        ),
      );
      expect(source, orderedEquals(before));
    },
  );

  test('rendering still requires a visible layer', () async {
    await expectLater(
      WatermarkRenderService.render(
        WatermarkRenderRequest(
          sourceBytes: img.encodePng(img.Image(width: 12, height: 8)),
          settings: const WatermarkSettings(
            textStyle: WatermarkTextStyle(enabled: false),
          ),
          preserveMetadata: false,
        ),
      ),
      throwsA(
        isA<WatermarkRenderException>().having(
          (e) => e.message,
          'reason',
          contains('Enable at least one watermark layer'),
        ),
      ),
    );
  });
}
