import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/crypto/nai_crypto_service.dart';
import '../../core/network/nai_api_endpoint.dart';
import '../../core/network/nai_api_endpoint_service.dart';
import '../../core/services/auth_error_service.dart';
import '../../core/storage/secure_storage_service.dart';
import '../../core/storage/secure_storage_unavailable_exception.dart';
import '../../core/utils/app_logger.dart';
import '../datasources/remote/nai_auth_api_service.dart';
import '../models/auth/saved_account.dart';
import 'account_manager_provider.dart';
import 'legacy_auth_snapshot.dart';
import 'lfn/lfn_client.dart';
import 'lfn/lfn_account_coordinator.dart';

part 'auth_provider.g.dart';

/// 认证状态
enum AuthStatus { initial, loading, authenticated, unauthenticated, error }

/// 需要认证后才能继续的在线操作。
enum AuthPromptReason {
  imageGeneration,
  queueExecution,
  directorTools,
  novelAiUpscale,
  kritaBridge,
  vibeEncoding,
  sessionExpired,
}

/// 发给主界面的登录提示请求。
///
/// [id] 单调递增，确保连续点击在线操作时 Riverpod 仍会发出新事件。
class AuthPromptRequest {
  const AuthPromptRequest({required this.id, required this.reason});

  final int id;
  final AuthPromptReason reason;
}

class AuthPromptRequestNotifier extends Notifier<AuthPromptRequest?> {
  int _nextId = 0;

  @override
  AuthPromptRequest? build() => null;

  void publish(AuthPromptReason reason) {
    state = AuthPromptRequest(id: ++_nextId, reason: reason);
  }

  void consume(int id) {
    if (state?.id == id) {
      state = null;
    }
  }
}

final authPromptRequestProvider =
    NotifierProvider<AuthPromptRequestNotifier, AuthPromptRequest?>(
      AuthPromptRequestNotifier.new,
    );

void publishAuthPrompt(Ref ref, AuthPromptReason reason) {
  ref.read(authPromptRequestProvider.notifier).publish(reason);
}

bool _requireAuthenticatedAction({
  required AuthState authState,
  required AuthPromptReason reason,
  required void Function(AuthPromptReason reason) publish,
}) {
  if (authState.isAuthenticated) return true;
  publish(reason);
  return false;
}

/// 在线操作的统一认证门禁。
///
/// 返回 false 时只发布登录提示，不修改用户正在编辑的业务状态。
bool requireAuthenticatedAction(Ref ref, AuthPromptReason reason) {
  return _requireAuthenticatedAction(
    authState: ref.read(authNotifierProvider),
    reason: reason,
    publish: (reason) => publishAuthPrompt(ref, reason),
  );
}

bool requireAuthenticatedWidgetAction(WidgetRef ref, AuthPromptReason reason) {
  return _requireAuthenticatedAction(
    authState: ref.read(authNotifierProvider),
    reason: reason,
    publish: ref.read(authPromptRequestProvider.notifier).publish,
  );
}

/// 认证状态模型
class AuthState {
  final AuthStatus status;
  final String? accountId;
  final LfnSession? lfnSession;
  final String? displayName;
  final AuthErrorCode? errorCode;
  final int? httpStatusCode;
  final Map<String, dynamic>? subscriptionInfo;

  /// 当前会话端点不提供 `/user/subscription`（部分第三方站点）。
  ///
  /// 运行时态：每次登录/自动登录由 Token 验证结果重新推导，不落盘。
  final bool subscriptionUnsupported;

  const AuthState({
    this.status = AuthStatus.initial,
    this.lfnSession,
    this.accountId,
    this.displayName,
    this.errorCode,
    this.httpStatusCode,
    this.subscriptionInfo,
    this.subscriptionUnsupported = false,
  });

