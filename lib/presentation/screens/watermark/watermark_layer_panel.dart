import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/models/watermark/watermark_preset.dart';
import '../../../data/models/watermark/watermark_settings.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../themes/core/layered_surface_style.dart';
import '../../widgets/common/labeled_slider_rows.dart';
import '../settings/widgets/settings_card.dart';
import 'watermark_draft.dart';

class WatermarkLayerPanel extends StatelessWidget {
  const WatermarkLayerPanel({
    super.key,
    required this.draft,
    required this.available,
  });
  final WatermarkDraft draft;
  final Set<String> available;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final preset = draft.preset;
    final layers = preset.ordered(draft.kind);
    final selected = draft.selected;
    final index = layers.indexOf(selected);
    final group = preset.groupFor(selected.id);
    return SettingsCard(
      title: l10n.lfnPresetsLayers,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 4,
              children: [
                TextButton.icon(
                  onPressed: () => draft.add(WatermarkLayerKind.text),
                  icon: const Icon(Icons.text_fields),
                  label: Text(l10n.lfnPresetsAddText),
                ),
                TextButton.icon(
                  onPressed: () => draft.add(WatermarkLayerKind.logo),
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  label: Text(l10n.lfnPresetsAddLogo),
                ),
              ],
            ),
            for (final (i, layer) in layers.indexed)
              _row(context, layer, i, layers),
            Wrap(
              spacing: 4,
              children: [
                IconButton(
                  tooltip: l10n.lfnPresetsBackward,
                  onPressed: index == 0
                      ? null
                      : () => draft.change(
                          preset.move(draft.kind, index, index - 1),
                        ),
                  icon: const Icon(Icons.arrow_upward),
                ),
                IconButton(
                  tooltip: l10n.lfnPresetsForward,
                  onPressed: index == layers.length - 1
                      ? null
                      : () => draft.change(
                          preset.move(draft.kind, index, index + 1),
                        ),
                  icon: const Icon(Icons.arrow_downward),
                ),
                IconButton(
                  tooltip: l10n.lfnPresetsDuplicate,
                  onPressed: () => draft.add(selected.kind, source: selected),
                  icon: const Icon(Icons.copy_outlined),
                ),
                IconButton(
                  tooltip: l10n.common_delete,
                  onPressed: layers.length < 2
                      ? null
                      : () => draft.change(preset.remove(selected.id)),
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
            Wrap(
              spacing: 4,
              children: [
                TextButton.icon(
                  onPressed: layers.length < 2 ? null : () => _group(context),
                  icon: const Icon(Icons.group_work_outlined),
                  label: Text(l10n.lfnPresetsGroup),
                ),
                if (group != null)
                  TextButton(
                    onPressed: () => draft.change(
                      preset.group(
                        selected.id,
                        const [],
                        const WatermarkComposition(),
                      ),
                    ),
                    child: Text(l10n.lfnPresetsUngroup),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context,
    WatermarkLayer layer,
    int index,
    List<WatermarkLayer> layers,
  ) {
    final preset = draft.preset;
    final selected = layer.id == draft.selected.id;
    final missing =
        layer.logo != null &&
        layer.enabled &&
        !available.contains(layer.assetId);
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final group = preset.groupFor(layer.id);
    final title = _name(context, layer, index);
    return DragTarget<String>(
      key: ValueKey(layer.id),
      onWillAcceptWithDetails: (value) =>
          value.data != layer.id && layers.any((l) => l.id == value.data),
      onAcceptWithDetails: (value) {
        final from = layers.indexWhere((l) => l.id == value.data);
        if (from >= 0) {
          draft.change(
            preset.move(draft.kind, from, index),
            select: value.data,
          );
        }
      },
      builder: (context, candidates, _) => Material(
        color: candidates.isNotEmpty
            ? scheme.secondaryContainer
            : selected
            ? controlSurfaceColor(scheme)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: Row(
          children: [
            Semantics(
              label: l10n.lfnPresetsReorder,
              child: Draggable<String>(
                data: layer.id,
                axis: Axis.vertical,
                feedback: Material(
                  color: overlaySurfaceColor(scheme),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text('${index + 1}'),
                  ),
                ),
                child: const SizedBox.square(
                  dimension: 48,
                  child: Icon(Icons.drag_indicator),
                ),
              ),
            ),
            Expanded(
              child: Semantics(
                selected: selected,
                button: true,
                child: InkWell(
                  onTap: () => draft.select(layer.id),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (group != null)
                            Text(
                              '${l10n.lfnPresetsGroup} ${preset.groups.indexOf(group) + 1}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          if (missing)
                            Text(
                              l10n.watermark_logoMissing,
                              style: TextStyle(color: scheme.error),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: layer.enabled
                  ? l10n.lfnPresetsHide
                  : l10n.watermark_enableLayer,
              onPressed: () => draft.change(
                preset.replace(layer.toggle()),
                select: layer.id,
              ),
              icon: Icon(
                layer.enabled
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _name(BuildContext context, WatermarkLayer layer, int index) {
    final label = layer.text == null
        ? context.l10n.watermark_logoLayer
        : context.l10n.watermark_textLayer;
    return '${index + 1}. $label ${layer.text?.text ?? ''}';
  }

  Future<void> _group(BuildContext context) async {
    final preset = draft.preset;
    final anchor = draft.selected.id;
    final group = preset.groupFor(anchor);
    final eligible = preset.ordered(draft.kind);
    final members = <String>{...?group?.members, anchor};
    var style =
        group?.composition ??
        const WatermarkComposition(
          arrangement: WatermarkLayerArrangement.horizontal,
        );
    final result = await AdaptivePresenter.showForm<WatermarkPreset>(
      context: context,
      title: context.l10n.lfnPresetsGroup,
      dialogWidth: 440,
      headerScrollsWithContent: true,
      builder: (panel, controller) => StatefulBuilder(
        builder: (context, setState) {
          final l10n = context.l10n;
          return ContentSizedAdaptiveForm(
            scrollController: controller,
            padding: const EdgeInsets.all(16),
            content: [
              Text(l10n.lfnPresetsGroupAnchor),
              for (final (i, l) in eligible.indexed)
                if (preset.groupFor(l.id) == null ||
                    preset.groupFor(l.id) == group)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(_name(context, l, i)),
                    value: members.contains(l.id),
                    onChanged: l.id == anchor
                        ? null
                        : (yes) => setState(() {
                            if (yes == true) {
                              members.add(l.id);
                            } else {
                              members.remove(l.id);
                            }
                          }),
                  ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  style.arrangement == WatermarkLayerArrangement.horizontal
                      ? l10n.watermark_arrangementHorizontal
                      : l10n.watermark_arrangementVertical,
                ),
                value: style.arrangement == WatermarkLayerArrangement.vertical,
                onChanged: (v) => setState(
                  () => style = style.copyWith(
                    arrangement: v
                        ? WatermarkLayerArrangement.vertical
                        : WatermarkLayerArrangement.horizontal,
                  ),
                ),
              ),
              LabeledSliderRows(
                sliders: [
                  LabeledSlider(
                    label: l10n.lfnPresetsGap,
                    value: style.gapRatio,
                    min: 0,
                    max: 0.25,
                    valueText: (v) => '${(100 * v).toStringAsFixed(1)}%',
                    onChanged: (v) =>
                        setState(() => style = style.copyWith(gapRatio: v)),
                  ),
                ],
              ),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(panel).pop(),
                    child: Text(l10n.common_cancel),
                  ),
                  FilledButton(
                    onPressed: members.length < 2
                        ? null
                        : () => Navigator.of(
                            panel,
                          ).pop(preset.group(anchor, members.toList(), style)),
                    child: Text(l10n.common_confirm),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
    if (context.mounted && result != null) draft.change(result);
  }
}
