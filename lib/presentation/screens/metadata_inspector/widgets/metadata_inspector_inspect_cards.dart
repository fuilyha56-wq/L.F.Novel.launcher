import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/utils/localization_extension.dart';
import '../../../../data/models/gallery/nai_image_metadata.dart';
import '../../../../data/services/lfn/artifacts/lfn_artifacts.dart';
import '../../../../data/services/metadata/image_metadata_editor_service.dart';
import '../../../themes/core/layered_surface_style.dart';
import '../../../widgets/common/app_toast.dart';

typedef MetadataKeyValueEntry = ({String label, String value});

/// Returns the user-facing label for an LFN provenance category.
String? lfnProvenanceLabel(LfnImageProvenance? kind) => switch (kind) {
  LfnImageProvenance.generated => 'LFN 原始生成',
  LfnImageProvenance.processed => 'LFN 图片处理',
  LfnImageProvenance.gallery => 'LFN 画廊作品',
  LfnImageProvenance.shared => 'LFN 分享副本',
  LfnImageProvenance.imported => '外部导入作品',
  null => null,
};

/// Extracts standard parameter entries from a parsed [NaiImageMetadata].
List<MetadataKeyValueEntry> buildStandardParameterEntries(
  NaiImageMetadata? parsed,
) {
  if (parsed == null) return const [];
  return [
    if (parsed.effectiveModel != null)
      (label: 'Model', value: parsed.effectiveModel!),
    if (parsed.seed != null) (label: 'Seed', value: '${parsed.seed}'),
    if (parsed.steps != null) (label: 'Steps', value: '${parsed.steps}'),
    if (parsed.scale != null) (label: 'CFG', value: '${parsed.scale}'),
    if ((parsed.sampler ?? '').isNotEmpty)
      (label: 'Sampler', value: parsed.sampler!),
    if ((parsed.software ?? '').isNotEmpty)
      (label: 'Software', value: parsed.software!),
    if ((parsed.source ?? '').isNotEmpty)
      (label: 'Source', value: parsed.source!),
  ];
}

/// Extracts character prompt lines for either positive or negative prompts.
List<String> buildCharacterPromptLines(
  NaiImageMetadata? metadata, {
  required bool negative,
}) {
  if (metadata == null || metadata.characterInfos.isEmpty) return const [];
  final lines = <String>[];
  for (var i = 0; i < metadata.characterInfos.length; i++) {
    final info = metadata.characterInfos[i];
    final text = (negative ? info.negativePrompt : info.prompt)?.trim() ?? '';
    if (text.isNotEmpty) {
      lines.add('角色 ${i + 1}: $text');
    }
  }
  return lines;
}

class MetadataInspectorInfoPanel extends StatelessWidget {
  const MetadataInspectorInfoPanel({
    super.key,
    required this.colorScheme,
    required this.child,
  });

  final ColorScheme colorScheme;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: sectionSurfaceColor(colorScheme),
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: child,
      ),
    );
  }
}

