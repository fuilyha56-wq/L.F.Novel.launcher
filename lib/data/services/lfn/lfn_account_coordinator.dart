import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../../core/network/nai_api_endpoint_service.dart';
import '../../../core/storage/secure_storage_service.dart';
import '../../models/auth/saved_account.dart';
import '../account_manager_provider.dart';
import '../legacy_auth_snapshot.dart';
import 'lfn_client.dart';

/// All exchanges are completed before the active transport is changed. The
/// public profile points at one credential revision, never an in-place update.
class LfnAccountCoordinator {
  LfnAccountCoordinator(this.ref);
  final Ref ref;
  static const activeKey = 'lfn.activeAccount';
  static int _epoch = 0;
  bool _busy = false;
  bool get busy => _busy;
  int _generation = 0;
  LfnSession? _current;
  String? _revision;

  void invalidate() {
    _generation++;
    _current?.close();
    _current = null;
    _revision = null;
  }

  void _check(int captured) {
    if (!ref.mounted || captured != _generation) {
      throw const LfnException('session_changed');
    }
  }

  /// Used both for a newly exchanged login and a saved account. A failed
  /// attempt owns and closes its own client, not the previous session's.
  Future<void> activate({
    LfnClient? exchanged,
    SavedAccount? stored,
    Duration? identityTimeout,
    required bool addOnly,
    required void Function(LfnSession session) commit,
    required void Function(LfnSession session) expire,
  }) async {
    if (_busy) throw const LfnException('busy');
    _busy = true;
    final captured = _generation;
    LfnClient? client = exchanged;
    var transferred = false;
    try {
      final accounts = ref.read(accountManagerNotifierProvider.notifier);
      final storage = ref.read(secureStorageServiceProvider);
      final vault = LfnVault(storage);
      await accounts.whenLoaded;
      _check(captured);
      final before = ref.read(accountManagerNotifierProvider);
      if (before.error != null) {
        throw const LfnException('accounts_unavailable');
      }
      if (stored != null) {
        if (!stored.isLfn ||
            stored.lfnRevision == null ||
            stored.lfnOwnerId == null ||
            stored.lfnOrigin == null ||
            !before.accounts.contains(stored)) {
          throw const LfnException('expired', status: 401);
        }
        client = await vault.restore(
          stored.id,
          stored.lfnOwnerId!,
          stored.lfnOrigin!,
          stored.lfnRevision!,
        );
        _check(captured);
      }
      if (client == null) throw const LfnException('invalid_session');
      // 仅限时身份探测。超时进入 finally 关闭本次客户端，任何迟到结果都无法发布会话。
      final request = client.identity();
      final identity = identityTimeout == null
          ? await request
          : await request.timeout(
              identityTimeout,
              onTimeout: () => throw const LfnException('timeout'),
            );
      _check(captured);
      final origin = client.origin;
      final previous = before.accounts
          .where(
            (a) =>
                a.isLfn &&
                a.lfnOrigin == origin &&
                a.lfnOwnerId == identity.ownerId,
          )
          .firstOrNull;
      if (stored != null && previous?.id != stored.id) {
        throw const LfnException('owner_mismatch');
      }
      final activateNow =
          !addOnly || previous != null && previous.id == _current?.accountId;
      final profile =
          previous ??
          SavedAccount.create(
            email: 'LFN #${identity.ownerId} · ${Uri.parse(origin).authority}',
            nickname: identity.name,
            accountType: AccountType.lfn,
            isDefault: before.accounts.isEmpty,
          );
      final revision = stored?.lfnRevision ?? const Uuid().v4();
      final updated = profile.copyWith(
        lfnOrigin: origin,
        lfnOwnerId: identity.ownerId,
        lfnRevision: revision,
        lastUsedAt: activateNow
            ? DateTime.now()
            : profile.lastUsedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
      );
      if (stored == null) {
        await vault.save(profile.id, identity.ownerId, revision, client);
      }
      var wroteProfile = false;
      try {
        _check(captured);
        await accounts.saveLfn(
          updated,
          expectedRevision: previous?.lfnRevision,
        );
        wroteProfile = true;
        _check(captured);
        if (activateNow) {
          await _publish(captured, updated, client, storage, commit, expire);
          transferred = true;
        }
      } catch (_) {
        try {
          if (wroteProfile && ref.mounted) {
            await accounts.rollbackLfn(updated, previous);
          }
        } finally {
          if (stored == null) await _forget(vault, profile.id, revision);
        }
        rethrow;
      }
      final oldRevision = previous?.lfnRevision;
      if (oldRevision != null && oldRevision != revision) {
        await _forget(vault, profile.id, oldRevision);
      }
    } finally {
      if (!transferred) client?.close();
      _busy = false;
    }
  }

