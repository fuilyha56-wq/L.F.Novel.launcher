import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_billing.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';

class _Client extends Fake implements LfnClient {
  final requested = Completer<void>();
  final wallet = Completer<LfnJson>();
  final pricing = Completer<LfnJson>();

  @override
  Future<LfnJson> get(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) {
    if (path == '/api/public/credit-pricing') return pricing.future;
    expect(path, '/api/wallet');
    requested.complete();
    return wallet.future;
  }
}

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  bool current = true;

  @override
  void checkCurrent() {
    if (!current) throw const LfnException('session_changed');
  }
}

void main() {
  late _Session session;
  late CancelToken token;

  setUp(() {
    session = _Session();
    token = CancelToken();
  });

  Stream<LfnBilling> watch() =>
      LfnBilling.watchDisplay(session, cancelToken: token);

  test(
    'leaving before the wallet returns closes the display cleanly',
    () async {
      final result = watch().toList();
      await session.client.requested.future;
      token.cancel();
      session.client.wallet.completeError(const LfnException('cancelled'));
      session.client.pricing.completeError(const LfnException('cancelled'));
      expect(await result, isEmpty);
    },
  );

  test(
    'disposal during a pending wallet request has no uncaught error',
    () async {
      final subscription = watch().listen((_) => fail('unexpected update'));
      await session.client.requested.future;
      final done = subscription.cancel();
      token.cancel();
      session.client.wallet.completeError(const LfnException('cancelled'));
      session.client.pricing.completeError(const LfnException('cancelled'));
      await done;
    },
  );

  test('cancelling after the wallet prevents a stale pricing update', () async {
    final result = watch().map((value) {
      token.cancel();
      session.current = false;
      session.client.pricing.completeError(const LfnException('cancelled'));
      return value.isPricingPending;
    }).toList();
    await session.client.requested.future;
    session.client.wallet.complete({});
    expect(await result, [true]);
  });

  test('a cancelled transaction still fails without making requests', () async {
    token.cancel();
    await expectLater(
      LfnBilling.load(session, cancelToken: token),
      throwsA(isA<LfnException>().having((e) => e.code, 'code', 'cancelled')),
    );
    expect(session.client.requested.isCompleted, isFalse);
  });

  for (final error in const [
    LfnException('cancelled'),
    LfnException('network'),
    LfnException('http_error', status: 401),
    LfnException('session_changed'),
  ]) {
    test('keeps wallet error ${error.code} for an active display', () async {
      final done = expectLater(watch().toList(), throwsA(same(error)));
      await session.client.requested.future;
      session.client.wallet.completeError(error);
      session.client.pricing.complete({});
      await done;
    });
  }
}
