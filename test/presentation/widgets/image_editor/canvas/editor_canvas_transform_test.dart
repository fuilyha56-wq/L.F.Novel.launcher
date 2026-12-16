import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/canvas/editor_canvas.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/canvas/transform_overlay_painter.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/core/editor_state.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/core/input_handler.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/layers/layer.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/tools/move_tool.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../layers/layer_pixel_test_helpers.dart';

const _layerRect = Rect.fromLTWH(50, 50, 100, 100);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('the transform box is drawn only for the move tool', (
    tester,
  ) async {
    final (state, _) = await _pumpCanvas(tester);
    expect(_overlay(tester), findsOneWidget);

    state.setToolById('brush');
    await tester.pumpAndSettle();
    expect(_overlay(tester), findsNothing);
  });

  testWidgets('hovering a corner shows a resize cursor', (tester) async {
    final (state, _) = await _pumpCanvas(tester);
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: const Offset(5, 5));
    addTearDown(gesture.removePointer);

    await gesture.moveTo(_screen(state, _layerRect.bottomRight));
    await tester.pumpAndSettle();
    expect(_cursor(tester), SystemMouseCursors.resizeUpLeftDownRight);

    await gesture.moveTo(_screen(state, _layerRect.center));
    await tester.pumpAndSettle();
    expect(_cursor(tester), SystemMouseCursors.move);
  });

  testWidgets('a corner drag scales the layer; Enter applies, Esc cancels', (
    tester,
  ) async {
    final (state, layer) = await _pumpCanvas(tester);
    final transformer = state.layerTransformer;

    await _drag(
      tester,
      _screen(state, _layerRect.bottomRight),
      _screen(state, const Offset(250, 250)),
    );
    expect(transformer.isActive, isTrue);
    expect(layer.contentBounds, const Rect.fromLTWH(50, 50, 200, 200));

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(transformer.isActive, isFalse);
    expect(layer.contentBounds, const Rect.fromLTWH(50, 50, 200, 200));
    expect(state.historyManager.undoStackSize, 1);

    await _drag(
      tester,
      _screen(state, const Offset(250, 250)),
      _screen(state, const Offset(150, 150)),
    );
    expect(layer.contentBounds, const Rect.fromLTWH(50, 50, 100, 100));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(transformer.isActive, isFalse);
    expect(layer.contentBounds, const Rect.fromLTWH(50, 50, 200, 200));
    expect(state.historyManager.undoStackSize, 1);
  });

  testWidgets('Ctrl+T switches to the move tool and opens a transform', (
    tester,
  ) async {
    final (state, _) = await _pumpCanvas(tester);
    state.setToolById('brush');
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(state.currentTool, isA<MoveTool>());
    expect(state.layerTransformer.isActive, isTrue);
  });

  testWidgets('switching tools keeps the applied result', (tester) async {
    final (state, layer) = await _pumpCanvas(tester);
    await _drag(
      tester,
      _screen(state, _layerRect.bottomRight),
      _screen(state, const Offset(200, 200)),
    );
    expect(state.layerTransformer.isActive, isTrue);

    state.setToolById('brush');
    await tester.pumpAndSettle();
    expect(state.layerTransformer.isActive, isFalse);
    expect(layer.contentBounds.size, const Size(150, 150));
  });

  testWidgets('rotation crosses the dead zone smoothly in both directions', (
    tester,
  ) async {
    final (state, _) = await _pumpCanvas(tester);
    final input = _inputFor(state);
    final view = state.canvasController;
    const focal = Offset(115, 75);
    view.setRotation(0.4);
    expect(state.layerTransformer.begin(), isTrue);
    for (final sign in [1.0, -1.0]) {
      final initial = view.rotation;
      final anchor = view.screenToCanvas(focal, frame: state.frame);
      // No touch pointers: a trackpad controls the view even in transform mode.
      input.handleScaleStart(ScaleStartDetails(focalPoint: focal, pointerCount: 2));
      void turn(double radians, {double scale = 1}) => input.handleScaleUpdate(
        ScaleUpdateDetails(
          focalPoint: focal,
          pointerCount: 2,
          rotation: sign * radians,
          scale: scale,
        ),
      );

      turn(0.059, scale: 1.5);
      expect(view.rotation, initial);
      expect(view.scale, closeTo(1.5, 1e-9));
      turn(0.06);
      expect(view.rotation, initial);
      expect(view.scale, closeTo(1, 1e-9));
      turn(0.061);
      expect(view.rotation, closeTo(initial + sign * 0.001, 1e-9));
      turn(0.058);
      expect(view.rotation, closeTo(initial - sign * 0.002, 1e-9));
      expect((_screen(state, anchor) - focal).distance, lessThan(1e-8));
      expect(state.layerTransformer.isDragging, isFalse);
      input.handleScaleEnd(ScaleEndDetails());
    }
  });

  testWidgets('an update without start rebases scale and unwraps rotation', (
    tester,
  ) async {
    final (state, _) = await _pumpCanvas(tester);
    final input = _inputFor(state);
    final view = state.canvasController
      ..setScale(2)
      ..setRotation(-0.3);
    void update(double angle, double scale) => input.handleScaleUpdate(
      ScaleUpdateDetails(
        focalPoint: const Offset(130, 100),
        pointerCount: 2,
        rotation: angle,
        scale: scale,
      ),
    );

    update(math.pi - 0.015, 1.5);
    expect(view.scale, closeTo(2, 1e-9));
    expect(view.rotation, -0.3);
    update(-math.pi + 0.005, 1.5);
    expect(view.rotation, -0.3);
    update(-math.pi + 0.065, 3);
    expect(view.rotation, closeTo(-0.28, 1e-9));
    expect(view.scale, closeTo(4, 1e-9));
    input.handleScaleEnd(ScaleEndDetails());
  });

  testWidgets('mirrored tool pinch keeps fine rotation outside the view filter', (
    tester,
  ) async {
    final (state, _) = await _pumpCanvas(tester);
    state.canvasController.toggleMirrorHorizontal();
    expect(state.layerTransformer.begin(), isTrue);
    final input = _inputFor(state);
    final focal = _screen(state, _layerRect.center);
    for (final pointer in [1, 2]) {
      input.handlePointerDown(
        PointerDownEvent(
          pointer: pointer,
          kind: PointerDeviceKind.touch,
          position: focal + Offset(pointer == 1 ? -15 : 15, 0),
        ),
      );
    }
    input.handleScaleStart(ScaleStartDetails(focalPoint: focal, pointerCount: 2));
    for (final rotation in [0.2, 0.22]) {
      input.handleScaleUpdate(
        ScaleUpdateDetails(
          focalPoint: focal,
          pointerCount: 2,
          rotation: rotation,
        ),
      );
    }
    expect(state.layerTransformer.params!.rotation, closeTo(-0.02, 1e-9));
    expect(state.canvasController.rotation, 0);
    expect(state.canvasController.offset, Offset.zero);
    input.handlePointerCancel(const PointerCancelEvent(pointer: 2));
    input.handlePointerUp(const PointerUpEvent(pointer: 1));
    expect(state.layerTransformer.isDragging, isFalse);
  });

  testWidgets('cancel rolls back the tool pinch and ignores the remaining finger', (
    tester,
  ) async {
    final (state, layer) = await _pumpCanvas(tester);
    expect(state.layerTransformer.begin(), isTrue);
    final before = state.historyManager.undoStackSize;
    final a = await tester.startGesture(const Offset(80, 100), pointer: 1);
    final b = await tester.startGesture(const Offset(120, 100), pointer: 2);
    for (var step = 0; step < 3; step++) {
      await a.moveBy(const Offset(-20, 0));
      await b.moveBy(const Offset(20, 0));
      await tester.pump();
    }
    expect(state.layerTransformer.isDragging, isTrue);
    expect(state.layerTransformer.params!.scaleX, greaterThan(1));
    await b.cancel();
    await a.moveBy(const Offset(60, 40));
    await a.up();
    await tester.pump();
    expect(state.layerTransformer.isDragging, isFalse);
    expect(state.layerTransformer.params!.scaleX, 1);
    expect(state.historyManager.undoStackSize, before);
    expect(layer.contentBounds, _layerRect);
    expect(state.canvasController.scale, 1);
    expect(state.canvasController.offset, Offset.zero);
  });

  testWidgets('edge controls and palm touches never join a canvas pinch', (
    tester,
  ) async {
    final (state, _) = await _pumpCanvas(tester, suppress: (p) => p.dx >= 300);
    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
      final first = await tester.startGesture(
        const Offset(100, 100),
        pointer: 1,
        kind: kind,
      );
      final other = await tester.startGesture(
        Offset(kind == PointerDeviceKind.touch ? 320 : 220, 100),
        pointer: 2,
      );
      await other.moveBy(const Offset(-40, 30));
      await other.moveBy(const Offset(-30, 40));
      await tester.pump();
      await other.up();
      await first.up();
      await tester.pump();
      expect(state.canvasController.scale, 1);
      expect(state.canvasController.offset, Offset.zero);
      expect(state.canvasController.rotation, 0);
    }
  });

  testWidgets('a two-finger tap releases the view before the next drag', (
    tester,
  ) async {
    final (state, layer) = await _pumpCanvas(tester);
    final a = await tester.startGesture(const Offset(190, 200), pointer: 1);
    final b = await tester.startGesture(const Offset(210, 200), pointer: 2);
    await b.up();
    await a.up();
    await tester.pump();

    expect(state.layerTransformer.begin(), isTrue);
    final start = _screen(state, _layerRect.center);
    final drag = await tester.startGesture(start, pointer: 3);
    await drag.moveBy(const Offset(30, 0));
    await drag.up();
    await tester.pump();
    expect(layer.contentBounds, _layerRect.shift(const Offset(30, 0)));
    expect(state.canvasController.offset, Offset.zero);
  });

  testWidgets('two fingers zoom the view until a transform is open', (
    tester,
  ) async {
    final (state, layer) = await _pumpCanvas(tester);
    final scaleBefore = state.canvasController.scale;

    await _pinch(tester, const Offset(190, 200), const Offset(210, 200), 60);
    expect(state.canvasController.scale, greaterThan(scaleBefore));
    expect(layer.contentBounds, _layerRect);

    final scaleDuringTransform = state.canvasController.scale;
    expect(state.layerTransformer.begin(), isTrue);
    await _pinch(tester, const Offset(190, 200), const Offset(210, 200), 60);
    expect(state.canvasController.scale, scaleDuringTransform);
    expect(layer.contentBounds.width, greaterThan(_layerRect.width));
    expect(state.layerTransformer.isActive, isTrue);
  });

  testWidgets('a second finger continues a one-finger drag where it is', (
    tester,
  ) async {
    final (state, layer) = await _pumpCanvas(tester);
    expect(state.layerTransformer.begin(), isTrue);
    final start = _screen(state, _layerRect.center);
    final dragged = _screen(state, _layerRect.center + const Offset(40, 0));
    final moved = _layerRect.shift(const Offset(40, 0));

    final first = await tester.startGesture(start, pointer: 1);
    await first.moveTo(Offset.lerp(start, dragged, 0.5)!);
    await first.moveTo(dragged);
    await tester.pump();
    final second = await tester.startGesture(
      dragged + const Offset(0, 60),
      pointer: 2,
    );
    await second.moveTo(dragged + const Offset(0, 61));
    await tester.pump();
    expect(layer.contentBounds, moved);

    await first.up();
    await second.up();
    await tester.pump();
    expect(layer.contentBounds, moved);
    expect(state.historyManager.undoStackSize, 1);
  });
}

