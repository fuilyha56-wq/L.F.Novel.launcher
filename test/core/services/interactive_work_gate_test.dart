import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/services/interactive_work_gate.dart';

void main() {
  testWidgets('a returned home preview can pass a stalled maintenance job', (
    tester,
  ) async {
    final gate = _gateOnTestClock(tester);
    final owner = Object();
    final events = <String>[];
    final release = Completer<void>();
    gate.setHomeCovered(owner, true);
    final preview = gate.runWhenIdle(
      priority: InteractiveWorkPriority.userVisible,
      requiresHome: true,
      quietPeriod: const Duration(milliseconds: 300),
      action: () async => events.add('preview'),
    );
    final first = gate.runWhenIdle(
      priority: InteractiveWorkPriority.maintenance,
      quietPeriod: Duration.zero,
      action: () async {
        events.add('maintenance');
        await release.future;
      },
    );
    await tester.pump();
    final second = gate.runWhenIdle(
      priority: InteractiveWorkPriority.maintenance,
      quietPeriod: Duration.zero,
      action: () async => events.add('second'),
    );
    await tester.pump(const Duration(minutes: 2));
    expect(events, ['maintenance']);
    gate.setHomeCovered(owner, false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 299));
    expect(events, ['maintenance']);
    await tester.pump(const Duration(milliseconds: 1));
    expect(events, ['maintenance', 'preview']);
    await preview;
    release.complete();
    await first;
    await second;
    expect(events, ['maintenance', 'preview', 'second']);
  });

  testWidgets('returning home resumes a preview even with a looping ticker', (
    tester,
  ) async {
    final gate = _gateOnTestClock(tester);
    final owner = Object();
    final ticker = Ticker((_) {})..start();
    gate.setHomeCovered(owner, true);
    var runs = 0;
    final preview = gate.runWhenIdle(
      requiresHome: true,
      quietPeriod: const Duration(milliseconds: 100),
      pollInterval: const Duration(milliseconds: 50),
      action: () async {
        runs++;
      },
    );
    await tester.pump(const Duration(seconds: 5));
    expect(runs, 0);
    gate.setHomeCovered(owner, false);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    gate.markInteraction();
    await tester.pump(const Duration(seconds: 2));
    expect(runs, 0);
    await tester.pump(const Duration(milliseconds: 200));
    expect(runs, 1);
    await preview;
    ticker.dispose();
  });

  testWidgets('covered home waits without blocking other work', (tester) async {
    final gate = _gateOnTestClock(tester);
    final events = <String>[];
    final first = Object();
    final second = Object();
    final history = gate.runWhenIdle(
      requiresHome: true,
      minimumDelay: const Duration(milliseconds: 100),
      quietPeriod: const Duration(milliseconds: 50),
      action: () async => events.add('history'),
    );
    gate.setHomeCovered(first, true);
    gate.setHomeCovered(second, true);
    await tester.pump(const Duration(seconds: 1));
    final other = gate.runWhenIdle(
      quietPeriod: Duration.zero,
      action: () async => events.add('other'),
    );
    await tester.pump();
    await other;
    gate.setHomeCovered(first, false);
    await tester.pump(const Duration(seconds: 1));
    expect(events, ['other']);
    gate.setHomeCovered(second, false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 49));
    expect(events, ['other']);
    await tester.pump(const Duration(milliseconds: 1));
    await history;
    expect(events, ['other', 'history']);
  });

  testWidgets('idle work is serialized in registration order', (tester) async {
    final gate = _gateOnTestClock(tester);
    final firstRelease = Completer<void>();
    final events = <String>[];

    final first = gate.runWhenIdle(
      quietPeriod: Duration.zero,
      action: () async {
        events.add('first-start');
        await firstRelease.future;
        events.add('first-end');
      },
    );
    final second = gate.runWhenIdle(
      quietPeriod: Duration.zero,
      action: () async {
        events.add('second');
      },
    );

    await tester.pump();
    expect(events, ['first-start']);

    firstRelease.complete();
    await first;
    await second;
    expect(events, ['first-start', 'first-end', 'second']);
  });

  testWidgets('higher priority bypasses work registered first', (tester) async {
    final gate = _gateOnTestClock(tester);
    final events = <String>[];
    final maintenance = gate.runWhenIdle(
      quietPeriod: Duration.zero,
      priority: InteractiveWorkPriority.maintenance,
      action: () async => events.add('maintenance'),
    );
    final visible = gate.runWhenIdle(
      quietPeriod: Duration.zero,
      priority: InteractiveWorkPriority.userVisible,
      action: () async => events.add('visible'),
    );

    await tester.pump();
    await visible;
    await maintenance;
    expect(events, ['visible', 'maintenance']);
  });

  testWidgets('each task keeps its own quiet period', (tester) async {
    final gate = _gateOnTestClock(tester);
    final events = <String>[];

    gate.markInteraction();
    unawaited(
      gate.runWhenIdle(
        quietPeriod: const Duration(milliseconds: 80),
        priority: InteractiveWorkPriority.userVisible,
        action: () async => events.add('long'),
      ),
    );
    unawaited(
      gate.runWhenIdle(
        quietPeriod: Duration.zero,
        priority: InteractiveWorkPriority.maintenance,
        action: () async => events.add('ready'),
      ),
    );

    await tester.pump(const Duration(milliseconds: 79));
    expect(events, ['ready']);

    await tester.pump(const Duration(milliseconds: 1));
    expect(events, ['ready', 'long']);
  });

  group('a visible window without focus', () {
    tearDown(() {
      WidgetsBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
    });

    testWidgets('admits work despite recent interaction and animations', (
      tester,
    ) async {
      final gate = _gateOnTestClock(tester);
      final events = <String>[];
      final animation = Ticker((_) {})..start();
      gate.markInteraction();
      unawaited(
        gate.runWhenIdle(
          pollInterval: const Duration(milliseconds: 10),
          priority: InteractiveWorkPriority.userVisible,
          action: () async => events.add('ordinary'),
        ),
      );
      unawaited(
        gate.runWhenIdle(
          pollInterval: const Duration(milliseconds: 10),
          priority: InteractiveWorkPriority.maintenance,
          action: () async => events.add('maintenance'),
        ),
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      gate.handleLifecycleStateChanged(AppLifecycleState.inactive);
      gate.setWindowFocused(false);
      await tester.pump(const Duration(milliseconds: 50));

      expect(events, ['ordinary', 'maintenance']);
      animation.dispose();
    });

    testWidgets('still waits out input the window itself receives', (
      tester,
    ) async {
      final gate = _gateOnTestClock(tester);
      var ran = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      gate.setWindowFocused(false);

      // Windows scrolls an inactive window under the cursor.
      gate.markInteraction();
      unawaited(
        gate.runWhenIdle(
          quietPeriod: const Duration(milliseconds: 80),
          pollInterval: const Duration(milliseconds: 10),
          priority: InteractiveWorkPriority.maintenance,
          action: () async => ran = true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 79));
      expect(ran, isFalse);

      await tester.pump(const Duration(milliseconds: 1));
      expect(ran, isTrue);
    });

    testWidgets('still waits for the minimum delay', (tester) async {
      final gate = _gateOnTestClock(tester);
      var ran = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      gate.setWindowFocused(false);

      unawaited(
        gate.runWhenIdle(
          minimumDelay: const Duration(milliseconds: 80),
          pollInterval: const Duration(milliseconds: 10),
          action: () async => ran = true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 79));
      expect(ran, isFalse);

      await tester.pump(const Duration(milliseconds: 1));
      expect(ran, isTrue);
    });

    testWidgets('still waits while the window is hidden', (tester) async {
      final gate = _gateOnTestClock(tester);
      var ran = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);

      final operation = gate.runWhenIdle(
        quietPeriod: Duration.zero,
        pollInterval: const Duration(milliseconds: 10),
        action: () async => ran = true,
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(ran, isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(milliseconds: 20));
      await operation;
      expect(ran, isTrue);
    });
  });

  group('returning to the window', () {
    tearDown(() {
      WidgetsBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
    });

    void enter(
      WidgetTester tester,
      InteractiveWorkGate gate,
      List<AppLifecycleState> states,
    ) {
      for (final state in states) {
        tester.binding.handleAppLifecycleStateChanged(state);
        gate.handleLifecycleStateChanged(state);
      }
    }

    testWidgets('regaining focus is not an interaction', (tester) async {
      final gate = _gateOnTestClock(tester);
      var ran = false;
      enter(tester, gate, [AppLifecycleState.inactive]);
      gate.setWindowFocused(false);

      gate.setWindowFocused(true);
      enter(tester, gate, [AppLifecycleState.resumed]);
      unawaited(
        gate.runWhenIdle(
          pollInterval: const Duration(milliseconds: 10),
          action: () async => ran = true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(ran, isTrue);
    });

    testWidgets('coming back from the background defers work like an '
        'interaction', (tester) async {
      final gate = _gateOnTestClock(tester);
      var ran = false;
      enter(tester, gate, [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);

      unawaited(
        gate.runWhenIdle(
          quietPeriod: const Duration(milliseconds: 80),
          pollInterval: const Duration(milliseconds: 10),
          action: () async => ran = true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 79));
      expect(ran, isFalse);

      await tester.pump(const Duration(milliseconds: 1));
      expect(ran, isTrue);
    });

    testWidgets('work queued while hidden waits out the return even before '
        'focus comes back', (tester) async {
      final gate = _gateOnTestClock(tester);
      var ran = false;
      enter(tester, gate, [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
      ]);

      unawaited(
        gate.runWhenIdle(
          quietPeriod: const Duration(milliseconds: 80),
          pollInterval: const Duration(milliseconds: 10),
          priority: InteractiveWorkPriority.maintenance,
          action: () async => ran = true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(ran, isFalse);

      // The engine reports the window shown before it reports focus.
      enter(tester, gate, [AppLifecycleState.inactive]);
      await tester.pump(const Duration(milliseconds: 79));
      expect(ran, isFalse);

      await tester.pump(const Duration(milliseconds: 1));
      expect(ran, isTrue);
    });
  });

  testWidgets('idle work waits while the application is backgrounded', (
    tester,
  ) async {
    final gate = _gateOnTestClock(tester);
    var ran = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);

    final operation = gate.runWhenIdle(
      quietPeriod: Duration.zero,
      pollInterval: const Duration(milliseconds: 10),
      action: () async => ran = true,
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(ran, isFalse);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 20));
    await operation;
    expect(ran, isTrue);
  });
}

InteractiveWorkGate _gateOnTestClock(WidgetTester tester) =>
    InteractiveWorkGate.forTesting(now: tester.binding.clock.now);
