import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/cloud_sync/operation.dart';
import 'package:lfn_launcher/core/services/android_foreground_task_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/foreground');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> calls;
  late List<Object?> startArguments;
  late AndroidForegroundTaskService service;

  setUp(() {
    calls = [];
    startArguments = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'start') startArguments.add(call.arguments);
      return null;
    });
    service = AndroidForegroundTaskService(
      supported: true,
      enhanced: () => true,
      channel: channel,
      requestNotificationPermission: () async {},
    );
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'default mode shares only generation and Agent, without progress',
    () async {
      var permissions = 0;
      final legacy = AndroidForegroundTaskService(
        supported: true,
        channel: channel,
        requestNotificationPermission: () async {
          permissions++;
        },
      );
      final ignored = await legacy.tryAcquire(context: 'batch');
      expect(calls, isEmpty);
      expect(permissions, 0);

      final generation = await legacy.acquire();
      final agent = await legacy.acquire();
      await legacy.updateProgress(progress: 1, max: 2, force: true);
      await ignored();
      await generation();
      await generation();
      expect(permissions, 1);
      expect(startArguments, [
        {'tasks': ['ai']},
      ]);
      expect(calls, ['start']);
      await agent();
      expect(calls, ['start', 'stop']);
    },
  );

  test(
    'legacy permission failure leaves the next owner free to start',
    () async {
      var first = true;
      final legacy = AndroidForegroundTaskService(
        supported: true,
        channel: channel,
        requestNotificationPermission: () async {
          if (first) {
            first = false;
            throw StateError('permission unavailable');
          }
        },
      );
      await expectLater(legacy.acquire(), throwsStateError);
      expect(calls, isEmpty);
      final release = await legacy.acquire();
      await release();
      expect(calls, ['start', 'stop']);
    },
  );

  test('changing modes never restarts or steals an active lease', () async {
    var enhanced = false;
    final shared = AndroidForegroundTaskService(
      supported: true,
      enhanced: () => enhanced,
      channel: channel,
      requestNotificationPermission: () async {},
    );
    final generation = await shared.acquire();
    enhanced = true;
    final agent = await shared.acquire();
    await shared.updateProgress(progress: 1, force: true);
    await generation();
    expect(calls, ['start']);
    await agent();

    final batch = await shared.tryAcquire(context: 'batch');
    final nextAgent = await shared.acquire();
    enhanced = false;
    final ignored = await shared.tryAcquire(context: 'upscale');
    await ignored();
    await nextAgent();
    await shared.updateProgress(progress: 2, force: true);
    expect(calls, ['start', 'stop', 'start', 'update']);
    await batch();
    final next = await shared.acquire();
    await batch();
    await shared.updateProgress(progress: 3, force: true);
    expect(startArguments, [
      {'tasks': ['ai']},
      {'tasks': ['ai'], 'enhanced': true},
      {'tasks': ['ai']},
    ]);
    expect(calls, ['start', 'stop', 'start', 'update', 'stop', 'start']);
    await next();
    expect(calls.last, 'stop');
  });

  test(
    'generation and Agent keep service until the last owner finishes',
    () async {
      final releases = await Future.wait([
        service.acquire(),
        service.acquire(),
      ]);
      expect(calls, ['start']);
      await releases.first();
      await releases.first();
      expect(calls, ['start']);
      await releases.last();
      expect(calls, ['start', 'stop']);
    },
  );

  test('only the first owner is asked for the notification', () async {
    var requests = 0;
    final service = AndroidForegroundTaskService(
      supported: true,
      channel: channel,
      requestNotificationPermission: () async => requests++,
    );

    final releases = await Future.wait([
      service.acquire(),
      service.acquire(AndroidForegroundTask.cloudBackup),
    ]);
    expect(requests, 1);

    for (final release in releases) {
      await release();
    }
    await service.acquire();
    expect(requests, 2);
  });

  test('close and concurrent late releases share a single stop', () async {
    final first = await service.tryAcquire();
    final second = await service.acquire();
    final closing = service.close();
    expect(service.close(), same(closing));
    await Future.wait([closing, first(), second(), first(), service.close()]);
    final lateRelease = await service.acquire();
    await lateRelease();
    expect(calls, ['start', 'stop']);
  });

  test('closing during permission request does not start a service', () async {
    final entered = Completer<void>();
    final permission = Completer<void>();
    final pending = AndroidForegroundTaskService(
      supported: true,
      enhanced: () => true,
      channel: channel,
      requestNotificationPermission: () {
        entered.complete();
        return permission.future;
      },
    );
    final acquiring = pending.acquire();
    await entered.future;
    final closing = pending.close();
    permission.complete();
    final release = await acquiring;
    await Future.wait([closing, release()]);
    expect(calls, isEmpty);
  });

  for (final method in ['start', 'update', 'stop']) {
    test('hung $method does not block cleanup or later owners', () async {
      final stalled = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == method &&
            calls.indexOf(method) == calls.length - 1) {
          await stalled.future;
        }
        return null;
      });
      final bounded = AndroidForegroundTaskService(
        supported: true,
        enhanced: () => true,
        channel: channel,
        requestNotificationPermission: () async {},
        channelTimeout: const Duration(milliseconds: 20),
      );
      final release = await bounded.tryAcquire();
      if (method == 'update') unawaited(bounded.updateProgress(progress: 1));
      await Future.wait([
        release(),
        release(),
      ]).timeout(const Duration(seconds: 1));
      final next = await bounded.acquire();
      stalled.complete();
      await pumpEventQueue();
      expect(calls, [
        'start',
        if (method == 'update') 'update',
        'stop',
        'start',
      ]);
      await next();
      expect(calls.last, 'stop');
    });
  }

  test(
    'late update from the previous owner is not sent to a new session',
    () async {
      final release = await service.acquire();
      final stopping = release();
      final starting = service.acquire();
      await service.updateProgress(progress: 3, max: 4);
      await stopping;
      final next = await starting;
      await next();
      expect(calls, ['start', 'stop', 'start', 'stop']);
    },
  );

  test('new owner waits for pending stop before starting again', () async {
    final stop = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'stop') await stop.future;
      return null;
    });
    final release = await service.acquire();
    final stopping = release();
    final next = service.acquire();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['start', 'stop']);
    stop.complete();
    await stopping;
    final releaseNext = await next;
    expect(calls, ['start', 'stop', 'start']);
    await releaseNext();
  });

  test('failed start is reported and does not acquire an owner', () async {
    var failed = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (!failed) {
        failed = true;
        throw PlatformException(code: 'start_failed');
      }
      return null;
    });
    await expectLater(service.acquire(), throwsA(isA<PlatformException>()));
    final release = await service.acquire();
    await release();
    expect(calls, ['start', 'start', 'stop']);
  });

  test(
    'failed stop reaches the owner and a subsequent task can start',
    () async {
      var failed = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'stop' && !failed) {
          failed = true;
          throw PlatformException(code: 'stop_failed');
        }
        return null;
      });
      final release = await service.acquire();
      await expectLater(release(), throwsA(isA<PlatformException>()));
      final next = await service.acquire();
      await next();
      expect(calls, ['start', 'stop', 'start', 'stop']);
    },
  );

  test(
    'unsupported platforms do not invoke permissions or native methods',
    () async {
      final service = AndroidForegroundTaskService(
        supported: false,
        channel: channel,
        requestNotificationPermission: () async =>
            fail('unexpected permission request'),
      );
      final release = await service.acquire();
      await release();
      expect(calls, isEmpty);
    },
  );

  test(
    'permission failure or timeout does not block foreground service start',
    () async {
      final failingService = AndroidForegroundTaskService(
        supported: true,
        enhanced: () => true,
        channel: channel,
        requestNotificationPermission: () async =>
            throw StateError('permission channel unavailable'),
      );
      final release1 = await failingService.acquire();
      await release1();

      final hangingService = AndroidForegroundTaskService(
        supported: true,
        enhanced: () => true,
        channel: channel,
        permissionTimeout: const Duration(milliseconds: 20),
        requestNotificationPermission: () => Completer<void>().future,
      );
      final release2 = await hangingService.acquire();
      await release2();

      expect(calls, ['start', 'stop', 'start', 'stop']);
    },
  );

  test(
    'tryAcquire degrades to no-op release when start or stop throws',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        throw PlatformException(code: 'fgs_not_allowed');
      });
      final release = await service.tryAcquire(context: 'test');
      await release();
      expect(calls, ['start']);

      calls.clear();
      var shouldFailStop = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'stop' && shouldFailStop) {
          throw PlatformException(code: 'stop_failed');
        }
        return null;
      });
      shouldFailStop = true;
      final release2 = await service.tryAcquire(context: 'test-stop');
      await release2();
      expect(calls, ['start', 'stop']);
    },
  );

  test(
    'updateProgress throttles updates within window and ignores inactive service',
    () async {
      final payloads = <Object?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'update') {
          payloads.add(call.arguments);
        }
        return null;
      });
      var now = DateTime(2026, 1, 1, 12, 0, 0);
      final throttledService = AndroidForegroundTaskService(
        supported: true,
        enhanced: () => true,
        channel: channel,
        requestNotificationPermission: () async {},
        updateThrottle: const Duration(milliseconds: 500),
        now: () => now,
      );

      // No active owner: update is ignored.
      await throttledService.updateProgress(progress: 1, max: 4);
      expect(calls, isEmpty);

      final release = await throttledService.acquire();
      await throttledService.updateProgress(
        title: 'Upscaling',
        text: '1 / 4',
        progress: 1,
        max: 4,
      );
      now = now.add(const Duration(milliseconds: 200));
      await throttledService.updateProgress(progress: 2, max: 4, text: '2 / 4');
      now = now.add(const Duration(milliseconds: 400));
      await throttledService.updateProgress(progress: 3, max: 4, text: '3 / 4');
      await throttledService.updateProgress(
        progress: 4,
        max: 4,
        text: '4 / 4',
        force: true,
      );
      await release();

      expect(calls, ['start', 'update', 'update', 'update', 'stop']);
      expect(payloads, [
        {'title': 'Upscaling', 'text': '1 / 4', 'progress': 1, 'max': 4},
        {'text': '3 / 4', 'progress': 3, 'max': 4},
        {'text': '4 / 4', 'progress': 4, 'max': 4},
      ]);
    },
  );

  test('Android has its own notification for every task but generation', () {
    final native = File(
      'android/app/src/main/kotlin/com/lfn/launcher/'
      'GenerationForegroundService.kt',
    ).readAsStringSync();
    for (final task in AndroidForegroundTask.values) {
      if (task == AndroidForegroundTask.ai) continue;
      expect(native, contains('${task.name}Task = "${task.name}"'));
      expect(native, contains('${task.name}Task in tasks ->'));
    }
  });

  group('with a cloud backup', () {
    late Map<String, Object> failures;
    late AndroidForegroundTaskService standard;

    setUp(() {
      failures = {};
      messenger.setMockMethodCallHandler(channel, (call) async {
        final arguments = call.arguments as Map<Object?, Object?>?;
        final tasks = arguments?['tasks'] as List<Object?>? ?? const [];
        calls.add([call.method, ...tasks].join(' '));
        if (failures[call.method] case final failure?) throw failure;
        return null;
      });
      standard = AndroidForegroundTaskService(
        supported: true,
        channel: channel,
        requestNotificationPermission: () async {},
      );
    });

    Future<Future<void> Function()> acquireBackup() =>
        standard.acquire(AndroidForegroundTask.cloudBackup);

    /// Android ends the service on its own.
    Future<void> interrupt() => messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('interrupted')),
      null,
    );

    test('the notification names what is still running', () async {
      final endBackup = await acquireBackup();
      final endGeneration = await standard.acquire();
      final endAgent = await standard.acquire();
      await endGeneration();
      await endBackup();
      await endAgent();

      expect(calls, [
        'start cloudBackup',
        'update cloudBackup ai',
        'update ai',
        'stop',
      ]);
    });

    test('a notification that cannot be changed disturbs no task', () async {
      failures['update'] = PlatformException(code: 'update_failed');
      final endGeneration = await standard.acquire();
      final endBackup = await acquireBackup();
      await endBackup();
      await endGeneration();

      expect(calls, ['start ai', 'update ai cloudBackup', 'update ai', 'stop']);
    });

    test('an interrupted service starts again for the next task', () async {
      final endBackup = await acquireBackup();
      await interrupt();
      final endGeneration = await standard.acquire();
      await endBackup();
      await endGeneration();

      expect(calls, [
        'start cloudBackup',
        'start cloudBackup ai',
        'update ai',
        'stop',
      ]);
    });

    test('an interrupted service lets its tasks end as usual', () async {
      final endGeneration = await standard.acquire();
      final endBackup = await acquireBackup();
      await interrupt();
      await endGeneration();
      await endBackup();
      final endNext = await acquireBackup();
      await endNext();

      expect(calls, [
        'start ai',
        'update ai cloudBackup',
        'stop',
        'start cloudBackup',
        'stop',
      ]);
    });

    group('run', () {
      Future<T> backUp<T>(Future<T> Function() action) =>
          standard.run(AndroidForegroundTask.cloudBackup, action);

      test('holds the service until the action has ended', () async {
        final result = await backUp(() async {
          await pumpEventQueue();
          expect(calls, ['start cloudBackup']);
          return 7;
        });

        expect(result, 7);
        expect(calls, ['start cloudBackup', 'stop']);
      });

      test('ends the service when the action fails or is cancelled', () async {
        final token = OperationToken();
        final cancelled = backUp(() => token.race(Completer<void>().future));
        final failed = backUp(() => Future<void>.error(StateError('offline')));
        await expectLater(failed, throwsStateError);
        expect(calls, ['start cloudBackup']);

        token.cancel();
        await expectLater(
          cancelled,
          throwsA(isA<OperationCancelledException>()),
        );
        expect(calls, ['start cloudBackup', 'stop']);
      });

      test('works without the service as well', () async {
        failures['start'] = PlatformException(code: 'not_allowed');
        expect(await backUp(() async => 7), 7);
        expect(calls, ['start cloudBackup']);

        calls.clear();
        failures
          ..clear()
          ..['stop'] = PlatformException(code: 'stop_failed');
        expect(await backUp(() async => 7), 7);
        expect(calls, ['start cloudBackup', 'stop']);
      });
    });
  });
}
