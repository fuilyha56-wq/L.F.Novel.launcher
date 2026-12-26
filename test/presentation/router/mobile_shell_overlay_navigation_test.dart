import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/mobile_shell_overlay_provider.dart';
import 'package:lfn_launcher/presentation/providers/replication_queue_provider.dart';
import 'package:lfn_launcher/presentation/providers/update_provider.dart';
import 'package:lfn_launcher/presentation/router/app_branch.dart';
import 'package:lfn_launcher/presentation/router/mobile_shell.dart';

class _EmptyQueueNotifier extends ReplicationQueueNotifier {
  @override
  ReplicationQueueState build() => const ReplicationQueueState();
}

class _IdleUpdateNotifier extends UpdateStateNotifier {
  @override
  UpdateState build() => const UpdateState();
}

void main() {
  testWidgets(
    'MobileShell keeps NavigationBar visible on Settings even if generation promptEditor overlay was active',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final router = GoRouter(
        initialLocation: '/generation',
        routes: [
          StatefulShellRoute.indexedStack(
            builder: (context, state, navigationShell) => MobileShell(
              navigationShell: navigationShell,
              branchCanHandlePop: false,
              content: navigationShell,
            ),
            branches: [
              for (final branch in AppBranch.values)
                StatefulShellBranch(
                  routes: [
                    GoRoute(
                      path: '/${branch.name}',
                      builder: (context, state) =>
                          Scaffold(body: Center(child: Text(branch.name))),
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
      addTearDown(router.dispose);

      final container = ProviderContainer(
        overrides: [
          replicationQueueNotifierProvider.overrideWith(
            _EmptyQueueNotifier.new,
          ),
          updateStateProvider.overrideWith(_IdleUpdateNotifier.new),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            routerConfig: router,
            locale: const Locale('zh'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open prompt editor overlay on generation branch -> hides bottom bar.
      container
          .read(mobileShellOverlayNotifierProvider.notifier)
          .setActive(MobileShellOverlay.promptEditor, true);
      await tester.pump();
      expect(find.byType(NavigationBar), findsNothing);

      // Navigate directly to settings (e.g. from autocomplete gear icon) -> bottom bar MUST reappear.
      router.go('/${AppBranch.settings.name}');
      await tester.pumpAndSettle();
      expect(find.text('settings'), findsOneWidget);
      expect(find.byType(NavigationBar), findsOneWidget);
    },
  );
}
