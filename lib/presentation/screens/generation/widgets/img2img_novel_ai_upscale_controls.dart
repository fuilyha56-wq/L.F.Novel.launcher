import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/services/anlas_calculator.dart';
import '../../../../core/utils/localization_extension.dart';
import '../../../../data/services/auth_provider.dart';
import '../../../providers/cost_estimate_provider.dart';
import '../../../providers/generation/image_workflow_controller.dart';
import '../../../providers/generation/novel_ai_upscale_task_provider.dart';
import '../../../providers/image_generation_provider.dart';
import '../../../utils/asset_protection_guard.dart';
import '../../../widgets/common/horizontal_segmented_control.dart';
import '../../../widgets/common/themed_confirm_dialog.dart';

class NovelAiUpscaleControls extends ConsumerWidget {
  const NovelAiUpscaleControls({
    super.key,
    required this.scale,
    required this.official,
    required this.overLimit,
    required this.insufficient,
    required this.task,
  });

  final int scale;
  final bool official;
  final bool overLimit;
  final bool insufficient;
  final NovelAiUpscaleTaskState task;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final hint = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final error = hint?.copyWith(color: theme.colorScheme.error);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.img2img_novelAiCloudUpscale,
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 6),
        Semantics(
          label: l10n.upscale_scale,
          child: HorizontalSegmentedControl(
            child: SegmentedButton<int>(
              segments: [
                const ButtonSegment(value: 2, label: Text('2×')),
                ButtonSegment(
                  value: 4,
                  label: const Text('4×'),
                  enabled: official,
                ),
              ],
              selected: {scale},
              showSelectedIcon: false,
              style: const ButtonStyle(
                minimumSize: WidgetStatePropertyAll(Size(64, 48)),
                visualDensity: VisualDensity.standard,
              ),
              onSelectionChanged: task.isRunning
                  ? null
                  : (value) => ref
                        .read(imageWorkflowControllerProvider.notifier)
                        .updateUpscaleNovelAiScale(value.single),
            ),
          ),
        ),
        if (scale == 4) ...[
          const SizedBox(height: 6),
          Text(
            official
                ? l10n.img2img_novelAiUpscaleFourHint
                : l10n.img2img_novelAiUpscaleOfficialOnly,
            style: official ? hint : error,
          ),
        ],
        if (overLimit || insufficient) ...[
          const SizedBox(height: 6),
          Text(
            overLimit
                ? l10n.img2img_novelAiUpscaleLimit
                : l10n.networkError_insufficientAnlas,
            style: error,
          ),
        ],
        if (task.status == NovelAiUpscaleTaskStatus.cancelled)
          Text(l10n.networkError_requestCancelled, style: hint),
      ],
    );
  }
}

/// 4× 涉及两次独立扣费，显式确认合计上限。等待确认不锁住其他会话，
/// 但原图、账号或设置变化后这次确认即作废。
Future<bool> confirmNovelAiUpscale(BuildContext context, WidgetRef ref) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final session = ref.read(authNotifierProvider);
  final lfnSession = session.lfnSession;
  if (lfnSession == null &&
      !requireAuthenticatedWidgetAction(ref, AuthPromptReason.novelAiUpscale)) {
    return false;
  }
  final request = readGenerationPageRequest(container);
  final (params, workflow, _) = request;
  final settings = workflow.upscale;
  bool unchanged() =>
      context.mounted &&
      identical(session, ref.read(authNotifierProvider)) &&
      identical(workflow, ref.read(imageWorkflowControllerProvider)) &&
      identical(
        params.sourceImage,
        ref.read(generationParamsNotifierProvider).sourceImage,
      ) &&
      !ref.read(novelAiUpscaleTaskProvider).isRunning;
  if (lfnSession != null) {
    bool supported;
    try {
      supported =
          lfnSession.apiKeyManager?.cachedSupportsApiKeys ??
          await lfnSession.supportsApiKeys();
    } on Object {
      return false;
    }
    if (!supported || !unchanged()) return false;
    if (settings.novelAiScale == 4) {
      if (!context.mounted) return false;
      final l10n = context.l10n;
      final confirmed = await ThemedConfirmDialog.show(
        context: context,
        title: '${l10n.img2img_novelAiCloudUpscale} 4×',
        content: l10n.img2img_novelAiUpscaleFourHint,
        confirmText: l10n.img2img_startUpscale,
        cancelText: l10n.common_cancel,
        icon: Icons.toll_outlined,
      );
      return confirmed && unchanged();
    }
    return unchanged();
  }
  if (settings.novelAiScale == 4) {
    final cost = await readSettledEstimatedCost(container, request);
    if (!context.mounted ||
        !unchanged() ||
        cost.confirmationCost == AnlasCalculator.invalidCost) {
      return false;
    }
    final l10n = context.l10n;
    final confirmed = await ThemedConfirmDialog.show(
      context: context,
      title: '${l10n.img2img_novelAiCloudUpscale} 4×',
      content:
          '${l10n.img2img_novelAiUpscaleFourHint}\n\n'
          '${l10n.agentChat_approvalEstimatedAnlas(cost.confirmationCost)}',
      confirmText: l10n.img2img_startUpscale,
      cancelText: l10n.common_cancel,
      icon: Icons.toll_outlined,
    );
    return confirmed && unchanged();
  }
  final confirmed = await AssetProtectionGuard.confirmHighAnlasCost(
    context: context,
    ref: ref,
    estimateCost: () => readSettledEstimatedCost(container, request),
  );
  return confirmed && unchanged();
}
