import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mocktail/mocktail.dart' show Mock, verify, when;
import 'package:lfn_launcher/core/constants/app_version.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/services/account_manager_provider.dart';
import 'package:lfn_launcher/data/services/auth_provider.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/agent_chat/providers/agent_chat_notifier.dart';
import 'package:lfn_launcher/presentation/providers/lfn_generation_billing.dart';
import 'package:lfn_launcher/presentation/providers/queue_execution_provider.dart';
import 'package:lfn_launcher/presentation/providers/replication_queue_provider.dart';
import 'package:lfn_launcher/presentation/router/app_branch.dart';
import 'package:lfn_launcher/presentation/router/app_router_config.dart';
import 'package:lfn_launcher/presentation/router/mobile_more_panel.dart';
import 'package:lfn_launcher/presentation/themes/app_theme.dart';
import 'package:lfn_launcher/presentation/widgets/navigation/main_nav_rail.dart';
import 'package:lfn_launcher/presentation/widgets/navigation/nav_rail_items.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../helpers/memory_local_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;
  setUpAll(() async {
    PackageInfo.setMockInitialValues(
      appName: 'LFN',
      packageName: 'nai_launcher',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    await AppVersion.initialize();
  });

  test('LFN navigation covers the complete 16-style catalog', () {
    expect(AppStyle.values, hasLength(16));
  });

  // Rotate widths and selection rather than multiplying every axis together.
  const widths = [840.0, 1180.0, 1600.0];
  for (final style in AppStyle.values) {
    testWidgets(
      '${style.name}: LFN rail destinations retain labels and routing',
      (tester) async {
        final width = widths[style.index % widths.length];
        _configure(tester, Size(width, 540));
        final theme = _theme(style);
        final selected = style.index.isEven
            ? AppBranch.tiledUpscale
            : AppBranch.creatorStudio;
        final shell = _Shell();
        when(() => shell.currentIndex).thenReturn(selected.index);
        await _pumpNavigation(
          tester,
          theme,
          MainNavRail(navigationShell: shell),
        );
        final l = AppLocalizations.of(
          tester.element(find.byType(MainNavRail)),
        )!;
        for (final (branch, label) in [
          (AppBranch.tiledUpscale, l.lfnTiledTitle),
          (AppBranch.creatorStudio, l.lfnCreatorTitle),
        ]) {
          final entry = find.byKey(Key('nav-branch-${branch.index}'));
          final item = tester.widget<NavRailIcon>(entry);
          expect(item.label, label);
          expect(item.isSelected, branch == selected);
          // The collapsed rail clips the label; tap the visible icon, not the row.
          final icon = find.descendant(of: entry, matching: find.byType(Icon));
          await tester.ensureVisible(icon);
          await tester.pump();
          expect(
            find.descendant(of: entry, matching: find.byTooltip(label)),
            findsOneWidget,
          );
          if (item.isSelected) {
            expect(tester.widget<Icon>(icon).color, theme.colorScheme.primary);
          }
          expect(icon.hitTestable(), findsOneWidget);
          await tester.tap(icon);
          await tester.pump();
          verify(() => shell.goBranch(branch.index)).called(1);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('320px mobile More routes both LFN destinations and closes', (
    tester,
  ) async {
    _configure(tester, const Size(320, 720));
    final shell = _Shell();
    await _pumpNavigation(
      tester,
      _theme(AppStyle.materialYou),
      Consumer(
        builder: (context, ref, _) => Center(
          child: IconButton(
            icon: const Icon(Icons.more_horiz),
            onPressed: () => showMobileMorePanel(
              context: context,
              ref: ref,
              navigationShell: shell,
            ),
          ),
        ),
      ),
    );
    final more = find.byIcon(Icons.more_horiz);
    final l = AppLocalizations.of(tester.element(more))!;
    for (final (branch, key, label) in [
      (AppBranch.tiledUpscale, 'mobile-more-tiled-upscale', l.lfnTiledTitle),
      (
        AppBranch.creatorStudio,
        'mobile-more-creator-studio',
        l.lfnCreatorTitle,
      ),
    ]) {
      await tester.tap(more);
      await _settle(tester);
      final entry = find.byKey(ValueKey(key));
      await tester.scrollUntilVisible(
        entry,
        80,
        scrollable: find.byType(Scrollable).first,
        maxScrolls: 10,
      );
      await _settle(tester);
      expect(
        find.descendant(of: entry, matching: find.text(label)),
        findsOneWidget,
      );
      expect(entry.hitTestable(), findsOneWidget);
      await tester.tap(entry);
      await _settle(tester);
      verify(() => shell.goBranch(branch.index)).called(1);
      expect(entry, findsNothing);
      expect(more.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  for (final (size, scale, inset, style, accept) in const [
    (Size(320, 720), 3.0, 180.0, AppStyle.appleLight, true),
    (Size(600, 320), 1.0, 120.0, AppStyle.neoDark, false),
  ]) {
    testWidgets(
      '$size ${scale}x: shared Anlas warning and decision above IME',
      (tester) async {
        _configure(tester, size);
        final router = GoRouter(
          routes: [GoRoute(path: '/', builder: (_, _) => const Scaffold())],
        );
        addTearDown(router.dispose);
        final theme = _theme(style);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [appRouterProvider.overrideWith((_) => router)],
            child: MaterialApp.router(
              routerConfig: router,
              theme: theme,
              themeAnimationDuration: Duration.zero,
              locale: const Locale('zh'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                  disableAnimations: true,
                ),
                child: child!,
              ),
            ),
          ),
        );
        await _settle(tester);
        final context = tester.element(find.byType(Scaffold));
        final l = AppLocalizations.of(context)!;
        final warn = ProviderScope.containerOf(
          context,
          listen: false,
        ).read(lfnHighAnlasWarningProvider);
        final result = warn((knownCost: 90, confirmationCost: 90), 50);
        await _settle(tester);
        final title = find.text(l.settings_highAnlasCostTitle);
        expect(title, findsOneWidget);
        expect(
          find.text(l.settings_highAnlasCostContent(90, 50)),
          findsOneWidget,
        );
        tester.view.viewInsets = FakeViewPadding(bottom: inset);
        await _settle(tester);
        final cancel = find.widgetWithText(TextButton, l.common_cancel);
        final confirm = find.widgetWithText(
          FilledButton,
          l.settings_continueGeneration,
        );
        for (final action in [cancel, confirm]) {
          await tester.ensureVisible(action);
          await _settle(tester);
          expect(action.hitTestable(), findsOneWidget);
          expect(
            tester.getBottomLeft(action).dy,
            lessThanOrEqualTo(size.height - inset),
          );
        }
        await tester.tap(accept ? confirm : cancel);
        await _settle(tester);
        expect(title, findsNothing);
        expect(await result, accept);
        expect(tester.takeException(), isNull);
      },
    );
  }
}

ThemeData _theme(AppStyle style) {
  final preferred = style.index.isEven ? Brightness.light : Brightness.dark;
  final brightness = style.supportsBrightness(preferred)
      ? preferred
      : Brightness.values.firstWhere(style.supportsBrightness);
  return AppTheme.getTheme(style, brightness);
}

void _configure(WidgetTester tester, Size size) {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size
    ..padding = const FakeViewPadding(top: 24, bottom: 16);
  addTearDown(tester.view.reset);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 2),
  );
}

Future<void> _pumpNavigation(
  WidgetTester tester,
  ThemeData theme,
  Widget body,
) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localStorageServiceProvider.overrideWithValue(MemoryLocalStorage()),
        authNotifierProvider.overrideWith(_SignedOut.new),
        accountManagerNotifierProvider.overrideWith(_Accounts.new),
        replicationQueueNotifierProvider.overrideWith(_Queue.new),
        queueExecutionNotifierProvider.overrideWith(_Execution.new),
        agentChatNotifierProvider.overrideWith(_Agent.new),
      ],
      child: MaterialApp(
        theme: theme,
        themeAnimationDuration: Duration.zero,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: SafeArea(child: body)),
      ),
    ),
  );
  await tester.pump();
}

class _Shell extends Mock implements StatefulNavigationShell {
  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      '_Shell';
}

class _SignedOut extends AuthNotifier {
  @override
  AuthState build() => const AuthState(status: AuthStatus.unauthenticated);
}

class _Accounts extends AccountManagerNotifier {
  @override
  AccountManagerState build() => const AccountManagerState();
}

class _Queue extends ReplicationQueueNotifier {
  @override
  ReplicationQueueState build() => const ReplicationQueueState();
}

class _Execution extends QueueExecutionNotifier {
  @override
  QueueExecutionState build() => const QueueExecutionState();
}

class _Agent extends AgentChatNotifier {
  @override
  AgentChatState build() => const AgentChatState(initialized: true);
}
