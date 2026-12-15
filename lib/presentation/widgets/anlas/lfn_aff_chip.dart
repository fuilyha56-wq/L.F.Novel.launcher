import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/lfn/lfn_billing.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../../data/services/lfn/tiled/lfn_tile_quote.dart';
import '../../../l10n/app_localizations.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../providers/lfn_generation_billing.dart';
import '../../providers/lfn_models.dart';

/// The preview is for one request. Independent batches can cross a price tier
/// or consume an allowance, so multiplying this value would be misleading.
class LfnAffChip extends ConsumerWidget {
  const LfnAffChip({super.key, this.compact = false, this.estimate = false});
  final bool compact;
  final bool estimate;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(lfnSessionProvider);
    if (session == null || !session.isCurrent) return const SizedBox.shrink();
    final l = context.l10n;
    final theme = Theme.of(context);
    final state = estimate ? ref.watch(lfnAffEstimateProvider) : null;
    final wallet = estimate ? null : ref.watch(lfnDisplayBillingProvider);
    final quote = state?.asData?.value;
    final balance = wallet?.asData?.value;
    final loading = state?.isLoading ?? wallet!.isLoading;
    final value = estimate ? quote?.totalAff : balance?.totalBalance;
    final title = estimate ? l.lfnPayEstimate : l.lfnCreatorTotal;
    final hint = estimate
        ? _quoteDetails(l, state!)
        : _walletDetails(l, wallet!);
    final label = '$title: ${_amount(value, loading)}';
    final text = Text(
      label,
      key: ValueKey(estimate ? 'lfn-aff-estimate' : 'lfn-aff-balance'),
      textAlign: TextAlign.center,
      style:
          (estimate || compact
                  ? theme.textTheme.labelMedium
                  : theme.textTheme.labelLarge)
              ?.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
                color: estimate
                    ? DefaultTextStyle.of(context).style.color
                    : theme.colorScheme.primary,
              ),
    );
    final warning = quote?.insufficient == true || quote?.conditional == true;
    return Tooltip(
      key: ObjectKey(session),
      message: hint,
      child: estimate
          ? Padding(
              padding: const EdgeInsetsDirectional.only(start: 6),
              child: warning
                  ? Wrap(
                      spacing: 4,
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(
                          quote!.insufficient
                              ? Icons.warning_amber_rounded
                              : Icons.info_outline,
                          size: 16,
                        ),
                        text,
                      ],
                    )
                  : text,
            )
          : TextButton(
              onPressed: () => _showBilling(context, session),
              style: TextButton.styleFrom(
                minimumSize: const Size(44, 44),
                visualDensity: VisualDensity.standard,
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              child: text,
            ),
    );
  }
}

String _amount(double? value, bool loading) => value != null
    ? formatLfnAff(value)
    : loading
    ? '… AFF'
    : '— AFF';

String _walletDetails(AppLocalizations l, AsyncValue<LfnBilling?> state) {
  final wallet = state.asData?.value;
  return [
    '${l.lfnCreatorTotal}: ${_amount(wallet?.totalBalance, state.isLoading)}',
    '${l.lfnPayPersonal}: ${_amount(wallet?.personalBalance, state.isLoading)}',
    '${l.lfnPayPackage}: ${_amount(wallet?.packageBalance, state.isLoading)}',
    if (state.isLoading)
      l.common_loading
    else if (wallet?.totalBalance == null)
      l.lfnPayUnavailable,
  ].join('\n');
}

String _quoteDetails(AppLocalizations l, AsyncValue<LfnAffEstimate?> state) {
  if (state.isLoading) return l.common_loading;
  final quote = state.asData?.value;
  if (quote == null) {
    return switch (state.error) {
      LfnException(code: 'unsupported_parameters') => l.lfnPayUnsupported,
      LfnException(code: 'model_unavailable') => l.lfnModelsSelect,
      LfnException(code: 'focused_crop') => l.lfnPayCrop,
      LfnException(code: 'ambiguous_billing') => l.lfnPayAmbiguous,
      _ => l.lfnPayUnavailable,
    };
  }
  return [
    '${l.lfnPayEstimate}: ${formatLfnAff(quote.totalAff)}',
    l.batchSize_tooltip(quote.samples),
    '${l.lfnPayPackageDebit}: ${formatLfnAff(quote.packageAff)}',
    '${l.lfnPayPersonalDebit}: ${formatLfnAff(quote.personalAff)}',
    if (quote.insufficient) l.lfnPayInsufficient,
    if (quote.conditional) l.lfnPayEstimateOnly,
  ].join('\n');
}

/// Touch users can inspect the breakdown without long-pressing Generate. Watch
/// the live session in the route too, so a sign-out clears an already open view.
void _showBilling(BuildContext context, LfnSession session) {
  AdaptivePresenter.showForm<void>(
    context: context,
    title: 'AFF',
    headerScrollsWithContent: true,
    builder: (context, scroll) => Consumer(
      builder: (context, ref, _) {
        final l = context.l10n;
        final active =
            identical(ref.watch(lfnSessionProvider), session) &&
            session.isCurrent;
        final wallet = active ? ref.watch(lfnDisplayBillingProvider) : null;
        final estimate = active ? ref.watch(lfnAffEstimateProvider) : null;
        return ContentSizedAdaptiveForm(
          scrollController: scroll,
          content: [
            if (wallet != null && estimate != null) ...[
              Text(_walletDetails(l, wallet)),
              const SizedBox(height: 16),
              Text(_quoteDetails(l, estimate)),
              const SizedBox(height: 12),
              Text(
                l.lfnPayNotice,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              TextButton.icon(
                icon: const Icon(Icons.refresh),
                label: Text(l.common_refresh),
                onPressed:
                    wallet.isLoading ||
                        wallet.asData?.value?.isPricingPending == true
                    ? null
                    : () {
                        ref.invalidate(lfnBillingProvider);
                        ref.invalidate(lfnModelsProvider);
                      },
              ),
            ] else
              Text(l.lfnPayUnavailable),
          ],
        );
      },
    ),
  );
}
