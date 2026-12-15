import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../adaptive/interaction_policy.dart';
import '../../themes/core/layered_surface_style.dart';
import '../../themes/theme_extension.dart';
import 'menu_action_label.dart';

/// Single-choice menu shared by gallery sources, activity filters and presets.
/// The closed control never lays out menu entries (or their check marks).
class LfnSelect<T extends Object> extends StatelessWidget {
  const LfnSelect({
    super.key,
    required this.selected,
    required this.options,
    required this.onChanged,
    this.selectedLabel,
    this.tooltip,
    this.disabled,
    this.maxLabelWidth = 150,
    this.expandLabel = false,
  });

  final T selected;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;
  final String? selectedLabel;
  final String? tooltip;
  final Set<T>? disabled;
  final double maxLabelWidth;
  final bool expandLabel;

  static double controlHeightFor(BuildContext context) => math.max(
    context.interactionPolicy.minimumControlExtent,
    MediaQuery.textScalerOf(context).scale(16) + 20,
  );

  bool _enabled(T value) => !(disabled?.contains(value) ?? false);

  PopupMenuItem<T> _item(BuildContext context, MapEntry<T, String> entry) {
    final checked = entry.key == selected;
    final enabled = _enabled(entry.key);
    return PopupMenuItem<T>(
      value: entry.key,
      enabled: enabled,
      child: Semantics(
        selected: checked,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: MenuActionLabel(
            label: entry.value,
            enabled: enabled,
            fontWeight: checked ? FontWeight.w600 : FontWeight.normal,
            trailing: checked
                ? Padding(
                    padding: const EdgeInsetsDirectional.only(start: 8),
                    child: Icon(
                      Icons.check,
                      size: 16,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  )
                : null,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final enabled = onChanged != null && options.keys.any(_enabled);
    final color = enabled ? colors.onSurfaceVariant : theme.disabledColor;
    final radius = BorderRadius.circular(theme.appTheme.controlRadius);
    final value = selectedLabel ?? options[selected] ?? selected.toString();
    final label = Text(
      value,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.labelLarge?.copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w500,
        color: color,
      ),
    );
    return Material(
      color: controlSurfaceColor(colors),
      borderRadius: radius,
      child: PopupMenuButton<T>(
        enabled: enabled,
        tooltip: tooltip ?? options[selected] ?? value,
        position: PopupMenuPosition.under,
        offset: const Offset(0, 4),
        borderRadius: radius,
        color: overlaySurfaceColor(colors),
        itemBuilder: (context) => [
          for (final entry in options.entries) _item(context, entry),
        ],
        onSelected: (next) {
          // Ignore a stale popup if its options changed while open.
          if (next != selected && options.containsKey(next) && _enabled(next)) {
            onChanged?.call(next);
          }
        },
        child: Container(
          constraints: BoxConstraints(minHeight: controlHeightFor(context)),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (expandLabel)
                Expanded(child: label)
              else
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxLabelWidth),
                    child: label,
                  ),
                ),
              const SizedBox(width: 4),
              Icon(Icons.arrow_drop_down, size: 16, color: color),
            ],
          ),
        ),
      ),
    );
  }
}