class MetadataInspectorTagBadge extends StatelessWidget {
  const MetadataInspectorTagBadge({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class MetadataKeyValueItem extends StatelessWidget {
  const MetadataKeyValueItem({
    super.key,
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        SelectableText(
          value,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class MetadataBlockCard extends StatelessWidget {
  const MetadataBlockCard({
    super.key,
    required this.title,
    required this.content,
    required this.colorScheme,
    this.shortTag,
    this.shortTagColor,
    this.shortTagIcon,
    this.statusTag,
    this.statusTagColor,
    this.emptyHint,
    this.characterLines = const [],
  });

  final String title;
  final String content;
  final ColorScheme colorScheme;
  final String? shortTag;
  final Color? shortTagColor;
  final IconData? shortTagIcon;
  final String? statusTag;
  final Color? statusTagColor;
  final String? emptyHint;
  final List<String> characterLines;

  String get _copyPayload {
    final trimmed = content.trim();
    if (characterLines.isEmpty) return trimmed;
    if (trimmed.isEmpty) return characterLines.join('\n');
    return '$trimmed\n${characterLines.join('\n')}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final payload = _copyPayload;

    return MetadataInspectorInfoPanel(
      colorScheme: colorScheme,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        title,
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (shortTag != null)
                        MetadataInspectorTagBadge(
                          label: shortTag!,
                          color: shortTagColor ?? colorScheme.onSurfaceVariant,
                          icon: shortTagIcon,
                        ),
                      if (statusTag != null)
                        MetadataInspectorTagBadge(
                          label: statusTag!,
                          color: statusTagColor ?? Colors.orange,
                        ),
                    ],
                  ),
                ),
              ),
              if (payload.isNotEmpty)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  tooltip: context.l10n.common_copy,
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: payload));
                    if (context.mounted) {
                      AppToast.success(context, context.l10n.common_copied);
                    }
                  },
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (payload.isEmpty)
            Text(
              emptyHint ?? '',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            )
          else ...[
            if (content.trim().isNotEmpty)
              SelectableText(content, style: theme.textTheme.bodyMedium),
            if (characterLines.isNotEmpty) ...[
              if (content.trim().isNotEmpty) const SizedBox(height: 8),
              for (var i = 0; i < characterLines.length; i++) ...[
                if (i > 0) const SizedBox(height: 4),
                SelectableText(
                  characterLines[i],
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ],
        ],
      ),
    );
  }
}

class MetadataParametersCard extends StatelessWidget {
  const MetadataParametersCard({
    super.key,
    required this.colorScheme,
    required this.entries,
    this.secondaryEntries = const [],
    this.shortTag,
    this.shortTagColor,
    this.shortTagIcon,
    this.statusTag,
    this.statusTagColor,
    this.showCopyButton = false,
    this.emptyHint,
  });

  final ColorScheme colorScheme;
  final List<MetadataKeyValueEntry> entries;
  final List<MetadataKeyValueEntry> secondaryEntries;
  final String? shortTag;
  final Color? shortTagColor;
  final IconData? shortTagIcon;
  final String? statusTag;
  final Color? statusTagColor;
  final bool showCopyButton;
  final String? emptyHint;

  String get _copyPayload => [
    for (final entry in entries) '${entry.label}: ${entry.value}',
    for (final entry in secondaryEntries) '${entry.label}: ${entry.value}',
  ].join('\n');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final payload = _copyPayload;
    final hasCopy = showCopyButton && payload.isNotEmpty;
    final hasTagBar = shortTag != null || statusTag != null || hasCopy;

    return MetadataInspectorInfoPanel(
      colorScheme: colorScheme,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hasTagBar) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (shortTag != null)
                        MetadataInspectorTagBadge(
                          label: shortTag!,
                          color: shortTagColor ?? colorScheme.onSurfaceVariant,
                          icon: shortTagIcon,
                        ),
                      if (statusTag != null)
                        MetadataInspectorTagBadge(
                          label: statusTag!,
                          color: statusTagColor ?? Colors.orange,
                        ),
                    ],
                  ),
                ),
                if (hasCopy)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    tooltip: context.l10n.common_copy,
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: payload));
                      if (context.mounted) {
                        AppToast.success(context, context.l10n.common_copied);
                      }
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          if (entries.isEmpty && secondaryEntries.isEmpty)
            Text(
              emptyHint ?? '',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            )
          else ...[
            if (entries.isNotEmpty)
              Wrap(
                spacing: 16,
                runSpacing: 10,
                children: [
                  for (final entry in entries)
                    MetadataKeyValueItem(
                      label: entry.label,
                      value: entry.value,
                    ),
                ],
              ),
            if (entries.isNotEmpty && secondaryEntries.isNotEmpty)
              Divider(
                height: 20,
                color: colorScheme.outlineVariant.withValues(alpha: 0.45),
              ),
            if (secondaryEntries.isNotEmpty)
              Wrap(
                spacing: 16,
                runSpacing: 10,
                children: [
                  for (final entry in secondaryEntries)
                    MetadataKeyValueItem(
                      label: entry.label,
                      value: entry.value,
                    ),
                ],
              ),
          ],
        ],
      ),
    );
  }
}