  AuthState copyWith({
    AuthStatus? status,
    String? accountId,
    String? displayName,
    AuthErrorCode? errorCode,
    int? httpStatusCode,
    Map<String, dynamic>? subscriptionInfo,
    bool? subscriptionUnsupported,
    bool clearError = false,
  }) {
    return AuthState(
      status: status ?? this.status,
      lfnSession: lfnSession,
      accountId: accountId ?? this.accountId,
      displayName: displayName ?? this.displayName,
      errorCode: clearError ? null : (errorCode ?? this.errorCode),
      httpStatusCode: clearError
          ? null
          : (httpStatusCode ?? this.httpStatusCode),
      subscriptionInfo: subscriptionInfo ?? this.subscriptionInfo,
      subscriptionUnsupported:
          subscriptionUnsupported ?? this.subscriptionUnsupported,
    );
  }

  bool get isAuthenticated => status == AuthStatus.authenticated;
  bool get isLoading => status == AuthStatus.loading;

  /// 已登录会话在切换账号或重新登录校验期间的过渡态，校验失败会恢复原会话。
  ///
  /// 只有从已登录状态 copyWith 出的 loading 会带着 accountId；启动与自动重登
  /// 的 loading 从空状态构造，不带账号。
  bool get isRevalidatingSession => isLoading && accountId != null;
  bool get hasError => errorCode != null;

  /// 从异常解析错误码
  static (AuthErrorCode, int?) parseError(Object e) {
    if (e is LfnException) {
      final code = switch (e.code) {
        'network' => AuthErrorCode.networkError,
        'timeout' => AuthErrorCode.networkTimeout,
        _ when e.status == 401 => AuthErrorCode.authFailed,
        _ when (e.status ?? 0) >= 500 => AuthErrorCode.serverError,
        _ => AuthErrorCode.unknown,
      };
      return (code, e.status);
    }
    if (e is SecureStorageUnavailableException) {
      return (AuthErrorCode.secureStorageUnavailable, null);
    }

    if (e is NaiEndpointIncompatibleException) {
      return (AuthErrorCode.endpointIncompatible, e.statusCode);
    }

    if (e is DioException) {
      final statusCode = e.response?.statusCode;

      // 超时错误
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        return (AuthErrorCode.networkTimeout, statusCode);
      }

      // 网络连接错误
      if (e.type == DioExceptionType.connectionError ||
          e.error is SocketException ||
          e.error is HandshakeException) {
        return (AuthErrorCode.networkError, statusCode);
      }

      // HTTP 状态码错误
      if (statusCode != null) {
        if (statusCode == 401) {
          return (AuthErrorCode.authFailed, statusCode);
        }
        if (statusCode == 400) {
          // 检查是否是 Authorization header 相关的错误
          final responseData = e.response?.data;
          final message = switch (responseData) {
            final Map data => data['message']?.toString(),
            final String text => text,
            _ => null,
          };
          if (message?.contains('Please refresh NovelAI.net') ?? false) {
            return (AuthErrorCode.credentialsLoginUnavailable, statusCode);
          }
          if (message?.contains('Authorization') ?? false) {
            return (AuthErrorCode.tokenInvalid, statusCode);
          }
        }
        if (statusCode >= 500) {
          return (AuthErrorCode.serverError, statusCode);
        }
      }

      return (AuthErrorCode.unknown, statusCode);
    }

    // Token 格式无效
    if (e.toString().contains('pst-')) {
      return (AuthErrorCode.tokenInvalid, null);
    }

    return (AuthErrorCode.unknown, null);
  }

  /// 获取 Anlas 余额
  int get anlasBalance {
    if (subscriptionInfo == null) return 0;
    final trainingStepsLeft = subscriptionInfo!['trainingStepsLeft'];
    if (trainingStepsLeft is Map) {
      return (trainingStepsLeft['fixedTrainingStepsLeft'] ?? 0) +
          (trainingStepsLeft['purchasedTrainingSteps'] ?? 0);
    }
    return 0;
  }
}

/// 把自动登录失败保留成可恢复状态，供主界面显示原因和重试入口。
AuthState autoLoginFailureState(Object error) {
  final (errorCode, httpStatusCode) = AuthState.parseError(error);
  return AuthState(
    status: AuthStatus.error,
    errorCode: errorCode,
    httpStatusCode: httpStatusCode,
  );
}

