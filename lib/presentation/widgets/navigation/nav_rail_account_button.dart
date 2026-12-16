import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';

import '../../../data/models/auth/saved_account.dart';
import '../../../data/services/account_manager_provider.dart';
import '../../../data/services/auth_provider.dart';
import '../../router/app_routes.dart';
import '../../themes/theme_extension.dart';
import '../auth/account_avatar.dart';
import '../common/menu_action_label.dart';
import '../settings/account_profile_sheet.dart';
import '../settings/lfn_account_entry.dart';
import 'nav_rail_expansion.dart';
import 'nav_rail_metrics.dart';

/// 账户头像按钮组件
class NavRailAccountButton extends StatefulWidget {
  final WidgetRef ref;

  const NavRailAccountButton({super.key, required this.ref});

  @override
  State<NavRailAccountButton> createState() => _NavRailAccountButtonState();
}

class _NavRailAccountButtonState extends State<NavRailAccountButton> {
  bool _isHovering = false;
  bool _isPressed = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pressDuration = boundedNavRailMotionDuration(
      context,
      theme.appTheme.fastDuration,
      minMilliseconds: 100,
      maxMilliseconds: 140,
    );
    final hoverDuration = boundedNavRailMotionDuration(
      context,
      theme.appTheme.normalDuration,
      minMilliseconds: 120,
      maxMilliseconds: 180,
    );
    final authState = widget.ref.watch(authNotifierProvider);
    final accounts = widget.ref.watch(accountManagerNotifierProvider).accounts;

    // 获取当前账户
    SavedAccount? currentAccount;
    if (authState.isAuthenticated && authState.accountId != null) {
      try {
        currentAccount = accounts.firstWhere(
          (a) => a.id == authState.accountId,
        );
      } catch (_) {
        currentAccount = null;
      }
    }
    if (currentAccount == null &&
        (authState.status == AuthStatus.loading || authState.hasError)) {
      final sortedAccounts = widget.ref
          .read(accountManagerNotifierProvider.notifier)
          .sortedAccounts;
      if (sortedAccounts.isNotEmpty) {
        currentAccount = sortedAccounts.first;
      }
    }

