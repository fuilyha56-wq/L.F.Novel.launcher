import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'image_card_action.dart';
import 'image_card_action_dispatch.dart';
import 'image_card_action_region.dart';
import 'image_card_context_menu.dart';

import '../../../l10n/app_localizations.dart';
import '../../adaptive/interaction_policy.dart';

/// 图像明暗不可预测，覆盖操作统一使用半透明暗色面与亮色前景，避免主题色
/// 在浅色图片上失去边界。
abstract final class ImageOverlayControlStyle {
  static const foreground = Colors.white;
  static const surface = Color(0x8F000000);
  static const hoveredSurface = Color(0xB8000000);
  static const disabledSurface = Color(0x66000000);
  static const border = Color(0x33FFFFFF);
  static const hoveredBorder = Color(0x52FFFFFF);
  static const toolbarSurface = Color(0x99000000);

  // 深红 error 压在覆盖面上看不清；只提亮不换色相，纯白图上的静止态也要够 3:1。
  static const _errorMinimumLightness = 0.85;

  static Color errorForeground(ColorScheme colors) {
    final error = HSLColor.fromColor(colors.error);
    return error.lightness >= _errorMinimumLightness
        ? colors.error
        : error.withLightness(_errorMinimumLightness).toColor();
  }

  static ButtonStyle iconButton(
    BuildContext context, {
    required double extent,
    Color? foregroundColor,
  }) {
    final resolvedForeground = foregroundColor ?? foreground;
    final interaction = context.interactionPolicy;
    return ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size.square(extent)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const WidgetStatePropertyAll(EdgeInsets.zero),
      shape: const WidgetStatePropertyAll(CircleBorder()),
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return disabledSurface;
        if (interaction.isControlHighlighted(states)) {
          return hoveredSurface;
        }
        return surface;
      }),
      foregroundColor: WidgetStateProperty.resolveWith((states) {
        return states.contains(WidgetState.disabled)
            ? resolvedForeground.withValues(alpha: 0.55)
            : resolvedForeground;
      }),
      side: WidgetStateProperty.resolveWith((states) {
        final emphasized = interaction.isControlHighlighted(states);
        return BorderSide(color: emphasized ? hoveredBorder : border);
      }),
    );
  }
}

/// 卡片操作按钮组。高频悬浮操作必须即时响应，不做延迟或出现动画。
class CardActionButtons extends StatelessWidget {
  final List<ImageCardAction> buttons;
  final bool visible;
  final Axis direction;
  final Size? availableSize;
  final Set<ImageCardActionId> touchShortcuts;
  final Axis touchDirection;
  final Key? menuKey;

  /// Keep the full context menu accessible even if every shortcut fits.
  final bool showPointerMenu;
  final double pointerExtent;
  final Map<ImageCardActionGroup, ({IconData icon, String label})> groupMenus;

  const CardActionButtons({
    super.key,
    required this.buttons,
    required this.visible,
    this.direction = Axis.horizontal,
    this.availableSize,
    this.touchShortcuts = const {},
    this.touchDirection = Axis.vertical,
    this.menuKey,
    this.showPointerMenu = false,
    this.pointerExtent = 32,
    this.groupMenus = const {},
  });

