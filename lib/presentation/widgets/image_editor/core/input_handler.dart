import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../tools/closed_region_fill_tool.dart';
import '../tools/tool_base.dart' show EditorTool;
import 'editor_state.dart';
import 'editor_view_action.dart';

/// 键盘状态管理
class KeyboardState {
  bool isSpacePressed = false;
  bool isShiftPressed = false;
  bool isCtrlPressed = false;
  bool isAltPressed = false;

  /// 从硬件键盘同步状态
  void syncFromHardware() {
    final keyboard = HardwareKeyboard.instance;
    isShiftPressed = keyboard.isShiftPressed;
    isCtrlPressed = keyboard.isControlPressed;
    isAltPressed = keyboard.isAltPressed;
  }

  /// 从事件更新状态
  void updateFromEvent(KeyEvent event) {
    final isDown = event is KeyDownEvent;
    final isUp = event is KeyUpEvent;

    if (event.logicalKey == LogicalKeyboardKey.space) {
      if (isDown) isSpacePressed = true;
      if (isUp) isSpacePressed = false;
    }

    if (event.logicalKey == LogicalKeyboardKey.shiftLeft ||
        event.logicalKey == LogicalKeyboardKey.shiftRight) {
      if (isDown) isShiftPressed = true;
      if (isUp) isShiftPressed = HardwareKeyboard.instance.isShiftPressed;
    }

    if (event.logicalKey == LogicalKeyboardKey.controlLeft ||
        event.logicalKey == LogicalKeyboardKey.controlRight) {
      if (isDown) isCtrlPressed = true;
      if (isUp) isCtrlPressed = HardwareKeyboard.instance.isControlPressed;
    }

    if (event.logicalKey == LogicalKeyboardKey.altLeft ||
        event.logicalKey == LogicalKeyboardKey.altRight) {
      if (isDown) isAltPressed = true;
      if (isUp) isAltPressed = HardwareKeyboard.instance.isAltPressed;
    }
  }

  /// 重置状态
  void reset() {
    isSpacePressed = false;
    isShiftPressed = false;
    isCtrlPressed = false;
    isAltPressed = false;
  }
}

/// 手势状态管理
class GestureState {
  /// 是否正在平移
  bool isPanning = false;

  /// 是否中键平移
  bool isMiddleButtonPanning = false;

  /// 是否主按钮（左键）按下
  bool isPrimaryButtonDown = false;

  /// 是否处于笔刷大小调整模式
  bool isBrushSizeMode = false;

  /// 上一次平移位置
  Offset? lastPanPosition;

  /// 笔刷大小调整起始位置
  Offset? brushSizeStartPosition;

  /// 初始笔刷大小
  double initialBrushSize = 0;

  /// 初始缩放比例
  double initialScale = 1.0;

  /// 旋转只在首次越过死区时扣除阈值，随后跟随手指的相对角度。
  static const _rotationDeadzone = 0.06; // 约 3.4°
  double initialRotation = 0.0;
  double _lastRotation = 0.0;
  double _rotationOrigin = 0.0;
  bool _rotationUnlocked = false;

  double canvasRotation(double rotation) {
    // atan2 在 ±π 处换边；跨界的小幅抖动不应解锁旋转。
    final step = rotation - _lastRotation;
    if (step.abs() > math.pi) _rotationOrigin += step.sign * 2 * math.pi;
    _lastRotation = rotation;
    final delta = rotation - _rotationOrigin;
    if (!_rotationUnlocked) {
      if (delta.abs() <= _rotationDeadzone) return initialRotation;
      _rotationOrigin += delta.sign * _rotationDeadzone;
      _rotationUnlocked = true;
    }
    return initialRotation + (rotation - _rotationOrigin);
  }

  /// 光标位置
  Offset? cursorPosition;

  /// 双指第一帧确定归属。未接管时，整段手势只改变视图。
  bool multiTouchDecided = false;
  EditorTool? multiTouchOwner;
  double toolMultiTouchBaseScale = 1.0;
  double toolMultiTouchBaseRotation = 0.0;

  void resetMultiTouch({double rotation = 0.0}) {
    multiTouchDecided = false;
    multiTouchOwner = null;
    toolMultiTouchBaseScale = 1.0;
    toolMultiTouchBaseRotation = 0.0;
    _rotationUnlocked = false;
    _lastRotation = _rotationOrigin = rotation;
  }

