import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'package:flutter/services.dart';

import '../../../adaptive/interaction_policy.dart';
import '../../common/image_viewport_surface.dart';
import '../../shortcuts/fallback_focus_home.dart';
import '../core/editor_state.dart';
import '../core/input_handler.dart';
import '../core/transform_geometry.dart';
import '../tools/clone_stamp_tool.dart';
import '../tools/move_tool.dart';
import 'clone_source_marker_painter.dart';
import 'layer_painter.dart';
import 'stroke_preview_painter.dart';
import 'transform_overlay_painter.dart';

/// 编辑器画布组件
/// 处理绑制、手势和键盘交互
class EditorCanvas extends StatefulWidget {
  final EditorState state;
  final bool suppressSelectionOverlay;
  final bool showTransparentCanvasBackground;

  /// 取景框外的内容照常绘制并压暗；关闭时裁到取景框
  final bool revealOutsideFrame;
  final bool Function(Offset localPosition)? shouldSuppressPointerInput;

  const EditorCanvas({
    super.key,
    required this.state,
    this.suppressSelectionOverlay = false,
    this.showTransparentCanvasBackground = false,
    this.revealOutsideFrame = false,
    this.shouldSuppressPointerInput,
  });

  @override
  State<EditorCanvas> createState() => _EditorCanvasState();
}

