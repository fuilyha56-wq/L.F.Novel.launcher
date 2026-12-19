import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;

import '../lfn_client.dart';

/// Manages the lifecycle of a NewAPI `sk-...` key for an active [LfnSession].
///
/// The key is obtained via the session's cookie-authenticated [LfnClient]
/// (`/api/keys` + `/api/keys/:id/key`), persisted under `lfn.api.<id>.<rev>`
/// in [LfnVault], and cached in memory for the session's lifetime.
class LfnApiKeyManager {
  LfnApiKeyManager({
    required this.client,
    required this.accountId,
    required void Function() checkCurrent,
    this.revision,
    LfnVault? vault,
    DateTime Function()? now,
  }) : _checkCurrent = checkCurrent,
       _vault = vault,
       _now = now ?? DateTime.now;

  static const String managedKeyName = 'lfn-launcher-api';
  static const int _minExpiryLeadSeconds = 300;
  static final RegExp _unsafeKeyChars = RegExp(r'[\s\x00-\x1f\x7f]');

  final LfnClient client;
  final String accountId;
  final String? revision;
  final LfnVault? _vault;
  final void Function() _checkCurrent;
  final DateTime Function() _now;

  String? _cachedKey;
  Future<String>? _inFlight;
  int _keyEpoch = 0;

  bool? _supportsApiKeys;
  Future<bool>? _supportsInFlight;

  /// Returns the cached API-key capability if already determined, otherwise null.
  bool? get cachedSupportsApiKeys => _supportsApiKeys;

  /// Parses `capabilities.auth` from `/api/wallet`.
  /// Returns `null` when the payload does not declare `capabilities.auth`.
  static bool? parseSupportsApiKeysFromWallet(LfnJson wallet) {
    final capabilities = wallet['capabilities'];
    if (capabilities is! Map) return null;
    final auth = capabilities['auth'];
    if (auth is! Map) return null;
    final provider = auth['provider'];
    final keys = auth['keys'];
    if (provider == 'local' || keys == false) return false;
    return true;
  }

  /// Updates the cached capability from an already-fetched `/api/wallet` body.
  bool? updateSupportsApiKeysFromWallet(LfnJson wallet) {
    final parsed = parseSupportsApiKeysFromWallet(wallet);
    if (parsed != null) {
      _supportsApiKeys = parsed;
    }
    return parsed;
  }

  /// Determines whether the LFN server supports API keys (`provider != 'local'`
  /// and `keys != false`). Reuses [wallet] if already fetched, else queries
  /// `GET /api/wallet` once per session.
  Future<bool> checkSupportsApiKeys({
    LfnJson? wallet,
    CancelToken? cancelToken,
  }) async {
    _check(cancelToken);
    if (wallet != null) {
      final parsed = parseSupportsApiKeysFromWallet(wallet);
      final supported = parsed ?? (wallet['newApi'] is Map);
      _supportsApiKeys = supported;
      return supported;
    }
    final cached = _supportsApiKeys;
    if (cached != null) return cached;
    final pending = _supportsInFlight ??= _fetchSupportsApiKeys();
    final result = cancelToken == null
        ? await pending
        : await _awaitWithCancel(pending, cancelToken);
    _check(cancelToken);
    return result;
  }

  Future<bool> _fetchSupportsApiKeys() async {
    try {
      _checkCurrent();
      final wallet = await client.get('/api/wallet');
      _checkCurrent();
      final parsed = parseSupportsApiKeysFromWallet(wallet);
      final supported = parsed ?? (wallet['newApi'] is Map);
      _supportsApiKeys = supported;
      return supported;
    } finally {
      _supportsInFlight = null;
    }
  }

