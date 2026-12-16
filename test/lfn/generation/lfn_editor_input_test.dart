import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/utils/editor_compression_utils.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/controllers/editor_compression_controller.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/export/editor_result_exporter.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/frame/editor_frame_controller.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/image_editor_controller.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/image_editor_types.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/layers/image_layer_source.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/layers/layer_role.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/widgets/editor_image_import.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../artifacts/artifact_fixtures.dart';

EditorResultExporter _editor({
  required Uint8List source,
  Uint8List? mask,
  ImageEditorMode mode = ImageEditorMode.inpaint,
}) {
  final config = ImageEditorSessionConfig(
    initialImage: source,
    existingMask: mask,
    mode: mode,
  );
  final session = ImageEditorController(config: config);
  addTearDown(session.dispose);
  const size = Size(2, 1);
  session.initializeSession(
    canvasSize: size,
    initialFocusRect: null,
    minimumContextMegaPixels: 88,
    focusedInpaintEnabled: false,
    outpaintCommitPending: false,
  );
  final state = session.editorState..initNewCanvas(size);
  final frame = EditorFrameController(session: session, editorState: state);
  addTearDown(frame.dispose);
  return EditorResultExporter(
    session: () => session,
    config: () => config,
    frameController: frame,
    imageSource: ImageLayerSource(state.layerManager)..captureBaseline(),
    compressionController: EditorCompressionController(
      session: () => session,
      config: () => config,
      frameController: frame,
    ),
  );
}

Future<void> _loadSource(EditorResultExporter editor) async {
  final layer = await editor.editorState.layerManager.addLayerFromImage(
    editor.config.initialImage!,
  );
  editor.session.sourceLayerId = layer!.id;
  if (editor.config.mode == ImageEditorMode.inpaint) {
    editor.frameController.attachSource(editor.editorState.frame);
  }
  editor.imageSource.captureBaseline();
}

