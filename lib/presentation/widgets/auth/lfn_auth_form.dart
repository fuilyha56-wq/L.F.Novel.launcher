import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/auth_provider.dart';
import '../../../data/services/lfn/auth/lfn_auth_policy.dart';
import '../../../data/services/lfn/auth/lfn_auth_service.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../../l10n/app_localizations.dart';
import '../../providers/auth_mode_provider.dart';
import '../common/app_toast.dart';
import 'auth_mode_switcher.dart';
import 'lfn_auth_controller.dart';
import 'lfn_auth_fields.dart';

/// Inject the factory, not a cached client: even two forms for the same server
/// must never share a candidate, a challenge, or an active account.
final lfnAuthClientFactoryProvider = Provider<LfnClient Function(String)>(
  (ref) => LfnClient.new,
);

class LfnAuthForm extends ConsumerStatefulWidget {
  const LfnAuthForm({
    super.key,
    this.addOnly = false,
    this.onSuccess,
    this.followMode = false,
  });

  final bool addOnly;
  final VoidCallback? onSuccess;
  final bool followMode;

  @override
  ConsumerState<LfnAuthForm> createState() => _LfnAuthFormState();
}

class _LfnAuthFormState extends ConsumerState<LfnAuthForm> {
  late final LfnAuthController _form;
  bool _editingOrigin = LfnClient.defaultOrigin.isEmpty;

  @override
  void initState() {
    super.initState();
    _form = LfnAuthController(
      newClient: ref.read(lfnAuthClientFactoryProvider),
      accept: (client, remember) => ref
          .read(authNotifierProvider.notifier)
          .acceptLfn(client, addOnly: widget.addOnly, remember: remember),
      onReferral: _showReferral,
    );
    if (widget.followMode) {
      ref.listenManual(authModeProvider, (previous, next) {
        if (previous == AuthMode.lfn && next != AuthMode.lfn) _form.abandon();
      });
    }
    if (_form.origin.text.isNotEmpty) unawaited(_form.loadPolicy());
  }

  @override
  void dispose() {
    _form.dispose();
    super.dispose();
  }

  void _showReferral(LfnAuthResult result) {
    if (!mounted) return;
    final l10n = context.l10n;
    final amount = result.referralReward;
    if (result.referralApplied == false) {
      AppToast.info(context, l10n.lfnAuthRewardPending);
    } else if (result.referralApplied == true || (amount ?? 0) > 0) {
      AppToast.info(
        context,
        amount == null
            ? l10n.lfnAuthReward
            : '${l10n.lfnAuthReward} $amount AFF',
      );
    }
  }

