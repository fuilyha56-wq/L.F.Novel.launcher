import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/app_version.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/warmup_provider.dart';
import 'package:lfn_launcher/presentation/screens/splash/endfield_contour_painter.dart';
import 'package:lfn_launcher/presentation/screens/splash/splash_logo_emblem.dart';
import 'package:lfn_launcher/presentation/screens/splash/splash_screen.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../helpers/flutter_error_collector.dart';

class _FakeWarmupNotifier extends WarmupNotifier {
  _FakeWarmupNotifier(this._initialState);

  final WarmupState _initialState;

  @override
  WarmupState build() => _initialState;

  void emit(WarmupState next) => state = next;
}

const _subTaskState = WarmupState(
  progress: WarmupProgress(progress: 0.25, currentTask: 'splash-test-task'),
  subTaskMessage: 'splash-test-subtask',
);

Future<void> _pumpSplash(
  WidgetTester tester, {
  required Size size,
  required bool disableAnimations,
  ThemeData? theme,
  WarmupState? warmupState,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        warmupNotifierProvider.overrideWith(
          () => _FakeWarmupNotifier(warmupState ?? WarmupState.initial()),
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
        home: const SplashScreen(),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _forEachBreathFrame(
  WidgetTester tester,
  void Function(int elapsedMs) check,
) async {
  for (var elapsedMs = 0; elapsedMs <= 4000; elapsedMs += 500) {
    if (elapsedMs > 0) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    check(elapsedMs);
  }
}

double _logoScale(WidgetTester tester) {
  final transform = tester.widget<Transform>(
    find
        .ancestor(
          of: find.image(const AssetImage('assets/icons/Icon.png')),
          matching: find.byType(Transform),
        )
        .first,
  );
  return transform.transform.storage[0];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    PackageInfo.setMockInitialValues(
      appName: 'LFN Launcher',
      packageName: 'lfn_launcher',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    await AppVersion.initialize();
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
      'Splash renders Endfield contour canvas without overflow at '
      '${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        final flutterErrors = FlutterErrorCollector.install(tester);
        addTearDown(flutterErrors.restoreAndAssertNoErrors);

        await _pumpSplash(
          tester,
          size: size,
          disableAnimations: false,
          theme: ThemeData.dark(),
        );

        expect(
          find.byKey(const ValueKey('splash_contour_canvas')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('splash_denoise_field')),
          findsOneWidget,
        );
        expect(find.byType(SplashLogoEmblem), findsOneWidget);
        final scaffold = tester.widget<Scaffold>(
          find.descendant(
            of: find.byType(SplashScreen),
            matching: find.byType(Scaffold),
          ),
        );
        expect(
          scaffold.backgroundColor,
          EndfieldContourPainter.endfieldDarkSurface,
        );
        await _forEachBreathFrame(tester, (elapsedMs) {
          flutterErrors.expectNoErrors(reason: 'frame at ${elapsedMs}ms');
        });
        expect(find.text('Love for NAI 启动器'), findsOneWidget);
        expect(find.text('0%'), findsOneWidget);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );
  }

  testWidgets('Splash adapts to light theme surface', (tester) async {
    final flutterErrors = FlutterErrorCollector.install(tester);
    addTearDown(flutterErrors.restoreAndAssertNoErrors);
    final theme = ThemeData.light();

    await _pumpSplash(
      tester,
      size: const Size(1180, 820),
      disableAnimations: false,
      theme: theme,
    );

    final scaffold = tester.widget<Scaffold>(
      find.descendant(
        of: find.byType(SplashScreen),
        matching: find.byType(Scaffold),
      ),
    );
    expect(scaffold.backgroundColor, theme.colorScheme.surface);
  });

  testWidgets('Splash is completely still when animations are disabled', (
    tester,
  ) async {
    await _pumpSplash(
      tester,
      size: const Size(1280, 800),
      disableAnimations: true,
      warmupState: _subTaskState,
    );
    expect(find.text('splash-test-subtask'), findsOneWidget);

    final scales = <double>[];
    final indicatorValues = <double?>[];
    await _forEachBreathFrame(tester, (elapsedMs) {
      scales.add(_logoScale(tester));
      indicatorValues.add(
        tester
            .widget<CircularProgressIndicator>(
              find.byType(CircularProgressIndicator),
            )
            .value,
      );
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'no frame should be scheduled at ${elapsedMs}ms',
      );
    });

    expect(scales, everyElement(closeTo(1.0, 1e-6)));
    expect(indicatorValues.first, isNotNull);
    expect(indicatorValues, everyElement(indicatorValues.first));
  });

  testWidgets(
    'Splash progress updates jump immediately when animations are disabled',
    (tester) async {
      await _pumpSplash(
        tester,
        size: const Size(1280, 800),
        disableAnimations: true,
        warmupState: _subTaskState,
      );

      final notifier =
          ProviderScope.containerOf(
                tester.element(find.byType(SplashScreen)),
              ).read(warmupNotifierProvider.notifier)
              as _FakeWarmupNotifier;
      notifier.emit(
        const WarmupState(
          progress: WarmupProgress(
            progress: 0.75,
            currentTask: 'splash-test-next-task',
          ),
          subTaskMessage: 'splash-test-subtask',
        ),
      );
      await tester.pump();

      expect(find.text('splash-test-task'), findsNothing);
      expect(find.text('splash-test-next-task'), findsOneWidget);
      expect(find.text('75%'), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
    },
  );
}