  /// 重置状态
  void reset() {
    isPanning = false;
    isMiddleButtonPanning = false;
    isPrimaryButtonDown = false;
    isBrushSizeMode = false;
    lastPanPosition = null;
    brushSizeStartPosition = null;
    initialBrushSize = 0;
    initialScale = 1.0;
    initialRotation = 0.0;
    resetMultiTouch();
  }
}

final Map<LogicalKeyboardKey, Offset> _arrowDirections = {
  LogicalKeyboardKey.arrowLeft: const Offset(-1, 0),
  LogicalKeyboardKey.arrowRight: const Offset(1, 0),
  LogicalKeyboardKey.arrowUp: const Offset(0, -1),
  LogicalKeyboardKey.arrowDown: const Offset(0, 1),
};

/// 输入处理器
/// 负责处理键盘、鼠标、手势等输入事件
class InputHandler {
  final EditorState state;
  final KeyboardState keyboard = KeyboardState();
  final GestureState gesture = GestureState();
  final Set<int> _activeTouchPointers = <int>{};
  bool _waitingForLift = false;
  int? _drawingPointerId;
  PointerDeviceKind? _drawingPointerKind;
  EditorTool? _drawingTool;

  // 工具切换会停用旧工具，余下的移动和抬指不应交给新工具。
  EditorTool? get _drawingOwner =>
      identical(_drawingTool, state.currentTool) ? _drawingTool : null;

  /// 焦点节点引用（用于检查焦点状态）
  final FocusNode focusNode;

  /// 状态变化回调（通知 UI 更新光标等）
  final VoidCallback onStateChanged;

  InputHandler({
    required this.state,
    required this.focusNode,
    required this.onStateChanged,
  });

  /// Alt 按下或拾色器工具生效时，画布改用跟随光标的放大镜覆盖层
  bool get isColorPickerActive =>
      state.currentTool?.id == 'color_picker' || keyboard.isAltPressed;

  /// 更新光标位置。
  ///
  /// 位置变化只写 cursorNotifier 驱动光标层重绘；只有光标层挂载与否发生翻转、
  /// 或放大镜覆盖层需要跟随定位时才请求 widget 重建，避免每个指针事件都重排画布子树。
  void _setCursorPosition(Offset? position, {bool forceRepaint = false}) {
    final wasVisible = gesture.cursorPosition != null;
    gesture.cursorPosition = position;
    if (forceRepaint && state.cursorNotifier.value == position) {
      state.notifyCursorVisualChange();
    } else {
      state.cursorNotifier.value = position;
    }
    if (wasVisible != (position != null) || isColorPickerActive) {
      onStateChanged();
    }
  }

  static bool _isStylus(PointerDeviceKind? kind) =>
      kind == PointerDeviceKind.stylus ||
      kind == PointerDeviceKind.invertedStylus;

  /// 触控笔可以替换先落下的单指；掌触、第三指和其他设备不加入已有手势。
  bool _acceptsPointer(PointerDownEvent event) {
    if (_waitingForLift || gesture.isBrushSizeMode || gesture.isMiddleButtonPanning) {
      return false;
    }
    if (event.kind == PointerDeviceKind.touch) {
      return _activeTouchPointers.length < 2 &&
          (_drawingPointerKind == null ||
              _drawingPointerKind == PointerDeviceKind.touch);
    }
    if (_isStylus(event.kind) && _drawingPointerKind == PointerDeviceKind.touch) {
      return true;
    }
    return _activeTouchPointers.isEmpty && _drawingPointerId == null;
  }

  /// 复位笔刷尺寸模式和中键平移。
  void cancelTransientGestures() {
    var changed = false;
    if (gesture.isBrushSizeMode) {
      gesture.isBrushSizeMode = false;
      gesture.brushSizeStartPosition = null;
      changed = true;
    }
    if (gesture.isMiddleButtonPanning) {
      gesture.isMiddleButtonPanning = false;
      gesture.lastPanPosition = null;
      changed = true;
    }
    if (changed) {
      onStateChanged();
    }
  }

