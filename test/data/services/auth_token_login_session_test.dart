import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/network/dio_client.dart';
import 'package:lfn_launcher/core/network/nai_api_endpoint.dart';
import 'package:lfn_launcher/core/network/nai_api_endpoint_service.dart';
import 'package:lfn_launcher/core/storage/secure_storage_service.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_auth_api_service.dart';
import 'package:lfn_launcher/data/models/auth/saved_account.dart';
import 'package:lfn_launcher/data/services/account_manager_provider.dart';
import 'package:lfn_launcher/data/services/auth_provider.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_account_coordinator.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _oldToken = 'pst-existing-session-12345';
const _newToken = 'pst-candidate-session-67890';
const _oldState = AuthState(
  status: AuthStatus.authenticated,
  accountId: 'existing',
  displayName: 'Existing account',
  subscriptionInfo: {'tier': 3},
);
final _interceptorProvider = Provider<AuthInterceptor>(AuthInterceptor.new);

void main() {
  late _ObservedSecureStorage storage;
  late ProviderContainer container;
  late NaiApiEndpointService endpoints;
  late Dio dio;
  late _ScriptedAdapter adapter;
  late Map<String, String> savedCredentials;
  const secureStorage = FlutterSecureStorage();

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'auto_login_enabled': true});
    storage = _ObservedSecureStorage(storage: secureStorage);
    await storage.clearAll();
    await storage.saveAuth(
      accessToken: _oldToken,
      expiry: DateTime.utc(2030),
      email: 'existing@example.invalid',
    );
    await storage.saveAccountToken('existing', _oldToken);
    savedCredentials = Map.of(await secureStorage.readAll());
    endpoints = NaiApiEndpointService();
    adapter = _ScriptedAdapter();
    dio = Dio()..httpClientAdapter = adapter;
    container = ProviderContainer(
      overrides: [
        secureStorageServiceProvider.overrideWithValue(storage),
        naiApiEndpointServiceProvider.overrideWithValue(endpoints),
        naiAuthApiServiceProvider.overrideWithValue(NAIAuthApiService(dio)),
        authNotifierProvider.overrideWith(_SessionAuthNotifier.new),
      ],
    );
    dio.interceptors.add(container.read(_interceptorProvider));
  });

  tearDown(() async {
    dio.close(force: true);
    container.dispose();
    await storage.clearAll();
  });

  Future<bool> login() => container
      .read(authNotifierProvider.notifier)
      .loginWithToken(
        _newToken,
        accountId: 'candidate',
        displayName: 'Candidate',
      );

  for (final thirdParty in [false, true]) {
    for (final failure in ['connection', 'timeout', 'unauthorized']) {
      final accountType = thirdParty ? 'third-party' : 'official';
      test(
        'failed $failure login preserves the $accountType session',
        () async {
          final previousEndpoint = thirdParty
              ? NaiApiEndpointConfig.fromInput(
                  mainBaseUrl: 'https://relay.invalid',
                )
              : NaiApiEndpointConfig.official;
          endpoints.setCurrent(previousEndpoint);
          Map<String, String>? credentialsDuringValidation;
          NaiApiEndpointConfig? endpointDuringValidation;
          adapter.respond = (options) async {
            credentialsDuringValidation = Map.of(await secureStorage.readAll());
            endpointDuringValidation = endpoints.current;
            if (failure == 'unauthorized') {
              return ResponseBody.fromString('unauthorized', 401);
            }
            throw DioException(
              requestOptions: options,
              type: failure == 'timeout'
                  ? DioExceptionType.connectionTimeout
                  : DioExceptionType.connectionError,
            );
          };

          expect(await login(), isFalse);
          expect(credentialsDuringValidation, savedCredentials);
          expect(endpointDuringValidation, previousEndpoint);
          expect(await secureStorage.readAll(), savedCredentials);
          expect(await storage.getAccessToken(), _oldToken);
          expect(endpoints.current, previousEndpoint);
          final state = container.read(authNotifierProvider);
          expect(state.isAuthenticated, isTrue);
          expect(state.accountId, _oldState.accountId);
          expect(state.displayName, _oldState.displayName);
          expect(state.subscriptionInfo, _oldState.subscriptionInfo);
          expect(state.hasError, isTrue);
          expect(
            adapter.requests.single.headers['Authorization'],
            'Bearer $_newToken',
          );
          expect(adapter.requests.single.uri.host, 'image.novelai.net');

          adapter.respond = (_) async => _subscriptionResponse();
          await dio.get<dynamic>(endpoints.userUrl('/user/subscription'));
          expect(
            adapter.requests.last.headers['Authorization'],
            'Bearer $_oldToken',
          );
        },
      );
    }
  }

  test(
    'a successful validation replaces credentials only after validating',
    () async {
      final previousEndpoint = NaiApiEndpointConfig.fromInput(
        mainBaseUrl: 'https://relay.invalid',
      );
      endpoints.setCurrent(previousEndpoint);
      Map<String, String>? credentialsDuringValidation;
      NaiApiEndpointConfig? endpointDuringValidation;
      NaiApiEndpointConfig? endpointDuringSave;
      storage.afterSave = () => endpointDuringSave = endpoints.current;
      adapter.respond = (_) async {
        credentialsDuringValidation = Map.of(await secureStorage.readAll());
        endpointDuringValidation = endpoints.current;
        return _subscriptionResponse();
      };

      expect(await login(), isTrue);
      expect(credentialsDuringValidation, savedCredentials);
      expect(endpointDuringValidation, previousEndpoint);
      expect(endpointDuringSave, NaiApiEndpointConfig.official);
      expect(await storage.getAccessToken(), _newToken);
      expect(await storage.getUserEmail(), 'Candidate');
      expect(await storage.getAccountToken('existing'), _oldToken);
      expect(endpoints.current, NaiApiEndpointConfig.official);
      expect(container.read(authNotifierProvider).accountId, 'candidate');
    },
  );

  test('a login from a signed-in session is a revalidation until it settles, '
      'even after the new token is stored', () async {
    final revalidating = <bool>[];
    bool observe() =>
        container.read(authNotifierProvider).isRevalidatingSession;
    adapter.respond = (_) async {
      revalidating.add(observe());
      return _subscriptionResponse();
    };
    storage.afterSave = () => revalidating.add(observe());

    expect(await login(), isTrue);
    expect(revalidating, [true, true]);
    expect(observe(), isFalse);
  });

  test('a failed login from a signed-in session ends the revalidation on the '
      'previous account', () async {
    adapter.respond = (_) async => ResponseBody.fromString('unauthorized', 401);

    expect(await login(), isFalse);
    final state = container.read(authNotifierProvider);
    expect(state.isRevalidatingSession, isFalse);
    expect(state.isAuthenticated, isTrue);
    expect(state.accountId, _oldState.accountId);
  });

  test('a pending clearError leaves a login that started meanwhile alone, and '
      'the login starts without the stale error', () async {
    adapter.respond = (_) async => ResponseBody.fromString('unauthorized', 401);
    expect(await login(), isFalse);
    expect(container.read(authNotifierProvider).hasError, isTrue);

    AuthState? duringValidation;
    adapter.respond = (_) async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      duringValidation = container.read(authNotifierProvider);
      return ResponseBody.fromString('unauthorized', 401);
    };
    container.read(authNotifierProvider.notifier).clearError(delayMs: 1);
    expect(await login(), isFalse);

    expect(duringValidation?.status, AuthStatus.loading);
    expect(duringValidation?.errorCode, isNull);
    expect(duringValidation?.isRevalidatingSession, isTrue);
    final restored = container.read(authNotifierProvider);
    expect(restored.isAuthenticated, isTrue);
    expect(restored.accountId, _oldState.accountId);
    expect(restored.hasError, isTrue);
  });

  for (final status in [200, 401]) {
    test(
      'delayed $status after logout never replaces a newer session',
      () async {
        final started = Completer<void>();
        final response = Completer<ResponseBody>();
        adapter.respond = (_) {
          started.complete();
          return response.future;
        };
        final pending = login();
        await started.future;
        final auth = container.read(authNotifierProvider.notifier);
        await auth.logout();
        expect(await storage.getAccessToken(), isNull);
        adapter.respond = (_) async => _subscriptionResponse();
        expect(
          await auth.loginWithToken(_oldToken, accountId: 'replacement'),
          isTrue,
        );
        response.complete(
          status == 200
              ? _subscriptionResponse()
              : ResponseBody.fromString('expired', 401),
        );
        expect(await pending, isFalse);
        expect(container.read(authNotifierProvider).accountId, 'replacement');
        expect(await storage.getAccessToken(), _oldToken);
      },
    );
  }

  test(
    'a late persistence failure restores the previous account and endpoint',
    () async {
      final previous = NaiApiEndpointConfig.fromInput(
        mainBaseUrl: 'https://relay.invalid',
      );
      endpoints.setCurrent(previous);
      storage.afterSave = () {
        storage.afterSave = null;
        throw StateError('simulated persistence failure');
      };
      expect(await login(), isFalse);
      expect(container.read(authNotifierProvider).accountId, 'existing');
      expect(endpoints.current, previous);
      expect(await storage.getAccessToken(), _oldToken);
      expect(await secureStorage.readAll(), savedCredentials);
    },
  );

  test(
    'logout during token persistence invalidates the pending activation',
    () async {
      final auth = container.read(authNotifierProvider.notifier);
      late Future<void> logout;
      storage.afterSave = () {
        logout = auth.logout();
      };
      expect(await login(), isFalse);
      await logout;
      expect(
        container.read(authNotifierProvider).status,
        AuthStatus.unauthenticated,
      );
      expect(await storage.getAccessToken(), isNull);
    },
  );

  test(
    'implicit authorization is pinned to the current provider and its base path',
    () async {
      endpoints.setCurrent(
        NaiApiEndpointConfig.fromInput(
          mainBaseUrl: 'https://relay.invalid/provider',
        ),
      );
      for (final url in [
        'https://relay.invalid/provider2/user/subscription',
        'https://image.novelai.net/user/subscription',
      ]) {
        await expectLater(dio.get<dynamic>(url), throwsA(isA<DioException>()));
      }
      expect(adapter.requests, isEmpty);
      await dio.get<dynamic>(
        'https://relay.invalid/provider/user/subscription',
      );
      expect(
        adapter.requests.single.headers['Authorization'],
        'Bearer $_oldToken',
      );
      expect(adapter.requests.single.followRedirects, isFalse);
    },
  );

  test(
    'sign-in records an issuer without re-enabling automatic login',
    () async {
      SharedPreferences.setMockInitialValues({'auto_login': false});
      expect(await login(), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(LfnAccountCoordinator.activeKey),
        'legacy:candidate',
      );
      expect(prefs.getBool('auto_login'), isFalse);
    },
  );

  for (final scenario in [
    'ambiguous',
    'selected',
    'offline',
    'removed',
    'signedOut',
  ]) {
    test('restart with identical token values: $scenario', () async {
      SharedPreferences.setMockInitialValues({
        if (scenario != 'ambiguous')
          LfnAccountCoordinator.activeKey: switch (scenario) {
            'removed' => 'legacy:absent',
            'signedOut' => '',
            _ => 'legacy:relay',
          },
      });
      if (scenario == 'offline') {
        adapter.respond = (options) async => throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionTimeout,
        );
      }
      final restart = ProviderContainer(
        overrides: [
          secureStorageServiceProvider.overrideWithValue(storage),
          naiApiEndpointServiceProvider.overrideWithValue(endpoints),
          naiAuthApiServiceProvider.overrideWithValue(NAIAuthApiService(dio)),
          accountManagerNotifierProvider.overrideWith(_SameTokenAccounts.new),
        ],
      );
      addTearDown(restart.dispose);
      await restart.read(authNotifierProvider.notifier).whenInitialized;
      final auth = restart.read(authNotifierProvider);
      if (scenario == 'selected' || scenario == 'offline') {
        expect(adapter.requests.single.uri.host, 'selected.invalid');
        expect(
          auth.status,
          scenario == 'offline' ? AuthStatus.error : AuthStatus.authenticated,
        );
        if (scenario == 'selected') expect(auth.accountId, 'relay');
      } else {
        expect(adapter.requests, isEmpty);
        expect(auth.status, AuthStatus.unauthenticated);
      }
      expect(await secureStorage.readAll(), savedCredentials);
    });
  }

  test('invalid token format does not touch stored credentials', () async {
    final success = await container
        .read(authNotifierProvider.notifier)
        .loginWithToken('invalid');

    expect(success, isFalse);
    expect(adapter.requests, isEmpty);
    expect(await secureStorage.readAll(), savedCredentials);
    expect(await storage.getAccessToken(), _oldToken);
    expect(container.read(authNotifierProvider).accountId, 'existing');
  });
}

