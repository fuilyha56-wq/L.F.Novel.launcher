import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/auth_error_service.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/models/auth/saved_account.dart';
import '../../../data/services/account_manager_provider.dart';
import '../../../data/services/auth_provider.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../providers/auth_mode_provider.dart';
import '../auth/account_avatar.dart';
import '../auth/login_form_container.dart';
import '../auth/saved_account_token_reader.dart';
import '../common/app_toast.dart';

/// 登录页自行监听鉴权结果；其他入口在此反馈失败，避免重复提示。
Future<bool> switchSavedLauncherAccount(
  BuildContext context,
  WidgetRef ref,
  SavedAccount account, {
  bool quickLogin = false,
}) async {
  final before = ref.read(authNotifierProvider);
  if (before.isLoading ||
      (before.isAuthenticated &&
          (quickLogin || before.accountId == account.id))) {
    return false;
  }
  final auth = ref.read(authNotifierProvider.notifier);
  final bool success;
  if (account.isLfn) {
    success = await auth.switchLfn(account);
  } else {
    final token = await readSavedAccountTokenForSwitch(
      context: context,
      ref: ref,
      account: account,
    );
    if (token == null || !context.mounted) return false;
    if (quickLogin && ref.read(authNotifierProvider).isAuthenticated) {
      return false;
    }
    success = await auth.switchAccount(
      account.id,
      token,
      displayName: account.displayName,
      accountType: account.accountType,
    );
  }
  if (!success && !quickLogin && context.mounted) {
    final state = ref.read(authNotifierProvider);
    final error = state.errorCode;
    AppToast.error(
      context,
      error == null
          ? context.l10n.auth_loginFailed
          : ref
                .read(authErrorServiceProvider)
                .getErrorText(context.l10n, error, state.httpStatusCode),
    );
  }
  return success;
}

/// 指定站点的操作只选择该渠道的账号，不自动重放上一次业务操作。
Future<void> showLfnAccountEntry(BuildContext context) async {
  await AdaptivePresenter.showForm<void>(
    context: context,
    title: '${context.l10n.lfnAuthLabel} · ${context.l10n.auth_login}',
    dialogWidth: 500,
    headerScrollsWithContent: true,
    builder: (panel, scroll) => ContentSizedAdaptiveForm(
      scrollViewKey: const Key('lfn-account-entry'),
      scrollController: scroll,
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
      content: const [_LfnAccountPicker()],
    ),
  );
}

class _LfnAccountPicker extends ConsumerStatefulWidget {
  const _LfnAccountPicker();

  @override
  ConsumerState<_LfnAccountPicker> createState() => _LfnAccountPickerState();
}

class _LfnAccountPickerState extends ConsumerState<_LfnAccountPicker> {
  bool? _adding;

  void _close() {
    if (mounted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final saved = ref.watch(accountManagerNotifierProvider);
    final auth = ref.watch(authNotifierProvider);
    final accounts = saved.accounts.where((account) => account.isLfn);
    if (saved.isLoading && _adding == null) {
      return const Center(child: CircularProgressIndicator());
    }
    // 保存新账号会先刷新列表，再提交会话。保留表单直到成功回调。
    _adding ??= accounts.isEmpty;
    if (_adding! || accounts.isEmpty) {
      return LoginFormContainer(
        key: const Key('lfn-entry-login'),
        preset: AuthMode.lfn,
        onLoginSuccess: _close,
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final account in accounts)
          ListTile(
            key: ValueKey('lfn-switch-${account.id}'),
            leading: AccountAvatarSmall(account: account),
            title: Text(account.displayName),
            subtitle: Text(account.email),
            trailing: account.id == auth.accountId
                ? const Icon(Icons.check_rounded)
                : null,
            onTap: auth.isLoading || account.id == auth.accountId
                ? null
                : () async {
                    final success = await switchSavedLauncherAccount(
                      context,
                      ref,
                      account,
                    );
                    if (success) _close();
                  },
          ),
        TextButton.icon(
          key: const Key('lfn-entry-add'),
          icon: const Icon(Icons.add),
          label: Text(context.l10n.auth_addAccount),
          onPressed: auth.isLoading
              ? null
              : () => setState(() => _adding = true),
        ),
      ],
    );
  }
}

Future<void> showAddLauncherAccount(
  BuildContext context, {
  bool addOnly = true,
  Key scrollViewKey = const Key('profile-add-account-form'),
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  container.read(authModeNotifierProvider.notifier).reset();
  container.read(authNotifierProvider.notifier).clearError(delayMs: 0);
  await AdaptivePresenter.showForm<void>(
    context: context,
    title: context.l10n.auth_addAccount,
    dialogWidth: 450,
    headerScrollsWithContent: true,
    builder: (panel, scroll) => ContentSizedAdaptiveForm(
      scrollViewKey: scrollViewKey,
      scrollController: scroll,
      padding: const EdgeInsets.fromLTRB(8, 16, 8, 32),
      content: [
        LoginFormContainer(
          addOnly: addOnly,
          onLoginSuccess: () {
            if (ModalRoute.of(panel)?.isCurrent == true) {
              Navigator.of(panel).pop();
            }
          },
        ),
      ],
    ),
  );
}