/// Three dedicated LFN watermark inspection cards shown only when the image
/// carries an LFN watermark:
/// 1. Watermark positive prompt (`水印正面提示词`)
/// 2. Watermark negative prompt (`水印负面提示词`)
/// 3. Watermark parameters & provenance (`水印参数`)
class MetadataLfnWatermarkSection extends StatelessWidget {
  const MetadataLfnWatermarkSection({
    super.key,
    required this.item,
    required this.colorScheme,
    this.verification,
    this.verificationError,
    this.isVerifying = false,
  });

  final InspectedImageMetadata item;
  final ColorScheme colorScheme;
  final LfnWatermarkVerification? verification;
  final String? verificationError;
  final bool isVerifying;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final wm = item.lfnWatermarkMetadata;
    final outer = item.outerParsed;

    final wmPrompt = wm?.prompt ?? '';
    final wmNegative = wm?.negativePrompt ?? '';
    final wmPositiveChars = buildCharacterPromptLines(wm, negative: false);
    final wmNegativeChars = buildCharacterPromptLines(wm, negative: true);

    final promptDiffers =
        outer != null &&
        outer.prompt.trim().isNotEmpty &&
        wmPrompt.trim().isNotEmpty &&
        outer.prompt.trim() != wmPrompt.trim();
    final negativeDiffers =
        outer != null &&
        outer.negativePrompt.trim().isNotEmpty &&
        wmNegative.trim().isNotEmpty &&
        outer.negativePrompt.trim() != wmNegative.trim();
    final paramsDiffer = _paramsDifferFromOuter(outer, wm);

