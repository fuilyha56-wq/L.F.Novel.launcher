import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/auth_feature_flags.dart';
import '../../providers/auth_mode_provider.dart';
import 'auth_mode_switcher.dart';
import 'credentials_login_form.dart';
import 'lfn_auth_form.dart';
import 'third_party_api_login_card.dart';
import 'token_login_card.dart';

/// 登录表单容器 - 支持 Token、邮箱密码、第三方站点和 LFN 账号。
class LoginFormContainer extends ConsumerWidget {
  final VoidCallback? onLoginSuccess;

  /// 添加 LFN 账号时仅保存，不激活；成功回调只负责关闭弹窗。
  final bool addOnly;

  /// 指定渠道的入口直接展示对应表单，不修改其他登录窗口的选择。
  final AuthMode? preset;

  const LoginFormContainer({
    super.key,
    this.onLoginSuccess,
    this.addOnly = false,
    this.preset,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AuthMode currentMode =
        preset ?? ref.watch<AuthMode>(authModeProvider);
    final effectiveMode =
        currentMode == AuthMode.credentials &&
            !AuthFeatureFlags.credentialsLoginEnabled
        ? AuthMode.token
        : currentMode;
    const transitionDuration = Duration(milliseconds: 300);
    final form = switch (effectiveMode) {
      AuthMode.credentials => CredentialsLoginForm(
        key: const Key('credentials_form'),
        onLoginSuccess: onLoginSuccess,
      ),
      AuthMode.token => TokenLoginCard(
        key: const Key('token_form'),
        onLoginSuccess: onLoginSuccess,
      ),
      AuthMode.thirdParty => ThirdPartyApiLoginCard(
        key: const Key('third_party_form'),
        onLoginSuccess: onLoginSuccess,
      ),
      AuthMode.lfn => LfnAuthForm(
        key: const Key('lfn_form'),
        addOnly: addOnly,
        onSuccess: onLoginSuccess,
        followMode: preset == null,
      ),
    };
    if (preset != null) return form;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 登录模式切换器
          const AuthModeSwitcher(),
          const SizedBox(height: 24),

          // A zero-duration AnimatedSize can mark itself dirty during layout
          // when the challenge replaces the password form. Skip it entirely.
          if (MediaQuery.disableAnimationsOf(context))
            form
          else
            AnimatedSize(
              duration: transitionDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: transitionDuration,
                // 使用更自然的曲线
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                // 自定义过渡动画：淡入淡出 + 轻微垂直位移
                transitionBuilder: (Widget child, Animation<double> animation) {
                  return FadeTransition(
                    opacity: animation,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0.0, 0.05), // 从下方 5% 处滑入
                        end: Offset.zero,
                      ).animate(animation),
                      child: child,
                    ),
                  );
                },
                // 布局构建器，确保动画期间顶部对齐
                layoutBuilder:
                    (Widget? currentChild, List<Widget> previousChildren) {
                      return Stack(
                        alignment: Alignment.topCenter,
                        children: <Widget>[
                          ...previousChildren,
                          if (currentChild != null) currentChild,
                        ],
                      );
                    },
                child: form,
              ),
            ),
        ],
      ),
    );
  }
}