void _expectCarrier(Uint8List png, String proof) {
  Uint8List? payload;
  final container = LfnImageContainer.inspect(
    png,
    onCarrier: (start, end) {
      payload = png.sublist(start, end);
    },
  );
  expect(container, LfnImageContainer.carrier);
  expect(payload, orderedEquals('LFN-Watermark\x00$proof'.codeUnits));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  final blocked = throwsA(isA<LfnProtectedImageException>());

  testWidgets('imports show the localized warning before decoding', (
    tester,
  ) async {
    const child = SizedBox();
    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: child,
      ),
    );
    final context = tester.element(find.byWidget(child));
    final message = AppLocalizations.of(context)!.lfnArtifactsProtected;
    expect(checkEditorImageBytes(context, ordinaryPng()), isTrue);
    expect(checkEditorImageBytes(context, signedPng()), isTrue);
    expect(checkEditorImageBytes(context, jpeg(markers: 2)), isFalse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 301));
    expect(find.text(message), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 301));
  });

  testWidgets('ambiguous originals and protected masks cannot flatten', (
    _,
  ) async {
    final edit = _editor(source: jpeg(markers: 2), mode: ImageEditorMode.edit);
    await expectLater(edit.exportResult(), blocked);
    final mask = _editor(source: ordinaryPng(), mask: webp());
    await expectLater(mask.exportResult(), blocked);
    final normal = _editor(source: ordinaryPng(), mode: ImageEditorMode.edit);
    expect((await normal.exportResult()).modifiedImage, isNull);
  });

  test('local edit preserves the original until layers change', () async {
    final original = signedPng('layer-proof');
    final editor = _editor(source: original, mode: ImageEditorMode.edit);
    await _loadSource(editor);
    final unchanged = await editor.exportResult();
    expect(unchanged.hasImageChanges, isFalse);
    expect(unchanged.modifiedImage, orderedEquals(original));
    expect(unchanged.inpaintSourceImage, isNull);

    final overlay = img.Image(width: 1, height: 1)..setPixelRgb(0, 0, 0, 255, 0);
    await editor.editorState.layerManager.addLayerFromImage(
      img.encodePng(overlay),
      index: 0,
    );
    final result = await editor.exportResult();
    expect(result.hasImageChanges, isTrue);
    expect(result.inpaintSourceImage, isNull);
    expect(result.maskImage, isNull);
    final png = result.modifiedImage!;
    _expectCarrier(png, 'layer-proof');
    final image = img.decodePng(png)!;
    expect((image.width, image.height), (2, 1));
    final pixel = image.getPixel(0, 0);
    expect((pixel.r, pixel.g, pixel.b), (0, 255, 0));
    expect(image.getPixel(1, 0).r, 10);
    expect(original, orderedEquals(signedPng('layer-proof')));
  });

  test('crop is local only, not a signed inpaint source', () async {
    const crop = Rect.fromLTWH(0, 0, 1, 1);
    final editor = _editor(source: signedPng(), mode: ImageEditorMode.edit);
    await _loadSource(editor);
    editor.editorState.setFrame(crop);
    final result = await editor.exportResult();
    expect(result.hasImageChanges, isTrue);
    expect(result.compressionApplied, isFalse);
    final png = result.modifiedImage!;
    _expectCarrier(png, 'fake-proof');
    final image = img.decodePng(png)!;
    expect((image.width, image.height), (1, 1));

    final inpaint = _editor(source: signedPng());
    await _loadSource(inpaint);
    inpaint.editorState.setFrame(crop);
    await expectLater(inpaint.exportResult(), blocked);
  });

  test('local compression carries JPEG provenance into PNG', () async {
    final editor = _editor(source: jpeg(), mode: ImageEditorMode.edit);
    await _loadSource(editor);
    editor.session.compressionTarget = const EditorCompressionTarget(
      width: 1,
      height: 1,
    );
    final result = await editor.exportResult();
    expect(result.hasImageChanges, isTrue);
    expect(result.compressionApplied, isTrue);
    expect((result.outputWidth, result.outputHeight), (1, 1));
    expect(result.inpaintSourceImage, isNull);
    final png = result.modifiedImage!;
    _expectCarrier(png, 'jpeg-proof');
    final image = img.decodePng(png)!;
    expect((image.width, image.height), (1, 1));
  });

  testWidgets('unaltered inpaint source is returned byte for byte', (_) async {
    final original = signedPng();
    final editor = _editor(source: original);
    editor.session.inpaintWorkingSourceImage = ordinaryPng();
    original.fillRange(0, original.length, 0);
    final result = await editor.exportResult();
    expect(result.hasSourceImageChanges, isFalse);
    expect(result.modifiedImage, isNull);
    expect(result.inpaintSourceImage, orderedEquals(signedPng()));
    expect(() => result.inpaintSourceImage![0] = 0, throwsUnsupportedError);
  });

  test('mask-only inpaint returns a separate mask and exact source', () async {
    final original = signedPng();
    final editor = _editor(source: original);
    await _loadSource(editor);
    editor.session.inpaintWorkingSourceImage = ordinaryPng();
    final white = img.Image(width: 1, height: 1)
      ..setPixelRgb(0, 0, 255, 255, 255);
    await editor.editorState.layerManager.addLayerFromImage(
      img.encodePng(white),
      index: 0,
      role: LayerRole.mask,
    );
    final result = await editor.exportResult();
    expect(result.hasMaskChanges, isTrue);
    expect(result.hasSourceImageChanges, isFalse);
    expect(result.modifiedImage, isNull);
    expect(result.inpaintSourceImage, orderedEquals(original));
    expect(() => result.inpaintSourceImage![0] = 0, throwsUnsupportedError);
    final mask = img.decodePng(result.maskImage!)!;
    expect(mask.getPixel(0, 0).r, 255);
    expect(mask.getPixel(1, 0).r, 0);
  });

  testWidgets('inpaint blocks source edits, normalization and outpaint', (
    _,
  ) async {
    final editor = _editor(source: signedPng());
    await expectLater(editor.buildFocusOutpaintResult(), blocked);
    editor.session.sourceWasNormalized = true;
    editor.session.inpaintWorkingSourceImage = ordinaryPng();
    await expectLater(editor.exportResult(), blocked);
    editor.session.sourceWasNormalized = false;
    editor.session.compressionTarget = const EditorCompressionTarget(
      width: 1,
      height: 1,
    );
    await expectLater(editor.exportResult(), blocked);
    editor.session.compressionTarget = null;
    editor.editorState.layerManager.addLayer();
    await expectLater(editor.exportResult(), blocked);
  });
}
