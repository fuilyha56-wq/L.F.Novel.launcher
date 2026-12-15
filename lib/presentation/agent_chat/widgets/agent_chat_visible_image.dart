import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// The history sliver briefly measures every retained turn. Do not resolve
/// original images just because a measurement has built their placeholders.
class AgentChatVisibleImage extends StatefulWidget {
  const AgentChatVisibleImage({
    super.key,
    required this.placeholder,
    this.onHidden,
    required this.builder,
  });

  final VoidCallback? onHidden;
  final Widget placeholder;
  final WidgetBuilder builder;

  @override
  State<AgentChatVisibleImage> createState() => _AgentChatVisibleImageState();
}

class _AgentChatVisibleImageState extends State<AgentChatVisibleImage> {
  ScrollPosition? _position;
  bool _scheduled = false;
  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
    if (!identical(position, _position)) {
      _position?.removeListener(_schedule);
      _position = position?..addListener(_schedule);
    }
    if (position == null) _visible = true;
    _schedule();
  }

  @override
  void didUpdateWidget(covariant AgentChatVisibleImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _schedule();
  }

  void _schedule() {
    if (_scheduled || _position == null) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return;
      final viewport = RenderAbstractViewport.maybeOf(box);
      final rect = viewport?.paintBounds;
      if (viewport == null || rect == null) return;
      final bounds = MatrixUtils.transformRect(
        box.getTransformTo(viewport),
        box.paintBounds,
      );
      if (!bounds.isFinite) return;
      // A wider release band prevents churn while scrolling around a boundary.
      final visible = rect.inflate(_visible ? 1000 : 400).overlaps(bounds);
      if (visible == _visible) return;
      if (!visible) widget.onHidden?.call();
      setState(() => _visible = visible);
    });
  }

  @override
  void dispose() {
    _position?.removeListener(_schedule);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _visible ? widget.builder(context) : widget.placeholder;
}
