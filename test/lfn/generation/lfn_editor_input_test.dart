import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/lfn/lfn_image_container.dart';
import 'package:nai_launcher/core/utils/editor_compression_utils.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/widgets/image_editor/controllers/editor_compression_controller.dart';
import 'package:nai_launcher/presentation/widgets/image_editor/export/editor_result_exporter.dart';
import 'package:nai_launcher/presentation/widgets/image_editor/frame/editor_frame_controller.dart';
import 'package:nai_launcher/presentation/widgets/image_editor/image_editor_controller.dart';
import 'package:nai_launcher/presentation/widgets/image_editor/image_editor_types.dart';
import 'package:nai_launcher/presentation/widgets/image_editor/layers/image_layer_source.dart';
import 'package:nai_launcher/presentation/widgets/image_editor/widgets/editor_image_import.dart';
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
    expect(checkEditorImageBytes(context, jpeg(markers: 2)), isFalse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 301));
    expect(find.text(message), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 301));
  });

  testWidgets('local edits and pre-existing protected masks cannot flatten', (
    _,
  ) async {
    final edit = _editor(source: signedPng(), mode: ImageEditorMode.edit);
    await expectLater(edit.exportResult(), blocked);
    final mask = _editor(source: ordinaryPng(), mask: webp());
    await expectLater(mask.exportResult(), blocked);
    final normal = _editor(source: ordinaryPng(), mode: ImageEditorMode.edit);
    expect((await normal.exportResult()).modifiedImage, isNull);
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
