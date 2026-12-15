import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/utils/localization_extension.dart';
import '../../data/models/image/image_params.dart';
import '../../data/services/lfn/lfn_billing.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../adaptive/adaptive_presenter.dart';
import '../adaptive/content_sized_adaptive_form.dart';
import '../router/app_router_config.dart';
import 'generation/image_generation_coordinator.dart';
import 'lfn_models.dart';

final lfnBillingProvider = FutureProvider<LfnBilling?>((ref) async {
  final session = ref.watch(lfnSessionProvider);
  if (session == null) return null;
  return LfnBilling.load(session);
}, retry: (_, _) => null);

String formatLfnAff(num value) =>
    '${value.toStringAsFixed(4).replaceFirst(RegExp(r'\.?0+$'), '')} AFF';

final lfnPaymentApprovalProvider = Provider<LfnPaymentApproval>((ref) {
  return (session, model, params, quote) async {
    final navigator = ref
        .read(appRouterProvider)
        .routerDelegate
        .navigatorKey
        .currentState;
    final context = navigator?.overlay?.context;
    if (context == null || !context.mounted) return false;
    final l = context.l10n;
    final accepted = await AdaptivePresenter.showForm<bool>(
      context: context,
      title: l.lfnPayTitle,
      headerScrollsWithContent: true,
      builder: (panel, scroll) => ContentSizedAdaptiveForm(
        scrollController: scroll,
        content: [
          Text('${session.displayName} · ${session.origin}'),
          const SizedBox(height: 12),
          Text(
            '$model · ${params.width} × ${params.height} · ${params.effectiveSteps} ${l.lfnPaySteps} × ${quote.requests}',
          ),
          const SizedBox(height: 16),
          Text('${l.lfnPayPackage}: ${formatLfnAff(quote.packageAff)}'),
          Text('${l.lfnPayPersonal}: ${formatLfnAff(quote.personalAff)}'),
          Text(
            '${l.lfnPayEstimate}: ${formatLfnAff(quote.totalAff)}',
            style: Theme.of(panel).textTheme.titleMedium,
          ),
          const SizedBox(height: 12),
          Text(l.lfnPayNotice),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 12,
            runSpacing: 8,
            children: [
              TextButton(
                onPressed: () => Navigator.pop(panel, false),
                child: Text(l.common_cancel),
              ),
              FilledButton(
                key: const Key('lfn-payment-approve'),
                onPressed: () => Navigator.pop(panel, true),
                child: Text(l.common_confirm),
              ),
            ],
          ),
        ],
      ),
    );
    return accepted == true;
  };
});

PaidImageRequest bindLfnGeneration(Ref ref, LfnSession session) {
  bool current() =>
      ref.mounted &&
      identical(ref.read(lfnSessionProvider), session) &&
      session.isCurrent;
  return (params, cancel) async {
    if (!current()) throw const LfnException('session_changed');
    try {
      return await submitLfnGeneration(
        session: session,
        params: params,
        cancellation: cancel,
        approve: ref.read(lfnPaymentApprovalProvider),
        isCurrent: current,
      );
    } on LfnException catch (error) {
      if (current() && error.code == 'model_unavailable') {
        ref.invalidate(lfnModelsProvider);
      }
      rethrow;
    } finally {
      if (current()) ref.invalidate(lfnBillingProvider);
    }
  };
}