  @override
  Widget build(BuildContext context) {
    if (this.buttons.isEmpty) return const SizedBox.shrink();

    final shortcuts = this.buttons
        .where((a) => a.visible && touchShortcuts.contains(a.id))
        .toList();
    final interactionPolicy = context.interactionPolicy;
    final buttons = this.buttons.where(
      (a) =>
          a.visible &&
          a.showOnHover &&
          !(showPointerMenu && touchShortcuts.contains(a.id)),
    );

    if (interactionPolicy.usesTouchActionMenu) {
      final extent = interactionPolicy.minimumControlExtent;
      final more = IconButton(
        key: menuKey,
        tooltip:
            AppLocalizations.of(context)?.common_moreActions ??
            MaterialLocalizations.of(context).showMenuTooltip,
        onPressed: () => _showTouchActions(context),
        constraints: BoxConstraints.tightFor(width: extent, height: extent),
        style: ImageOverlayControlStyle.iconButton(context, extent: extent),
        icon: const Icon(Icons.more_vert_rounded),
      );
      if (shortcuts.isEmpty) return more;
      final row = Flex(
        direction: touchDirection,
        spacing: touchDirection == Axis.horizontal ? 4 : 0,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final action in shortcuts)
            ImageCardOverlayActionButton(config: action, extent: extent),
          more,
        ],
      );
      return touchDirection == Axis.horizontal
          ? FittedBox(fit: BoxFit.scaleDown, child: row)
          : row;
    }

    // Remove hidden tooltips from the overlay together with their card. Keeping
    // transparent buttons mounted lets a tooltip linger while the pointer has
    // already moved to another card, producing duplicate labels.
    if (!visible) return const SizedBox.shrink();

    // Dense image overlays use compact pointer targets while retaining the
    // stable touch target once a touch device has been observed.
    final extent = interactionPolicy.touchAvailable
        ? interactionPolicy.minimumControlExtent
        : pointerExtent;
    final size = availableSize;
    final columns = size == null || !size.width.isFinite
        ? 2
        : ((size.width + 4) / (extent + 4)).floor().clamp(1, 2).toInt();
    final allWidgets = <Widget>[
      for (final button in buttons.where((a) => !a.isDanger))
        ImageCardOverlayActionButton(config: button, extent: extent),
      for (final group in groupMenus.entries)
        if (this.buttons.any((a) => a.visible && a.group == group.key))
          _CardOverflowButton(
            buttons: this.buttons
                .where((a) => a.visible && a.group == group.key)
                .toList(),
            extent: extent,
            icon: group.value.icon,
            label: group.value.label,
          ),
      for (final button in buttons.where((a) => a.isDanger))
        ImageCardOverlayActionButton(config: button, extent: extent),
    ];
    final rowCount = size == null || !size.height.isFinite
        ? allWidgets.length + 1
        : math.max(1, ((size.height + 4) / (extent + 4)).floor());
    final rowCapacity = size == null || !size.width.isFinite
        ? allWidgets.length + 1
        : math.max(1, ((size.width + 4) / (extent + 4)).floor());
    final capacity = direction == Axis.vertical
        ? columns * rowCount
        : rowCapacity * rowCount;
    final menu = _CardOverflowButton(
      key: menuKey,
      buttons: this.buttons,
      extent: extent,
    );
    if (showPointerMenu && shortcuts.isNotEmpty) {
      // Keep shortcuts and More on one row even when a panorama only fits
      // that row. The full menu owns the same bound actions as the shortcuts.
      final remaining = allWidgets.take((rowCount - 1) * columns);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                for (final action in shortcuts)
                  ImageCardOverlayActionButton(config: action, extent: extent),
                menu,
              ],
            ),
          ),
          if (remaining.isNotEmpty)
            SizedBox(
              width: columns * (extent + 4) - 4,
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 4,
                runSpacing: 4,
                children: remaining.toList(),
              ),
            ),
        ],
      );
    }
    final widgetsWithMenu = showPointerMenu
        ? <Widget>[...allWidgets, menu]
        : allWidgets;
    final actionWidgets =
        (showPointerMenu || direction == Axis.vertical) &&
            widgetsWithMenu.length > capacity
        ? <Widget>[...widgetsWithMenu.take(math.max(0, capacity - 1)), menu]
        : widgetsWithMenu;

    // Keep pointer actions along the edge in at most two balanced columns,
    // instead of extending more columns over the image subject.
    final needsColumns =
        actionWidgets.length > 3 ||
        (size != null && actionWidgets.length * (extent + 4) - 4 > size.height);
    if (direction == Axis.vertical && needsColumns && columns > 1) {
      final rows = (actionWidgets.length / columns).ceil();
      return SizedBox(
        height: extent * rows + 4 * (rows - 1),
        child: Wrap(
          direction: Axis.vertical,
          spacing: 4,
          runSpacing: 4,
          children: actionWidgets,
        ),
      );
    }

    // Landscape cards can be narrower than the combined pointer shortcuts.
    // Wrap within the card's bounded width instead of clipping trailing actions.
    if (direction == Axis.horizontal) {
      return Wrap(spacing: 4, runSpacing: 4, children: actionWidgets);
    }

    return Flex(
      direction: direction,
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        for (var index = 0; index < actionWidgets.length; index++)
          Padding(
            padding: EdgeInsets.only(
              left: direction == Axis.horizontal && index > 0 ? 4 : 0,
              top: direction == Axis.vertical && index > 0 ? 4 : 0,
            ),
            child: actionWidgets[index],
          ),
      ],
    );
  }

  Future<void> _showTouchActions(BuildContext context) {
    final scope = ImageCardActionPresentationScope.maybeOf(context);
    scope?.onMenuOpened?.call();
    return ImageCardContextMenu.show(
      context: context,
      position: Offset.zero,
      actions: scope?.menuActions ?? buttons,
      title: scope?.menuTitle,
      listenable: scope?.menuRunner ?? scope?.runner,
    );
  }
}