/// 添加账号结果
class AddAccountResult {
  final bool success;
  final AuthErrorCode? errorCode;
  final int? httpStatusCode;

  const AddAccountResult({
    required this.success,
    this.errorCode,
    this.httpStatusCode,
  });

  factory AddAccountResult.ok() => const AddAccountResult(success: true);

  factory AddAccountResult.failed(
    AuthErrorCode errorCode,
    int? httpStatusCode,
  ) {
    return AddAccountResult(
      success: false,
      errorCode: errorCode,
      httpStatusCode: httpStatusCode,
    );
  }
}

/// 认证状态 Notifier
@Riverpod(keepAlive: true)
class AuthNotifier extends _$AuthNotifier {
  static const String _autoLoginKey = 'auto_login';
  late Future<void> _initialization;
  late final _lfn = LfnAccountCoordinator(ref);
  bool _addingLegacy = false;
  int _attempt = 0;
  Future<void>? _pendingWrite;
  Future<void>? _signingOut;

  bool _active(int attempt) => ref.mounted && _attempt == attempt;
  bool get _busy => _lfn.busy || _addingLegacy || _signingOut != null;

  // Invalidate network/crypto callbacks immediately on sign-out. Only writes
  // already in flight need to settle before credentials can be cleared.
  Future<void> _write(Future<void> operation) async {
    _pendingWrite = operation;
    try {
      await operation;
    } finally {
      if (identical(_pendingWrite, operation)) _pendingWrite = null;
    }
  }

  @override
  AuthState build() {
    final coordinator = _lfn;
    ref.onDispose(coordinator.invalidate);
    listenSelf((previous, next) {
      if (previous?.lfnSession != null && next.lfnSession == null) {
        coordinator.invalidate();
      }
    });
    _initialization = _checkExistingAuth();
    return const AuthState(status: AuthStatus.loading);
  }

  Future<void> get whenInitialized => _initialization;

  void _commitLfn(LfnSession session) {
    state = AuthState(
      status: AuthStatus.authenticated,
      accountId: session.accountId,
      displayName: session.displayName,
      subscriptionUnsupported: true,
      lfnSession: session,
    );
  }

  void _expireLfn(LfnSession session) {
    if (ref.mounted && identical(state.lfnSession, session)) {
      unawaited(
        logout(errorCode: AuthErrorCode.authFailed, httpStatusCode: 401),
      );
    }
  }

  /// The backend sets the lifetime in Set-Cookie according to `remember`.
  /// The local auto-login preference is independent and is left untouched.
  Future<void> acceptLfn(
    LfnClient client, {
    required bool addOnly,
    required bool remember,
  }) async {
    if (state.isLoading || _busy) {
      client.close();
      throw const LfnException('busy');
    }
    _attempt++;
    await _lfn.activate(
      exchanged: client,
      addOnly: addOnly,
      commit: _commitLfn,
      expire: _expireLfn,
    );
  }

  Future<bool> switchLfn(SavedAccount account, {bool startup = false}) async {
    if (_busy || !account.isLfn || (state.isLoading && !startup)) return false;
    final attempt = ++_attempt;
    final before = state;
    state = state.copyWith(status: AuthStatus.loading, clearError: true);
    try {
      await _lfn.activate(
        stored: account,
        identityTimeout: startup ? const Duration(seconds: 5) : null,
        addOnly: false,
        commit: _commitLfn,
        expire: _expireLfn,
      );
      return true;
    } catch (error) {
      if (_active(attempt) && state.isLoading) {
        final failure = autoLoginFailureState(error);
        state = before.isAuthenticated
            ? before.copyWith(
                errorCode: failure.errorCode,
                httpStatusCode: failure.httpStatusCode,
              )
            : failure;
      }
      return false;
    }
  }

