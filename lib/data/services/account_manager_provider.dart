import 'dart:convert';

import 'package:hive_ce/hive_ce.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../core/network/nai_api_endpoint.dart';
import '../../core/services/avatar_service.dart';
import '../../core/storage/secure_storage_service.dart';
import '../models/auth/saved_account.dart';
import 'lfn/lfn_client.dart';

part 'account_manager_provider.g.dart';

/// 账号管理状态
class AccountManagerState {
  final List<SavedAccount> accounts;
  final Map<String, NaiApiEndpointConfig> accountApiEndpoints;
  final bool isLoading;
  final String? error;

  const AccountManagerState({
    this.accounts = const [],
    this.accountApiEndpoints = const {},
    this.isLoading = false,
    this.error,
  });

  AccountManagerState copyWith({
    List<SavedAccount>? accounts,
    Map<String, NaiApiEndpointConfig>? accountApiEndpoints,
    bool? isLoading,
    String? error,
  }) {
    return AccountManagerState(
      accounts: accounts ?? this.accounts,
      accountApiEndpoints: accountApiEndpoints ?? this.accountApiEndpoints,
      isLoading: isLoading ?? this.isLoading,
      error: error,
    );
  }
}

/// 账号管理器
@Riverpod(keepAlive: true)
class AccountManagerNotifier extends _$AccountManagerNotifier {
  static const String _boxName = 'accounts';
  static const String _accountsKey = 'saved_accounts';
  static const String _accountApiEndpointsKey = 'account_api_endpoints';

  final _avatarService = AvatarService();

  Box? _box;
  Future<void> _initialLoad = Future<void>.value();

  @override
  AccountManagerState build() {
    _initialLoad = _loadAccounts();
    return const AccountManagerState(isLoading: true);
  }

  Future<void> get whenLoaded => _initialLoad;

  /// 获取 SecureStorageService
  SecureStorageService get _secureStorage =>
      ref.read(secureStorageServiceProvider);