    final recipeEntries = _buildWatermarkRecipeEntries(wm, verification);
    final provenanceEntries = _buildWatermarkProvenanceEntries(
      item: item,
      verification: verification,
      verificationError: verificationError,
      isVerifying: isVerifying,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MetadataBlockCard(
          key: const ValueKey('metadataInspector_watermarkPromptCard'),
          title: l10n.metadataInspector_watermarkPrompt,
          shortTag: l10n.metadataInspector_tagWatermarkPrompt,
          shortTagColor: Colors.teal,
          shortTagIcon: Icons.verified_user_outlined,
          statusTag: promptDiffers
              ? l10n.metadataInspector_watermarkDiffers
              : null,
          statusTagColor: Colors.orange,
          content: wmPrompt,
          characterLines: wmPositiveChars,
          emptyHint: l10n.metadataInspector_watermarkPromptEmpty,
          colorScheme: colorScheme,
        ),
        const SizedBox(height: 12),
        MetadataBlockCard(
          key: const ValueKey('metadataInspector_watermarkNegativeCard'),
          title: l10n.metadataInspector_watermarkNegative,
          shortTag: l10n.metadataInspector_tagWatermarkNegative,
          shortTagColor: Colors.indigo,
          shortTagIcon: Icons.verified_user_outlined,
          statusTag: negativeDiffers
              ? l10n.metadataInspector_watermarkDiffers
              : null,
          statusTagColor: Colors.orange,
          content: wmNegative,
          characterLines: wmNegativeChars,
          emptyHint: l10n.metadataInspector_watermarkNegativeEmpty,
          colorScheme: colorScheme,
        ),
        const SizedBox(height: 12),
        MetadataParametersCard(
          key: const ValueKey('metadataInspector_watermarkParamsCard'),
          shortTag: l10n.metadataInspector_tagWatermarkParams,
          shortTagColor: Colors.teal,
          shortTagIcon: Icons.verified_user_outlined,
          statusTag: paramsDiffer
              ? l10n.metadataInspector_watermarkDiffers
              : null,
          statusTagColor: Colors.orange,
          showCopyButton: true,
          entries: recipeEntries,
          secondaryEntries: provenanceEntries,
          colorScheme: colorScheme,
        ),
      ],
    );
  }

  static bool _paramsDifferFromOuter(
    NaiImageMetadata? outer,
    NaiImageMetadata? wm,
  ) {
    if (outer == null || wm == null) return false;
    if (outer.effectiveModel != null &&
        wm.effectiveModel != null &&
        outer.effectiveModel != wm.effectiveModel) {
      return true;
    }
    if (outer.seed != null && wm.seed != null && outer.seed != wm.seed) {
      return true;
    }
    if (outer.steps != null && wm.steps != null && outer.steps != wm.steps) {
      return true;
    }
    if (outer.scale != null &&
        wm.scale != null &&
        (outer.scale! - wm.scale!).abs() > 0.0001) {
      return true;
    }
    if ((outer.sampler ?? '').isNotEmpty &&
        (wm.sampler ?? '').isNotEmpty &&
        outer.sampler != wm.sampler) {
      return true;
    }
    return false;
  }

  static List<MetadataKeyValueEntry> _buildWatermarkRecipeEntries(
    NaiImageMetadata? wm,
    LfnWatermarkVerification? verification,
  ) {
    final model = wm?.effectiveModel ?? verification?.payload?.model;
    final hasSize =
        wm?.width != null &&
        wm?.height != null &&
        wm!.width! > 0 &&
        wm.height! > 0;
    return [
      if (model != null && model.isNotEmpty) (label: 'Model', value: model),
      if (wm?.seed != null) (label: 'Seed', value: '${wm!.seed}'),
      if (wm?.steps != null) (label: 'Steps', value: '${wm!.steps}'),
      if (wm?.scale != null) (label: 'CFG', value: '${wm!.scale}'),
      if ((wm?.sampler ?? '').isNotEmpty)
        (label: 'Sampler', value: wm!.sampler!),
      if (hasSize) (label: 'Size', value: '${wm.width} × ${wm.height}'),
      if ((wm?.noiseSchedule ?? '').isNotEmpty)
        (label: 'Noise', value: wm!.noiseSchedule!),
      if (wm?.cfgRescale != null)
        (label: 'CFG Rescale', value: '${wm!.cfgRescale}'),
      if (wm?.varietyPlus == true) (label: 'Variety+', value: 'On'),
      if ((wm?.software ?? '').isNotEmpty)
        (label: 'Software', value: wm!.software!),
    ];
  }

  static List<MetadataKeyValueEntry> _buildWatermarkProvenanceEntries({
    required InspectedImageMetadata item,
    required LfnWatermarkVerification? verification,
    required String? verificationError,
    required bool isVerifying,
  }) {
    final entries = <MetadataKeyValueEntry>[];

    final statusText = isVerifying
        ? '正在校验…'
        : verificationError != null
        ? '校验失败'
        : verification == null
        ? '待校验'
        : verification.isVerifiedOriginal
        ? '完整有效'
        : verification.alpha != null
        ? ((verification.alpha!.recoveredPixels ?? 0) > 0
              ? '纠错后画面匹配（${verification.alpha!.recoveredPixels} 像素）'
              : verification.alpha!.pixelsMatch
              ? '来源标记与画面匹配'
              : '仅检测到来源标记（像素已变动）')
        : '未通过校验';
    entries.add((label: '校验状态', value: statusText));

    final kindLabel = lfnProvenanceLabel(
      verification?.kind ??
          verification?.alpha?.kind ??
          LfnImageProvenance.tryParse(item.lfnAlphaKind),
    );
    if (kindLabel != null) {
      entries.add((label: '来源', value: kindLabel));
    }

    final carriers = <String>[
      if (verification?.encrypted == true)
        'V2 加密签名'
      else if (verification?.legacy == true)
        '旧版签名'
      else if (item.hasProtectedLfnCarrier)
        'LFN 溯源载体',
      if (verification?.alphaEmbedded == true || item.hasLfnAlphaWatermark)
        item.lfnAlphaHasFec ? 'Alpha 隐写 + RGB 纠错' : 'Alpha 隐写',
    ];
    if (carriers.isNotEmpty) {
      entries.add((label: '载体', value: carriers.join(' · ')));
    }

    final payload = verification?.payload;
    if (payload != null) {
      if (payload.metadataStripped == true) {
        entries.add((label: '参数状态', value: '已抹除生成参数'));
      }
      if (payload.timestamp != null && payload.timestamp!.isNotEmpty) {
        entries.add((label: '签发时间', value: payload.timestamp!));
      }
      if (payload.issuer != null && payload.issuer!.isNotEmpty) {
        entries.add((label: '发行方', value: payload.issuer!));
      }
      if (payload.requestId != null && payload.requestId!.isNotEmpty) {
        entries.add((label: 'Request ID', value: payload.requestId!));
      }
      if (verification?.recordFound == true) {
        entries.add((label: '签发记录', value: '命中服务端记录'));
      }
    }

    return entries;
  }
}