class _CardOverflowButton extends StatelessWidget {
  const _CardOverflowButton({
    super.key,
    required this.buttons,
    required this.extent,
    this.icon,
    this.label,
  });
  final List<ImageCardAction> buttons;
  final double extent;
  final IconData? icon;
  final String? label;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: extent,
    child: IconButton(
      tooltip:
          label ??
          AppLocalizations.of(context)?.common_moreActions ??
          MaterialLocalizations.of(context).showMenuTooltip,
      padding: EdgeInsets.zero,
      style: ImageOverlayControlStyle.iconButton(context, extent: extent),
      icon: Icon(icon ?? Icons.more_horiz_rounded, size: 16),
      onPressed: () => _showMenu(context),
    ),
  );

  Future<void> _showMenu(BuildContext context) async {
    final anchor = context.findRenderObject()! as RenderBox;
    final scope = ImageCardActionPresentationScope.maybeOf(context);
    scope?.onMenuOpened?.call();
    // The hover button may disappear when the pointer enters the menu.
    // Keep callbacks anchored to the card's mounted action scope instead.
    final owner = context
        .getElementForInheritedWidgetOfExactType<
          ImageCardActionPresentationScope
        >();
    await ImageCardContextMenu.show(
      context: owner ?? context,
      position: anchor.localToGlobal(Offset.zero),
      actions: scope?.menuActions ?? buttons,
      title: scope?.menuTitle,
      listenable: scope?.menuRunner ?? scope?.runner,
    );
  }
}

/// 图片上的单个覆盖动作按钮，危险动作统一使用 [ImageOverlayControlStyle.errorForeground]。
class ImageCardOverlayActionButton extends StatelessWidget {
  const ImageCardOverlayActionButton({
    super.key,
    required this.config,
    required this.extent,
  });

  final ImageCardAction config;
  final double extent;

  @override
  Widget build(BuildContext context) {
    final canActivate = config.enabled && !config.isLoading;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final foreground = config.isDanger
        ? ImageOverlayControlStyle.errorForeground(
            Theme.of(context).colorScheme,
          )
        : config.iconColor;
    return Semantics(
      button: true,
      enabled: canActivate,
      liveRegion: config.isLoading,
      label: config.isLoading
          ? '${config.semanticLabel ?? config.label}, '
                '${AppLocalizations.of(context)?.common_loading ?? 'Loading…'}'
          : config.semanticLabel ?? config.label,
      child: ExcludeSemantics(
        child: IconButton(
          key: config.key,
          tooltip: config.label,
          onPressed: canActivate
              ? () => unawaited(dispatchImageCardAction(context, config))
              : null,
          constraints: BoxConstraints.tightFor(width: extent, height: extent),
          style: ImageOverlayControlStyle.iconButton(
            context,
            extent: extent,
            foregroundColor: foreground,
          ),
          icon: config.isLoading
              ? SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    value: reducedMotion ? 0.72 : null,
                    color: foreground ?? ImageOverlayControlStyle.foreground,
                  ),
                )
              : Icon(config.icon, size: 16),
        ),
      ),
    );
  }
}