  /// 加载账号列表
  Future<void> _loadAccounts() async {
    try {
      _box = await Hive.openBox(_boxName);
      if (!ref.mounted) return;
      final accountsJson = _box?.get(_accountsKey) as String?;

      List<SavedAccount> accounts = [];
      if (accountsJson != null) {
        final List<dynamic> decoded = jsonDecode(accountsJson);
        accounts = decoded
            .map((e) => SavedAccount.fromJson(e as Map<String, dynamic>))
            .toList();
      }

      Map<String, NaiApiEndpointConfig> accountApiEndpoints = {};
      final endpointsJson = _box?.get(_accountApiEndpointsKey) as String?;
      if (endpointsJson != null) {
        final decoded = jsonDecode(endpointsJson) as Map<String, dynamic>;
        accountApiEndpoints = decoded.map(
          (accountId, value) => MapEntry(
            accountId,
            NaiApiEndpointConfig.fromJson(value as Map<String, dynamic>),
          ),
        );
      }

      state = AccountManagerState(
        accounts: accounts,
        accountApiEndpoints: accountApiEndpoints,
        isLoading: false,
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = AccountManagerState(isLoading: false, error: e.toString());
    }
  }

  /// 保存账号列表
  Future<void> _saveAccounts(List<SavedAccount> accounts) async {
    final json = jsonEncode(accounts.map((e) => e.toJson()).toList());
    await _box?.put(_accountsKey, json);
  }

  /// 保存账号 API 端点配置
  Future<void> _saveAccountApiEndpoints(
    Map<String, NaiApiEndpointConfig> endpoints,
  ) async {
    final json = jsonEncode(
      endpoints.map((accountId, endpoint) {
        return MapEntry(accountId, endpoint.toJson());
      }),
    );
    await _box?.put(_accountApiEndpointsKey, json);
  }

  /// 获取账号 Token
  Future<String?> getAccountToken(String accountId) async {
    if (state.accounts.any((a) => a.id == accountId && a.isLfn)) return null;
    return _secureStorage.getAccountToken(accountId);
  }

  /// 保存账号 Token
  Future<void> _saveAccountToken(String accountId, String token) async {
    await _secureStorage.saveAccountToken(accountId, token);
  }

  /// 删除账号 Token
  Future<void> _deleteAccountToken(String accountId) async {
    await _secureStorage.deleteAccountToken(accountId);
  }

  /// 获取账号 API 端点配置；未配置时使用 NovelAI 官方端点。
  NaiApiEndpointConfig getAccountApiEndpoint(String accountId) {
    return state.accountApiEndpoints[accountId] ??
        NaiApiEndpointConfig.official;
  }

  /// 判断账号是否使用第三方 API 端点。
  bool hasCustomApiEndpoint(String accountId) {
    return getAccountApiEndpoint(accountId).isThirdParty;
  }

  /// 添加账号
  ///
  /// [identifier] 账号标识符（用于内部存储）
  /// [token] API Token
  /// [nickname] 昵称（必填，用于显示和生成默认头像）
  /// [setAsDefault] 是否设为默认账号
  /// [accountType] 账号类型（Token 或 Credentials）
  Future<SavedAccount> addAccount({
    required String identifier,
    required String token,
    required String nickname,
    bool setAsDefault = false,
    AccountType accountType = AccountType.token,
    NaiApiEndpointConfig apiEndpoint = NaiApiEndpointConfig.official,
  }) async {
    if (accountType == AccountType.lfn) throw ArgumentError('Use saveLfn');
    await whenLoaded;
    if (!ref.mounted || state.error != null || _box == null) {
      throw StateError('Account storage unavailable');
    }
    // Provider addresses identify an issuer, not a user. Distinct keys on
    // one relay must not replace each other or an official account.
    SavedAccount? existing;
    for (final profile in state.accounts) {
      if (profile.accountType != accountType ||
          profile.email != identifier ||
          getAccountApiEndpoint(profile.id) != apiEndpoint) {
        continue;
      }
      if (apiEndpoint.isThirdParty &&
          await getAccountToken(profile.id) != token) {
        continue;
      }
      existing = profile;
      break;
    }
    if (!ref.mounted) throw StateError('Account storage unavailable');
    if (existing != null) {
      if (!state.accounts.contains(existing)) {
        throw StateError('Account changed');
      }
      await _saveAccountToken(existing.id, token);
      if (!ref.mounted) throw StateError('Account storage unavailable');
      final existingIndex = state.accounts.indexOf(existing);
      if (existingIndex < 0 ||
          getAccountApiEndpoint(existing.id) != apiEndpoint) {
        throw StateError('Account changed during update');
      }

      final updated = existing.copyWith(
        nickname: nickname,
        accountType: accountType,
        lastUsedAt: DateTime.now(),
      );

      final newAccounts = List<SavedAccount>.from(state.accounts);
      newAccounts[existingIndex] = updated;

      if (setAsDefault) {
        // 取消其他默认
        for (int i = 0; i < newAccounts.length; i++) {
          if (i == existingIndex) {
            newAccounts[i] = newAccounts[i].copyWith(isDefault: true);
          } else {
            newAccounts[i] = newAccounts[i].copyWith(isDefault: false);
          }
        }
      }

      // Matching above includes both service URLs, so the existing binding
      // is already correct and must not change when refreshing a profile.
      await _saveAccounts(newAccounts);
      state = state.copyWith(accounts: newAccounts);
      return newAccounts[existingIndex];
    }

    // 创建新账号
    final newAccount = SavedAccount.create(
      email: identifier,
      nickname: nickname,
      isDefault: setAsDefault || state.accounts.isEmpty,
      accountType: accountType,
    );

    // 保存 Token
    await _saveAccountToken(newAccount.id, token);

    final endpoints = Map<String, NaiApiEndpointConfig>.from(
      state.accountApiEndpoints,
    );
    if (apiEndpoint.isThirdParty) {
      endpoints[newAccount.id] = apiEndpoint;
    }

    // 更新账号列表
    var newAccounts = [...state.accounts, newAccount];

    // 如果设为默认，取消其他默认
    if (setAsDefault && newAccounts.length > 1) {
      newAccounts = newAccounts.map((a) {
        if (a.id == newAccount.id) return a;
        return a.copyWith(isDefault: false);
      }).toList();
    }

    // A relay profile must never be visible without its matching endpoint,
    // even if Hive is interrupted mid-write and the app restarts.
    try {
      await _box!.putAll({
        _accountApiEndpointsKey: jsonEncode(
          endpoints.map((id, value) => MapEntry(id, value.toJson())),
        ),
        _accountsKey: jsonEncode(newAccounts.map((a) => a.toJson()).toList()),
      });
    } catch (_) {
      await _deleteAccountToken(newAccount.id);
      rethrow;
    }
    state = state.copyWith(
      accounts: newAccounts,
      accountApiEndpoints: endpoints,
    );
    return newAccount;
  }

  /// Commit only public LFN profile fields. The credential has already been
  /// written under a new revision, so a failed Hive write leaves the old login intact.
  Future<void> saveLfn(
    SavedAccount account, {
    required String? expectedRevision,
  }) async {
    if (!account.isLfn || _box == null || state.error != null) {
      throw const LfnException('accounts_unavailable');
    }
    final list = [...state.accounts];
    final index = list.indexWhere((a) => a.id == account.id);
    if (index < 0) {
      if (expectedRevision != null) throw const LfnException('session_changed');
      list.add(account);
    } else {
      if (!list[index].isLfn || list[index].lfnRevision != expectedRevision) {
        throw const LfnException('session_changed');
      }
      list[index] = account;
    }
    await _saveAccounts(list);
    if (ref.mounted) state = state.copyWith(accounts: list);
  }

  /// Undo only the exact profile written by a failed activation. Never resurrect
  /// a profile removed by the user or overwrite a newer credential revision.
  Future<void> rollbackLfn(SavedAccount written, SavedAccount? previous) async {
    if (!ref.mounted || _box == null) return;
    final list = [...state.accounts];
    final index = list.indexOf(written);
    if (index == -1 || !written.isLfn) return;
    if (previous == null) {
      list.removeAt(index);
    } else {
      list[index] = previous;
    }
    await _saveAccounts(list);
    if (ref.mounted) state = state.copyWith(accounts: list);
  }

  /// 删除账号
  Future<void> removeAccount(String accountId) async {
    final removed = state.accounts.where((a) => a.id == accountId).firstOrNull;
    if (removed?.lfnRevision case final revision?) {
      await LfnVault(_secureStorage).remove(accountId, revision);
    }
    // 先清凭据：中途失败最多留下无 token 的列表项，不会留下不可见的凭据
    await _deleteAccountToken(accountId);
    // 删除 accessKey（用于 token 刷新）
    await _secureStorage.deleteAccountAccessKey(accountId);
    final endpoints = Map<String, NaiApiEndpointConfig>.from(
      state.accountApiEndpoints,
    )..remove(accountId);

    // 更新账号列表
    final newAccounts = state.accounts.where((a) => a.id != accountId).toList();

    // 如果删除的是默认账号，设置第一个为默认
    if (newAccounts.isNotEmpty) {
      final hasDefault = newAccounts.any((a) => a.isDefault);
      if (!hasDefault) {
        newAccounts[0] = newAccounts[0].copyWith(isDefault: true);
      }
    }

    await _saveAccounts(newAccounts);
    await _saveAccountApiEndpoints(endpoints);
    state = state.copyWith(
      accounts: newAccounts,
      accountApiEndpoints: endpoints,
    );

    if (removed != null) {
      await _avatarService.removeAvatar(removed);
    }
  }

  /// 更新账号信息
  Future<void> updateAccount(SavedAccount account) async {
    final newAccounts = state.accounts.map((a) {
      if (a.id == account.id) return account;
      return a;
    }).toList();

    await _saveAccounts(newAccounts);
    state = state.copyWith(accounts: newAccounts);
  }

  /// 设置默认账号
  Future<void> setDefaultAccount(String accountId) async {
    final newAccounts = state.accounts.map((a) {
      return a.copyWith(isDefault: a.id == accountId);
    }).toList();

    await _saveAccounts(newAccounts);
    state = state.copyWith(accounts: newAccounts);
  }

  /// 更新最后使用时间
  Future<void> updateLastUsed(String accountId) async {
    final newAccounts = state.accounts.map((a) {
      if (a.id == accountId) {
        return a.copyWith(lastUsedAt: DateTime.now());
      }
      return a;
    }).toList();

    await _saveAccounts(newAccounts);
    if (ref.mounted) state = state.copyWith(accounts: newAccounts);
  }

  /// 根据邮箱查找账号
  SavedAccount? findByEmail(String email) {
    return state.accounts.where((a) => a.email == email).firstOrNull;
  }

  /// 更新账号的 Token（用于 token 刷新后更新）
  Future<void> updateAccountToken(String accountId, String newToken) async {
    // 刷新请求可能在账号移除后才返回，不能把凭据写回已移除的账号
    if (!state.accounts.any((a) => a.id == accountId && !a.isLfn)) return;
    await _saveAccountToken(accountId, newToken);
  }

  /// 按最后使用时间排序的账号列表（最近使用的在前）
  List<SavedAccount> get sortedAccounts {
    final accounts = List<SavedAccount>.from(state.accounts);
    accounts.sort((a, b) {
      // 按最后使用时间排序，最新的在前
      final aTime = a.lastUsedAt ?? a.createdAt;
      final bTime = b.lastUsedAt ?? b.createdAt;
      return bTime.compareTo(aTime);
    });
    return accounts;
  }

  /// 默认账号（最近使用的账号）
  SavedAccount? get defaultAccount {
    if (state.accounts.isEmpty) return null;

    // 按最后使用时间排序，返回最近使用的账号
    final sorted = List<SavedAccount>.from(state.accounts);
    sorted.sort((a, b) {
      final aTime = a.lastUsedAt ?? a.createdAt;
      final bTime = b.lastUsedAt ?? b.createdAt;
      return bTime.compareTo(aTime); // 降序，最新的在前
    });
    return sorted.first;
  }
}
