import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/core/editor_state.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/core/layer_role_policy.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/core/mask_paint_style.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/layers/layer.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/layers/layer_role.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/tools/brush_tool.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/tools/eraser_tool.dart';
import 'package:lfn_launcher/presentation/widgets/image_editor/tools/tool_base.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // EditorState 构造时会异步读取工具设置
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('mask layers keep their own brush size, color and opacity', () {
    final session = _inpaintSession();
    final state = session.state;
    final brush = state.tools.whereType<BrushTool>().single;
    state.setTool(brush);
    state.setForegroundColor(const Color(0xFF123456));

    state.layerManager.setActiveLayer(session.image.id);
    state.setBrushSize(12);
    state.setBrushOpacity(0.3);
    expect(state.paintColor, const Color(0xFF123456));
    expect(state.brushOpacity, 0.3);

    state.layerManager.setActiveLayer(session.mask.id);
    expect(state.brushSize, brush.maskSize);
    expect(state.paintColor, MaskPaintStyle.color);
    expect(state.brushOpacity, MaskPaintStyle.opacity);

    state.setBrushSize(64);
    state.setBrushOpacity(0.9);
    expect(state.brushSize, 64);
    expect(state.brushOpacity, MaskPaintStyle.opacity);

    state.layerManager.setActiveLayer(session.image.id);
    expect(state.brushSize, 12);
    expect(brush.settings.opacity, 0.3);
  });

  test('strokes follow the active layer role', () {
    final session = _inpaintSession();
    final state = session.state;
    final brush = state.tools.whereType<BrushTool>().single;
    state.setTool(brush);
    state.setForegroundColor(const Color(0xFF123456));
    brush.setOpacity(0.4);
    brush.setHardness(0.2);

    state.layerManager.setActiveLayer(session.mask.id);
    _drawLine(brush, state);
    final maskStroke = session.mask.strokes.single;
    expect(maskStroke.color, MaskPaintStyle.color);
    expect(maskStroke.opacity, MaskPaintStyle.opacity);
    expect(maskStroke.hardness, MaskPaintStyle.hardness);
    expect(maskStroke.size, brush.maskSize);

    state.layerManager.setActiveLayer(session.image.id);
    _drawLine(brush, state);
    final imageStroke = session.image.strokes.single;
    expect(imageStroke.color, const Color(0xFF123456));
    expect(imageStroke.opacity, 0.4);
    expect(imageStroke.hardness, 0.2);
  });

  test('brush presets and layer switches preserve independent shapes', () {
    final session = _inpaintSession();
    final state = session.state;
    final brush = state.tools.whereType<BrushTool>().single;
    state.layerManager.setActiveLayer(session.image.id);
    brush.setShapeFor(state, BrushShape.square);
    brush.applyPreset(defaultBrushPresets.first, 0);
    expect(brush.shapeFor(state), BrushShape.square);
    expect(brush.settings.size, defaultBrushPresets.first.size);
    expect(BrushSettings.fromJson(brush.settings.toJson()).shape, BrushShape.square);
    expect(BrushSettings.fromJson({}).shape, BrushShape.round);
    expect(BrushSettings.fromJson({'shape': 'old'}).shape, BrushShape.round);
    state.layerManager.setActiveLayer(session.mask.id);
    expect(brush.shapeFor(state), BrushShape.round);
    _drawLine(brush, state);
    expect(session.mask.strokes.single.shape, BrushShape.round);
    state.layerManager.setActiveLayer(session.image.id);
    _drawLine(brush, state);
    expect(session.image.strokes.single.shape, BrushShape.square);
  });

  test('reopening restores separate brush and eraser tips for each role', () async {
    final first = _inpaintSession();
    final state = first.state;
    await state.toolManager.settingsReady;
    final brush = state.currentTool! as BrushTool;
    brush
      ..setShape(BrushShape.square)
      ..setMaskShape(BrushShape.round)
      ..setSize(9)
      ..setMaskSize(43);
    state.setToolById('eraser');
    final eraser = state.currentTool! as EraserTool;
    eraser
      ..setShape(BrushShape.round)
      ..setMaskShape(BrushShape.square)
      ..setSize(15)
      ..setMaskSize(31);
    state.switchToPreviousTool();
    await state.toolManager.settingsManager.save();

    final next = _inpaintSession();
    await next.state.toolManager.settingsReady;
    final restoredBrush = next.state.currentTool! as BrushTool;
    next.state.layerManager.setActiveLayer(next.image.id);
    expect(restoredBrush.shapeFor(next.state), BrushShape.square);
    expect(next.state.brushSize, 9);
    next.state.layerManager.setActiveLayer(next.mask.id);
    expect(restoredBrush.shapeFor(next.state), BrushShape.round);
    expect(next.state.brushSize, 43);
    next.state.setToolById('eraser');
    final restoredEraser = next.state.currentTool! as EraserTool;
    expect(restoredEraser.shapeFor(next.state), BrushShape.square);
    expect(next.state.brushSize, 31);
    next.state.layerManager.setActiveLayer(next.image.id);
    expect(restoredEraser.shapeFor(next.state), BrushShape.round);
    expect(next.state.brushSize, 15);
  });

  test('brush and eraser snapshot their tips for preview, undo and redo', () {
    final session = _inpaintSession();
    final state = session.state;
    final brush = state.tools.whereType<BrushTool>().single;
    final eraser = state.tools.whereType<EraserTool>().single;
    state.layerManager.setActiveLayer(session.mask.id);
    brush.setShapeFor(state, BrushShape.square);
    state.setBrushSize(14);
    brush.onPointerDown(const PointerDownEvent(position: Offset(20, 20)), state);
    brush.setShapeFor(state, BrushShape.round);
    state.setBrushSize(22);
    brush.onPointerMove(const PointerMoveEvent(position: Offset(50, 20)), state);
    final preview = state.liveLayerStroke!;
    expect(preview.shape, BrushShape.square);
    expect(preview.size, 14);
    expect(preview.points, hasLength(2));
    brush.onPointerUp(const PointerUpEvent(position: Offset(50, 20)), state);
    expect(state.activeStroke, isNull);
    expect(session.mask.strokes.single.points, isNot(same(preview.points)));
    expect(session.mask.strokes.single.shape, BrushShape.square);

    state.setTool(eraser);
    state.layerManager.setActiveLayer(session.image.id);
    state.setBrushSize(24);
    state.setBrushHardness(0.3);
    state.layerManager.setActiveLayer(session.mask.id);
    state.setBrushSize(8);
    state.setBrushHardness(0.9);
    expect(eraser.hardnessFor(state), MaskPaintStyle.hardness);
    eraser.setShapeFor(state, BrushShape.square);
    eraser.onPointerDown(const PointerDownEvent(position: Offset(28, 20)), state);
    eraser.setShapeFor(state, BrushShape.round);
    expect(state.liveLayerStroke!.shape, BrushShape.square);
    expect(state.liveLayerStroke!.isEraser, isTrue);
    eraser.onPointerUp(const PointerUpEvent(position: Offset(28, 20)), state);
    expect(state.undo(), isTrue);
    expect(session.mask.strokes.single.isEraser, isFalse);
    expect(state.undo(), isTrue);
    expect(session.mask.strokes, isEmpty);
    state.layerManager.setActiveLayer(session.image.id);
    expect(eraser.shapeFor(state), BrushShape.round);
    expect(eraser.getCursorRadius(state), 12);
    expect(state.brushSize, 24);
    expect(eraser.hardnessFor(state), 0.3);
    expect(state.redo(), isTrue);
    expect(state.redo(), isTrue);
    expect(session.image.strokes, isEmpty);
    final strokes = session.mask.strokes;
    expect(strokes.map((s) => s.shape), everyElement(BrushShape.square));
    expect(strokes.map((s) => s.size), [14, 8]);
    expect(strokes.last.isEraser, isTrue);
    expect(strokes.last.hardness, MaskPaintStyle.hardness);
    session.mask.translateContent(const Offset(2, -2));
    final moved = session.mask.toHardEdgeMaskStrokes();
    expect(moved.map((s) => s.shape), everyElement(BrushShape.square));
    expect(moved.last.points.single, const Offset(30, 18));
  });

  test('changing layers cancels the live tip instead of painting another layer', () {
    final session = _inpaintSession();
    final state = session.state;
    state.layerManager.setActiveLayer(session.mask.id);
    state.startStroke(const Offset(10, 10));
    expect(state.liveLayerStroke, isNotNull);
    state.layerManager.setActiveLayer(session.image.id);
    expect(state.activeStroke, isNull);
    expect(state.isDrawing, isFalse);
    expect(state.canUndo, isFalse);
    expect(session.image.strokes, isEmpty);
  });

  test('the eraser always clears a mask with a hard edge', () {
    final session = _inpaintSession();
    final state = session.state;
    final eraser = state.tools.whereType<EraserTool>().single;
    state.setTool(eraser);
    eraser.setHardness(0.2);

    state.layerManager.setActiveLayer(session.mask.id);
    _drawLine(eraser, state);
    state.layerManager.setActiveLayer(session.image.id);
    _drawLine(eraser, state);

    expect(session.mask.strokes.single.hardness, MaskPaintStyle.hardness);
    expect(session.image.strokes.single.hardness, 0.2);
  });
}

({EditorState state, Layer image, Layer mask}) _inpaintSession() {
  final state = EditorState();
  addTearDown(state.dispose);
  final layers = state.layerManager;
  final image = layers.addLayer(name: 'image');
  final mask = layers.addLayer(name: 'mask', index: 0, role: LayerRole.mask);
  state.setRolePolicy(LayerRolePolicy.inpaint(protectedLayerId: image.id));
  state.setFrame(const Rect.fromLTWH(0, 0, 100, 100));
  return (state: state, image: image, mask: mask);
}

void _drawLine(EditorTool tool, EditorState state) {
  tool.onPointerDown(const PointerDownEvent(position: Offset(10, 10)), state);
  tool.onPointerMove(const PointerMoveEvent(position: Offset(30, 30)), state);
  tool.onPointerUp(const PointerUpEvent(position: Offset(30, 30)), state);
}
