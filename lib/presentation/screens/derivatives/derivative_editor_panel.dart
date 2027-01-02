import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../core/watermark/watermark_scene.dart';
import '../../../data/models/watermark/watermark_library.dart';
import '../../widgets/common/horizontal_segmented_control.dart';
import 'derivative_editor_session.dart';
import 'derivative_editor_state.dart';
import 'derivative_panel_controls.dart';
import 'mosaic_tool_cards.dart';
import 'watermark_layer_list_card.dart';
import 'watermark_preset_card.dart';
import 'watermark_tool_cards.dart';

/// 编辑器的参数面板：上方切换工具，下方是该工具的分组参数与共用的输出设置。
class DerivativeEditorPanel extends StatelessWidget {
  const DerivativeEditorPanel({
    super.key,
    required this.session,
    required this.defaultsOnly,
    required this.layoutKind,
    required this.availableAssetIds,
    required this.onChooseLogo,
    this.onLibrarySaved,
    this.autoPlacementStatus,
    this.onLayoutKindChanged,
  });

  final DerivativeEditorSession session;
  final bool defaultsOnly;
  final WatermarkLayoutKind layoutKind;
  final Set<String> availableAssetIds;
  final VoidCallback onChooseLogo;
  final ValueChanged<WatermarkLibraryV2>? onLibrarySaved;
  final String? autoPlacementStatus;

  /// 仅编辑默认样式时提供，用来切换示例图的比例。
  final ValueChanged<WatermarkLayoutKind>? onLayoutKindChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final canvasHint = switch (session.tool) {
      DerivativeEditorTool.mosaic => l10n.mosaic_keyboardHint,
      DerivativeEditorTool.watermark when session.state.showsWatermark =>
        l10n.watermark_dragHint,
      DerivativeEditorTool.watermark => null,
    };
    final showToolSelector = MediaQuery.viewInsetsOf(context).bottom == 0;
    return LayoutBuilder(
      builder: (context, constraints) {
        // 极矮视口（例如 Scaffold 已消费软键盘高度的短横屏）下让工具切换栏随列表滚动，避免顶部挤爆
        final pinToolSelector =
            showToolSelector && constraints.maxHeight >= 160;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (pinToolSelector) _ToolSelector(session: session),
            Expanded(
              child: ListView(
                // 两个工具各自记住滚动位置
                key: PageStorageKey(session.tool),
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                children: [
                  if (showToolSelector && !pinToolSelector)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _ToolSelector(
                        session: session,
                        padding: const EdgeInsets.only(top: 4),
                      ),
                    ),
                  ...switch (session.tool) {
                    DerivativeEditorTool.mosaic => _buildMosaicCards(),
                    DerivativeEditorTool.watermark => _buildWatermarkCards(),
                  },
                  _OutputCard(session: session),
                  if (canvasHint != null)
                    Text(
                      canvasHint,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  List<Widget> _buildMosaicCards() {
    final selected = session.state.selectedRegion;
    return [
      MosaicDrawCard(session: session),
      if (selected != null)
        MosaicRegionCard(session: session, region: selected),
      MosaicEffectCard(session: session),
    ];
  }

  List<Widget> _buildWatermarkCards() => [
    if (!defaultsOnly) WatermarkSwitchCard(session: session),
    if (session.state.addsWatermark) ...[
      WatermarkPresetCard(session: session, onLibrarySaved: onLibrarySaved),
      WatermarkLayerListCard(
        session: session,
        layoutKind: layoutKind,
        availableAssetIds: availableAssetIds,
      ),
      WatermarkLayerCard(
        session: session,
        logoAvailable: availableAssetIds.contains(
          session.selectedWatermarkLayer.assetId,
        ),
        onChooseLogo: onChooseLogo,
      ),
      WatermarkPlacementCard(
        session: session,
        layoutKind: layoutKind,
        autoPlacementStatus: autoPlacementStatus,
        onLayoutKindChanged: onLayoutKindChanged,
      ),
    ],
  ];
}

class _ToolSelector extends StatelessWidget {
  const _ToolSelector({
    required this.session,
    this.padding = const EdgeInsets.fromLTRB(16, 12, 16, 8),
  });

  final DerivativeEditorSession session;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: padding,
      child: HorizontalSegmentedControl(
        child: SegmentedButton<DerivativeEditorTool>(
          showSelectedIcon: false,
          segments: [
            ButtonSegment(
              value: DerivativeEditorTool.mosaic,
              icon: const Icon(Icons.grid_on_rounded),
              label: Text(l10n.derivative_toolMosaic),
            ),
            ButtonSegment(
              value: DerivativeEditorTool.watermark,
              icon: const Icon(Icons.branding_watermark_outlined),
              label: Text(l10n.derivative_toolWatermark),
            ),
          ],
          selected: {session.tool},
          onSelectionChanged: (value) => session.selectTool(value.first),
        ),
      ),
    );
  }
}

class _OutputCard extends StatelessWidget {
  const _OutputCard({required this.session});

  final DerivativeEditorSession session;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DerivativePanelCard(
      title: l10n.derivative_output,
      icon: Icons.save_alt,
      children: [
        DerivativePanelSwitch(
          title: l10n.derivative_preserveMetadata,
          subtitle: Text(l10n.derivative_preserveMetadataHint),
          value: session.state.preservesMetadata,
          onChanged: session.setPreservesMetadata,
        ),
      ],
    );
  }
}