  Future<void> _submit() async {
    final success = await _form.submit();
    if (mounted && success) widget.onSuccess?.call();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _form,
    builder: (context, _) => Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: _content(context),
      ),
    ),
  );

  Widget _content(BuildContext context) {
    final l10n = context.l10n;
    final policy = _form.policy;
    final method = _form.method;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 12,
      children: [
        if (_form.action == LfnAuthAction.policy)
          const Center(child: LfnAuthProgress()),
        if (_form.registered && !_form.accepted && !_form.busy)
          Semantics(
            liveRegion: true,
            child: Text(l10n.lfnAuthCreated, key: const Key('lfn_registered')),
          ),
        if (policy != null && method != null) ...[
          if (!_form.inChallenge && policy.methods.length > 1)
            _methods(l10n, policy, method),
          LfnAuthFields(
            form: _form,
            policy: policy,
            method: method,
            onSubmit: _submit,
          ),
        ],
        if (_form.issue != null || _form.retrySeconds > 0) _feedback(context),
        if (method != null) _submitButton(l10n, method),
        if (_form.inChallenge)
          TextButton(
            key: const Key('lfn_cancel_challenge'),
            onPressed: _form.busy ? null : _form.cancelChallenge,
            style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
            child: Text(l10n.common_cancel),
          ),
        if (!_form.inChallenge) ..._siteControls(l10n),
      ],
    );
  }

  List<Widget> _siteControls(AppLocalizations l10n) {
    final loading = _form.action == LfnAuthAction.policy;
    final needsPolicy =
        _form.method == null || _form.issue == LfnAuthIssue.disabled;
    final origin = _form.origin.text;
    return [
      if (_editingOrigin)
        LfnAuthField(
          key: const Key('lfn_origin'),
          label: l10n.lfnAuthOrigin,
          controller: _form.origin,
          kind: LfnInputKind.origin,
          enabled: !_form.busy || loading,
          onChanged: _form.changeOrigin,
          onSubmit: _form.loadPolicy,
        ),
      if (!loading && needsPolicy)
        TextButton(
          key: const Key('lfn_load_policy'),
          onPressed: _form.canSubmit ? _form.loadPolicy : null,
          style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
          child: Text(
            _form.issue == null ? l10n.common_apply : l10n.common_retry,
          ),
        ),
      if (!_editingOrigin || !needsPolicy)
        TextButton.icon(
          key: const Key('lfn_edit_origin'),
          onPressed: !_form.busy || loading
              ? () => setState(() => _editingOrigin = !_editingOrigin)
              : null,
          style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
          icon: Icon(_editingOrigin ? Icons.expand_less : Icons.expand_more),
          label: Text(
            _editingOrigin
                ? l10n.common_collapse
                : origin == LfnClient.defaultOrigin
                ? l10n.lfnAuthOrigin
                : origin,
          ),
        ),
    ];
  }

  Widget _methods(
    AppLocalizations l10n,
    LfnAuthPolicy policy,
    LfnAuthMethod selected,
  ) {
    String label(LfnAuthMethod method) => switch (method) {
      LfnAuthMethod.password => l10n.lfnAuthPassword,
      LfnAuthMethod.token => l10n.lfnAuthToken,
      LfnAuthMethod.email => l10n.lfnAuthEmailRegistration,
      LfnAuthMethod.invite => l10n.lfnAuthInviteRegistration,
    };
    return AuthChoiceStrip<LfnAuthMethod>(
      value: selected,
      onChanged: _form.busy ? null : _form.select,
      choices: [
        for (final method in policy.methods)
          AuthChoice(method, 'lfn_mode_${method.name}', label(method)),
      ],
    );
  }

  Widget _submitButton(AppLocalizations l10n, LfnAuthMethod method) {
    final label = _form.inChallenge
        ? l10n.lfnAuthVerify
        : method.isRegistration
        ? l10n.lfnAuthRegister
        : widget.addOnly
        ? l10n.auth_addAccount
        : l10n.auth_loginButton;
    return FilledButton(
      key: const Key('lfn_submit'),
      onPressed: _form.canSubmit ? _submit : null,
      style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
      child: _actionLabel(
        label,
        _form.action != null && _form.action != LfnAuthAction.sendCode,
      ),
    );
  }

  Widget _actionLabel(String label, bool loading) => Stack(
    alignment: Alignment.center,
    children: [
      Opacity(opacity: loading ? 0 : 1, child: Text(label)),
      if (loading) const LfnAuthProgress(),
    ],
  );

  Widget _feedback(BuildContext context) {
    final l10n = context.l10n;
    final issue = _form.retrySeconds > 0 ? LfnAuthIssue.retry : _form.issue!;
    final text = switch (issue) {
      LfnAuthIssue.origin => l10n.lfnAuthInvalidOrigin,
      LfnAuthIssue.policy => l10n.lfnAuthPolicyError,
      LfnAuthIssue.disabled => l10n.lfnAuthDisabled,
      LfnAuthIssue.username => l10n.lfnAuthUsernameRequired,
      LfnAuthIssue.localUsername => l10n.lfnAuthLocalUsername,
      LfnAuthIssue.newApiUsername => l10n.lfnAuthNewApiUsername,
      LfnAuthIssue.password => l10n.auth_passwordRequired,
      LfnAuthIssue.newPassword => l10n.lfnAuthNewPassword,
      LfnAuthIssue.token => l10n.lfnAuthInvalidToken,
      LfnAuthIssue.email => l10n.auth_emailInvalid,
      LfnAuthIssue.alias => l10n.lfnAuthAlias,
      LfnAuthIssue.domain => l10n.lfnAuthDomain,
      LfnAuthIssue.invite => l10n.lfnAuthInvalidInvite,
      LfnAuthIssue.emailCode => l10n.lfnAuthInvalidEmailCode,
      LfnAuthIssue.secondFactor => l10n.lfnAuthInvalidSecondFactor,
      LfnAuthIssue.expired => l10n.lfnAuthExpired,
      LfnAuthIssue.rejected => l10n.lfnAuthRejected,
      LfnAuthIssue.registration => l10n.lfnAuthRegistrationError,
      LfnAuthIssue.limit => l10n.lfnAuthSessionLimit,
      LfnAuthIssue.retry => '${l10n.lfnAuthRetry} (${_form.retrySeconds}s)',
      LfnAuthIssue.unavailable => l10n.lfnAuthUnavailable,
      LfnAuthIssue.unconfirmed => l10n.lfnAuthUnconfirmed,
    };
    return Semantics(
      liveRegion: issue != LfnAuthIssue.retry,
      child: Text(
        text,
        key: const Key('lfn_auth_issue'),
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
    );
  }
}
