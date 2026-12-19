import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/services/lfn/auth/lfn_api_key_manager.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';

import '../../../lfn/tiled/tile_fixtures.dart' show MemoryStorage, code;

class _FakeCookieClient extends Fake implements LfnClient {
  @override
  final String origin = 'https://keys.example.invalid';

  final List<String> calls = [];
  final List<LfnJson> createdPayloads = [];
  LfnJson walletResponse = {
    'capabilities': {
      'auth': {'provider': 'newapi', 'keys': true},
    },
  };
  List<LfnJson> keysItems = [];
  List<LfnJson> groups = [
    {'name': 'default', 'desc': 'Default', 'ratio': 1},
    {'name': 'draw', 'desc': 'Draw', 'ratio': 1},
  ];
  Map<int, String> plaintextKeys = {};
  bool failCreate = false;
  int nextCreatedId = 100;
  Completer<void>? holdKeysGet;

  @override
  Future<LfnJson> get(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    calls.add('GET $path');
    if (path == '/api/wallet') return walletResponse;
    if (path == '/api/keys') {
      if (holdKeysGet != null) {
        await holdKeysGet!.future;
      }
      return {'items': List<LfnJson>.from(keysItems), 'groups': groups};
    }
    throw StateError('Unexpected GET $path');
  }

  @override
  Future<LfnJson> post(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    calls.add('POST $path');
    if (path == '/api/keys') {
      final body = Map<String, dynamic>.from(data! as Map);
      createdPayloads.add(body);
      if (failCreate) {
        throw const LfnException('http_error', status: 400);
      }
      final id = nextCreatedId++;
      keysItems.add({
        'id': id,
        'name': body['name'],
        'status': 1,
        'deleted_at': null,
        'allow_ips': '',
        'expired_time': -1,
        'model_limits_enabled': false,
        'unlimited_quota': body['unlimitedQuota'] == true,
        'remain_quota': 0,
        'group': body['group'],
      });
      plaintextKeys[id] = 'sk-created-$id';
      return {'success': true};
    }
    final match = RegExp(r'^/api/keys/(\d+)/key$').firstMatch(path);
    if (match != null) {
      final id = int.parse(match.group(1)!);
      final key = plaintextKeys[id];
      if (key == null) throw const LfnException('http_error', status: 404);
      return {'key': key};
    }
    throw StateError('Unexpected POST $path');
  }
}

