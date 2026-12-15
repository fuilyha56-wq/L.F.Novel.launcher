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
    final value = estimate
        ? (quote == null ? _placeholder(loading) : formatLfnQuote(quote.charge))
        : _balances(balance, loading);
    final title = estimate ? l.lfnPayEstimate : l.lfnPayBalance;
    final hint = estimate
        ? _quoteDetails(l, state!)
        : _walletDetails(l, wallet!);
    final label = compact && !estimate ? value : '$title: $value';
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
    final warning = quote?.insufficient == true;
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
                        const Icon(Icons.warning_amber_rounded, size: 16),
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

String _placeholder(bool loading) => loading ? '…' : '—';

String _balances(LfnBilling? billing, bool loading) {
  final values = [
    if (billing?.totalBalance case final total?) formatLfnAff(total),
    if (billing?.newApiBalance case final usd?) 'NewAPI ${formatLfnUsd(usd)}',
  ];
  return values.isEmpty ? _placeholder(loading) : values.join(' · ');
}

String _walletDetails(AppLocalizations l, AsyncValue<LfnBilling?> state) {
  final wallet = state.asData?.value;
  if (wallet == null) {
    return state.isLoading ? l.common_loading : l.lfnPayUnavailable;
  }
  final lines = [
    if (wallet.personalBalance case final personal?)
      '${l.lfnPayPersonal}: ${formatLfnAff(personal)}',
    if (wallet.packageBalance case final pack?)
      '${l.lfnPayPackage}: ${formatLfnAff(pack)}',
    if (wallet.totalBalance != null &&
        (wallet.personalBalance == null || wallet.packageBalance == null))
      '${l.lfnCreatorTotal}: ${formatLfnAff(wallet.totalBalance!)}',
    if (wallet.newApiBalance case final usd?) 'NewAPI: ${formatLfnUsd(usd)}',
  ];
  return lines.isEmpty ? l.lfnPayUnavailable : lines.join('\n');
}

String _quoteDetails(AppLocalizations l, AsyncValue<LfnAffEstimate?> state) {
  if (state.isLoading) return l.common_loading;
  final quote = state.asData?.value;
  if (quote == null) {
    return switch (state.error) {
      LfnException(code: 'unsupported_parameters') => l.lfnPayUnsupported,
      LfnException(code: 'model_unavailable') => l.lfnModelsSelect,
      LfnException(code: 'focused_crop') => l.lfnPayCrop,
      _ => l.lfnPayUnavailable,
    };
  }
  return [
    '${l.lfnPayEstimate}: ${formatLfnQuote(quote.charge)}',
    if (quote.samples > 1) l.batchSize_tooltip(quote.samples),
    if (quote.packageAff > 0)
      '${l.lfnPayPackageDebit}: ${formatLfnAff(quote.packageAff)}',
    if (quote.personalAff > 0)
      '${l.lfnPayPersonalDebit}: ${formatLfnAff(quote.personalAff)}',
    if (quote.insufficient) l.lfnPayInsufficient,
  ].join('\n');
}

/// Touch users can inspect the breakdown without long-pressing Generate. Watch
/// the live session in the route too, so a sign-out clears an already open view.
void _showBilling(BuildContext context, LfnSession session) {
  AdaptivePresenter.showForm<void>(
    context: context,
    title: context.l10n.lfnPayBalance,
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
