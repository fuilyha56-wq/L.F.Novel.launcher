import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/lfn/auth/lfn_auth_policy.dart';
import '../../themes/core/input_surface_style.dart';
import '../../themes/theme_extension.dart';
import '../common/themed_checkbox.dart';
import 'lfn_auth_controller.dart';

/// Only the active method's inputs exist in the focus and semantics trees.
class LfnAuthFields extends StatelessWidget {
  const LfnAuthFields({
    super.key,
    required this.form,
    required this.policy,
    required this.method,
    required this.onSubmit,
  });

  final LfnAuthController form;
  final LfnAuthPolicy policy;
  final LfnAuthMethod method;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (form.inChallenge) {
      return LfnAuthField(
        key: const Key('lfn_second_factor'),
        label: l10n.lfnAuthSecondFactor,
        controller: form.secondFactor,
        kind: LfnInputKind.code,
        enabled: !form.busy,
        onSubmit: onSubmit,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 12,
      children: [
        if (method == LfnAuthMethod.token) ...[
          LfnAuthField(
            key: const Key('lfn_token'),
            label: l10n.lfnAuthToken,
            controller: form.token,
            kind: LfnInputKind.token,
            enabled: !form.busy,
            onSubmit: onSubmit,
          ),
          Text(l10n.lfnAuthTokenHelp),
        ] else ...[
          LfnAuthField(
            key: const Key('lfn_username'),
            label: l10n.lfnAuthUsername,
            controller: form.username,
            kind: LfnInputKind.username,
            enabled: !form.busy,
          ),
          LfnAuthField(
            key: const Key('lfn_password'),
            label: l10n.auth_password,
            controller: form.password,
            kind: method.isRegistration
                ? LfnInputKind.newPassword
                : LfnInputKind.password,
            enabled: !form.busy,
            onSubmit: method.isRegistration ? null : onSubmit,
          ),
          if (method.isRegistration) ..._registration(context),
        ],
        _remember(context),
      ],
    );
  }

  List<Widget> _registration(BuildContext context) {
    final l10n = context.l10n;
    final hint = Theme.of(context).textTheme.bodySmall;
    return [
      Text(l10n.lfnAuthNewPassword, style: hint),
      if (policy.needsInvite(method))
        LfnAuthField(
          key: const Key('lfn_invite'),
          label: l10n.lfnAuthInvite,
          controller: form.invite,
          kind: LfnInputKind.invite,
          enabled: !form.busy,
          onChanged: (_) => form.emailCode.clear(),
          onSubmit: policy.needsEmail(method) ? null : onSubmit,
        ),
      if (policy.needsEmail(method)) ...[
        LfnAuthField(
          key: const Key('lfn_email'),
          label: l10n.auth_email,
          controller: form.email,
          kind: LfnInputKind.email,
          enabled: !form.busy,
          onChanged: form.changeEmail,
          onSubmit: policy.verificationRequired ? null : onSubmit,
        ),
        if (policy.allowedDomains case final domains?)
          Text(
            '${l10n.lfnAuthAllowedDomains} ${domains.join(', ')}',
            style: hint,
          ),
      ],
      if (policy.verificationRequired) ...[
        FilledButton.tonal(
          key: const Key('lfn_send_code'),
          onPressed: form.canSend ? form.sendEmailCode : null,
          style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
          child: form.action == LfnAuthAction.sendCode
              ? const LfnAuthProgress()
              : Text(
                  form.resendSeconds > 0
                      ? '${form.codeSent ? l10n.lfnAuthSent : l10n.lfnAuthSendCode} (${form.resendSeconds}s)'
                      : l10n.lfnAuthSendCode,
                ),
        ),
        LfnAuthField(
          key: const Key('lfn_email_code'),
          label: l10n.lfnAuthEmailCode,
          controller: form.emailCode,
          kind: LfnInputKind.code,
          enabled: !form.busy,
          onSubmit: onSubmit,
        ),
      ],
    ];
  }