void main() {
  late MemoryStorage storage;
  late LfnVault vault;
  late _FakeCookieClient client;
  late bool isCurrent;
  late DateTime now;
  late LfnApiKeyManager manager;

  setUp(() {
    storage = MemoryStorage();
    vault = LfnVault(storage);
    client = _FakeCookieClient();
    isCurrent = true;
    now = DateTime.utc(2026, 6, 1, 12, 0, 0);
    manager = LfnApiKeyManager(
      client: client,
      accountId: 'acc-1',
      revision: 'rev-1',
      vault: vault,
      checkCurrent: () {
        if (!isCurrent) throw const LfnException('session_changed');
      },
      now: () => now,
    );
  });

  group('LfnVault API key storage', () {
    test('stores under lfn.api.<id>.<rev> and remove clears both web & api keys', () async {
      await storage.write('lfn.web.acc-1.rev-1', '{"cookie":"abc"}');
      await vault.writeApiKey('acc-1', 'rev-1', 'sk-stored-key');

      expect(storage.values['lfn.api.acc-1.rev-1'], 'sk-stored-key');
      expect(await vault.readApiKey('acc-1', 'rev-1'), 'sk-stored-key');

      await vault.remove('acc-1', 'rev-1');
      expect(storage.values.containsKey('lfn.web.acc-1.rev-1'), isFalse);
      expect(storage.values.containsKey('lfn.api.acc-1.rev-1'), isFalse);
      expect(await vault.readApiKey('acc-1', 'rev-1'), isNull);
    });

    test('removeApiKey removes only the API key', () async {
      await storage.write('lfn.web.acc-1.rev-1', '{"cookie":"abc"}');
      await vault.writeApiKey('acc-1', 'rev-1', 'sk-only');
      await vault.removeApiKey('acc-1', 'rev-1');
      expect(storage.values.containsKey('lfn.web.acc-1.rev-1'), isTrue);
      expect(await vault.readApiKey('acc-1', 'rev-1'), isNull);
    });
  });

  group('LfnApiKeyManager provisioning & caching', () {
    test('reads persisted vault key without calling /api/keys', () async {
      await vault.writeApiKey('acc-1', 'rev-1', 'sk-from-vault');
      final first = await manager.getApiKey();
      final second = await manager.getApiKey();
      expect(first, 'sk-from-vault');
      expect(second, 'sk-from-vault');
      expect(client.calls, isEmpty);
    });

    test('reuses valid managed key and skips ineligible tokens', () async {
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      client.keysItems = [
        // Disabled
        {
          'id': 1,
          'name': LfnApiKeyManager.managedKeyName,
          'status': 2,
          'deleted_at': null,
          'allow_ips': null,
          'expired_time': -1,
          'model_limits_enabled': false,
          'unlimited_quota': true,
        },
        // Soft deleted
        {
          'id': 2,
          'name': LfnApiKeyManager.managedKeyName,
          'status': 1,
          'deleted_at': '2026-05-01T00:00:00Z',
          'allow_ips': '',
          'expired_time': -1,
          'model_limits_enabled': false,
          'unlimited_quota': true,
        },
        // IP restricted
        {
          'id': 3,
          'name': LfnApiKeyManager.managedKeyName,
          'status': 1,
          'deleted_at': null,
          'allow_ips': '127.0.0.1',
          'expired_time': -1,
          'model_limits_enabled': false,
          'unlimited_quota': true,
        },
        // Expiring within 300s
        {
          'id': 4,
          'name': LfnApiKeyManager.managedKeyName,
          'status': 1,
          'deleted_at': null,
          'allow_ips': null,
          'expired_time': nowSec + 120,
          'model_limits_enabled': false,
          'unlimited_quota': true,
        },
        // Model-limited
        {
          'id': 5,
          'name': LfnApiKeyManager.managedKeyName,
          'status': 1,
          'deleted_at': null,
          'allow_ips': null,
          'expired_time': -1,
          'model_limits_enabled': true,
          'unlimited_quota': true,
        },
        // Zero quota
        {
          'id': 6,
          'name': LfnApiKeyManager.managedKeyName,
          'status': 1,
          'deleted_at': null,
          'allow_ips': null,
          'expired_time': -1,
          'model_limits_enabled': false,
          'unlimited_quota': false,
          'remain_quota': 0,
        },
        // Valid!
        {
          'id': 7,
          'name': LfnApiKeyManager.managedKeyName,
          'status': 1,
          'deleted_at': null,
          'allow_ips': '',
          'expired_time': nowSec + 3600,
          'model_limits_enabled': false,
          'unlimited_quota': false,
          'remain_quota': 500000,
        },
      ];
      client.plaintextKeys[7] = 'sk-reused-7';

      final key = await manager.getApiKey();
      expect(key, 'sk-reused-7');
      expect(client.calls, ['GET /api/keys', 'POST /api/keys/7/key']);
      expect(await vault.readApiKey('acc-1', 'rev-1'), 'sk-reused-7');
    });

    test('creates managed key in draw group when absent and persists it', () async {
      final key = await manager.getApiKey();
      expect(key, 'sk-created-100');
      expect(client.createdPayloads.single, {
        'name': LfnApiKeyManager.managedKeyName,
        'group': 'draw',
        'unlimitedQuota': true,
      });
      expect(client.calls, [
        'GET /api/keys',
        'POST /api/keys',
        'GET /api/keys',
        'POST /api/keys/100/key',
      ]);
      expect(await vault.readApiKey('acc-1', 'rev-1'), 'sk-created-100');
    });

    test('creates managed key with empty group when draw group is absent', () async {
      client.groups = [
        {'name': 'default', 'desc': 'Default', 'ratio': 1},
      ];
      await manager.getApiKey();
      expect(client.createdPayloads.single['group'], '');
    });

    test('falls back to any valid unrestricted key when creation is limited', () async {
      client.failCreate = true;
      client.keysItems = [
        {
          'id': 55,
          'name': 'my-other-key',
          'status': 1,
          'deleted_at': null,
          'allow_ips': null,
          'expired_time': -1,
          'model_limits_enabled': false,
          'unlimited_quota': true,
        },
      ];
      client.plaintextKeys[55] = 'sk-fallback-55';

      final key = await manager.getApiKey();
      expect(key, 'sk-fallback-55');
      expect(client.calls, [
        'GET /api/keys',
        'POST /api/keys',
        'POST /api/keys/55/key',
      ]);
    });

    test('deduplicates concurrent getApiKey calls without creating duplicates', () async {
      final gate = Completer<void>();
      client.holdKeysGet = gate;

      final futures = [
        manager.getApiKey(),
        manager.getApiKey(),
        manager.getApiKey(),
      ];
      await Future<void>.delayed(Duration.zero);
      client.holdKeysGet = null;
      gate.complete();

      final keys = await Future.wait(futures);
      expect(keys, ['sk-created-100', 'sk-created-100', 'sk-created-100']);
      expect(client.createdPayloads, hasLength(1));
    });

    test('invalidate clears memory and vault so next call re-provisions', () async {
      final first = await manager.getApiKey();
      expect(first, 'sk-created-100');

      // Simulate server disabling key 100.
      client.keysItems.first['status'] = 2;
      await manager.invalidate(first);
      expect(await vault.readApiKey('acc-1', 'rev-1'), isNull);

      final second = await manager.getApiKey();
      expect(second, 'sk-created-101');
      expect(await vault.readApiKey('acc-1', 'rev-1'), 'sk-created-101');

      // Late invalidation of the old key must NOT wipe the newer key.
      await manager.invalidate(first);
      expect(await manager.getApiKey(), 'sk-created-101');
      expect(await vault.readApiKey('acc-1', 'rev-1'), 'sk-created-101');
    });

    test('stops cleanly when session changes or cancelToken is cancelled', () async {
      final token = CancelToken()..cancel();
      await expectLater(manager.getApiKey(cancelToken: token), throwsA(code('cancelled')));

      isCurrent = false;
      await expectLater(manager.getApiKey(), throwsA(code('session_changed')));
    });
  });

  group('supportsApiKeys detection', () {
    test('detects NewAPI vs local and keys=false from /api/wallet', () async {
      expect(await manager.checkSupportsApiKeys(), isTrue);
      expect(client.calls, ['GET /api/wallet']);
      // Cached on second call
      expect(await manager.checkSupportsApiKeys(), isTrue);
      expect(client.calls, ['GET /api/wallet']);

      // Inline wallet override: local provider
      expect(
        await manager.checkSupportsApiKeys(
          wallet: {
            'capabilities': {
              'auth': {'provider': 'local', 'keys': true},
            },
          },
        ),
        isFalse,
      );

      // Inline wallet override: keys=false
      expect(
        await manager.checkSupportsApiKeys(
          wallet: {
            'capabilities': {
              'auth': {'provider': 'newapi', 'keys': false},
            },
          },
        ),
        isFalse,
      );

      // Inline wallet override: newapi + keys=true
      expect(
        await manager.checkSupportsApiKeys(
          wallet: {
            'capabilities': {
              'auth': {'provider': 'newapi', 'keys': true},
            },
          },
        ),
        isTrue,
      );
      expect(client.calls, ['GET /api/wallet']);
    });
  });
}
