import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nai_launcher/data/services/lfn/auth/lfn_auth_policy.dart';
import 'package:nai_launcher/data/services/lfn/lfn_session.dart';
import 'package:nai_launcher/presentation/widgets/auth/lfn_auth_controller.dart';

import 'auth_test_support.dart';

void main() {
  late List<LfnClient> candidates;
  late List<LfnClient> accepted;
  late LfnAuthController form;

  setUp(() {
    candidates = [policyClient()];
    accepted = [];
    form = LfnAuthController(
      newClient: (_) => candidates.removeAt(0),
      accept: (client, remember) async => accepted.add(client),
      onReferral: (_) {},
    );
    form.origin.text = testSite;
  });
  tearDown(() => form.dispose());

  Future<void> enterChallenge(MockAuthClient client) async {
    candidates.add(client);
    when(
      () => client.post('/api/auth/login', data: any(named: 'data')),
    ).thenAnswer((_) async => {'twoFactorRequired': true});
    await form.loadPolicy();
    form.username.text = 'test';
    form.password.text = 'test-only';
    expect(await form.submit(), isFalse);
    expect(form.inChallenge, isTrue);
    expect(form.password.text, isEmpty);
    expect(accepted, isEmpty);
  }

  test('origin edits invalidate even late policy responses', () async {
    final first = candidates.single;
    final pending = Completer<Map<String, dynamic>>();
    when(() => first.get('/api/auth/policy')).thenAnswer((_) => pending.future);
    final old = form.loadPolicy();
    form.origin.text = 'https://new.example.invalid/';
    form.changeOrigin(form.origin.text);
    candidates.add(policyClient(options(provider: 'local')));
    await form.loadPolicy();
    pending.complete(options());
    await old;
    expect(form.origin.text, 'https://new.example.invalid');
    expect(form.policy!.methods, isNot(contains(LfnAuthMethod.token)));
    verify(() => first.close()).called(1);
  });

  test('an invalid origin makes no request', () async {
    form.origin.text = 'https://auth.example.invalid/not-root';
    await form.loadPolicy();
    expect(form.issue, LfnAuthIssue.origin);
    expect(candidates, hasLength(1));
  });

  test(
    'duplicate submit ignored and outgoing forms never accept late sign-ins',
    () async {
      final client = MockAuthClient();
      final pending = Completer<Map<String, dynamic>>();
      candidates.add(client);
      when(
        () => client.post('/api/auth/login', data: any(named: 'data')),
      ).thenAnswer((_) => pending.future);
      await form.loadPolicy();
      form.username.text = 'test';
      form.password.text = 'test-only';
      final result = form.submit();
      expect(await form.submit(), isFalse);
      form.abandon();
      pending.complete(signedIn);
      expect(await result, isFalse);
      expect(accepted, isEmpty);
      verify(
        () => client.post('/api/auth/login', data: any(named: 'data')),
      ).called(1);
      verify(() => client.close()).called(1);
    },
  );

  test(
    'explicit challenge expiry returns to password login and closes once',
    () async {
      final client = MockAuthClient();
      await enterChallenge(client);
      when(
        () => client.post('/api/auth/2fa', data: any(named: 'data')),
      ).thenThrow(
        const LfnException(
          'http_error',
          status: 401,
          body: {'message': '两步验证会话已过期，请重新登录'},
        ),
      );
      form.secondFactor.text = '123456';
      expect(await form.submit(), isFalse);
      expect(form.issue, LfnAuthIssue.expired);
      expect(form.inChallenge, isFalse);
      expect(form.secondFactor.text, isEmpty);
      expect(form.method, LfnAuthMethod.password);
      verify(() => client.close()).called(1);
    },
  );

  testWidgets('challenge expires automatically and releases its client', (
    tester,
  ) async {
    final client = MockAuthClient();
    await enterChallenge(client);
    await tester.pump(const Duration(minutes: 5));
    expect(form.issue, LfnAuthIssue.expired);
    expect(form.inChallenge, isFalse);
    verify(() => client.close()).called(1);
  });

  testWidgets(
    '429 honors Retry-After, 409 is distinct, retry uses the same challenge',
    (tester) async {
      final client = MockAuthClient();
      await enterChallenge(client);
      final failures = [
        const LfnException('http_error', status: 429, retryAfter: 12),
        const LfnException('http_error', status: 409),
        const LfnException('http_error', status: 401),
      ];
      when(
        () => client.post('/api/auth/2fa', data: any(named: 'data')),
      ).thenAnswer((_) async {
        if (failures.isNotEmpty) throw failures.removeAt(0);
        return signedIn;
      });
      Future<bool> verifyCode() {
        form.secondFactor.text = 'AA-BB-123';
        return form.submit();
      }

      expect(await verifyCode(), isFalse);
      expect(form.issue, LfnAuthIssue.retry);
      await tester.pump(const Duration(seconds: 11));
      expect(form.retrySeconds, 1);
      expect(await verifyCode(), isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(await verifyCode(), isFalse);
      expect(form.issue, LfnAuthIssue.limit);
      expect(await verifyCode(), isFalse);
      expect(form.issue, LfnAuthIssue.secondFactor);
      expect(await verifyCode(), isTrue);
      expect(accepted, [client]);
      expect(form.secondFactor.text, isEmpty);
      verifyNever(() => client.close());
    },
  );

  test('cancelling a challenge closes its temporary client', () async {
    final client = MockAuthClient();
    await enterChallenge(client);
    form.secondFactor.text = '123456';
    form.cancelChallenge();
    expect(form.inChallenge, isFalse);
    expect(form.secondFactor.text, isEmpty);
    verify(() => client.close()).called(1);
  });

  test(
    'registered but not signed in moves to sign-in and clears registration inputs',
    () async {
      final client = MockAuthClient();
      candidates.add(client);
      when(
        () => client.post('/api/auth/register', data: any(named: 'data')),
      ).thenAnswer((_) async => {'success': true, 'signedIn': false});
      await form.loadPolicy();
      form.select(LfnAuthMethod.email);
      form.username.text = 'test';
      form.password.text = 'test-only';
      form.email.text = 'test@example.org';
      form.emailCode.text = '123456';
      expect(await form.submit(), isFalse);
      expect(form.registered, isTrue);
      expect(form.method, LfnAuthMethod.password);
      expect(form.password.text, isEmpty);
      expect(form.emailCode.text, isEmpty);
      expect(accepted, isEmpty);
      verify(() => client.close()).called(1);
      verify(
        () => client.post('/api/auth/register', data: any(named: 'data')),
      ).called(1);
    },
  );
}