InputHandler _inputFor(EditorState state) {
  final focusNode = FocusNode();
  addTearDown(focusNode.dispose);
  return InputHandler(state: state, focusNode: focusNode, onStateChanged: () {});
}

Future<(EditorState, Layer)> _pumpCanvas(
  WidgetTester tester, {
  bool Function(Offset)? suppress,
}) async {
  final state = EditorState()..setCanvasSize(const Size(400, 400));
  addTearDown(state.dispose);
  final layer = state.layerManager.addLayer(name: 'layer');
  final image = await tester.runAsync(
    () => solidImage(100, 100, const Color(0xFFFF0000)),
  );
  state.layerManager.replaceLayerBaseImageSync(
    layer.id,
    image!,
    null,
    offset: _layerRect.topLeft,
  );
  state.setToolById(MoveTool.toolId);

  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 400,
          height: 400,
          child: EditorCanvas(state: state, shouldSuppressPointerInput: suppress),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (state, layer);
}

Finder _overlay(WidgetTester tester) => find.byWidgetPredicate(
  (widget) =>
      widget is CustomPaint && widget.painter is TransformOverlayPainter,
);

MouseCursor _cursor(WidgetTester tester) {
  return tester
      .widget<MouseRegion>(
        find
            .descendant(
              of: find.byType(EditorCanvas),
              matching: find.byType(MouseRegion),
            )
            .first,
      )
      .cursor;
}

Offset _screen(EditorState state, Offset document) =>
    state.canvasController.canvasToScreen(document, frame: state.frame);

Future<void> _drag(WidgetTester tester, Offset from, Offset to) async {
  final gesture = await tester.startGesture(
    from,
    kind: PointerDeviceKind.mouse,
  );
  await gesture.moveTo(Offset.lerp(from, to, 0.5)!);
  await gesture.moveTo(to);
  await gesture.up();
  await tester.pump();
}

Future<void> _pinch(
  WidgetTester tester,
  Offset first,
  Offset second,
  double spread,
) async {
  final a = await tester.startGesture(first, pointer: 1);
  final b = await tester.startGesture(second, pointer: 2);
  await tester.pump();
  for (var step = 1; step <= 4; step++) {
    final offset = Offset(spread * step / 4, 0);
    await a.moveTo(first - offset);
    await b.moveTo(second + offset);
    await tester.pump();
  }
  await a.up();
  await b.up();
  await tester.pump();
}