ResponseBody _subscriptionResponse() => ResponseBody.fromString(
  '{"tier":3}',
  200,
  headers: {
    Headers.contentTypeHeader: [Headers.jsonContentType],
  },
);

class _SameTokenAccounts extends AccountManagerNotifier {
  @override
  AccountManagerState build() => AccountManagerState(
    accounts: [
      for (final id in ['existing', 'relay'])
        SavedAccount(id: id, email: id, createdAt: DateTime.utc(2026)),
    ],
    accountApiEndpoints: {
      'relay': NaiApiEndpointConfig.fromInput(
        mainBaseUrl: 'https://selected.invalid',
      ),
    },
  );
  @override
  Future<String?> getAccountToken(String accountId) async => _oldToken;
}

class _SessionAuthNotifier extends AuthNotifier {
  @override
  AuthState build() => _oldState;
}

class _ObservedSecureStorage extends SecureStorageService {
  _ObservedSecureStorage({required super.storage});

  void Function()? afterSave;

  @override
  Future<void> saveAuth({
    required String accessToken,
    required DateTime expiry,
    required String email,
  }) async {
    await super.saveAuth(
      accessToken: accessToken,
      expiry: expiry,
      email: email,
    );
    afterSave?.call();
  }
}

class _ScriptedAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  Future<ResponseBody> Function(RequestOptions) respond = (_) async =>
      _subscriptionResponse();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}
