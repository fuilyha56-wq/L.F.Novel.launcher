import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/platform/platform_capabilities.dart';
import '../themes/core/layered_surface_style.dart';
import '../themes/theme_extension.dart';
import '../widgets/shortcuts/editable_text_focus.dart';
import 'content_sized_adaptive_form.dart';
import 'window_size_class.dart';

/// Builds a panel body with the presenter-owned scroll controller.
///
/// Centered forms receive a loose height constraint so short content can size
/// naturally. Scrollable short forms must use `ContentSizedAdaptiveForm`; long,
/// virtualized collections can consume the bounded viewport instead.
typedef AdaptivePanelBuilder =
    Widget Function(BuildContext context, ScrollController scrollController);

/// Presents secondary controls without forcing one desktop or mobile surface.
class AdaptivePresenter {
  AdaptivePresenter._();

  static const double defaultDialogWidth = 560;

  static FocusNode? _beforePresent(bool requestFocus, bool restoreFocus) {
    final node = FocusManager.instance.primaryFocus;
    if (!PlatformCapabilities.current.isDesktop && isWritableTextFocused()) {
      // Android's Back can hide the IME without clearing the editor's focus.
      // Clear the route's remembered editor before pushing the next focus
      // scope. A non-focusing overlay should instead leave the editor alone.
      if (requestFocus) node?.unfocus();
      return null;
    }
    return restoreFocus ? node : null;
  }