  /// Obtains or provisions a reusable `sk-...` API key for this session.
  /// Concurrent calls deduplicate on a single in-flight future.
  Future<String> getApiKey({CancelToken? cancelToken}) async {
    _check(cancelToken);
    final cached = _cachedKey;
    if (cached != null && cached.isNotEmpty) {
      return cached;
    }
    final existing = _inFlight;
    final Future<String> pending;
    if (existing != null) {
      pending = existing;
    } else {
      final capturedEpoch = _keyEpoch;
      late final Future<String> created;
      created = _loadOrProvision(capturedEpoch).whenComplete(() {
        if (identical(_inFlight, created)) {
          _inFlight = null;
        }
      });
      _inFlight = created;
      pending = created;
    }
    final key = cancelToken == null
        ? await pending
        : await _awaitWithCancel(pending, cancelToken);
    _check(cancelToken);
    return key;
  }

  /// Clears a rejected key from memory and [LfnVault] so the caller can retry
  /// once with a freshly provisioned key.
  Future<void> invalidate(String failedKey) async {
    final trimmed = failedKey.trim();
    if (trimmed.isEmpty) return;
    if (_cachedKey != null && _cachedKey != trimmed) {
      return;
    }
    _cachedKey = null;
    _keyEpoch++;
    _inFlight = null;
    final vault = _vault;
    final rev = revision;
    if (vault != null && rev != null) {
      try {
        final stored = await vault.readApiKey(accountId, rev);
        if (stored == null || stored == trimmed) {
          await vault.removeApiKey(accountId, rev);
        }
      } catch (_) {
        // Vault cleanup is best-effort; memory cache is already cleared.
      }
    }
  }

  /// Clears all in-memory state when the session closes.
  void clearMemory() {
    _cachedKey = null;
    _keyEpoch++;
    _inFlight = null;
    _supportsApiKeys = null;
    _supportsInFlight = null;
  }

  Future<String> _loadOrProvision(int capturedEpoch) async {
    _checkCurrent();
    final vault = _vault;
    final rev = revision;
    if (vault != null && rev != null) {
      try {
        final stored = await vault.readApiKey(accountId, rev);
        _checkCurrent();
        if (stored != null && _isValidKeyString(stored)) {
          if (capturedEpoch == _keyEpoch) {
            _cachedKey = stored;
          }
          return stored;
        }
      } catch (_) {
        // Fall through to remote lookup if secure storage read fails.
      }
    }

    final initial = await client.get('/api/keys');
    _checkCurrent();
    final nowSeconds = _now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final initialItems = _parseItems(initial['items']);
    var tokenId = _findMatchingTokenId(
      initialItems,
      nowSeconds,
      onlyManagedName: true,
    );

    if (tokenId == null) {
      final fallbackId = _findMatchingTokenId(
        initialItems,
        nowSeconds,
        onlyManagedName: false,
      );
      final group = _resolvePreferredGroup(initial['groups']);
      var created = false;
      try {
        await client.post(
          '/api/keys',
          data: <String, dynamic>{
            'name': managedKeyName,
            'group': group,
            'unlimitedQuota': true,
          },
        );
        created = true;
      } on LfnException catch (error) {
        if (error.status == 401 ||
            error.code == 'cancelled' ||
            error.code == 'session_changed' ||
            fallbackId == null) {
          rethrow;
        }
        // Key creation may be blocked by an account token count limit; fall
        // back to an existing valid unrestricted key.
        tokenId = fallbackId;
      }
      _checkCurrent();

      if (created) {
        final refreshed = await client.get('/api/keys');
        _checkCurrent();
        final refreshedNow = _now().toUtc().millisecondsSinceEpoch ~/ 1000;
        final refreshedItems = _parseItems(refreshed['items']);
        tokenId =
            _findMatchingTokenId(
              refreshedItems,
              refreshedNow,
              onlyManagedName: true,
            ) ??
            _findMatchingTokenId(
              refreshedItems,
              refreshedNow,
              onlyManagedName: false,
            ) ??
            fallbackId;
      }
    }

    if (tokenId == null) {
      throw const LfnException('invalid_api_key', status: 401);
    }

    final revealed = await client.post('/api/keys/$tokenId/key');
    _checkCurrent();
    final rawKey = revealed['key'];
    final key = rawKey is String ? rawKey.trim() : '';
    if (!_isValidKeyString(key)) {
      throw const LfnException('invalid_response');
    }

    if (capturedEpoch == _keyEpoch) {
      _cachedKey = key;
      if (vault != null && rev != null) {
        try {
          await vault.writeApiKey(accountId, rev, key);
        } catch (_) {
          // Keep the in-memory key usable even if disk write fails.
        }
      }
    }
    return key;
  }