  Future<void> _publish(
    int captured,
    SavedAccount profile,
    LfnClient client,
    SecureStorageService storage,
    void Function(LfnSession) commit,
    void Function(LfnSession) expire,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    _check(captured);
    if (!client.hasSession) throw const LfnException('expired', status: 401);
    final old = prefs.getString(activeKey);
    final endpoints = ref.read(naiApiEndpointServiceProvider);
    final endpoint = endpoints.current;
    final legacy = await LegacyAuthSnapshot.capture(storage);
    _check(captured);
    var clearing = false;
    try {
      if (!await prefs.setString(activeKey, profile.id)) {
        throw const LfnException('activation_failed');
      }
      _check(captured);
      clearing = true;
      await storage.clearAuth();
      _check(captured);
      if (!client.hasSession) throw const LfnException('expired', status: 401);
      if (!ref
          .read(accountManagerNotifierProvider)
          .accounts
          .contains(profile)) {
        throw const LfnException('session_changed');
      }
      late final LfnSession session;
      session = LfnSession(
        accountId: profile.id,
        ownerId: profile.lfnOwnerId!,
        displayName: profile.displayName,
        epoch: ++_epoch,
        client: client,
        revision: profile.lfnRevision,
        vault: LfnVault(storage),
        onExpired: () {
          if (ref.mounted && identical(_current, session)) expire(session);
        },
      );
      final prior = _current;
      final priorRevision = _revision;
      endpoints.resetToOfficial();
      _current = session;
      _revision = profile.lfnRevision;
      try {
        commit(session);
      } catch (_) {
        _current = prior;
        _revision = priorRevision;
        endpoints.setCurrent(endpoint);
        rethrow;
      }
      prior?.close();
    } catch (_) {
      // An explicit logout owns the tombstone and any pending disk clear.
      if (captured == _generation && prefs.getString(activeKey) == profile.id) {
        try {
          if (clearing) await legacy.restore(storage, cleared: true);
        } finally {
          if (captured == _generation &&
              prefs.getString(activeKey) == profile.id) {
            if (old == null) {
              await prefs.remove(activeKey);
            } else {
              await prefs.setString(activeKey, old);
            }
          }
        }
      }
      rethrow;
    }
  }

  Future<void> _forget(LfnVault vault, String id, String revision) async {
    try {
      await vault.remove(id, revision);
    } catch (_) {
      // A retired revision is never selected again, even after a restart.
    }
  }

  Future<void> logout({required bool revoke}) async {
    final session = _current;
    final revision = _revision;
    final storage = ref.read(secureStorageServiceProvider);
    final vault = LfnVault(storage);
    if (revoke && session != null) unawaited(session.client.revoke());
    invalidate();
    try {
      final prefs = await SharedPreferences.getInstance();
      // A signed-out tombstone prevents fallback to an unrelated saved account.
      await prefs.setString(activeKey, '');
    } finally {
      if (session != null && revision != null) {
        await _forget(vault, session.accountId, revision);
      }
    }
  }
}