  /// 检查已存储的认证状态
  Future<void> _checkExistingAuth() async {
    final attempt = ++_attempt;
    try {
      await _restoreStoredSession(attempt);
    } catch (error) {
      if (!_active(attempt)) return;
      // 凭据读不到不等于已登出，保留为可重试的失败状态，避免清掉仍然有效的会话
      AppLogger.w('Auto-login paused: ${error.runtimeType}', 'Auth');
      state = autoLoginFailureState(error);
    }
  }

  Future<void> _restoreStoredSession(int attempt) async {
    // 0. 检查自动登录设置（默认启用，确保重启后自动恢复登录）
    final prefs = await SharedPreferences.getInstance();
    if (!_active(attempt)) return;
    final autoLogin = prefs.getBool(_autoLoginKey) ?? true;

    if (!autoLogin) {
      AppLogger.i(
        'Auto-login disabled by preference, showing login page',
        'Auth',
      );
      ref.read(naiApiEndpointServiceProvider).resetToOfficial();
      state = const AuthState(status: AuthStatus.unauthenticated);
      return;
    }

    final storage = ref.read(secureStorageServiceProvider);
    final endpointService = ref.read(naiApiEndpointServiceProvider);

    // Await the actual Hive load. A slow or failed read must not be mistaken
    // for an empty account list and trigger deletion of the current login.
    final accountManagerNotifier = ref.read(
      accountManagerNotifierProvider.notifier,
    );
    await accountManagerNotifier.whenLoaded.timeout(const Duration(seconds: 5));
    if (!_active(attempt)) return;
    final accountManagerState = ref.read(accountManagerNotifierProvider);
    if (accountManagerState.isLoading || accountManagerState.error != null) {
      throw StateError('Account storage unavailable');
    }

    final selected = prefs.getString(LfnAccountCoordinator.activeKey);
    if (selected != null && !selected.startsWith(_legacyPrefix)) {
      // Both signed-out tombstones and missing profiles prevent fallback.
      final account = accountManagerState.accounts
          .where((a) => a.id == selected && a.isLfn)
          .firstOrNull;
      if (account == null) {
        state = const AuthState(status: AuthStatus.unauthenticated);
      } else {
        await switchLfn(account, startup: true);
      }
      return;
    }

    final current = await storage.getAccessToken();
    if (!_active(attempt)) return;
    final accounts = accountManagerNotifier.sortedAccounts.where(
      (a) => !a.isLfn,
    );
    SavedAccount? profile;
    if (selected != null) {
      final id = selected.substring(_legacyPrefix.length);
      profile = accounts.where((a) => a.id == id).firstOrNull;
    } else if (current != null && current.isNotEmpty) {
      // Older installs had no UUID. A token alone is ambiguous when two
      // issuers accepted the same value. Never guess which site to contact.
      for (final candidate in accounts) {
        final stored = await accountManagerNotifier.getAccountToken(
          candidate.id,
        );
        if (!_active(attempt)) return;
        if (stored != current) continue;
        if (profile != null) {
          state = const AuthState(status: AuthStatus.unauthenticated);
          return;
        }
        profile = candidate;
      }
    } else {
      profile = accounts.firstOrNull;
    }
    if (profile == null) {
      state = const AuthState(status: AuthStatus.unauthenticated);
      return;
    }
    final account = profile;
    final token = await accountManagerNotifier.getAccountToken(account.id);
    if (!_active(attempt)) return;
    if (token == null ||
        token.isEmpty ||
        (current != null && current.isNotEmpty && current != token)) {
      state = const AuthState(status: AuthStatus.unauthenticated);
      return;
    }
    final endpoint = accountManagerNotifier.getAccountApiEndpoint(account.id);
    bool stillSelected() =>
        ref.read(accountManagerNotifierProvider).accounts.contains(account) &&
        accountManagerNotifier.getAccountApiEndpoint(account.id) == endpoint;
    if (!stillSelected()) throw StateError('Account changed during startup');
    if (account.accountType == AccountType.token &&
        endpoint.isOfficial &&
        !NAIAuthApiService.isValidTokenFormat(token)) {
      throw const FormatException('Expected pst- token');
    }
    final validation = await ref
        .read(naiAuthApiServiceProvider)
        .validateToken(
          token,
          endpoint: endpoint,
          allowAnyTokenFormat: endpoint.isThirdParty,
        )
        .timeout(
          const Duration(seconds: 5),
          onTimeout: () => throw DioException(
            type: DioExceptionType.connectionTimeout,
            requestOptions: RequestOptions(path: '/user/subscription'),
          ),
        );
    if (!_active(attempt)) return;
    if (!stillSelected()) throw StateError('Account changed during validation');
    if (current != token) {
      await _write(
        storage.saveAuth(
          accessToken: token,
          expiry: DateTime.now().add(
            Duration(
              days: account.accountType == AccountType.credentials
                  ? 30
                  : 365 * 10,
            ),
          ),
          email: account.displayName,
        ),
      );
      if (!_active(attempt)) return;
    }
    if (selected == null) {
      await _write(_selectLegacy(prefs, account.id));
      if (!_active(attempt)) return;
    }
    if (!stillSelected()) throw StateError('Account changed during activation');
    endpointService.setCurrent(endpoint);
    state = AuthState(
      status: AuthStatus.authenticated,
      accountId: account.id,
      displayName: account.displayName,
      subscriptionInfo: validation.subscriptionInfo,
      subscriptionUnsupported: validation.subscriptionUnsupported,
    );
    unawaited(_recordLastUsed(accountManagerNotifier, account.id));
  }

