import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/data/models/auth/saved_account.dart';
import 'package:lfn_launcher/data/services/account_manager_provider.dart';
import 'package:lfn_launcher/data/services/auth_provider.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/auth_mode_provider.dart';
import 'package:lfn_launcher/presentation/widgets/auth/lfn_auth_form.dart';
import 'package:lfn_launcher/presentation/widgets/auth/login_form_container.dart';
import 'package:lfn_launcher/presentation/widgets/settings/lfn_account_entry.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auth_test_support.dart';

class _Auth extends AuthNotifier {
  final accepted = <({LfnClient client, bool addOnly, bool remember})>[];
  final switched = <SavedAccount>[];

  @override
  Future<bool> switchLfn(SavedAccount account, {bool startup = false}) async {
    switched.add(account);
    return true;
  }

  @override
  AuthState build() => const AuthState(status: AuthStatus.unauthenticated);

  @override
  Future<void> acceptLfn(
    LfnClient client, {
    required bool addOnly,
    required bool remember,
  }) async {
    accepted.add((client: client, addOnly: addOnly, remember: remember));
  }
}

final _lfnAccount = SavedAccount(
  id: 'lfn-saved',
  email: 'LFN #42 · auth.example.invalid',
  nickname: 'Saved LFN',
  accountType: AccountType.lfn,
  createdAt: DateTime(2026),
  lfnOrigin: testSite,
  lfnOwnerId: '42',
);

class _Accounts extends AccountManagerNotifier {
  _Accounts(this.hasSavedLfn);
  final bool hasSavedLfn;

  @override
  AccountManagerState build() => AccountManagerState(
    accounts: [
      SavedAccount(id: 'token', email: 'Other site', createdAt: DateTime(2026)),
      if (hasSavedLfn) _lfnAccount,
    ],
  );

  void publish() => state = AccountManagerState(accounts: [_lfnAccount]);
}

Finder _key(String id) => find.byKey(Key(id));
Finder _field(String id) =>
    find.descendant(of: _key(id), matching: find.byType(TextField));

Future<void> _tap(WidgetTester tester, String id) async {
  final target = _key(id);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget, reason: id);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _input(WidgetTester tester, String id, String text) async {
  await tester.ensureVisible(_key(id));
  await tester.enterText(_field(id), text);
  await tester.pumpAndSettle();
}

