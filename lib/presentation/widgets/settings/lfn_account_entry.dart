import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/account_manager_provider.dart';
import '../../../data/services/auth_provider.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../providers/auth_mode_provider.dart';
import '../auth/lfn_auth_form.dart';
import '../auth/login_form_container.dart';
import '../common/app_toast.dart';

/// Used by LFN-only surfaces, including guest gallery browsing. It never
/// resubmits a previous action on the newly selected account.
Future<void> showLfnAccountEntry(BuildContext context) async {
  await AdaptivePresenter.showForm<void>(
    context: context,
    title: 'LFN · ${context.l10n.auth_switchAccount}',
    dialogWidth: 500,
    headerScrollsWithContent: true,
    builder: (panel, scroll) => Consumer(
      builder: (context, ref, _) {
        final accounts = ref.watch(accountManagerNotifierProvider).accounts;
        final active = ref.watch(authNotifierProvider).accountId;
        return ContentSizedAdaptiveForm(
          scrollViewKey: const Key('lfn-account-entry'),
          scrollController: scroll,
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
          content: [
            for (final account in accounts.where((a) => a.isLfn))
              ListTile(
                title: Text(account.displayName),
                subtitle: Text(account.email),
                trailing: account.id == active
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: account.id == active
                    ? null
                    : () async {
                        final success = await ref
                            .read(authNotifierProvider.notifier)
                            .switchLfn(account);
                        if (!context.mounted || !panel.mounted) return;
                        if (success) {
                          Navigator.of(panel).pop();
                        } else {
                          AppToast.error(
                            context,
                            context.l10n.auth_loginFailed,
                          );
                        }
                      },
              ),
            LfnAuthForm(onSuccess: () => Navigator.of(panel).pop()),
          ],
        );
      },
    ),
  );
}

Future<void> showAddLauncherAccount(BuildContext context) async {
  ProviderScope.containerOf(
    context,
    listen: false,
  ).read(authModeNotifierProvider.notifier).reset();
  await AdaptivePresenter.showForm<void>(
    context: context,
    title: context.l10n.auth_addAccount,
    dialogWidth: 500,
    headerScrollsWithContent: true,
    builder: (panel, scroll) => ContentSizedAdaptiveForm(
      scrollViewKey: const Key('profile-add-account-form'),
      scrollController: scroll,
      padding: const EdgeInsets.fromLTRB(8, 16, 8, 32),
      content: [
        LoginFormContainer(
          addOnly: true,
          onLoginSuccess: () => Navigator.of(panel).pop(),
        ),
      ],
    ),
  );
}