  Future<void> _recordLastUsed(
    AccountManagerNotifier accounts,
    String id,
  ) async {
    try {
      await accounts.updateLastUsed(id);
    } catch (error) {
      // Recency is cosmetic. The selected UUID has already been committed.
      AppLogger.w(
        'Failed to update account recency: ${error.runtimeType}',
        'Auth',
      );
    }
  }

  /// 重新尝试自动登录
  /// 在网络恢复后由外部调用
  Future<void> retryAutoLogin() async {
    // 未认证或上次自动登录失败时均可重试。
    if (state.status == AuthStatus.unauthenticated ||
        state.status == AuthStatus.error) {
      final attempt = _attempt;
      AppLogger.auth('Retrying auto-login...');

      // 短暂延迟，确保之前的请求已经超时完成
      // 避免重复请求问题
      await Future.delayed(const Duration(milliseconds: 500));

      // 再次检查状态，可能延迟期间状态已改变
      if (!_active(attempt) || _busy) return;
      if (state.status != AuthStatus.unauthenticated &&
          state.status != AuthStatus.error) {
        AppLogger.auth('Auth status changed during delay, skipping retry');
        return;
      }

      state = const AuthState(status: AuthStatus.loading);
      await _checkExistingAuth();
    }
  }

  /// Login forms ask to save a new account after a single successful check.
  /// Existing-account switches reuse their UUID and never recreate a profile.
  Future<bool> loginWithToken(
    String token, {
    String? accountId,
    String? displayName,
    bool saveAccount = false,
  }) => _loginToken(
    token,
    accountId: accountId,
    displayName: displayName,
    saveAccount: saveAccount,
    endpoint: NaiApiEndpointConfig.official,
  );

  Future<bool> loginWithThirdPartyToken(
    String token, {
    required NaiApiEndpointConfig apiEndpoint,
    String? accountId,
    String? displayName,
    bool saveAccount = false,
  }) => _loginToken(
    token.trim(),
    accountId: accountId,
    displayName: displayName,
    saveAccount: saveAccount,
    endpoint: apiEndpoint,
  );

