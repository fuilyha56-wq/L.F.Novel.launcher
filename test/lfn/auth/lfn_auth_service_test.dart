import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/services/lfn/auth/lfn_auth_policy.dart';
import 'package:lfn_launcher/data/services/lfn/auth/lfn_auth_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';

import 'auth_test_support.dart';

void main() {
  test(
    'policy gates registration separately from existing sign-in methods',
    () {
      for (final flag in [
        'registrationEnabled',
        'passwordRegistrationEnabled',
      ]) {
        final data = options(changes: {flag: false});
        expect(LfnAuthPolicy.fromJson(data).methods, [
          LfnAuthMethod.password,
          LfnAuthMethod.token,
        ]);
      }
      final local = LfnAuthPolicy.fromJson(
        options(
          provider: 'local',
          changes: {'emailRegistrationEnabled': false},
        ),
      );
      expect(local.methods, [LfnAuthMethod.password, LfnAuthMethod.invite]);
      final newApi = LfnAuthPolicy.fromJson(
        options(
          changes: {
            'passwordLoginEnabled': false,
            'inviteRegistrationEnabled': false,
          },
        ),
      );
      expect(newApi.methods, [LfnAuthMethod.token, LfnAuthMethod.email]);
      expect(() => LfnAuthPolicy.fromJson({}), throwsA(LfnAuthIssue.policy));
      expect(
        () => LfnAuthPolicy.fromJson(options(provider: 'unknown')),
        throwsA(LfnAuthIssue.policy),
      );
    },
  );

  test(
    'registration enforces provider-specific lengths and allowed symbols',
    () {
      for (final provider in ['local', 'newapi']) {
        final policy = LfnAuthPolicy.fromJson(options(provider: provider));
        final max = provider == 'local' ? 32 : 20;
        final invalid = provider == 'local'
            ? LfnAuthIssue.localUsername
            : LfnAuthIssue.newApiUsername;
        policy.validateRegistration('a-._0', 'p' * 8);
        policy.validateRegistration('n' * max, 'p' * 64);
        for (final name in ['ab', 'has space', 'n' * (max + 1)]) {
          expect(
            () => policy.validateRegistration(name, 'p' * 8),
            throwsA(invalid),
          );
        }
        for (final size in [7, 65]) {
          expect(
            () => policy.validateRegistration('user', 'p' * size),
            throwsA(LfnAuthIssue.newPassword),
          );
        }
      }
    },
  );

  test(
    'domain restriction requires email even for invite; aliases rejected',
    () {
      final policy = LfnAuthPolicy.fromJson(
        options(
          changes: {
            'requireEmailVerification': false,
            'emailDomainRestrictionEnabled': true,
            'blockEmailAliases': true,
          },
        ),
      );
      Map<String, String> fields(String address) => policy.registrationFields(
        LfnAuthMethod.invite,
        email: address,
        inviteCode: 'TEST',
      );
      expect(fields(' A@EXAMPLE.ORG ')['email'], 'a@example.org');
      for (final email in [
        'a+b@example.org',
        'a.b@gmail.com',
        'a@googlemail.com',
      ]) {
        expect(() => fields(email), throwsA(LfnAuthIssue.alias));
      }
      expect(() => fields(''), throwsA(LfnAuthIssue.email));
      expect(() => fields('a@other.example'), throwsA(LfnAuthIssue.domain));
    },
  );

  group('isolated LFN HTTP client with local response adapter', () {
    late _Adapter http;
    late LfnAuthService service;
    late LfnAuthPolicy policy;
    setUp(() {
      http = _Adapter();
      service = LfnAuthService(LfnClient(testSite, adapter: http));
      policy = LfnAuthPolicy.fromJson(options());
    });
    tearDown(() => service.client.close());

    test(
      'password and 2FA use one attempt; wrong code allows recovery code',
      () async {
        http.replies.addAll([
          _reply(options()),
          _reply({
            'twoFactorRequired': true,
          }, cookie: 'lfn_2fa=fixture; Max-Age=300; Secure; Path=/'),
          _reply({'message': 'invalid'}, status: 401),
          _reply(
            signedIn,
            cookie: 'lfn_session=fixture; Max-Age=60; Secure; Path=/',
          ),
        ]);
        final result = await service.signIn(
          await service.loadPolicy(),
          username: ' Example ',
          password: ' dummy ',
          remember: true,
        );
        expect(result.needsSecondFactor, isTrue);
        expect(service.client.hasSession, isFalse);
        await expectLater(
          service.verify('abc!'),
          throwsA(LfnAuthIssue.secondFactor),
        );
        await expectLater(
          service.verify('123 456'),
          throwsA(LfnAuthIssue.secondFactor),
        );
        expect((await service.verify('AB-CD 123')).signedIn, isTrue);
        expect(service.client.hasSession, isTrue);
        expect(http.requests.map((r) => '${r.method} ${r.uri.path}'), [
          'GET /api/auth/policy',
          'POST /api/auth/login',
          'POST /api/auth/2fa',
          'POST /api/auth/2fa',
        ]);
        expect(http.requests[1].headers['Cookie'], isNull);
        expect(http.requests[1].data, {
          'username': 'Example',
          'password': ' dummy ',
          'remember': true,
        });
        expect(http.requests[2].data, {'code': '123456'});
        expect(http.requests[3].data, {'code': 'AB-CD123'});
        for (final request in http.requests.skip(2)) {
          expect(request.headers['Cookie'], 'lfn_2fa=fixture');
          expect(request.uri.origin, testSite);
        }
      },
    );

    test(
      'system token goes only in token exchange JSON, never a header',
      () async {
        Future<LfnAuthResult> exchange(String value) =>
            service.exchangeToken(policy, token: value, remember: false);
        for (final token in [
          'lfn_session=x',
          'lfn_2fa=x',
          'Cookie: x',
          'x; y',
          'pst-dummy',
          'sk-dummy',
          'eyJdummy.test.test',
          'a b',
          'x' * 2049,
        ]) {
          await expectLater(exchange(token), throwsA(LfnAuthIssue.token));
        }
        await expectLater(
          service.exchangeToken(
            LfnAuthPolicy.fromJson(options(provider: 'local')),
            token: 'test',
            remember: false,
          ),
          throwsA(LfnAuthIssue.disabled),
        );
        http.replies.add(_reply(signedIn));
        expect((await exchange('Bearer test-only')).signedIn, isTrue);
        final request = http.requests.single;
        expect(request.uri.path, '/api/auth/token');
        expect(request.data, {'token': 'test-only', 'remember': false});
        expect(request.headers['Authorization'], isNull);
        expect(request.headers['Cookie'], isNull);
      },
    );

    test(
      'email verification and registration require the same invitation',
      () async {
        policy = LfnAuthPolicy.fromJson(
          options(changes: {'requireInviteCode': true}),
        );
        http.replies.addAll([
          _reply({'success': true}),
          _reply({
            'success': true,
            'signedIn': false,
            'referralApplied': false,
          }),
        ]);
        Future<void> send(String invite) => service.sendEmailCode(
          policy,
          LfnAuthMethod.email,
          email: ' TEST@EXAMPLE.ORG ',
          inviteCode: invite,
        );
        await expectLater(send(''), throwsA(LfnAuthIssue.invite));
        await expectLater(send('x' * 33), throwsA(LfnAuthIssue.invite));
        await send(' TEST ');
        final result = await service.register(
          policy,
          LfnAuthMethod.email,
          username: 'test',
          password: 'test-only',
          email: 'test@example.org',
          inviteCode: 'TEST',
          verificationCode: ' 1234 ',
          remember: true,
        );
        expect(result.created, isTrue);
        expect(result.signedIn, isFalse);
        expect(result.needsSecondFactor, isFalse);
        expect(result.referralApplied, isFalse);
        expect(http.requests.map((r) => '${r.method} ${r.uri.path}'), [
          'PUT /api/auth/register',
          'POST /api/auth/register',
        ]);
        const shared = {
          'method': 'email',
          'email': 'test@example.org',
          'inviteCode': 'TEST',
        };
        expect(http.requests.first.data, shared);
        expect(http.requests.last.data, {
          ...shared,
          'username': 'test',
          'password': 'test-only',
          'verificationCode': '1234',
          'remember': true,
        });
      },
    );

    test(
      'invite-only registration omits hidden fields and preserves reward',
      () async {
        policy = LfnAuthPolicy.fromJson(
          options(changes: {'requireEmailVerification': false}),
        );
        await expectLater(
          service.sendEmailCode(
            policy,
            LfnAuthMethod.invite,
            email: 'a@example.org',
            inviteCode: 'TEST',
          ),
          throwsA(LfnAuthIssue.disabled),
        );
        http.replies.add(
          _reply({
            'success': true,
            'signedIn': true,
            'referralApplied': true,
            'referralReward': 2,
          }),
        );
        final result = await service.register(
          policy,
          LfnAuthMethod.invite,
          username: 'test',
          password: 'test-only',
          email: 'hidden@example.org',
          inviteCode: 'TEST',
          verificationCode: 'hidden',
          remember: false,
        );
        expect(result.signedIn, isTrue);
        expect(result.referralReward, 2);
        expect(http.requests.single.data, {
          'method': 'invite',
          'inviteCode': 'TEST',
          'username': 'test',
          'password': 'test-only',
          'remember': false,
        });
      },
    );
  });
}

ResponseBody _reply(
  Map<String, dynamic> body, {
  int status = 200,
  String? cookie,
}) => ResponseBody.fromString(
  jsonEncode(body),
  status,
  headers: {
    'content-type': ['application/json'],
    if (cookie != null) 'set-cookie': [cookie],
  },
);

class _Adapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  final replies = <ResponseBody>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return replies.removeAt(0);
  }

  @override
  void close({bool force = false}) {}
}