  /// 处理键盘事件
  KeyEventResult handleKeyEvent(FocusNode node, KeyEvent event) {
    final isDown = event is KeyDownEvent;
    final isUp = event is KeyUpEvent;

    // 同步修饰键状态
    keyboard.syncFromHardware();
    keyboard.updateFromEvent(event);

    // 空格键 - 进入平移模式
    if (event.logicalKey == LogicalKeyboardKey.space) {
      onStateChanged();
      return KeyEventResult.handled;
    }

    // Shift 键
    if (event.logicalKey == LogicalKeyboardKey.shiftLeft ||
        event.logicalKey == LogicalKeyboardKey.shiftRight) {
      return KeyEventResult.handled;
    }

    // Ctrl 键
    if (event.logicalKey == LogicalKeyboardKey.controlLeft ||
        event.logicalKey == LogicalKeyboardKey.controlRight) {
      return KeyEventResult.handled;
    }

    // Alt 键 - 临时切换到拾色器（当前工具自行处理 Alt 时跳过）
    if (event.logicalKey == LogicalKeyboardKey.altLeft ||
        event.logicalKey == LogicalKeyboardKey.altRight) {
      final currentTool = state.currentTool;
      if (currentTool != null && currentTool.handlesAltKey) {
        return KeyEventResult.handled;
      }
      if (isDown) {
        state.enterTemporaryColorPicker();
      } else if (isUp && !keyboard.isAltPressed) {
        state.exitTemporaryColorPicker();
      }
      return KeyEventResult.handled;
    }

    // Ctrl 快捷键
    if (isDown && keyboard.isCtrlPressed) {
      switch (event.logicalKey) {
        case LogicalKeyboardKey.keyZ:
          if (keyboard.isShiftPressed) {
            state.redo();
          } else {
            state.undo();
          }
          return KeyEventResult.handled;
        case LogicalKeyboardKey.keyY:
          state.redo();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.digit0:
          EditorViewAction.actualSize.perform(state);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.equal:
        case LogicalKeyboardKey.add:
          state.canvasController.zoomIn();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.minus:
          state.canvasController.zoomOut();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.keyT:
          state.beginFreeTransform();
          return KeyEventResult.handled;
      }
    }

    // Krita 风格视图快捷键（无修饰键）
    if (isDown && !keyboard.isCtrlPressed) {
      final viewAction = EditorViewAction.forShortcut(event.logicalKey);
      if (viewAction != null) {
        viewAction.perform(state);
        return KeyEventResult.handled;
      }

      switch (event.logicalKey) {
        case LogicalKeyboardKey.keyX:
          state.swapColors();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.bracketLeft:
          state.setBrushSize(state.brushSize - 5);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.bracketRight:
          state.setBrushSize(state.brushSize + 5);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.keyI:
          state.decreaseBrushOpacity();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.keyO:
          state.increaseBrushOpacity();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.escape:
          // 拖动中的工具（移动、选区、取景框）一并放弃本次手势；没有手势时交给工具取消待定操作
          final hadGesture = _drawingPointerId != null;
          _cancelDrawingPointer();
          state.cancelStroke();
          if (!hadGesture) state.currentTool?.onEscape(state);
          return KeyEventResult.handled;
        case LogicalKeyboardKey.enter:
        case LogicalKeyboardKey.numpadEnter:
          if (state.currentTool?.onConfirm(state) ?? false) {
            return KeyEventResult.handled;
          }
        case LogicalKeyboardKey.delete:
        case LogicalKeyboardKey.backspace:
          if (state.selectionPath != null) {
            state.layerCommands.clearSelectionPixels();
          }
          return KeyEventResult.handled;
      }
    }

    // 方向键微移：1 像素，按住 Shift 为 10 像素
    if ((isDown || event is KeyRepeatEvent) && !keyboard.isCtrlPressed) {
      final direction = _arrowDirections[event.logicalKey];
      final tool = state.currentTool;
      if (direction != null && tool != null) {
        final step = keyboard.isShiftPressed ? 10.0 : 1.0;
        if (tool.onArrowNudge(state, direction * step)) {
          return KeyEventResult.handled;
        }
      }
    }

    return KeyEventResult.ignored;
  }

  /// 硬件键盘处理（优先级高于 IME，用于工具快捷键）
  bool handleHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (!focusNode.hasFocus) return false;
    if (HardwareKeyboard.instance.isControlPressed) return false;

    // 处理工具快捷键
    for (final tool in state.tools) {
      if (tool.shortcutKey == event.logicalKey && tool.isAvailableIn(state)) {
        state.setTool(tool);
        return true;
      }
    }