  Future<bool> _loginToken(
    String token, {
    required NaiApiEndpointConfig endpoint,
    String? accountId,
    String? displayName,
    bool saveAccount = false,
    bool credentials = false,
  }) async {
    if (_busy || state.isLoading) return false;
    final attempt = ++_attempt;
    final before = state;
    state = before.copyWith(status: AuthStatus.loading, clearError: true);
    try {
      if (endpoint.isOfficial &&
          !credentials &&
          !NAIAuthApiService.isValidTokenFormat(token)) {
        throw const FormatException('Expected pst- token');
      }
      if (token.isEmpty) throw const FormatException('Empty token');
      final validation = await ref
          .read(naiAuthApiServiceProvider)
          .validateToken(
            token,
            endpoint: endpoint,
            allowAnyTokenFormat: endpoint.isThirdParty,
          );
      if (!_active(attempt)) return false;
      if (saveAccount) {
        final account = await ref
            .read(accountManagerNotifierProvider.notifier)
            .addAccount(
              identifier: endpoint.isThirdParty
                  ? endpoint.mainBaseUrl
                  : 'token_${DateTime.now().microsecondsSinceEpoch}',
              nickname: displayName ?? '',
              token: token,
              apiEndpoint: endpoint,
              setAsDefault: true,
            );
        if (!_active(attempt)) return false;
        accountId = account.id;
        displayName = account.displayName;
      }
      return await _activateLegacy(
        attempt,
        token: token,
        validation: validation,
        endpoint: endpoint,
        accountId: accountId,
        displayName: displayName,
        email:
            displayName ??
            (endpoint.isThirdParty ? endpoint.mainBaseUrl : 'Token User'),
        credentials: credentials,
      );
    } catch (error) {
      if (_active(attempt)) _loginFailed(before, error);
      return false;
    }
  }

  void _loginFailed(AuthState before, Object error) {
    final failure = autoLoginFailureState(error);
    state = before.isAuthenticated
        ? before.copyWith(
            errorCode: failure.errorCode,
            httpStatusCode: failure.httpStatusCode,
          )
        : failure;
  }

  Future<bool> _activateLegacy(
    int attempt, {
    required String token,
    required TokenValidationResult validation,
    required NaiApiEndpointConfig endpoint,
    required String? accountId,
    required String? displayName,
    required String email,
    required bool credentials,
  }) async {
    if (!_active(attempt)) return false;
    final endpoints = ref.read(naiApiEndpointServiceProvider);
    final previous = endpoints.current;
    final storage = ref.read(secureStorageServiceProvider);
    final prior = await LegacyAuthSnapshot.capture(storage);
    if (!_active(attempt)) return false;
    final prefs = await SharedPreferences.getInstance();
    if (!_active(attempt)) return false;
    final marker = prefs.getString(LfnAccountCoordinator.activeKey);
    endpoints.setCurrent(endpoint);
    try {
      await _write(
        storage.saveAuth(
          accessToken: token,
          expiry: DateTime.now().add(
            Duration(days: credentials ? 30 : 365 * 10),
          ),
          email: email,
        ),
      );
      if (!_active(attempt)) return false;
      await _write(_selectLegacy(prefs, accountId));
      if (!_active(attempt)) return false;
      state = AuthState(
        status: AuthStatus.authenticated,
        accountId: accountId,
        displayName: displayName,
        subscriptionInfo: validation.subscriptionInfo,
        subscriptionUnsupported: validation.subscriptionUnsupported,
      );
      return true;
    } catch (_) {
      if (_active(attempt)) {
        endpoints.setCurrent(previous);
        try {
          await _write(prior.restore(storage));
        } finally {
          if (_active(attempt) &&
              prefs.getString(LfnAccountCoordinator.activeKey) != marker) {
            final rollback = marker == null
                ? prefs.remove(LfnAccountCoordinator.activeKey)
                : prefs.setString(LfnAccountCoordinator.activeKey, marker);
            await _write(rollback.then<void>((_) {}));
          }
        }
      }
      rethrow;
    }
  }

