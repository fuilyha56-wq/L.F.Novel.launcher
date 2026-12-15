import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/storage/secure_storage_service.dart';
import 'package:nai_launcher/data/services/lfn/lfn_session.dart';

Matcher code(String value) =>
    isA<LfnException>().having((e) => e.code, 'code', value);

LfnJson pricing() {
  const tiers = [
    {
      'afterImages': 0,
      'baseCny': .01,
      'totalMultiplier': 1,
      'anlasMultiplier': 1,
    },
    {
      'afterImages': 2,
      'baseCny': .015,
      'totalMultiplier': 2,
      'anlasMultiplier': 2,
    },
  ];
  return {
    'serverTime': DateTime.utc(2026, 1, 30, 16).millisecondsSinceEpoch,
    'cnyPerAff': .005,
    'fixedCosts': <String, dynamic>{},
    'policy': <String, dynamic>{
      'enabled': true,
      'strictApiBilling': true,
      'v5': tiers,
      'v45': tiers,
      'v5LimitBaseAff': 2,
      'v5BaseAff': 3,
      'v5AnlasCny': .02,
      'v45LimitBaseAff': 1,
      'v45BaseAff': 2,
      'v45AnlasCny': .02,
    },
  };
}

LfnJson balance() => {
  'aff': <String, dynamic>{
    'enabled': true,
    'balance': 200,
    'packageBalance': 1.5,
    'packageRateLimitRemaining': 1,
  },
  'dailyBilling': <String, dynamic>{
    'day': '2026-01-31',
    'counts': {'v5': 1, 'v45': 1},
  },
  'packageFreeAllowance': {'remaining': 1},
};

class MemoryStorage extends Fake implements SecureStorageService {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class TestSession extends Fake implements LfnSession {
  @override
  final LfnClient client = _LocalFixtureClient();
  @override
  final String origin = 'https://lfn.example.test';
  @override
  final String ownerId = '7';
  @override
  final String accountId = 'test-7';
  @override
  final int epoch = 1;
  @override
  final String displayName = 'Fixture';
  @override
  bool isCurrent = true;
  @override
  void checkCurrent() {
    if (!isCurrent) throw const LfnException('session_changed');
  }
}

class _LocalFixtureClient extends Fake implements LfnClient {}
