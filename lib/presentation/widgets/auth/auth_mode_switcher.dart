import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/config/auth_feature_flags.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';

import '../../providers/auth_mode_provider.dart';
import '../../themes/theme_extension.dart';
import '../common/horizontal_segmented_control.dart';
import '../common/lfn_mark.dart';
import '../common/surface_ink_well.dart';

/// 登录模式切换组件
class AuthModeSwitcher extends ConsumerWidget {
  const AuthModeSwitcher({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currentMode = ref.watch(authModeProvider);
    const credentialsEnabled = AuthFeatureFlags.credentialsLoginEnabled;
    final effectiveMode =
        !credentialsEnabled && currentMode == AuthMode.credentials
        ? AuthMode.token
        : currentMode;
    final l10n = context.l10n;
    return LayoutBuilder(
      builder: (context, constraints) => AuthChoiceStrip<AuthMode>(
        key: const Key('auth_mode_switcher'),
        value: effectiveMode,
        onChanged: ref.read(authModeNotifierProvider.notifier).switchMode,
        choices: [
          AuthChoice(
            AuthMode.token,
            'auth_mode_token',
            constraints.maxWidth < 480
                ? l10n.auth_tokenLoginCompact
                : l10n.auth_tokenLoginRecommended,
            icon: Icons.key_outlined,
          ),
          AuthChoice(
            AuthMode.credentials,
            'auth_mode_credentials',
            l10n.auth_credentialsLogin,
            icon: Icons.email_outlined,
            disabledReason: credentialsEnabled
                ? null
                : l10n.auth_credentialsLoginUnavailable,
          ),
          AuthChoice(
            AuthMode.lfn,
            'auth_mode_lfn',
            l10n.lfnAuthLabel,
            leading: const LfnMark(size: 20),
          ),
          AuthChoice(
            AuthMode.thirdParty,
            'auth_mode_third_party',
            l10n.auth_thirdPartyLogin,
            icon: Icons.public_outlined,
          ),
        ],
      ),
    );
  }
}

class AuthChoice<T> {
  const AuthChoice(
    this.value,
    this.id,
    this.label, {
    this.icon,
    this.leading,
    this.disabledReason,
  });

  final T value;
  final String id;
  final String label;
  final IconData? icon;
  final Widget? leading;
  final String? disabledReason;
}

/// Shared by the backend selector and site-specific authentication methods.
/// Preserve the equal-width, single-row layout without truncating translations.
class AuthChoiceStrip<T> extends StatelessWidget {
  const AuthChoiceStrip({
    super.key,
    required this.value,
    required this.choices,
    required this.onChanged,
  });

  final T value;
  final List<AuthChoice<T>> choices;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth - (choices.length - 1) * 8;
        final width = math.max(84 * scale, available / choices.length);
        return HorizontalSegmentedControl(
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final choice in choices) ...[
                  if (choice != choices.first) const SizedBox(width: 8),
                  SizedBox(width: width, child: _button(context, choice)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _button(BuildContext context, AuthChoice<T> choice) {
    final theme = Theme.of(context);
    final selected = value == choice.value;
    final enabled = choice.disabledReason == null && onChanged != null;
    final foreground = !enabled
        ? theme.disabledColor
        : selected
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurfaceVariant;
    final leading =
        choice.leading ??
        (choice.icon == null
            ? null
            : Icon(choice.icon, size: 20, color: foreground));
    final button = Semantics(
      selected: selected,
      enabled: enabled,
      button: true,
      child: SurfaceInkWell(
        key: Key(choice.id),
        borderRadius: BorderRadius.circular(theme.appTheme.controlRadius),
        color: selected
            ? theme.colorScheme.primaryContainer
            : Colors.transparent,
        duration: theme.appTheme.normalDuration,
        curve: theme.appTheme.standardCurve,
        onTap: enabled ? () => onChanged!(choice.value) : null,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: leading == null ? 48 : 76),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (leading != null) ...[leading, const SizedBox(height: 6)],
                Text(
                  choice.label,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: foreground,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final tooltip = choice.disabledReason;
    return tooltip == null ? button : Tooltip(message: tooltip, child: button);
  }
}
