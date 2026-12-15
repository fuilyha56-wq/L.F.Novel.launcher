import '../../core/storage/secure_storage_service.dart';

/// Short-lived rollback state for a launcher account switch, never persisted
/// outside the existing secure storage entries or included in diagnostics.
final class LegacyAuthSnapshot {
  const LegacyAuthSnapshot._(this._token, this._expiry, this._email);
  final String? _token;
  final DateTime? _expiry;
  final String? _email;

  static Future<LegacyAuthSnapshot> capture(
    SecureStorageService storage,
  ) async {
    final token = await storage.getAccessToken();
    if (token == null || token.isEmpty) {
      return const LegacyAuthSnapshot._(null, null, null);
    }
    final expiry = await storage.getTokenExpiry();
    final email = await storage.getUserEmail();
    if (token != await storage.getAccessToken()) {
      throw StateError('Account changed during activation');
    }
    return LegacyAuthSnapshot._(token, expiry, email);
  }

  Future<void> restore(
    SecureStorageService storage, {
    bool cleared = false,
  }) async {
    final token = _token;
    if (token == null) {
      if (!cleared) await storage.clearAuth();
      return;
    }
    await storage.saveAuth(
      accessToken: token,
      expiry: _expiry ?? DateTime.fromMillisecondsSinceEpoch(0),
      email: _email ?? '',
    );
  }
}