  Future<bool> switchAccount(
    String accountId,
    String token, {
    String? displayName,
    required AccountType accountType,
  }) async {
    if (_busy || state.isLoading || accountType == AccountType.lfn) {
      return false;
    }
    final manager = ref.read(accountManagerNotifierProvider.notifier);
    final profile = ref
        .read(accountManagerNotifierProvider)
        .accounts
        .where((a) => a.id == accountId)
        .firstOrNull;
    if (profile == null ||
        profile.isLfn ||
        profile.accountType != accountType) {
      return false;
    }
    final endpoint = manager.getAccountApiEndpoint(accountId);
    final success = await _loginToken(
      endpoint.isThirdParty ? token.trim() : token,
      accountId: accountId,
      displayName: displayName,
      endpoint: endpoint,
      credentials: accountType == AccountType.credentials,
    );
    if (!success ||
        !ref.mounted ||
        state.accountId != accountId ||
        !state.isAuthenticated) {
      return false;
    }
    await _recordLastUsed(manager, accountId);
    return ref.mounted && state.accountId == accountId && state.isAuthenticated;
  }

  Future<bool> loginWithCredentials(
    String email,
    String password, {
    String? displayName,
  }) async => (await _credentials(
    email,
    password,
    displayName: displayName,
    localErrors: false,
  )).success;

  /// The add-account form owns errors; only a successful login switches accounts.
  Future<AddAccountResult> tryAddAccount(
    String email,
    String password, {
    String? displayName,
  }) => _credentials(
    email,
    password,
    displayName: displayName,
    localErrors: true,
  );

  Future<AddAccountResult> _credentials(
    String email,
    String password, {
    required String? displayName,
    required bool localErrors,
  }) async {
    final stale = AddAccountResult.failed(AuthErrorCode.unknown, null);
    if (_busy || state.isLoading) return stale;
    final before = state;
    final attempt = ++_attempt;
    if (localErrors) {
      _addingLegacy = true;
    } else {
      state = before.copyWith(status: AuthStatus.loading, clearError: true);
    }
    try {
      final api = ref.read(naiAuthApiServiceProvider);
      final key = await ref
          .read(naiCryptoServiceProvider)
          .deriveAccessKey(email, password);
      if (!_active(attempt)) return stale;
      const endpoint = NaiApiEndpointConfig.official;
      final login = await api.loginWithKey(key, endpoint: endpoint);
      if (!_active(attempt)) return stale;
      final token = login['accessToken'] as String;
      final validation = await api.validateToken(token, endpoint: endpoint);
      if (!_active(attempt)) return stale;
      final name = displayName ?? email.split('@').first;
      final profile = await ref
          .read(accountManagerNotifierProvider.notifier)
          .addAccount(
            identifier: email,
            token: token,
            nickname: name,
            setAsDefault: true,
            accountType: AccountType.credentials,
          );
      if (!_active(attempt)) return stale;
      await ref
          .read(secureStorageServiceProvider)
          .saveAccountAccessKey(profile.id, key);
      if (!_active(attempt)) return stale;
      if (localErrors) {
        state = before.copyWith(status: AuthStatus.loading, clearError: true);
      }
      final success = await _activateLegacy(
        attempt,
        token: token,
        validation: validation,
        endpoint: endpoint,
        accountId: profile.id,
        displayName: name,
        email: email,
        credentials: true,
      );
      return success ? AddAccountResult.ok() : stale;
    } catch (error) {
      if (!_active(attempt)) return stale;
      if (!localErrors) {
        _loginFailed(before, error);
      } else if (state.isLoading) {
        state = before;
      }
      final (code, status) = AuthState.parseError(error);
      return AddAccountResult.failed(code, status);
    } finally {
      if (_attempt == attempt) _addingLegacy = false;
    }
  }

  /// 登出
  ///
  /// [errorCode] 和 [httpStatusCode] 用于在登出时保留错误信息，以便 UI 显示提示
  Future<void> logout({AuthErrorCode? errorCode, int? httpStatusCode}) {
    return _signingOut ??= _logout(
      errorCode,
      httpStatusCode,
    ).whenComplete(() => _signingOut = null);
  }

