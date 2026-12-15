import 'package:flutter/widgets.dart';

/// Publish just the IME transition across the shell Scaffold, which consumes
/// the bottom inset. Only the Scaffold needs the intermediate pixel values.
class KeyboardVisibilityScope extends StatelessWidget {
  const KeyboardVisibilityScope({super.key, required this.child});

  final Widget child;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_Visibility>()?.visible ??
      (MediaQuery.viewInsetsOf(context).bottom > 0 ||
          View.of(context).viewInsets.bottom > 0);

  @override
  Widget build(BuildContext context) => _Visibility(
    visible: MediaQuery.viewInsetsOf(context).bottom > 0,
    child: child,
  );
}

class _Visibility extends InheritedWidget {
  const _Visibility({required this.visible, required super.child});

  final bool visible;

  @override
  bool updateShouldNotify(_Visibility oldWidget) => visible != oldWidget.visible;
}

/// A hidden Navigator still gets laid out by IndexedStack. Give it the last
/// visible viewport until it comes back, without detaching its element tree.
class RetainedViewport extends StatefulWidget {
  const RetainedViewport({super.key, required this.active, required this.child});

  final bool active;
  final Widget child;

  @override
  State<RetainedViewport> createState() => _RetainedViewportState();
}

class _RetainedViewportState extends State<RetainedViewport> {
  Size? _lastSize;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (!size.isFinite) return widget.child;
      if (widget.active || _lastSize == null || _lastSize!.width != size.width) {
        _lastSize = size;
      }
      final viewport = _lastSize!;
      return OverflowBox(
        alignment: Alignment.topLeft,
        minWidth: viewport.width,
        maxWidth: viewport.width,
        minHeight: viewport.height,
        maxHeight: viewport.height,
        child: widget.child,
      );
    },
  );
}