  static void _restoreFocus(BuildContext context, FocusNode? node) {
    if (node == null || !context.mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted ||
          node.context == null ||
          !node.canRequestFocus ||
          node.hasFocus ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      final current = FocusManager.instance.primaryFocus;
      if (current != null && current is! FocusScopeNode) return;
      node.requestFocus();
    });
  }

  // Choosing a surface must not subscribe its caller to keyboard insets.
  static WindowSizeClass _sizeClassOf(BuildContext context) =>
      WindowSizeClass.fromWidth(
        MediaQuery.widthOf(context) - MediaQuery.paddingOf(context).horizontal,
      );

  /// Presents dialog-style editing flows in a content-sized bottom sheet on
  /// compact panes and in a bounded, centered surface on wider panes.
  ///
  /// With [headerScrollsWithContent], the body returned by [builder] hosts the
  /// header in its scroll view through [AdaptivePanelHeaderScope] (as
  /// [ContentSizedAdaptiveForm] does): pinned while the panel has room,
  /// scrolling away on short viewports so a tall title cannot starve the form.
  static Future<T?> showForm<T>({
    required BuildContext context,
    String? title,
    WidgetBuilder? titleBuilder,
    required AdaptivePanelBuilder builder,
    double? dialogWidth,
    double? maxCenteredHeight,
    bool expandCompact = false,
    bool barrierDismissible = true,
    bool requestFocus = true,
    bool restoreFocus = true,
    bool showHeader = true,
    bool headerScrollsWithContent = false,
  }) async {
    assert(!showHeader || title != null || titleBuilder != null);
    final sizeClass = _sizeClassOf(context);
    final resolvedTitleBuilder =
        titleBuilder ??
        (context) =>
            Text(title!, style: Theme.of(context).textTheme.titleLarge);
    final previousFocus = _beforePresent(requestFocus, restoreFocus);
    if (!sizeClass.isCompact) {
      final result = await _showCenteredForm<T>(
        context: context,
        titleBuilder: resolvedTitleBuilder,
        builder: builder,
        width: dialogWidth ?? defaultDialogWidth,
        maxHeight: maxCenteredHeight,
        barrierDismissible: barrierDismissible,
        requestFocus: requestFocus,
        showHeader: showHeader,
        hostHeaderInContent: headerScrollsWithContent,
      );
      if (context.mounted) _restoreFocus(context, previousFocus);
      return result;
    }
    final result = await _showBottomForm<T>(
      context: context,
      titleBuilder: resolvedTitleBuilder,
      builder: builder,
      maxHeight: maxCenteredHeight,
      expand: expandCompact,
      barrierDismissible: barrierDismissible,
      requestFocus: requestFocus,
      showHeader: showHeader,
      hostHeaderInContent: headerScrollsWithContent,
    );
    if (context.mounted) _restoreFocus(context, previousFocus);
    return result;
  }

  static Future<T?> _showBottomForm<T>({
    required BuildContext context,
    required WidgetBuilder titleBuilder,
    required AdaptivePanelBuilder builder,
    required bool barrierDismissible,
    required bool requestFocus,
    required bool showHeader,
    required bool expand,
    required bool hostHeaderInContent,
    double? maxHeight,
  }) {
    final sheet = _RouteInsetPadding(
      child: expand
          ? DraggableScrollableSheet(
              expand: false,
              initialChildSize: 1,
              minChildSize: 0.5,
              maxChildSize: 1,
              builder: (context, scrollController) => _PanelSurface(
                titleBuilder: titleBuilder,
                scrollController: scrollController,
                showHeader: showHeader,
                hostHeaderInContent: hostHeaderInContent,
                child: builder(context, scrollController),
              ),
            )
          : _FormPanel(
              titleBuilder: titleBuilder,
              builder: builder,
              showHeader: showHeader,
              hostHeaderInContent: hostHeaderInContent,
              maxHeight: maxHeight,
            ),
    );
    return showModalBottomSheet<T>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      isDismissible: barrierDismissible,
      enableDrag: barrierDismissible,
      requestFocus: requestFocus,
      backgroundColor: Colors.transparent,
      barrierColor: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.4),
      builder: (_) => sheet,
    );
  }

  /// Presents a searchable picker using a bottom sheet below the expanded
  /// breakpoint and a geometrically stable, centered surface on wider panes.
  static Future<T?> showPicker<T>({
    required BuildContext context,
    required AdaptivePanelBuilder builder,
    double initialChildSize = 0.9,
    double minChildSize = 0.5,
    double maxChildSize = 0.96,
    double? width,
    double? maxCenteredHeight,
    bool barrierDismissible = true,
    bool requestFocus = true,
    bool restoreFocus = true,
  }) async {
    final sizeClass = _sizeClassOf(context);
    if (!sizeClass.isExpandedOrWider) {
      final motion = Theme.of(context).appTheme;
      return showPanel<T>(
        context: context,
        title: '',
        builder: builder,
        initialChildSize: initialChildSize,
        minChildSize: minChildSize,
        maxChildSize: maxChildSize,
        dialogWidth: width,
        barrierDismissible: barrierDismissible,
        requestFocus: requestFocus,
        restoreFocus: restoreFocus,
        showHeader: false,
        sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : AnimationStyle(
                duration: motion.normalDuration,
                reverseDuration: motion.fastDuration,
              ),
      );
    }

    final previousFocus = _beforePresent(requestFocus, restoreFocus);
    final result = await _showCenteredForm<T>(
      context: context,
      titleBuilder: (_) => const SizedBox.shrink(),
      builder: builder,
      width: width ?? defaultDialogWidth,
      maxHeight: maxCenteredHeight,
      barrierDismissible: barrierDismissible,
      requestFocus: requestFocus,
      showHeader: false,
    );
    if (context.mounted) _restoreFocus(context, previousFocus);
    return result;
  }

  /// Presents auxiliary content as a bottom sheet on compact panes and as an
  /// independent, centered dialog everywhere else.
  static Future<T?> showPanel<T>({
    required BuildContext context,
    String? title,
    WidgetBuilder? titleBuilder,
    required AdaptivePanelBuilder builder,
    double initialChildSize = 0.72,
    double minChildSize = 0.38,
    double maxChildSize = 0.94,
    double? dialogWidth,
    bool barrierDismissible = true,
    bool allowDragDismissal = true,
    bool requestFocus = true,
    bool restoreFocus = true,
    bool showHeader = true,
    AnimationStyle? sheetAnimationStyle,
  }) async {
    assert(!showHeader || title != null || titleBuilder != null);
    final resolvedTitleBuilder =
        titleBuilder ??
        (context) =>
            Text(title!, style: Theme.of(context).textTheme.titleLarge);
    final sizeClass = _sizeClassOf(context);
    final previousFocus = _beforePresent(requestFocus, restoreFocus);
    final Future<T?> presentation;
    if (sizeClass.isExpandedOrWider) {
      presentation = _showCenteredForm<T>(
        context: context,
        titleBuilder: resolvedTitleBuilder,
        builder: builder,
        width: dialogWidth ?? defaultDialogWidth,
        barrierDismissible: barrierDismissible,
        requestFocus: requestFocus,
        showHeader: showHeader,
      );
    } else {
      final size = MediaQuery.sizeOf(context);
      final sheet = _RouteInsetPadding(
        child: DraggableScrollableSheet(
          expand: false,
          initialChildSize: initialChildSize,
          minChildSize: minChildSize,
          maxChildSize: maxChildSize,
          snap: true,
          snapSizes: initialChildSize == maxChildSize
              ? [maxChildSize]
              : [initialChildSize, maxChildSize],
          builder: (context, scrollController) => _PanelSurface(
            titleBuilder: resolvedTitleBuilder,
            scrollController: scrollController,
            showHeader: showHeader,
            child: builder(context, scrollController),
          ),
        ),
      );
      presentation = showModalBottomSheet<T>(
        context: context,
        useRootNavigator: true,
        anchorPoint: Offset(size.width - 1, size.height - 1),
        isScrollControlled: true,
        useSafeArea: true,
        isDismissible: barrierDismissible,
        enableDrag: allowDragDismissal,
        requestFocus: requestFocus,
        backgroundColor: Colors.transparent,
        barrierColor: Theme.of(
          context,
        ).colorScheme.scrim.withValues(alpha: 0.4),
        sheetAnimationStyle: sheetAnimationStyle,
        builder: (_) => sheet,
      );
    }

    final result = await presentation;
    if (context.mounted) _restoreFocus(context, previousFocus);
    return result;
  }

  static Future<T?> _showCenteredForm<T>({
    required BuildContext context,
    required WidgetBuilder titleBuilder,
    required AdaptivePanelBuilder builder,
    required double width,
    required bool barrierDismissible,
    required bool requestFocus,
    required bool showHeader,
    bool hostHeaderInContent = false,
    double? maxHeight,
  }) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final motion = Theme.of(context).appTheme;
    final dialog = _RouteInsetPadding(
      child: SafeArea(
        child: _FormPanel(
          centeredWidth: width,
          titleBuilder: titleBuilder,
          builder: builder,
          showHeader: showHeader,
          hostHeaderInContent: hostHeaderInContent,
          maxHeight: maxHeight,
        ),
      ),
    );
    return showGeneralDialog<T>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: barrierDismissible,
      barrierLabel: barrierDismissible
          ? MaterialLocalizations.of(context).modalBarrierDismissLabel
          : null,
      requestFocus: requestFocus,
      barrierColor: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.36),
      transitionDuration: reduceMotion ? Duration.zero : motion.fastDuration,
      pageBuilder: (_, _, _) => dialog,
      transitionBuilder: (context, animation, _, child) {
        if (reduceMotion) return child;
        return FadeTransition(opacity: animation, child: child);
      },
    );
  }
}

