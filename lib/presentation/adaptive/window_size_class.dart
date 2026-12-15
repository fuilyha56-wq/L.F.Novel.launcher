import 'package:flutter/material.dart';

/// App-wide window size classes based on the safe usable pane width.
enum WindowSizeClass {
  compact,
  medium,
  expanded,
  wide;

  static const double mediumMinWidth = 600;
  static const double expandedMinWidth = 840;
  static const double wideMinWidth = 1180;

  static WindowSizeClass fromWidth(double width) {
    if (width.isNaN || width < mediumMinWidth) {
      return WindowSizeClass.compact;
    }
    if (width < expandedMinWidth) return WindowSizeClass.medium;
    if (width < wideMinWidth) return WindowSizeClass.expanded;
    return WindowSizeClass.wide;
  }

  bool get isCompact => this == WindowSizeClass.compact;
  bool get isMedium => this == WindowSizeClass.medium;
  bool get isExpanded => this == WindowSizeClass.expanded;
  bool get isWide => this == WindowSizeClass.wide;
  bool get isExpandedOrWider => index >= WindowSizeClass.expanded.index;
}

@immutable
class AdaptiveWindowMetrics {
  const AdaptiveWindowMetrics({
    required this.paneSize,
    required this.safeUsableSize,
    required this.unobscuredSize,
    required this.safePadding,
    required this.viewInsets,
    required this.sizeClass,
  });

  factory AdaptiveWindowMetrics.of(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final safeUsableWidth = (size.width - padding.horizontal)
        .clamp(0.0, double.infinity)
        .toDouble();
    final safeUsableHeight = (size.height - padding.vertical)
        .clamp(0.0, double.infinity)
        .toDouble();
    final safeUsableSize = Size(safeUsableWidth, safeUsableHeight);
    return AdaptiveWindowMetrics(
      paneSize: size,
      safeUsableSize: safeUsableSize,
      unobscuredSize: Size(
        (safeUsableWidth - viewInsets.horizontal)
            .clamp(0.0, double.infinity)
            .toDouble(),
        (safeUsableHeight - viewInsets.vertical)
            .clamp(0.0, double.infinity)
            .toDouble(),
      ),
      safePadding: padding,
      viewInsets: viewInsets,
      // The software keyboard must not change the horizontal layout class.
      sizeClass: WindowSizeClass.fromWidth(safeUsableWidth),
    );
  }

  /// Size of the unobstructed pane selected by the app root.
  final Size paneSize;

  /// Pane size after system safe-area padding, before software keyboard insets.
  final Size safeUsableSize;

  /// Safe usable size currently visible above platform view insets.
  final Size unobscuredSize;
  final EdgeInsets safePadding;
  final EdgeInsets viewInsets;
  final WindowSizeClass sizeClass;

  /// Backwards-compatible aliases while callers migrate to explicit names.
  Size get size => paneSize;
  Size get usableSize => safeUsableSize;

  bool get isCompact => sizeClass.isCompact;
  bool get isMedium => sizeClass.isMedium;
  bool get isExpanded => sizeClass.isExpanded;
  bool get isWide => sizeClass.isWide;
  bool get isExpandedOrWider => sizeClass.isExpandedOrWider;
}

extension AdaptiveWindowBuildContext on BuildContext {
  AdaptiveWindowMetrics get adaptiveWindow => AdaptiveWindowMetrics.of(this);
}

EdgeInsets _insetsWithinPane(EdgeInsets insets, Size fullSize, Rect pane) {
  double bounded(double value, double maximum) =>
      value.clamp(0.0, maximum).toDouble();

  return EdgeInsets.fromLTRB(
    bounded(insets.left - pane.left, pane.width),
    bounded(insets.top - pane.top, pane.height),
    bounded(pane.right - (fullSize.width - insets.right), pane.width),
    bounded(pane.bottom - (fullSize.height - insets.bottom), pane.height),
  );
}

/// Keeps the app inside the largest unobstructed pane on dual-screen and
/// half-open foldables. Flat zero-width folds remain available as one canvas.
class LargestDisplayFeatureSubScreen extends StatelessWidget {
  const LargestDisplayFeatureSubScreen({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final features = MediaQuery.displayFeaturesOf(context);
    if (features.isEmpty) return child;

    final size = MediaQuery.sizeOf(context);
    final avoidBounds = DisplayFeatureSubScreen.avoidBounds(
      MediaQueryData(size: size, displayFeatures: features),
    ).toList();
    if (avoidBounds.isEmpty) return child;

    final bounds = Offset.zero & size;
    final subScreens = DisplayFeatureSubScreen.subScreensInBounds(
      bounds,
      avoidBounds,
    ).toList();
    if (subScreens.isEmpty) return child;

    final largest = subScreens.reduce(
      (current, candidate) =>
          candidate.width * candidate.height > current.width * current.height
          ? candidate
          : current,
    );
    return Padding(
      padding: EdgeInsets.only(
        left: largest.left,
        top: largest.top,
        right: size.width - largest.right,
        bottom: size.height - largest.bottom,
      ),
      child: _PaneMediaQuery(pane: largest, child: child),
    );
  }
}

/// Recalculate insets without selecting the display pane on every IME frame.
class _PaneMediaQuery extends StatelessWidget {
  const _PaneMediaQuery({required this.pane, required this.child});

  final Rect pane;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    EdgeInsets crop(EdgeInsets insets) =>
        _insetsWithinPane(insets, mediaQuery.size, pane);
    return MediaQuery(
      data: mediaQuery
          .removeDisplayFeatures(pane)
          .copyWith(
            size: pane.size,
            padding: crop(mediaQuery.padding),
            viewPadding: crop(mediaQuery.viewPadding),
            viewInsets: crop(mediaQuery.viewInsets),
            systemGestureInsets: crop(mediaQuery.systemGestureInsets),
          ),
      child: child,
    );
  }
}