  Future<void> _logout(AuthErrorCode? errorCode, int? httpStatusCode) async {
    final attempt = ++_attempt;
    _addingLegacy = false;
    AppLogger.w(
      '[AuthNotifier] logout() called, errorCode=$errorCode, httpStatusCode=$httpStatusCode',
      'AUTH',
    );
    AppLogger.w(
      '[AuthNotifier] current state: status=${state.status}, hasError=${state.hasError}',
      'AUTH',
    );

    final storage = ref.read(secureStorageServiceProvider);
    final logout = _lfn.logout(revoke: httpStatusCode != 401);
    state = const AuthState(status: AuthStatus.loading);
    try {
      await logout;
    } catch (error) {
      AppLogger.w('Failed to persist sign-out: ${error.runtimeType}', 'AUTH');
    }
    final pending = _pendingWrite;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {
        /* sign-out still clears the session */
      }
    }
    try {
      await storage.clearAuth();
    } catch (error) {
      // The cache and selected-account tombstone already enforce sign-out.
      AppLogger.w(
        '[AuthNotifier] stored auth not cleared: ${error.runtimeType}',
        'AUTH',
      );
    }
    if (!_active(attempt)) return;
    ref.read(naiApiEndpointServiceProvider).resetToOfficial();

    if (errorCode != null) {
      // 保留错误信息，让 UI 可以显示错误提示
      state = AuthState(
        status: AuthStatus.error,
        errorCode: errorCode,
        httpStatusCode: httpStatusCode,
      );
      AppLogger.w(
        '[AuthNotifier] state set to error: errorCode=$errorCode',
        'AUTH',
      );
      if (errorCode == AuthErrorCode.authFailed ||
          errorCode == AuthErrorCode.tokenInvalid ||
          httpStatusCode == 401) {
        publishAuthPrompt(ref, AuthPromptReason.sessionExpired);
      }
    } else {
      state = const AuthState(status: AuthStatus.unauthenticated);
      AppLogger.w('[AuthNotifier] state set to unauthenticated', 'AUTH');
    }
  }

  /// 清除错误状态
  ///
  /// [delayMs] 延迟毫秒数，让 UI 有时间显示错误 Toast
  void clearError({int delayMs = 100}) async {
    AppLogger.w(
      '[AuthNotifier] clearError() called, current state: status=${state.status}, hasError=${state.hasError}',
      'AUTH',
    );

    if (state.hasError || state.status == AuthStatus.error) {
      // 延迟清除，让 UI 有时间显示错误提示
      AppLogger.w(
        '[AuthNotifier] waiting ${delayMs}ms before clearing error...',
        'AUTH',
      );
      final attempt = _attempt;
      await Future.delayed(Duration(milliseconds: delayMs));
      if (!_active(attempt)) return;
      // 等待期间可能已开始新的登录，不能把进行中的 loading 改成未登录
      if (state.isLoading ||
          !(state.hasError || state.status == AuthStatus.error)) {
        return;
      }

      // 如果当前是已登录状态，清除错误但不改变状态
      // 如果当前是错误/未登录状态，重置为未登录
      final nextStatus = state.isAuthenticated
          ? AuthStatus.authenticated
          : AuthStatus.unauthenticated;

      state = state.copyWith(status: nextStatus, clearError: true);
      AppLogger.w(
        '[AuthNotifier] error cleared, state now: status=${state.status}',
        'AUTH',
      );
    }
  }

  static const _legacyPrefix = 'legacy:';

  // One preference write selects the issuer. An explicit opt-out of automatic
  // login is independent of signing in and must survive account switches.
  Future<void> _selectLegacy(SharedPreferences prefs, String? accountId) async {
    final saved = await prefs.setString(
      LfnAccountCoordinator.activeKey,
      accountId == null ? '' : '$_legacyPrefix$accountId',
    );
    if (!saved) throw StateError('Account selection failed');
  }
}

/// 是否已认证 Provider
@riverpod
bool isAuthenticated(Ref ref) {
  return ref.watch(authNotifierProvider).isAuthenticated;
}
