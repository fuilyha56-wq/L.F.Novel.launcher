import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/models/auth/saved_account.dart';
import 'package:lfn_launcher/data/services/account_manager_provider.dart';
import 'package:lfn_launcher/data/services/auth_provider.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/screens/auth/login_screen.dart';
import 'package:lfn_launcher/presentation/screens/splash/endfield_contour_painter.dart';
import 'package:lfn_launcher/presentation/screens/splash/splash_logo_emblem.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../helpers/flutter_error_collector.dart';

class _UnauthenticatedAuthNotifier extends AuthNotifier {
  @override
  AuthState build() => const AuthState(status: AuthStatus.unauthenticated);
}

class _EmptyAccountManagerNotifier extends AccountManagerNotifier {
  @override
  AccountManagerState build() => const AccountManagerState();
}

class _SavedAccountManagerNotifier extends AccountManagerNotifier {
  @override
  AccountManagerState build() => AccountManagerState(
    accounts: [
      SavedAccount(
        id: 'account-1',
        email: 'alice@example.com',
        nickname: 'Alice',
        createdAt: DateTime(2026),
      ),
    ],
  );
}

Future<void> _pumpLogin(
  WidgetTester tester, {
  required Size size,
  required bool disableAnimations,
  required bool withSavedAccount,
  ThemeData? theme,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        authNotifierProvider.overrideWith(_UnauthenticatedAuthNotifier.new),
        accountManagerNotifierProvider.overrideWith(
          withSavedAccount
              ? _SavedAccountManagerNotifier.new
              : _EmptyAccountManagerNotifier.new,
        ),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme ?? ThemeData.dark(),
        locale: const Locale('zh'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(disableAnimations: disableAnimations),
          child: child!,
        ),
        home: const LoginScreen(),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  const layoutSizes = [
    Size(320, 640),
    Size(600, 900),
    Size(840, 600),
    Size(1180, 820),
    Size(1600, 900),
    Size(844, 390),
  ];

  for (final size in layoutSizes) {
    testWidgets(
      'Login renders Endfield backdrop and denoise field without overflow at '
      '${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        final flutterErrors = FlutterErrorCollector.install(tester);
        addTearDown(flutterErrors.restoreAndAssertNoErrors);

        await _pumpLogin(
          tester,
          size: size,
          disableAnimations: false,
          withSavedAccount: false,
          theme: ThemeData.dark(),
        );

        expect(
          find.byKey(const ValueKey('login_contour_canvas')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('login_denoise_field')),
          findsOneWidget,
        );
        expect(find.byType(SplashLogoEmblem), findsOneWidget);

        final scaffold = tester.widget<Scaffold>(
          find.descendant(
            of: find.byType(LoginScreen),
            matching: find.byType(Scaffold),
          ),
        );
        expect(
          scaffold.backgroundColor,
          EndfieldContourPainter.endfieldDarkSurface,
        );

        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 500));
          flutterErrors.expectNoErrors(reason: 'frame $i');
        }
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );
  }

  testWidgets('Login adapts to light theme surface', (tester) async {
    final flutterErrors = FlutterErrorCollector.install(tester);
    addTearDown(flutterErrors.restoreAndAssertNoErrors);
    final theme = ThemeData.light();

    await _pumpLogin(
      tester,
      size: const Size(1180, 820),
      disableAnimations: false,
      withSavedAccount: true,
      theme: theme,
    );

    final scaffold = tester.widget<Scaffold>(
      find.descendant(
        of: find.byType(LoginScreen),
        matching: find.byType(Scaffold),
      ),
    );
    expect(scaffold.backgroundColor, theme.colorScheme.surface);
    expect(find.byKey(const ValueKey('login_contour_canvas')), findsOneWidget);
    expect(find.byKey(const ValueKey('login_denoise_field')), findsOneWidget);
  });

  testWidgets('Login is completely still when animations are disabled', (
    tester,
  ) async {
    await _pumpLogin(
      tester,
      size: const Size(1280, 800),
      disableAnimations: true,
      withSavedAccount: true,
    );

    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'no frame should be scheduled when animations are disabled',
      );
    }

    await tester.pumpAndSettle();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
