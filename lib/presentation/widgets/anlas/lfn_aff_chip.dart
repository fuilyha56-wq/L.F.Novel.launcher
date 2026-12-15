import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/lfn/lfn_client.dart';
import '../../../data/services/lfn/models/lfn_models.dart';
import '../../providers/generation/generation_params_notifier.dart';
import '../../providers/generation/generation_settings_notifiers.dart';
import '../../providers/lfn_generation_billing.dart';
import '../../providers/lfn_models.dart';

/// The small preview is per request, matching the confirmation cadence. Do not
/// multiply a free tier by the number of batches or treat AFF as Anlas.
class LfnAffChip extends ConsumerWidget {
  const LfnAffChip({super.key, this.compact = false, this.estimate = false});
  final bool compact;
  final bool estimate;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final snapshot = ref.watch(lfnBillingProvider);
    final billing = snapshot.asData?.value;
    final personal = billing?.personalBalance;
    final package = billing?.packageBalance;
    String label = snapshot.isLoading ? '… AFF' : '— AFF';
    String hint = l.lfnPayUnavailable;
    if (estimate) {
      final params = ref.watch(generationParamsNotifierProvider);
      final samples = ref.watch(imagesPerRequestProvider);
      final models = ref.watch(lfnModelsProvider).asData?.value;
      if (billing != null && models != null) {
        try {
          final quote = billing.quote(
            params.copyWith(nSamples: samples),
            wireId: resolveLfnModel(params, models),
          );
          label = '≈${formatLfnAff(quote.totalAff)}';
          hint = '${l.lfnPayEstimate}: $label';
        } on LfnException catch (error) {
          if (error.status == 402) hint = l.lfnPayInsufficient;
          if (error.code == 'ambiguous_billing') hint = l.lfnPayAmbiguous;
        }
      }
    } else if (personal != null && package != null) {
      label = formatLfnAff(personal + package);
      hint =
          '${l.lfnPayPersonal}: ${formatLfnAff(personal)}\n${l.lfnPayPackage}: ${formatLfnAff(package)}';
    }
    final text = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: compact || estimate ? 92 : 152),
      child: Text(
        label,
        overflow: TextOverflow.ellipsis,
        maxLines: 1,
        style: estimate
            ? Theme.of(context).textTheme.labelSmall?.copyWith(
                color: DefaultTextStyle.of(context).style.color,
              )
            : null,
      ),
    );
    return Tooltip(
      message: hint,
      child: estimate
          ? Padding(padding: const EdgeInsets.only(left: 6), child: text)
          : TextButton(
              onPressed: () => ref.invalidate(lfnBillingProvider),
              style: TextButton.styleFrom(
                minimumSize: const Size(44, 44),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              child: text,
            ),
    );
  }
}