  void _check(CancelToken? cancelToken) {
    if (cancelToken?.isCancelled == true) {
      throw const LfnException('cancelled');
    }
    _checkCurrent();
  }

  Future<T> _awaitWithCancel<T>(Future<T> future, CancelToken cancelToken) {
    if (cancelToken.isCancelled) {
      return Future<T>.error(const LfnException('cancelled'));
    }
    final completer = Completer<T>();
    cancelToken.whenCancel.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(const LfnException('cancelled'));
      }
    });
    future.then(
      (value) {
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    return completer.future;
  }

  static bool _isValidKeyString(String value) =>
      value.isNotEmpty && !_unsafeKeyChars.hasMatch(value);

  static List<Map<Object?, Object?>> _parseItems(Object? raw) {
    if (raw is! List) return const [];
    return [for (final item in raw) if (item is Map) item];
  }

  static int? _findMatchingTokenId(
    List<Map<Object?, Object?>> items,
    int nowSeconds, {
    required bool onlyManagedName,
  }) {
    int? bestId;
    for (final item in items) {
      if (!_isReusableToken(item, nowSeconds)) continue;
      if (onlyManagedName) {
        final name = item['name'];
        if (name is! String || name.trim() != managedKeyName) continue;
      }
      final id = _positiveInt(item['id']);
      if (id == null) continue;
      if (bestId == null || id > bestId) {
        bestId = id;
      }
    }
    return bestId;
  }

  static bool _isReusableToken(Map<Object?, Object?> item, int nowSeconds) {
    if (_positiveInt(item['id']) == null) return false;
    final status = _intValue(item['status']);
    if (status != 1) return false;

    final deletedAt = item['deleted_at'];
    if (deletedAt != null &&
        !(deletedAt is String && deletedAt.trim().isEmpty)) {
      return false;
    }

    final allowIps = item['allow_ips'];
    if (allowIps != null && !(allowIps is String && allowIps.trim().isEmpty)) {
      return false;
    }

    final expiredTime = _intValue(item['expired_time']);
    if (expiredTime == null ||
        (expiredTime != -1 &&
            expiredTime <= nowSeconds + _minExpiryLeadSeconds)) {
      return false;
    }

    final modelLimitsEnabled = item['model_limits_enabled'];
    if (modelLimitsEnabled == true || modelLimitsEnabled == 1) return false;

    final unlimited =
        item['unlimited_quota'] == true || item['unlimited_quota'] == 1;
    final remainQuota = item['remain_quota'];
    final hasQuota =
        unlimited ||
        (remainQuota is num && remainQuota.isFinite && remainQuota > 0);
    return hasQuota;
  }

  static String _resolvePreferredGroup(Object? rawGroups) {
    if (rawGroups is! List) return '';
    String? caseInsensitiveMatch;
    for (final item in rawGroups) {
      final name = item is Map ? item['name'] : null;
      if (name is! String) continue;
      final trimmed = name.trim();
      if (trimmed == 'draw') return 'draw';
      if (caseInsensitiveMatch == null && trimmed.toLowerCase() == 'draw') {
        caseInsensitiveMatch = trimmed;
      }
    }
    return caseInsensitiveMatch ?? '';
  }

  static int? _intValue(Object? value) {
    if (value is int) return value;
    if (value is num && value.isFinite && value == value.truncateToDouble()) {
      return value.toInt();
    }
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static int? _positiveInt(Object? value) {
    final parsed = _intValue(value);
    return parsed != null && parsed > 0 ? parsed : null;
  }
}
