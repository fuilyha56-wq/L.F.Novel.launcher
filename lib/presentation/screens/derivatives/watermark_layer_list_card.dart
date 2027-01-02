import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/models/watermark/watermark_preset.dart';
import '../../../data/models/watermark/watermark_settings.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../themes/core/layered_surface_style.dart';
import '../../widgets/common/labeled_slider_rows.dart';
import 'derivative_editor_session.dart';
import 'derivative_panel_controls.dart';

/// 多图层水印的图层列表：添加文字/Logo、拖动与按钮排序、复制、删除、显隐与组合。
class WatermarkLayerListCard extends StatelessWidget {
  const WatermarkLayerListCard({
    super.key,
    required this.session,
    required this.layoutKind,
    required this.availableAssetIds,
  });

  final DerivativeEditorSession session;
  final WatermarkLayoutKind layoutKind;
  final Set<String> availableAssetIds;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final preset = session.watermarkPreset;
    final kind = session.effectiveLayoutKind(layoutKind);
    final layers = preset.ordered(kind);
    final selected = session.selectedWatermarkLayer;
    final index = layers.indexOf(selected);
    final group = preset.groupFor(selected.id);
    return DerivativePanelCard(
      title: l10n.lfnPresetsLayers,
      icon: Icons.layers_outlined,
      children: [
        Wrap(
          spacing: 4,
          runSpacing: 4,
          children: [
            TextButton.icon(
              onPressed: () =>
                  session.addWatermarkLayer(WatermarkLayerKind.text),
              icon: const Icon(Icons.text_fields),
              label: Text(l10n.lfnPresetsAddText),
            ),
            TextButton.icon(
              onPressed: () =>
                  session.addWatermarkLayer(WatermarkLayerKind.logo),
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: Text(l10n.lfnPresetsAddLogo),
            ),
          ],
        ),
        for (final (i, layer) in layers.indexed)
          _row(context, layer, i, layers, kind),
        const SizedBox(height: 4),
        Wrap(
          spacing: 4,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            IconButton(
              tooltip: l10n.lfnPresetsBackward,
              onPressed: index <= 0
                  ? null
                  : () => session.moveWatermarkLayer(kind, index, index - 1),
              icon: const Icon(Icons.arrow_upward),
            ),
            IconButton(
              tooltip: l10n.lfnPresetsForward,
              onPressed: index < 0 || index >= layers.length - 1
                  ? null
                  : () => session.moveWatermarkLayer(kind, index, index + 1),
              icon: const Icon(Icons.arrow_downward),
            ),
            IconButton(
              tooltip: l10n.lfnPresetsDuplicate,
              onPressed: () =>
                  session.addWatermarkLayer(selected.kind, source: selected),
              icon: const Icon(Icons.copy_outlined),
            ),
            IconButton(
              tooltip: l10n.common_delete,
              onPressed: layers.length < 2
                  ? null
                  : session.removeSelectedWatermarkLayer,
              icon: const Icon(Icons.delete_outline),
            ),
            TextButton.icon(
              onPressed: layers.length < 2
                  ? null
                  : () => _group(context, kind),
              icon: const Icon(Icons.group_work_outlined),
              label: Text(l10n.lfnPresetsGroup),
            ),
            if (group != null)
              TextButton(
                onPressed: session.ungroupSelectedWatermarkLayer,
                child: Text(l10n.lfnPresetsUngroup),
              ),
          ],
        ),
      ],
    );
  }

  Widget _row(
    BuildContext context,
    WatermarkLayer layer,
    int index,
    List<WatermarkLayer> layers,
    WatermarkLayoutKind kind,
  ) {
    final preset = session.watermarkPreset;
    final selected = layer.id == session.selectedWatermarkLayerId;
    final missing =
        layer.logo != null &&
        layer.enabled &&
        !availableAssetIds.contains(layer.assetId);
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final group = preset.groupFor(layer.id);
    final title = _name(context, layer, index);
    return DragTarget<String>(
      key: ValueKey('watermark-layer-row-${layer.id}'),
      onWillAcceptWithDetails: (value) =>
          value.data != layer.id && layers.any((l) => l.id == value.data),
      onAcceptWithDetails: (value) {
        final from = layers.indexWhere((l) => l.id == value.data);
        if (from >= 0) {
          session.moveWatermarkLayer(kind, from, index, selectLayerId: value.data);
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
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => session.selectWatermarkLayer(layer.id),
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
              onPressed: () => session.toggleWatermarkLayerVisibility(layer.id),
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
    final preview = layer.text?.text.trim() ?? '';
    return preview.isEmpty ? '${index + 1}. $label' : '${index + 1}. $label $preview';
  }

  Future<void> _group(BuildContext context, WatermarkLayoutKind kind) async {
    final preset = session.watermarkPreset;
    final anchor = session.selectedWatermarkLayerId;
    final group = preset.groupFor(anchor);
    final eligible = preset.ordered(kind);
    final members = <String>{...?group?.members, anchor};
    var style =
        group?.composition ??
        const WatermarkComposition(
          arrangement: WatermarkLayerArrangement.horizontal,
        );
    final result = await AdaptivePresenter.showForm<
      ({List<String> members, WatermarkComposition composition})
    >(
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
                        : () => Navigator.of(panel).pop((
                            members: members.toList(),
                            composition: style,
                          )),
                    child: Text(l10n.common_confirm),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
    if (context.mounted && result != null) {
      session.groupWatermarkLayers(anchor, result.members, result.composition);
    }
  }
}