class MetadataWatermarkVerificationCard extends StatelessWidget {
  const MetadataWatermarkVerificationCard({
    super.key,
    required this.theme,
    required this.colorScheme,
    this.verification,
    this.error,
  });

  final ThemeData theme;
  final ColorScheme colorScheme;
  final LfnWatermarkVerification? verification;
  final String? error;

  @override
  Widget build(BuildContext context) {
    if (error != null) {
      return Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: colorScheme.errorContainer.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          error!,
          style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.error),
        ),
      );
    }

    final result = verification!;
    final String title;
    final Color accent;
    final details = <String>[];

    if (result.isVerifiedOriginal) {
      title = 'LFN 水印完整有效';
      accent = Colors.teal;
      final kindLabel = lfnProvenanceLabel(result.kind);
      if (kindLabel != null) details.add('来源：$kindLabel');
      if (result.encrypted) {
        details.add('载体：V2 加密签名');
      } else if (result.legacy) {
        details.add('载体：旧版签名');
      }
      if (result.alphaEmbedded) details.add('已嵌入 Alpha 隐写溯源与纠错');
      if (result.payload case final payload?) {
        if (payload.model != null) details.add('模型：${payload.model}');
        if (payload.timestamp != null) details.add('签发时间：${payload.timestamp}');
        if (payload.metadataStripped == true) details.add('已抹除生成参数');
        if (result.recordFound == true) details.add('命中服务端签发记录');
      }
    } else if (result.alpha case final alpha?) {
      final kindLabel = lfnProvenanceLabel(alpha.kind);
      if (alpha.recoveredPixels != null && alpha.recoveredPixels! > 0) {
        title = '纠错后与 LFN 签发画面匹配（已修复 ${alpha.recoveredPixels} 像素）';
        accent = Colors.orange;
      } else if (alpha.pixelsMatch) {
        title = 'LFN 来源标记与画面匹配';
        accent = Colors.orange;
      } else {
        title = '仅检测到 LFN 来源标记（像素已变动）';
        accent = colorScheme.error;
      }
      if (kindLabel != null) details.add('来源：$kindLabel');
      details.add('原文件完整性校验未通过（不作为未改动原图证明）');
    } else {
      title = '未通过 LFN 水印校验';
      accent = colorScheme.error;
      if (result.error != null && result.error!.isNotEmpty) {
        details.add(result.error!);
      }
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: theme.textTheme.labelMedium?.copyWith(
              color: accent,
              fontWeight: FontWeight.w600,
            ),
          ),
          for (final line in details) ...[
            const SizedBox(height: 3),
            Text(
              line,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