/// The platform already sends animated IME insets. Only this padding follows
/// those frames; the route keeps its child and its scroll controller mounted.
class _RouteInsetPadding extends StatelessWidget {
  const _RouteInsetPadding({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final bottom = ModalRoute.isCurrentOf(context) == false
        ? 0.0
        : MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: child,
    );
  }
}

class _FormPanel extends StatefulWidget {
  const _FormPanel({
    required this.titleBuilder,
    required this.builder,
    required this.showHeader,
    required this.hostHeaderInContent,
    this.centeredWidth,
    this.maxHeight,
  });

  final WidgetBuilder titleBuilder;
  final AdaptivePanelBuilder builder;
  final bool showHeader;
  final bool hostHeaderInContent;
  final double? centeredWidth;
  final double? maxHeight;

  @override
  State<_FormPanel> createState() => _FormPanelState();
}

class _FormPanelState extends State<_FormPanel> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final width = widget.centeredWidth;
    final centered = width != null;
    // Leave the height cap to layout so an IME resize doesn't invoke the
    // form builder. Its own inherited dependencies still update normally.
    return Padding(
      padding: EdgeInsets.only(top: 16, bottom: centered ? 16 : 0),
      child: Align(
        alignment: centered ? Alignment.center : Alignment.bottomCenter,
        child: SizedBox(
          width: width == null
              ? null
              : math.min(
                  math.max(320.0, width),
                  MediaQuery.widthOf(context) * 0.9,
                ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: widget.maxHeight ?? double.infinity,
            ),
            child: _PanelSurface(
              titleBuilder: widget.titleBuilder,
              scrollController: _scrollController,
              centered: centered,
              contentSized: true,
              showHeader: widget.showHeader,
              hostHeaderInContent: widget.hostHeaderInContent,
              child: widget.builder(context, _scrollController),
            ),
          ),
        ),
      ),
    );
  }
}

class _PanelHeader extends StatelessWidget {
  const _PanelHeader({required this.titleBuilder});

  final WidgetBuilder titleBuilder;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      key: const ValueKey('adaptive-panel-header-surface'),
      color: sectionSurfaceColor(Theme.of(context).colorScheme),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 20, end: 8),
          child: Row(
            children: [
              Expanded(
                child: DefaultTextStyle.merge(
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  child: titleBuilder(context),
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).maybePop(),
                tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PanelSurface extends StatelessWidget {
  const _PanelSurface({
    required this.titleBuilder,
    required this.scrollController,
    required this.child,
    this.centered = false,
    this.contentSized = false,
    this.showHeader = true,
    this.hostHeaderInContent = false,
  });

  final WidgetBuilder titleBuilder;
  final ScrollController scrollController;
  final Widget child;
  final bool centered;
  final bool contentSized;
  final bool showHeader;
  final bool hostHeaderInContent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final header = showHeader ? _PanelHeader(titleBuilder: titleBuilder) : null;
    final hostedHeader = hostHeaderInContent ? header : null;
    final body = PrimaryScrollController(
      controller: scrollController,
      child: child,
    );
    return FocusTraversalGroup(
      policy: ReadingOrderTraversalPolicy(),
      child: Semantics(
        scopesRoute: true,
        explicitChildNodes: true,
        child: Material(
          key: ValueKey(
            centered ? 'adaptive-centered-form' : 'adaptive-bottom-sheet',
          ),
          color: theme.colorScheme.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: centered
                ? BorderRadius.circular(24)
                : const BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            mainAxisSize: centered || contentSized
                ? MainAxisSize.min
                : MainAxisSize.max,
            children: [
              if (!centered)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurfaceVariant.withValues(
                        alpha: 0.35,
                      ),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              if (header != null && hostedHeader == null) header,
              Flexible(
                fit: centered || contentSized ? FlexFit.loose : FlexFit.tight,
                child: SafeArea(
                  top: false,
                  left: false,
                  right: false,
                  bottom: true,
                  child: hostedHeader == null
                      ? body
                      : AdaptivePanelHeaderScope(
                          header: hostedHeader,
                          child: body,
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