    final avatar = currentAccount != null
        ? AccountAvatarSmall(account: currentAccount, size: 40)
        : Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.2),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.person,
              color: theme.colorScheme.primary,
              size: 24,
            ),
          );

    return Container(
      margin: const EdgeInsets.fromLTRB(6, 0, 6, 12),
      constraints: BoxConstraints(minHeight: navRailItemMinHeight(context)),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const Key('main-nav-account-menu-button'),
          onTap: () => _showAccountMenu(context, currentAccount),
          onHover: (val) => setState(() => _isHovering = val),
          onTapDown: (_) => setState(() => _isPressed = true),
          onTapUp: (_) => setState(() => _isPressed = false),
          onTapCancel: () => setState(() => _isPressed = false),
          borderRadius: BorderRadius.circular(22),
          child: AnimatedScale(
            scale: _isPressed ? 0.97 : 1.0,
            duration: pressDuration,
            curve: theme.appTheme.standardCurve,
            child: AnimatedContainer(
              duration: hoverDuration,
              decoration: BoxDecoration(
                color: _isHovering
                    ? theme.colorScheme.surfaceContainerHighest.withValues(
                        alpha: 0.5,
                      )
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(22),
              ),
              child: Row(
                children: [
                  Tooltip(
                    message:
                        currentAccount?.displayName ?? context.l10n.auth_login,
                    child: SizedBox(
                      width: 48,
                      height: 48,
                      child: Center(child: avatar),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ExpandedRailContent(
                      child: Text(
                        currentAccount?.displayName ?? context.l10n.auth_login,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  ExpandedRailContent(
                    child: Icon(
                      Icons.expand_more,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 显示账户菜单
  Future<void> _showAccountMenu(
    BuildContext context,
    SavedAccount? currentAccount,
  ) async {
    final theme = Theme.of(context);
    final authState = widget.ref.read(authNotifierProvider);
    final accounts = authState.isAuthenticated
        ? widget.ref
              .read(accountManagerNotifierProvider)
              .accounts
              .where((account) => account.id != authState.accountId)
        : const <SavedAccount>[];
    final menuCurrentAccount = authState.isAuthenticated
        ? currentAccount
        : null;

    Widget accountAction(
      IconData icon,
      String label, {
      bool destructive = false,
    }) => MenuActionLabel(
      leading: Icon(icon),
      label: label,
      destructive: destructive,
      iconColor: theme.colorScheme.onSurface,
      iconSize: 20,
      gap: 12,
    );

    // 获取按钮的位置用于定位菜单
    final RenderBox button = context.findRenderObject() as RenderBox;
    final Offset offset = button.localToGlobal(Offset.zero);
    final screenSize = MediaQuery.of(context).size;

    // 使用 Rect 定义菜单弹出的锚点位置
    final railWidth = NavRailExpansionScope.isExpandedOf(context)
        ? navRailExpandedWidthFor(context)
        : navRailCollapsedWidth;
    final menuAnchor = Rect.fromLTWH(
      railWidth + 8,
      offset.dy,
      1,
      button.size.height,
    );

    final value = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(menuAnchor, Offset.zero & screenSize),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      items: [
        if (!authState.isAuthenticated)
          PopupMenuItem<String>(
            value: 'login',
            child: accountAction(Icons.login, context.l10n.auth_login),
          ),

        // 当前账号标题
        if (menuCurrentAccount != null)
          PopupMenuItem<String>(
            enabled: false,
            height: 40,
            child: Text(
              '${context.l10n.auth_currentAccount}: ${menuCurrentAccount.displayName}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
          ),

        // 分割线
        if (menuCurrentAccount != null && accounts.isNotEmpty)
          const PopupMenuDivider(),

        // 账号列表
        ...accounts.map(
          (account) => PopupMenuItem<String>(
            value: 'switch_${account.id}',
            child: Row(
              children: [
                AccountAvatarSmall(account: account, size: 32),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    account.displayName,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (account.isLfn) Text(context.l10n.lfnAuthLabel),
              ],
            ),
          ),
        ),

        if (authState.isAuthenticated) const PopupMenuDivider(),

        // 添加账号
        if (authState.isAuthenticated)
          PopupMenuItem<String>(
            value: 'add',
            child: accountAction(Icons.add, context.l10n.auth_addAccount),
          ),

        if (menuCurrentAccount != null)
          PopupMenuItem<String>(
            key: const Key('main-nav-manage-accounts'),
            value: 'manage',
            child: accountAction(
              Icons.manage_accounts_outlined,
              context.l10n.auth_manageAccounts,
            ),
          ),

        // 退出登录
        if (authState.isAuthenticated)
          PopupMenuItem<String>(
            value: 'logout',
            child: accountAction(
              Icons.logout,
              context.l10n.auth_logout,
              destructive: true,
            ),
          ),
      ],
    );

    if (value == null || !context.mounted) return;

    if (value == 'login') {
      context.push(AppRoutes.login);
    } else if (value == 'add') {
      await showAddLauncherAccount(
        context,
        scrollViewKey: const Key('main-nav-add-account-form'),
      );
    } else if (value == 'manage' && menuCurrentAccount != null) {
      AccountProfileBottomSheet.show(
        context: context,
        account: menuCurrentAccount,
      );
    } else if (value == 'logout') {
      // Use SchedulerBinding.endOfFrame to ensure logout happens AFTER the menu is fully disposed
      // This prevents the "ref.listen can only be used within build method" error that occurs when
      // The router auth listener can run during menu disposal. endOfFrame is more reliable
      // than addPostFrameCallback because it waits for the entire frame to complete, including all
      // post-frame callbacks and microtasks, ensuring the widget tree is stable.
      SchedulerBinding.instance.endOfFrame.then((_) {
        if (mounted) {
          widget.ref.read(authNotifierProvider.notifier).logout();
        }
      });
    } else if (value.startsWith('switch_')) {
      final accountId = value.substring(7);
      final account = widget.ref
          .read(accountManagerNotifierProvider)
          .accounts
          .where((account) => account.id == accountId)
          .firstOrNull;
      if (account != null) {
        await switchSavedLauncherAccount(context, widget.ref, account);
      }
    }
  }
}