  Widget _remember(BuildContext context) => MergeSemantics(
    child: InkWell(
      key: const Key('lfn_remember'),
      onTap: form.busy ? null : () => form.setRemember(!form.remember),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 48,
            child: ThemedCheckbox(
              value: form.remember,
              onChanged: form.busy ? null : (value) => form.setRemember(value!),
            ),
          ),
          Expanded(child: Text(context.l10n.lfnAuthRemember)),
        ],
      ),
    ),
  );
}

enum LfnInputKind {
  origin(TextInputType.url, AutofillHints.url),
  username(TextInputType.text, AutofillHints.username),
  email(TextInputType.emailAddress, AutofillHints.email),
  invite(TextInputType.text, null),
  code(TextInputType.text, AutofillHints.oneTimeCode),
  password(TextInputType.visiblePassword, AutofillHints.password),
  newPassword(TextInputType.visiblePassword, AutofillHints.newPassword),
  token(TextInputType.visiblePassword, null);

  const LfnInputKind(this.keyboard, this.hint);
  final TextInputType keyboard;
  final String? hint;

  bool get secret => this == password || this == newPassword || this == token;
}

/// A separate, wrapping label keeps the full site and recovery-code guidance
/// readable at large font scales. Secret fields disable IME learning even when
/// the user temporarily reveals the value.
class LfnAuthField extends StatefulWidget {
  const LfnAuthField({
    super.key,
    required this.label,
    required this.controller,
    required this.enabled,
    required this.kind,
    this.onChanged,
    this.onSubmit,
  });

  final String label;
  final TextEditingController controller;
  final bool enabled;
  final LfnInputKind kind;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onSubmit;

  @override
  State<LfnAuthField> createState() => _LfnAuthFieldState();
}

class _LfnAuthFieldState extends State<LfnAuthField> {
  bool _visible = false;

  @override
  void didUpdateWidget(LfnAuthField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled ||
        oldWidget.kind != widget.kind ||
        oldWidget.controller != widget.controller) {
      _visible = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final kind = widget.kind;
    final hint = kind.hint;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final radius = BorderRadius.circular(theme.appTheme.controlRadius);
    final border = inputSurfaceBorder(colors, radius);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        ExcludeSemantics(
          child: Text(widget.label, style: theme.textTheme.labelLarge),
        ),
        Semantics(
          label: widget.label,
          child: TextField(
            controller: widget.controller,
            enabled: widget.enabled,
            obscureText: kind.secret && !_visible,
            autocorrect: false,
            enableSuggestions: !kind.secret,
            enableIMEPersonalizedLearning:
                !kind.secret && kind != LfnInputKind.code,
            keyboardType: kind.keyboard,
            autofillHints: hint == null ? null : [hint],
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            textInputAction: widget.onSubmit == null
                ? TextInputAction.next
                : TextInputAction.done,
            onChanged: widget.onChanged,
            onSubmitted: (_) => widget.onSubmit?.call(),
            decoration: InputDecoration(
              filled: true,
              fillColor: inputSurfaceFillColor(colors),
              constraints: const BoxConstraints(minHeight: 48),
              border: border,
              enabledBorder: border,
              disabledBorder: inputSurfaceBorder(
                colors,
                radius,
                enabled: false,
              ),
              focusedBorder: inputSurfaceBorder(colors, radius, focused: true),
              suffixIcon: kind.secret ? _visibility(context) : null,
            ),
          ),
        ),
      ],
    );
  }

  Widget _visibility(BuildContext context) => IconButton(
    tooltip: _visible ? context.l10n.lfnAuthHide : context.l10n.lfnAuthShow,
    onPressed: widget.enabled
        ? () => setState(() => _visible = !_visible)
        : null,
    icon: Icon(
      _visible ? Icons.visibility_off_outlined : Icons.visibility_outlined,
      size: 20,
    ),
  );
}

class LfnAuthProgress extends StatelessWidget {
  const LfnAuthProgress({super.key});

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 16,
    child: CircularProgressIndicator(
      value: MediaQuery.disableAnimationsOf(context) ? 0.75 : null,
      strokeWidth: 2,
      semanticsLabel: context.l10n.common_loading,
    ),
  );
}
