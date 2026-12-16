import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:lfn_launcher/core/network/nai_api_endpoint.dart';
import 'package:lfn_launcher/core/network/nai_api_endpoint_service.dart';
import 'package:lfn_launcher/core/storage/secure_storage_service.dart';
import 'package:lfn_launcher/data/models/auth/saved_account.dart';
import 'package:lfn_launcher/data/services/account_manager_provider.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_account_coordinator.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../tiled/tile_fixtures.dart' show MemoryStorage, code;
import 'auth_test_support.dart' show testSite;

final _coordinatorProvider = Provider<LfnAccountCoordinator>((ref) {
  final coordinator = LfnAccountCoordinator(ref);
  ref.onDispose(coordinator.invalidate);
  return coordinator;
});

class _Storage extends MemoryStorage {
  String? legacy;
  int clears = 0;
  Future<void> Function()? afterClear;
  @override
  Future<String?> getAccessToken() async => legacy;
  @override
  Future<String?> getUserEmail() async => 'previous@example.invalid';
  @override
  Future<DateTime?> getTokenExpiry() async => DateTime.utc(2030);
  @override
  Future<void> saveAuth({
    required String accessToken,
    required DateTime expiry,
    required String email,
  }) async {
    legacy = accessToken;
  }

  @override
  Future<void> clearAuth() async {
    clears++;
    legacy = null;
    await afterClear?.call();
  }
}

ResponseBody _response(LfnJson body, {int status = 200, String? cookie}) =>
    ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        'content-type': ['application/json'],
        if (cookie != null)
          'set-cookie': [
            'lfn_session=$cookie; HttpOnly; Max-Age=7200; Path=/; Secure',
          ],
        if (status == 302) 'location': ['https://other.invalid/me'],
      },
    );

class _Site implements HttpClientAdapter {
  _Site({this.owner = 42, this.origin = testSite});
  int owner;
  final String origin;
  final requests = <RequestOptions>[];
  Future<ResponseBody> Function()? reply;
  late final client = LfnClient(origin, adapter: this);
  bool closed = false;

  Future<LfnClient> login() async {
    await client.post('/api/auth/login');
    return client;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (options.uri.path == '/api/auth/login') {
      return _response({}, cookie: 'fixture-$owner');
    }
    if (reply != null) return reply!();
    return _response({
      'authenticated': true,
      'user': {'id': owner, 'name': 'Example'},
    }, cookie: 'ignored');
  }

  @override
  void close({bool force = false}) {
    closed = true;
  }
}