Future<void> _pump(
  WidgetTester tester, {
  required List<MockAuthClient> clients,
  _Auth? auth,
  bool addOnly = false,
  VoidCallback? onSuccess,
  bool container = false,
  double scale = 1,
}) async {
  final notifier = auth ?? _Auth();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        authNotifierProvider.overrideWith(() => notifier),
        lfnAuthClientFactoryProvider.overrideWithValue(
          (_) => clients.removeAt(0),
        ),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              padding: const EdgeInsets.only(top: 20, bottom: 12),
              viewInsets: const EdgeInsets.only(bottom: 80),
              disableAnimations: true,
            ),
            child: Scaffold(
              body: SafeArea(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(12),
                  child: container
                      ? LoginFormContainer(
                          addOnly: addOnly,
                          onLoginSuccess: onSuccess,
                        )
                      : LfnAuthForm(addOnly: addOnly, onSuccess: onSuccess),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (container) {
    expect(_key('token_form'), findsOneWidget);
    await _tap(tester, 'auth_mode_lfn');
    expect(_key('lfn_form'), findsOneWidget);
  }
  if (LfnClient.defaultOrigin.isEmpty) {
    await _input(tester, 'lfn_origin', testSite);
    await _tap(tester, 'lfn_load_policy');
  }
}

EditableText _editor(WidgetTester tester, String id) =>
    tester.widget<EditableText>(
      find.descendant(of: _key(id), matching: find.byType(EditableText)),
    );

void _plain(WidgetTester tester, String id) {
  expect(_editor(tester, id).obscureText, isFalse, reason: id);
  expect(
    tester.widget<TextField>(_field(id)).decoration!.suffixIcon,
    isNull,
    reason: id,
  );
}

Future<void> _toggle(WidgetTester tester, String id) async {
  final button = find.descendant(
    of: _key(id),
    matching: find.byType(IconButton),
  );
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final saved in [false, true]) {
    testWidgets(
      'LFN entry reuses the current channel selection, saved=$saved',
      (tester) async {
        final auth = _Auth();
        final accounts = _Accounts(saved);
        final sites = <String>[];
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authNotifierProvider.overrideWith(() => auth),
              accountManagerNotifierProvider.overrideWith(() => accounts),
              lfnAuthClientFactoryProvider.overrideWithValue((origin) {
                sites.add(origin);
                return policyClient();
              }),
            ],
            child: MaterialApp(
              locale: const Locale('en'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => TextButton(
                    key: const Key('entry'),
                    onPressed: () => showLfnAccountEntry(context),
                    child: Text(ref.watch(authModeProvider).name),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final scope = ProviderScope.containerOf(
          tester.element(_key('entry')),
          listen: false,
        );
        scope
            .read(authModeNotifierProvider.notifier)
            .switchMode(AuthMode.thirdParty);
        await tester.pumpAndSettle();
        await _tap(tester, 'entry');
        expect(find.text('Other site'), findsNothing);
        if (saved) {
          expect(sites, isEmpty);
          expect(_key('lfn_form'), findsNothing);
          await _tap(tester, 'lfn-switch-lfn-saved');
          expect(auth.switched, [_lfnAccount]);
          expect(_key('lfn-account-entry'), findsNothing);
          expect(sites, isEmpty);
          await _tap(tester, 'entry');
          await _tap(tester, 'lfn-entry-add');
        }
        expect(_key('auth_mode_switcher'), findsNothing);
        expect(_key('lfn_form'), findsOneWidget);
        expect(scope.read(authModeProvider), AuthMode.thirdParty);
        if (LfnClient.defaultOrigin.isNotEmpty) {
          expect(sites, [LfnClient.normalizeOrigin(LfnClient.defaultOrigin)]);
          await _input(tester, 'lfn_username', 'draft');
          accounts.publish();
          await tester.pumpAndSettle();
          expect(_editor(tester, 'lfn_username').controller.text, 'draft');
        }
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(scope.read(authModeProvider), AuthMode.thirdParty);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('LFN preset loads once, keeps drafts and permits custom sites', (
    tester,
  ) async {
    final original = policyClient();
    final custom = policyClient(
      options(changes: {'passwordLoginEnabled': false}),
    );
    await _pump(tester, clients: [original, custom], container: true);
    expect(_key('lfn_username'), findsOneWidget);
    expect(_key('lfn_load_policy'), findsNothing);
    if (LfnClient.defaultOrigin.isNotEmpty) {
      expect(_key('lfn_origin'), findsNothing);
      await _tap(tester, 'lfn_edit_origin');
    }
    await _input(tester, 'lfn_username', 'saved-draft');
    await _tap(tester, 'lfn_edit_origin');
    expect(_key('lfn_origin'), findsNothing);
    expect(_editor(tester, 'lfn_username').controller.text, 'saved-draft');
    await _tap(tester, 'lfn_edit_origin');
    verify(() => original.get('/api/auth/policy')).called(1);
    await _input(tester, 'lfn_origin', 'https://other.example.invalid');
    expect(_key('lfn_submit'), findsNothing);
    await _tap(tester, 'lfn_load_policy');
    verify(() => custom.get('/api/auth/policy')).called(1);
    expect(_key('lfn_mode_password'), findsNothing);
    expect(_key('lfn_token'), findsOneWidget);
    await _tap(tester, 'auth_mode_token');
    expect(_key('token_form'), findsOneWidget);
    expect(_key('lfn_form'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed LFN site lookup can retry without changing the site', (
    tester,
  ) async {
    final failed = MockAuthClient();
    when(
      () => failed.get('/api/auth/policy'),
    ).thenThrow(const LfnException('http_error', status: 503));
    await _pump(tester, clients: [failed, policyClient()]);
    expect(_key('lfn_auth_issue'), findsOneWidget);
    expect(_key('lfn_submit'), findsNothing);
    await _tap(tester, 'lfn_load_policy');
    expect(_key('lfn_auth_issue'), findsNothing);
    expect(_key('lfn_load_policy'), findsNothing);
    expect(_key('lfn_submit'), findsOneWidget);
  });

  for (final addOnly in [false, true]) {
    testWidgets(
      'only credentials have a visibility toggle; method switches re-mask, addOnly=$addOnly',
      (tester) async {
        await _pump(
          tester,
          clients: [policyClient()],
          addOnly: addOnly,
          container: true,
        );
        if (LfnClient.defaultOrigin.isNotEmpty) {
          await _tap(tester, 'lfn_edit_origin');
        }
        _plain(tester, 'lfn_origin');
        expect(_editor(tester, 'lfn_origin').keyboardType, TextInputType.url);
        await _input(tester, 'lfn_username', 'my-name');
        _plain(tester, 'lfn_username');
        expect(
          _editor(tester, 'lfn_username').autofillHints,
          contains(AutofillHints.username),
        );
        await _input(tester, 'lfn_password', 'test-pass');
        expect(_editor(tester, 'lfn_password').obscureText, isTrue);
        await _toggle(tester, 'lfn_password');
        expect(_editor(tester, 'lfn_password').obscureText, isFalse);
        expect(_editor(tester, 'lfn_password').controller.text, 'test-pass');
        await _tap(tester, 'lfn_mode_invite');
        for (final id in [
          'lfn_username',
          'lfn_email',
          'lfn_invite',
          'lfn_email_code',
        ]) {
          _plain(tester, id);
        }
        expect(_editor(tester, 'lfn_password').obscureText, isTrue);
        expect(
          _editor(tester, 'lfn_password').autofillHints,
          contains(AutofillHints.newPassword),
        );
        expect(
          _editor(tester, 'lfn_email').keyboardType,
          TextInputType.emailAddress,
        );
        expect(
          _editor(tester, 'lfn_email_code').autofillHints,
          contains(AutofillHints.oneTimeCode),
        );
        await _tap(tester, 'lfn_mode_token');
        await _input(tester, 'lfn_token', 'demo-token');
        expect(_editor(tester, 'lfn_token').obscureText, isTrue);
        await _toggle(tester, 'lfn_token');
        expect(_editor(tester, 'lfn_token').obscureText, isFalse);
        expect(
          _editor(tester, 'lfn_token').enableIMEPersonalizedLearning,
          isFalse,
        );
        await _toggle(tester, 'lfn_token');
        expect(_editor(tester, 'lfn_token').obscureText, isTrue);
      },
    );
    testWidgets(
      'login container passes intent and success after 2FA: addOnly=$addOnly',
      (tester) async {
        final auth = _Auth();
        final client = MockAuthClient();
        var successes = 0;
        when(
          () => client.post('/api/auth/login', data: any(named: 'data')),
        ).thenAnswer((_) async => {'twoFactorRequired': true});
        when(
          () => client.post('/api/auth/2fa', data: any(named: 'data')),
        ).thenAnswer((_) async => signedIn);
        await _pump(
          tester,
          clients: [policyClient(), client],
          auth: auth,
          addOnly: addOnly,
          container: true,
          onSuccess: () => successes++,
        );
        await _input(tester, 'lfn_username', 'test');
        await _input(tester, 'lfn_password', 'test-only');
        await _tap(tester, 'lfn_remember');
        await _tap(tester, 'lfn_submit');
        expect(_key('lfn_second_factor'), findsOneWidget);
        expect(_key('lfn_password'), findsNothing);
        expect(_key('lfn_mode_token'), findsNothing);
        expect(auth.accepted, isEmpty);
        expect(successes, 0);
        await _input(tester, 'lfn_second_factor', '1234-ABCD');
        _plain(tester, 'lfn_second_factor');
        expect(
          _editor(tester, 'lfn_second_factor').controller.text,
          '1234-ABCD',
        );
        await _tap(tester, 'lfn_submit');
        expect(auth.accepted.single.client, same(client));
        expect(auth.accepted.single.addOnly, addOnly);
        expect(auth.accepted.single.remember, isTrue);
        expect(successes, 1);
        verifyNever(() => client.close());
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'registration sends email, shows cooldown and returns to login without accepting',
    (tester) async {
      final auth = _Auth();
      final mail = MockAuthClient();
      final registration = MockAuthClient();
      when(
        () => mail.put('/api/auth/register', data: any(named: 'data')),
      ).thenAnswer((_) async => {'success': true});
      when(
        () => registration.post('/api/auth/register', data: any(named: 'data')),
      ).thenAnswer((_) async => {'success': true, 'signedIn': false});
      await _pump(
        tester,
        clients: [policyClient(), mail, registration],
        auth: auth,
      );
      await _tap(tester, 'lfn_mode_invite');
      await _input(tester, 'lfn_username', 'user');
      await _input(tester, 'lfn_password', 'test-only');
      await _input(tester, 'lfn_invite', 'TEST');
      await _input(tester, 'lfn_email', 'test@example.org');
      await _tap(tester, 'lfn_send_code');
      expect(
        tester.widget<FilledButton>(_key('lfn_send_code')).onPressed,
        isNull,
      );
      await _input(tester, 'lfn_email_code', '123456');
      await _tap(tester, 'lfn_submit');
      expect(_key('lfn_registered'), findsOneWidget);
      expect(_key('lfn_email_code'), findsNothing);
      expect(_key('lfn_password'), findsOneWidget);
      expect(auth.accepted, isEmpty);
      verify(() => registration.close()).called(1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'rejected token is cleared and arbitrary server text stays private',
    (tester) async {
      final token = MockAuthClient();
      when(
        () => token.post('/api/auth/token', data: any(named: 'data')),
      ).thenThrow(
        const LfnException(
          'http_error',
          status: 401,
          body: {'message': 'private-response'},
        ),
      );
      await _pump(tester, clients: [policyClient(), token]);
      await _tap(tester, 'lfn_mode_token');
      await _input(tester, 'lfn_token', 'test-only');
      await _tap(tester, 'lfn_submit');
      expect(
        tester.widget<TextField>(_field('lfn_token')).controller!.text,
        isEmpty,
      );
      expect(_key('lfn_auth_issue'), findsOneWidget);
      expect(find.textContaining('private-response'), findsNothing);
      verify(() => token.close()).called(1);
    },
  );

  testWidgets(
    'all methods remain reachable across widths, IME and 3x text; edits survive resize',
    (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(320, 680));
      await _pump(tester, clients: [policyClient()], scale: 3);
      await _tap(tester, 'lfn_mode_invite');
      await _input(tester, 'lfn_username', 'draft');
      for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
        await tester.binding.setSurfaceSize(
          Size(width, width == 840 ? 360 : 680),
        );
        await tester.pumpAndSettle();
        for (final id in [
          'lfn_invite',
          'lfn_email',
          'lfn_send_code',
          'lfn_email_code',
          'lfn_remember',
          'lfn_submit',
        ]) {
          final target = _key(id);
          await tester.ensureVisible(target);
          await tester.pumpAndSettle();
          expect(target.hitTestable(), findsOneWidget, reason: '$width: $id');
          expect(tester.getSize(target).height, greaterThanOrEqualTo(44));
        }
        expect(
          tester.widget<TextField>(_field('lfn_username')).controller!.text,
          'draft',
        );
        expect(tester.takeException(), isNull);
      }
      await _tap(tester, 'lfn_mode_email');
      expect(_key('lfn_invite'), findsNothing);
      await _tap(tester, 'lfn_mode_token');
      expect(_key('lfn_token'), findsOneWidget);
      await _tap(tester, 'lfn_mode_password');
      expect(_key('lfn_password'), findsOneWidget);
    },
  );
}