class _EditorCanvasState extends State<EditorCanvas>
    with SingleTickerProviderStateMixin {
  /// 输入处理器
  late InputHandler _inputHandler;

  /// 选区动画控制器
  late AnimationController _selectionAnimationController;
  bool _disableSelectionAnimations = true;
  TransformHandleMetrics _transformMetrics = TransformHandleMetrics.pointer;

  /// 焦点节点
  final FocusNode _focusNode = FocusNode();
  final Set<int> _acceptedPointers = <int>{};
  late ScaleGestureRecognizer _scaleRecognizer;

  void _bindInput() {
    _inputHandler = InputHandler(
      state: widget.state,
      focusNode: _focusNode,
      onStateChanged: () => setState(() {}),
    );
    HardwareKeyboard.instance.addHandler(_inputHandler.handleHardwareKey);
    _scaleRecognizer = ScaleGestureRecognizer(debugOwner: this)
      ..dragStartBehavior = DragStartBehavior.down
      ..onStart = _inputHandler.handleScaleStart
      ..onUpdate = _inputHandler.handleScaleUpdate
      ..onEnd = _inputHandler.handleScaleEnd;
  }

  void _unbindInput() {
    _acceptedPointers.clear();
    _scaleRecognizer.dispose();
    HardwareKeyboard.instance.removeHandler(_inputHandler.handleHardwareKey);
  }

  @override
  void initState() {
    super.initState();
    _bindInput();

    // 初始化选区动画（仅在存在选区或预览路径时循环播放）
    _selectionAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
    widget.state.renderNotifier.addListener(_syncSelectionAnimation);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 变换框的手柄尺寸随交互方式切换，绘制与命中共用同一份
    _transformMetrics = context.interactionPolicy.shouldExposeTouchAlternatives
        ? TransformHandleMetrics.touch
        : TransformHandleMetrics.pointer;
    widget.state.layerTransformer.handleMetrics = _transformMetrics;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (_disableSelectionAnimations == disableAnimations) return;
    _disableSelectionAnimations = disableAnimations;
    _syncSelectionAnimation();
  }

  void _syncSelectionAnimation() {
    final hasSelection =
        widget.state.previewPath != null || widget.state.selectionPath != null;
    if (hasSelection && !_disableSelectionAnimations) {
      if (!_selectionAnimationController.isAnimating) {
        _selectionAnimationController.repeat();
      }
    } else if (_selectionAnimationController.isAnimating) {
      _selectionAnimationController.stop();
    }
  }

  @override
  void didUpdateWidget(EditorCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      _unbindInput();
      _bindInput();
      oldWidget.state.renderNotifier.removeListener(_syncSelectionAnimation);
      widget.state.renderNotifier.addListener(_syncSelectionAnimation);
      widget.state.layerTransformer.handleMetrics = _transformMetrics;
      _syncSelectionAnimation();
    }
  }

  @override
  void dispose() {
    widget.state.renderNotifier.removeListener(_syncSelectionAnimation);
    _unbindInput();
    _selectionAnimationController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _scaleRecognizer.gestureSettings = MediaQuery.gestureSettingsOf(context);
    return FallbackFocusHome(
      focusNode: _focusNode,
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: _inputHandler.handleKeyEvent,
        child: Listener(
          onPointerSignal: _inputHandler.handlePointerSignal,
          onPointerHover: _inputHandler.handlePointerHover,
          onPointerDown: _handlePointerDown,
          onPointerUp: _handlePointerUp,
          onPointerCancel: _handlePointerCancel,
          onPointerMove: _handlePointerMove,
          behavior: HitTestBehavior.translucent,
          onPointerPanZoomStart: (event) {
            if (_acceptedPointers.isEmpty) {
              _scaleRecognizer.addPointerPanZoom(event);
            }
          },
          // 悬停在变换手柄上时只换光标，不重建画布子树
          child: ValueListenableBuilder<MouseCursor>(
              valueListenable: widget.state.layerTransformer.cursor,
              builder: (context, _, child) => MouseRegion(
                cursor: _inputHandler.getCursor(),
                onExit: _inputHandler.handleMouseExit,
                child: child,
              ),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // 更新视口尺寸
                  widget.state.canvasController.setViewportSize(
                    Size(constraints.maxWidth, constraints.maxHeight),
                  );

                  // 使用 toolNotifier 监听工具切换（轻量级，不触发画布重绘）
                  // renderNotifier 由 CustomPainter 内部监听
                  return ValueListenableBuilder<String?>(
                    valueListenable: widget.state.toolNotifier,
                    builder: (context, _, __) {
                      // Alt 模式或拾色器工具时都显示拾色器界面
                      final isColorPicker = _inputHandler.isColorPickerActive;
                      final cursorPosition = _inputHandler.cursorPosition;

                      return ClipRect(
                        child: Stack(
                          children: [
                            // 背景 - 独立重绘区域（静态内容）
                            Positioned.fill(
                              child: RepaintBoundary(
                                child: Container(
                                  color: ImageViewportSurface.background,
                                ),
                              ),
                            ),

                            // 图层绘制 - 不使用 RepaintBoundary 以避免缓存问题
                            Positioned.fill(
                              child: CustomPaint(
                                painter: LayerPainter(
                                  state: widget.state,
                                  showTransparentCanvasBackground:
                                      widget.showTransparentCanvasBackground,
                                  revealOutsideFrame: widget.revealOutsideFrame,
                                  devicePixelRatio:
                                      MediaQuery.devicePixelRatioOf(context),
                                ),
                              ),
                            ),

                            // 当前笔画预览 - 仅实时预览，不写入图层数据
                            Positioned.fill(
                              child: RepaintBoundary(
                                child: CustomPaint(
                                  painter: StrokePreviewPainter(
                                    state: widget.state,
                                  ),
                                  willChange: true,
                                ),
                              ),
                            ),

                            // 选区绘制 - 独立重绘区域（有动画，频繁更新）
                            Positioned.fill(
                              child: RepaintBoundary(
                                child: CustomPaint(
                                  painter: SelectionPainter(
                                    state: widget.state,
                                    animation: _selectionAnimationController,
                                    suppressSelectionOverlay:
                                        widget.suppressSelectionOverlay,
                                  ),
                                ),
                              ),
                            ),

                            // 移动工具的变换框 - 独立重绘区域（拖动时逐帧跟随）
                            if (widget.state.currentTool is MoveTool)
                              Positioned.fill(
                                child: RepaintBoundary(
                                  child: CustomPaint(
                                    painter: TransformOverlayPainter(
                                      state: widget.state,
                                      metrics: _transformMetrics,
                                    ),
                                  ),
                                ),
                              ),

                            // 仿制图章源点准星 - 独立重绘区域（涂抹时逐点移动）
                            if (widget.state.currentTool
                                case final CloneStampTool cloneStamp)
                              Positioned.fill(
                                child: RepaintBoundary(
                                  child: CustomPaint(
                                    painter: CloneSourceMarkerPainter(
                                      state: widget.state,
                                      tool: cloneStamp,
                                    ),
                                  ),
                                ),
                              ),

                            // 光标绘制 - 独立重绘区域（每次指针移动都重绘，
                            // 不隔离会连带整幅图层重绘，willChange 也会污染整块画布的光栅缓存）
                            // Alt 模式下不显示笔刷光标（显示系统精确光标）
                            if (cursorPosition != null && !isColorPicker)
                              Positioned.fill(
                                child: RepaintBoundary(
                                  child: CustomPaint(
                                    painter: CursorPainter(state: widget.state),
                                    willChange: true,
                                  ),
                                ),
                              ),

                            // 拾色器预览
                            if (isColorPicker)
                              ..._buildColorPickerOverlayList(),
                          ],
                        ),
                      );
                    },
                  );
                },
              ),
          ),
        ),
      ),
    );
  }

  void _handlePointerDown(PointerDownEvent event) {
    if ((event.buttons & kPrimaryButton) != 0 &&
        _shouldSuppressPointer(event)) {
      return;
    }

    // 同一指针只分配一次，边缘控件和掌触不参与双指中心、倍率和角度计算。
    if (!_inputHandler.handlePointerDown(event)) return;
    _acceptedPointers.add(event.pointer);
    if (!_focusNode.hasFocus) _focusNode.requestFocus();
    if ((event.buttons & kPrimaryButton) != 0) {
      _scaleRecognizer.addPointer(event);
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_acceptedPointers.contains(event.pointer)) {
      _inputHandler.handlePointerMove(event);
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (_acceptedPointers.remove(event.pointer)) {
      _inputHandler.handlePointerUp(event);
    }
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (_acceptedPointers.remove(event.pointer)) {
      _inputHandler.handlePointerCancel(event);
    }
  }

  bool _shouldSuppressPointer(PointerDownEvent event) {
    return widget.shouldSuppressPointerInput?.call(event.localPosition) ??
        false;
  }

  /// 构建拾色器预览覆盖层列表
  List<Widget> _buildColorPickerOverlayList() {
    final tool = widget.state.currentTool;
    if (tool == null) return const [];

    final cursor = tool.buildCursor(
      widget.state,
      screenCursorPosition: _inputHandler.cursorPosition,
    );
    if (cursor == null) return const [];

    return [cursor];
  }
}