void main() {
  test(
    'HTTPS origins, same-origin paths and reserved headers are enforced before dispatch',
    () async {
      expect(
        LfnClient.normalizeOrigin('https://AUTH.EXAMPLE.INVALID:443/'),
        testSite,
      );
      for (final invalid in [
        'http://example.invalid',
        '$testSite/path',
        '$testSite?x=1',
        'https://user@example.invalid',
      ]) {
        expect(
          () => LfnClient.normalizeOrigin(invalid),
          throwsA(code('invalid_origin')),
        );
      }
      final site = _Site();
      final client = await site.login();
      addTearDown(client.close);
      await expectLater(
        client.get('//other.invalid/a'),
        throwsA(code('invalid_path')),
      );
      await expectLater(
        client.get('https://other.invalid/a'),
        throwsA(code('cross_origin')),
      );
      for (final reserved in [
        'Authorization',
        'cOOkie',
        'X-LFN-Expected-Owner',
        'host',
        'origin',
      ]) {
        await expectLater(
          client.get('/api/me', headers: {reserved: 'test'}),
          throwsA(code('reserved_header')),
        );
      }
      expect(site.requests, hasLength(1));
      site.reply = () async =>
          _response({'message': 'private response'}, status: 302);
      await expectLater(
        client.get('$testSite/api/me'),
        throwsA(
          isA<LfnException>()
              .having((e) => e.status, 'HTTP', 302)
              .having(
                (e) => e.toString(),
                'details',
                isNot(contains('private response')),
              ),
        ),
      );
      expect(site.requests, hasLength(2));
      expect(site.requests.last.followRedirects, isFalse);
    },
  );

  group('account activation', () {
    late Directory directory;
    late ProviderContainer container;
    late _Storage storage;
    late LfnAccountCoordinator coordinator;
    late SharedPreferences prefs;
    late List<LfnSession> commits;
    late List<LfnSession> expirations;
    const key = LfnAccountCoordinator.activeKey;
    List<SavedAccount> profiles() =>
        container.read(accountManagerNotifierProvider).accounts;
    Future<void> accept(
      _Site site, {
      bool addOnly = false,
      bool fail = false,
    }) async {
      final client = await site.login();
      await coordinator.activate(
        exchanged: client,
        addOnly: addOnly,
        commit: (session) {
          if (fail) throw StateError('commit');
          commits.add(session);
        },
        expire: expirations.add,
      );
    }

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('lfn_account_');
      Hive.init(directory.path);
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      storage = _Storage();
      commits = [];
      expirations = [];
      container = ProviderContainer(
        overrides: [secureStorageServiceProvider.overrideWithValue(storage)],
      );
      coordinator = container.read(_coordinatorProvider);
    });
    tearDown(() async {
      container.dispose();
      await Hive.close();
      await directory.delete(recursive: true);
    });

    test(
      'a stalled startup identity cannot commit a late response or lock retries',
      () async {
        final site = _Site();
        final slow = Completer<ResponseBody>();
        site.reply = () => slow.future;
        final client = await site.login();
        await expectLater(
          coordinator.activate(
            exchanged: client,
            addOnly: false,
            identityTimeout: const Duration(milliseconds: 250),
            commit: commits.add,
            expire: expirations.add,
          ),
          throwsA(code('timeout')),
        );
        expect(site.requests.last.uri.path, '/api/me');
        expect(site.closed, isTrue);
        expect(coordinator.busy, isFalse);
        expect(prefs.getString(key), isNull);
        expect(storage.values, isEmpty);
        slow.complete(
          _response({
            'authenticated': true,
            'user': {'id': 42},
          }),
        );
        await accept(_Site(owner: 76));
        expect(commits.single.ownerId, '76');
        expect(profiles(), hasLength(1));
      },
    );

    test(
      'only a confirmed positive remote identity can be committed',
      () async {
        final site = _Site(owner: 0);
        await expectLater(accept(site), throwsA(code('unauthenticated')));
        expect(site.closed, isTrue);
        expect(storage.values, isEmpty);
        expect(profiles(), isEmpty);
        expect(commits, isEmpty);
      },
    );
    test(
      'add-only separates identical remote IDs by issuer, without replacing the active login',
      () async {
        final first = _Site();
        await accept(first);
        final active = commits.single;
        final other = _Site(origin: 'https://second.invalid');
        await accept(other, addOnly: true);
        expect(other.closed, isTrue);
        expect(active.isCurrent, isTrue);
        expect(storage.clears, 1);
        expect(storage.values, hasLength(2));
        expect(commits, hasLength(1));
        expect(profiles().map((a) => a.id).toSet(), hasLength(2));
        expect(prefs.getString(key), active.accountId);
        expect(jsonEncode(profiles()), isNot(contains('fixture-')));
        expect(
          await container
              .read(accountManagerNotifierProvider.notifier)
              .getAccountToken(active.accountId),
          isNull,
        );
        await active.client.identity();
        final request = first.requests.last;
        expect(request.headers['Cookie'], 'lfn_session=fixture-42');
        expect(request.headers['Authorization'], isNull);
        expect(request.headers['X-LFN-Expected-Owner'], '42');
        expect(request.headers['Origin'], testSite);
      },
    );
    test(
      'renewal rotates revision; stale profile and mismatched vault data fail locally',
      () async {
        await accept(_Site());
        final previous = profiles().single;
        final original = commits.single;
        final vault = LfnVault(storage);
        await expectLater(
          vault.restore(previous.id, '7', testSite, previous.lfnRevision!),
          throwsA(code('credential_mismatch')),
        );
        await accept(_Site());
        final renewed = profiles().single;
        expect(renewed.id, previous.id);
        expect(renewed.lfnRevision, isNot(previous.lfnRevision));
        expect(storage.values, hasLength(1));
        expect(original.isCurrent, isFalse);
        expect(commits.last.epoch, greaterThan(original.epoch));
        await expectLater(
          coordinator.activate(
            stored: previous,
            addOnly: false,
            commit: commits.add,
            expire: expirations.add,
          ),
          throwsA(code('expired')),
        );
        await expectLater(
          vault.restore(previous.id, '42', testSite, previous.lfnRevision!),
          throwsA(code('expired')),
        );
        await coordinator.logout(revoke: false);
        expect(storage.values, isEmpty);
        expect(prefs.getString(key), '');
        expect(commits.last.isCurrent, isFalse);
      },
    );
    for (final duringClear in [false, true]) {
      test(
        'rollback restores legacy credential, endpoint, marker and profile (clear failure: $duringClear)',
        () async {
          storage.legacy = 'old-login';
          final endpoints = container.read(naiApiEndpointServiceProvider);
          final old = NaiApiEndpointConfig.fromInput(
            mainBaseUrl: 'https://previous.invalid',
          );
          endpoints.setCurrent(old);
          if (duringClear) {
            storage.afterClear = () async => throw StateError('disk');
          }
          final site = _Site();
          await expectLater(accept(site, fail: !duringClear), throwsStateError);
          expect(storage.legacy, 'old-login');
          expect(endpoints.current, old);
          expect(prefs.containsKey(key), isFalse);
          expect(profiles(), isEmpty);
          expect(storage.values, isEmpty);
          expect(site.closed, isTrue);
          expect(coordinator.busy, isFalse);
        },
      );
    }
    test(
      'failed renewal leaves the previous LFN revision and login live',
      () async {
        await accept(_Site());
        final active = commits.single;
        final before = profiles().single;
        final values = Map.of(storage.values);
        await expectLater(accept(_Site(), fail: true), throwsStateError);
        expect(active.isCurrent, isTrue);
        expect(profiles().single, before);
        expect(storage.values, values);
        expect(prefs.getString(key), active.accountId);
      },
    );
    test('logout wins while global credential clearing is suspended', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      storage.afterClear = () {
        started.complete();
        return release.future;
      };
      final site = _Site();
      final failed = expectLater(
        accept(site),
        throwsA(code('session_changed')),
      );
      await started.future;
      await coordinator.logout(revoke: false);
      release.complete();
      await failed;
      expect(commits, isEmpty);
      expect(storage.values, isEmpty);
      expect(profiles(), isEmpty);
      expect(prefs.getString(key), '');
      expect(site.closed, isTrue);
    });
    test(
      'late 401 from a retired client never expires the replacement',
      () async {
        final first = _Site();
        await accept(first);
        final started = Completer<void>();
        final response = Completer<ResponseBody>();
        first.reply = () {
          started.complete();
          return response.future;
        };
        final failed = expectLater(
          first.client.identity(),
          throwsA(code('session_changed')),
        );
        await started.future;
        await accept(_Site(owner: 7));
        response.complete(_response({}, status: 401));
        await failed;
        expect(expirations, isEmpty);
        expect(commits.last.isCurrent, isTrue);
        expect(commits.last.ownerId, '7');
      },
    );
    for (final scenario in [
      'unauthenticated',
      'owner_mismatch',
      'http_error',
    ]) {
      test(
        'upstream outage preserves identity; $scenario expires current session',
        () async {
          final site = _Site();
          await accept(site);
          for (final status in [200, 503]) {
            site.reply = () async => _response({
              'authenticated': false,
              'upstreamUnavailable': true,
            }, status: status);
            await expectLater(
              site.client.identity(),
              throwsA(
                isA<LfnException>().having((e) => e.status, 'status', 503),
              ),
            );
            expect(expirations, isEmpty);
          }
          site.reply = () async => switch (scenario) {
            'owner_mismatch' => _response({
              'authenticated': true,
              'user': {'id': 7},
            }),
            'unauthenticated' => _response({'authenticated': false}),
            _ => _response({}, status: 401),
          };
          await expectLater(site.client.identity(), throwsA(code(scenario)));
          expect(expirations, [commits.single]);
        },
      );
    }
  });
}