    return false;
  }

  /// 处理鼠标滚轮
  void handlePointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      final delta = event.scrollDelta.dy;
      if (delta < 0) {
        state.canvasController.zoomIn(focalPoint: event.localPosition);
      } else {
        state.canvasController.zoomOut(focalPoint: event.localPosition);
      }
    }
  }

  /// 处理鼠标悬停
  void handlePointerHover(PointerHoverEvent event) {
    _setCursorPosition(event.localPosition);

    // 触发工具的悬停事件
    final tool = state.currentTool;
    if (tool != null) {
      final canvasPosition = state.canvasController.screenToCanvas(
        event.localPosition,
        frame: state.frame,
      );
      tool.onPointerHover(
        PointerHoverEvent(position: canvasPosition, kind: event.kind),
        state,
      );
    }
  }

  /// 接收后才允许该指针进入缩放识别器。
  bool handlePointerDown(PointerDownEvent event) {
    if (!_acceptsPointer(event)) return false;
    keyboard.syncFromHardware();

    if (event.kind == PointerDeviceKind.touch) {
      _activeTouchPointers.add(event.pointer);
      if (_activeTouchPointers.length == 2) {
        _cancelDrawingPointer(handoffToMultiTouch: true);
        // 部分平台加指后只发 update，不能沿用上一段手势的旋转基准。
        _beginPan(null);
        return true;
      }
    } else if (_isStylus(event.kind) &&
        _drawingPointerKind == PointerDeviceKind.touch) {
      _cancelDrawingPointer();
    }

    gesture.isPrimaryButtonDown = (event.buttons & kPrimaryButton) != 0;

    // 中键平移
    if (event.buttons == kMiddleMouseButton) {
      gesture.isMiddleButtonPanning = true;
      gesture.lastPanPosition = event.position;
      onStateChanged();
      return true;
    }

    // 右键 - 不触发绘画
    if (event.buttons == kSecondaryMouseButton) {
      return true;
    }

    // Shift + 左键 - 笔刷大小调整
    if (HardwareKeyboard.instance.isShiftPressed &&
        event.buttons == kPrimaryButton) {
      final tool = state.currentTool;
      if (tool != null && (tool.id == 'brush' || tool.id == 'eraser')) {
        gesture.isBrushSizeMode = true;
        gesture.brushSizeStartPosition = event.localPosition;
        gesture.initialBrushSize = state.brushSize;
        onStateChanged();
        return true;
      }
    }

    // 直接调用工具的 onPointerDown（使用原始指针事件，避免 GestureDetector 延迟）
    if (gesture.isPrimaryButtonDown && !keyboard.isSpacePressed) {
      final tool = state.currentTool;
      if (tool != null) {
        final canvasPosition = state.canvasController.screenToCanvas(
          event.localPosition,
          frame: state.frame,
        );
        _drawingPointerId = event.pointer;
        _drawingPointerKind = event.kind;
        _drawingTool = tool;
        tool.onPointerDown(
          PointerDownEvent(position: canvasPosition, kind: event.kind),
          state,
        );
      }
    }
    return true;
  }

  // Listener 先于识别器处理 up/cancel。首指离开即结束双指，避免识别器
  // 把 cancel 当作普通 scaleEnd 提交，或在短暂双指点按后卡在平移模式。
  void _releaseTouch(int pointer, {required bool cancelled}) {
    if (!_activeTouchPointers.remove(pointer)) return;
    _waitingForLift = _activeTouchPointers.isNotEmpty;
    if (gesture.isPanning) _endPan(cancelled: cancelled);
  }

  /// 处理指针抬起
  void handlePointerUp(PointerUpEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      _releaseTouch(event.pointer, cancelled: false);
      if (_isStylus(_drawingPointerKind)) return;
    }

    // 结束中键平移
    if (gesture.isMiddleButtonPanning) {
      gesture.isMiddleButtonPanning = false;
      gesture.lastPanPosition = null;
      onStateChanged();
    }

    // 结束笔刷大小调整
    if (gesture.isBrushSizeMode) {
      gesture.isBrushSizeMode = false;
      gesture.brushSizeStartPosition = null;
      gesture.isPrimaryButtonDown = false;
      onStateChanged();
      return;
    }

    // 直接调用工具的 onPointerUp（使用原始指针事件，避免 GestureDetector 延迟）
    final finishesDrawing = _drawingPointerId == event.pointer;
    if (finishesDrawing && !gesture.isPanning) {
      final tool = _drawingOwner;
      if (tool != null) {
        final canvasPosition = state.canvasController.screenToCanvas(
          event.localPosition,
          frame: state.frame,
        );
        tool.onPointerUp(
          PointerUpEvent(position: canvasPosition, kind: event.kind),
          state,
        );
      }
    }
    if (finishesDrawing) _clearDrawingPointer();
  }

  /// 处理被系统取消的指针，避免残留半条笔画或卡住平移状态。
  void handlePointerCancel(PointerCancelEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      _releaseTouch(event.pointer, cancelled: true);
      if (_isStylus(_drawingPointerKind)) return;
    }
    if (_drawingPointerId == event.pointer) _cancelDrawingPointer();
    cancelTransientGestures();
    if (gesture.isPanning) _endPan(cancelled: true);
  }

  /// 处理指针移动
  void handlePointerMove(PointerMoveEvent event) {
    // 中键平移
    if (gesture.isMiddleButtonPanning && gesture.lastPanPosition != null) {
      final delta = event.position - gesture.lastPanPosition!;
      state.canvasController.pan(delta);
      gesture.lastPanPosition = event.position;
      _setCursorPosition(event.localPosition);
      return;
    }

    // 笔刷大小调整
    if (gesture.isBrushSizeMode && gesture.brushSizeStartPosition != null) {
      final deltaX =
          event.localPosition.dx - gesture.brushSizeStartPosition!.dx;
      final sizeFactor = 1.0 + deltaX / 200.0;
      final newSize = (gesture.initialBrushSize * sizeFactor).clamp(1.0, 500.0);
      state.setBrushSize(newSize);
      // 位置钉在锚点不动，必须显式重绘才能让光标环跟上新半径
      _setCursorPosition(gesture.brushSizeStartPosition, forceRepaint: true);
      return;
    }

    if (event.kind == PointerDeviceKind.touch &&
        (_waitingForLift ||
            _activeTouchPointers.length > 1 ||
            _isStylus(_drawingPointerKind))) {
      return;
    }

    // 正常模式 - 更新光标位置
    _setCursorPosition(event.localPosition);

    // 直接调用工具的 onPointerMove（使用原始指针事件，避免 GestureDetector 延迟）
    if (_drawingPointerId == event.pointer &&
        gesture.isPrimaryButtonDown &&
        !gesture.isPanning &&
        !keyboard.isSpacePressed) {
      final tool = _drawingOwner;
      if (tool != null) {
        final canvasPosition = state.canvasController.screenToCanvas(
          event.localPosition,
          frame: state.frame,
        );
        tool.onPointerMove(
          PointerMoveEvent(position: canvasPosition, kind: event.kind),
          state,
        );
      }
    }
  }

  /// 处理鼠标退出
  void handleMouseExit(PointerExitEvent event) {
    if (HardwareKeyboard.instance.isAltPressed) return;
    _setCursorPosition(null);
  }

  bool get _ignoreScale =>
      _waitingForLift ||
      gesture.isMiddleButtonPanning ||
      gesture.isBrushSizeMode ||
      _drawingPointerId != null;

  void _beginPan(Offset? focalPoint, {double rotation = 0, double scale = 1}) {
    final wasPanning = gesture.isPanning;
    gesture.resetMultiTouch(rotation: rotation);
    gesture.isPanning = true;
    gesture.lastPanPosition = focalPoint;
    gesture.initialScale = state.canvasController.scale / scale;
    gesture.initialRotation = state.canvasController.rotation;
    if (!wasPanning) onStateChanged();
  }

  void _endPan({required bool cancelled}) {
    final owner = gesture.multiTouchOwner;
    gesture.resetMultiTouch();
    gesture.isPanning = false;
    gesture.lastPanPosition = null;
    if (owner != null && identical(owner, state.currentTool)) {
      if (cancelled) {
        owner.onPointerCancel(state);
      } else {
        owner.onMultiTouchEnd(state);
      }
    }
    onStateChanged();
  }

  /// 处理缩放/平移手势开始
  void handleScaleStart(ScaleStartDetails details) {
    if (_ignoreScale || gesture.multiTouchDecided) return;
    if (keyboard.isSpacePressed || details.pointerCount > 1) {
      _beginPan(details.localFocalPoint);
    }
  }

  /// 处理缩放/平移手势更新
  void handleScaleUpdate(ScaleUpdateDetails details) {
    if (_ignoreScale) return;
    final focal = details.localFocalPoint;
    if (details.pointerCount < 2) {
      if (gesture.isPanning &&
          keyboard.isSpacePressed &&
          _activeTouchPointers.length < 2 &&
          !gesture.multiTouchDecided) {
        final last = gesture.lastPanPosition;
        if (last != null) state.canvasController.pan(focal - last);
        gesture.lastPanPosition = focal;
      }
      return;
    }
    if (!details.scale.isFinite ||
        details.scale <= 0 ||
        !details.rotation.isFinite ||
        !focal.isFinite) {
      return;
    }

    // 加指时未收到 scaleStart，第一帧只建立基准，避免沿用旧的角度或倍率。
    if (!gesture.isPanning || gesture.lastPanPosition == null) {
      _beginPan(focal, rotation: details.rotation, scale: details.scale);
    }
    if (_routeMultiTouchToTool(details)) return;

    state.canvasController.applyGestureTransform(
      frame: state.frame,
      previousFocalPoint: gesture.lastPanPosition!,
      focalPoint: focal,
      scale: gesture.initialScale * details.scale,
      rotation: gesture.canvasRotation(details.rotation),
    );
    gesture.lastPanPosition = focal;
  }

  void handleScaleEnd(ScaleEndDetails details) {
    // 加指会结束识别器的上一段手势。触屏由原始 up/cancel 收尾。
    if (_activeTouchPointers.isEmpty && gesture.isPanning) {
      _endPan(cancelled: false);
    }
  }

  /// 只把真实触屏双指交给工具；触控板始终操作视图。
  bool _routeMultiTouchToTool(ScaleUpdateDetails details) {
    if (!gesture.multiTouchDecided) {
      gesture.multiTouchDecided = true;
      final tool = state.currentTool;
      if (_activeTouchPointers.length == 2 &&
          tool != null &&
          tool.onMultiTouchStart(state, _toCanvas(details.localFocalPoint))) {
        gesture.multiTouchOwner = tool;
        gesture.toolMultiTouchBaseScale = details.scale;
        gesture.toolMultiTouchBaseRotation = details.rotation;
        return true;
      }
      return false;
    }
    final tool = gesture.multiTouchOwner;
    if (tool == null) return false;
    // 途中切换工具，既不把余下的事件转给新工具，也不回落到画布。
    if (!identical(tool, state.currentTool)) return true;
    final turn = details.rotation - gesture.toolMultiTouchBaseRotation;
    tool.onMultiTouchUpdate(
      state,
      _toCanvas(details.localFocalPoint),
      details.scale / gesture.toolMultiTouchBaseScale,
      // 镜像视图里屏幕上的顺时针在文档里是逆时针
      state.canvasController.isMirroredHorizontally ? -turn : turn,
    );
    return true;
  }

  Offset _toCanvas(Offset localPosition) =>
      state.canvasController.screenToCanvas(localPosition, frame: state.frame);

  void _cancelDrawingPointer({bool handoffToMultiTouch = false}) {
    final tool = _drawingOwner;
    _clearDrawingPointer();
    if (tool == null) return;
    if (handoffToMultiTouch) {
      tool.onPointerHandoffToMultiTouch(state);
    } else {
      tool.onPointerCancel(state);
    }
  }

  void _clearDrawingPointer() {
    _drawingPointerId = null;
    _drawingPointerKind = null;
    _drawingTool = null;
    gesture.isPrimaryButtonDown = false;
  }

  /// 获取当前光标样式
  MouseCursor getCursor() {
    if (gesture.isPanning ||
        keyboard.isSpacePressed ||
        gesture.isMiddleButtonPanning) {
      return SystemMouseCursors.grab;
    }

    if (gesture.isBrushSizeMode) {
      return SystemMouseCursors.resizeLeftRight;
    }

    // Alt 键按下时显示拾色器光标
    if (keyboard.isAltPressed) {
      return SystemMouseCursors.precise;
    }

    final tool = state.currentTool;
    if (tool == null) return SystemMouseCursors.basic;

    switch (tool.id) {
      case 'brush':
      case 'eraser':
        // 自绘光标环要走完整渲染管线、必然滞后于真实指针；
        // 保留系统十字作为不滞后的锚点，光标环只表示笔刷直径。
        return SystemMouseCursors.precise;
      case 'rect_selection':
      case 'ellipse_selection':
      case 'lasso_selection':
      case 'magic_wand':
        return SystemMouseCursors.precise;
      case 'color_picker':
        return SystemMouseCursors.precise;
      case 'frame':
        return SystemMouseCursors.move;
      case 'move':
        // 悬停在变换手柄上时换成缩放或旋转的样式
        return state.layerTransformer.cursor.value;
      case ClosedRegionFillTool.toolId:
        return SystemMouseCursors.click;
      default:
        return SystemMouseCursors.basic;
    }
  }

  /// 获取当前光标位置
  Offset? get cursorPosition => gesture.cursorPosition;
}
