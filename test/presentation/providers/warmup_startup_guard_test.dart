import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/platform/platform_capabilities.dart';
import 'package:flutter/foundation.dart';
import 'package:lfn_launcher/core/services/data_migration_service.dart';
import 'package:lfn_launcher/core/services/warmup/startup_stage.dart';
import 'package:lfn_launcher/presentation/providers/startup_initialization_provider.dart';
import 'package:lfn_launcher/presentation/providers/warmup_provider.dart';

const _deadline = Duration(seconds: 30);
const _timeoutKey = 'warmup_criticalServicesTimeout';

void main() {
  testWidgets('Android 关键存储逐个打开，主页任务至多并发两个', (tester) async {
    final prior = PlatformCapabilities.debugOverride;
    PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
      TargetPlatform.android,
    );
    addTearDown(() => PlatformCapabilities.debugOverride = prior);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final stages = container.read(startupStagesProvider);
    for (final (stage, limit) in [(stages.services, 1), (stages.shell, 2)]) {
      final gates = List.generate(4, (_) => Completer<void>());
      final started = <int>[];
      final progress = <(int, int)>[];
      final done = stage.waitFor(
        () => stage.runParallel({
          for (var i = 0; i < gates.length; i++)
            'task$i': () {
              started.add(i);
              return gates[i].future;
            },
        }),
        timeout: _deadline,
        disposed: Completer<void>().future,
        report: (count, total) => progress.add((count, total)),
      );
      await tester.pump();
      for (var i = 0; i < gates.length; i++) {
        expect(started, [0, 1, 2, 3].take(i + limit));
        gates[i].complete();
        await tester.pump();
        await tester.pump(Duration.zero);
      }
      await done;
      expect(progress.last, (4, 4));
    }
  });

  test('容器销毁后不再启动排队的任务', () async {
    final stage = StartupStage('disposed', maxConcurrent: 1);
    final first = Completer<void>();
    var started = false;
    final operation = stage.runParallel({
      'pending': () => first.future,
      'next': () async {
        started = true;
      },
    });
    stage.dispose();
    first.complete();
    await operation;
    expect(started, isFalse);
  });

  testWidgets('移动端在途失败不能启动后续任务，等待其余在途操作后再重试', (tester) async {
    final stage = StartupStage('mobile', maxConcurrent: 2);
    final pending = Completer<void>();
    var startedLate = false;
    final operation = stage.runParallel({
      'failure': () => throw StateError('failed'),
      'pending': () => pending.future,
      'unstarted': () async {
        startedLate = true;
      },
    });
    final failure = expectLater(operation, throwsStateError);
    await tester.pump(Duration.zero);
    pending.complete();
    await tester.pump(Duration.zero);
    await failure;
    expect(startedLate, isFalse);
  });

  testWidgets('7/11 按子任务计数；超时重试复用在途工作，不重复打开数据库', (tester) async {
    final history = Completer<void>();
    final queue = Completer<void>();
    final fixture = _Fixture(
      services: (stage) => stage.runParallel({
        'history': () => history.future,
        'queue': () => queue.future,
      }),
    );
    await tester.pump();
    expect(fixture.state.progress.progress, closeTo(7 / 11, 1e-9));
    expect(
      fixture.state.progress.currentTask,
      'warmup_group_dataSourceInitialization',
    );
    history.complete();
    await tester.pump();
    expect(fixture.state.progress.progress, closeTo(8 / 11, 1e-9));
    expect(fixture.state.subTaskMessage, '1 / 2');

    await tester.pump(_deadline);
    expect(fixture.state.error, _timeoutKey);
    expect(fixture.state.subTaskMessage, isNull);
    fixture.notifier
      ..retry()
      ..retry();
    await tester.pump();
    expect(fixture.state.error, isNull);
    expect(fixture.state.subTaskMessage, '1 / 2');
    expect(fixture.calls, ['runtime', 'migration', 'database', 'services']);
    queue.complete();
    await tester.pump();
    expect(fixture.state.isComplete, isTrue);
    expect(fixture.calls.last, 'shell');
  });

  testWidgets('9/11 迟到成功不得自行跳过错误页；重试复用结果', (tester) async {
    final shell = Completer<void>();
    final fixture = _Fixture(shell: () => shell.future);
    await tester.pump();
    expect(fixture.state.progress.progress, closeTo(9 / 11, 1e-9));
    await tester.pump(_deadline);
    shell.complete();
    await tester.pump();
    expect(fixture.state.isComplete, isFalse);
    expect(fixture.state.error, _timeoutKey);
    fixture.notifier.retry();
    await tester.pump();
    expect(fixture.state.isComplete, isTrue);
    expect(fixture.calls, [
      'runtime',
      'migration',
      'database',
      'services',
      'shell',
    ]);
  });

  testWidgets('桌面并发时同步异常和异步失败均被接收；其余任务结束后才能新开一次', (tester) async {
    final prior = PlatformCapabilities.debugOverride;
    PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
      TargetPlatform.windows,
    );
    addTearDown(() => PlatformCapabilities.debugOverride = prior);
    final pending = Completer<void>();
    final lateError = Completer<void>();
    var attempts = 0;
    final fixture = _Fixture(
      services: (stage) {
        if (++attempts > 1) return Future<void>.value();
        return stage.runParallel({
          'asyncFailure': () => lateError.future,
          'syncFailure': () => throw StateError('box failed'),
          'pending': () => pending.future,
        });
      },
    );
    await tester.pump();
    lateError.completeError(StateError('secondary failure'));
    await tester.pump(_deadline);
    expect(fixture.state.error, _timeoutKey);
    fixture.notifier.retry();
    await tester.pump();
    expect(attempts, 1);
    pending.complete();
    await tester.pump();
    expect(fixture.state.error, contains('box failed'));
    expect(fixture.calls, isNot(contains('shell')));
    fixture.notifier.retry();
    await tester.pump();
    expect(attempts, 2);
    expect(fixture.state.isComplete, isTrue);
  });

  testWidgets('等待已超时后任务才失败，重试重新初始化且保留前置结果', (tester) async {
    final first = Completer<void>();
    var attempts = 0;
    final fixture = _Fixture(
      services: (_) {
        if (++attempts == 1) return first.future;
        if (attempts == 2) throw StateError('sync failure');
        return Future<void>.value();
      },
    );
    await tester.pump();
    await tester.pump(_deadline);
    first.completeError(StateError('late failure'));
    await tester.pump();
    expect(fixture.state.error, _timeoutKey);
    fixture.notifier.retry();
    await tester.pump();
    expect(fixture.state.error, contains('sync failure'));
    fixture.notifier.retry();
    await tester.pump();
    expect(fixture.state.isComplete, isTrue);
    expect(attempts, 3);
    expect(fixture.calls.where((call) => call == 'database'), hasLength(1));
  });

  testWidgets('销毁容器取消等待计时，迟到异常不触发主壳或访问已销毁的 ref', (tester) async {
    final pending = Completer<void>();
    final fixture = _Fixture(services: (_) => pending.future);
    await tester.pump();
    final done = fixture.notifier.whenComplete;
    var stopped = false;
    unawaited(done.then((_) => stopped = true));
    fixture.dispose();
    await tester.pump();
    expect(stopped, isTrue);
    pending.completeError(StateError('disposed'));
    await tester.pump();
    expect(fixture.calls, isNot(contains('shell')));
  });
}

class _Fixture {
  _Fixture({
    Future<void> Function(StartupStage stage)? services,
    Future<void> Function()? shell,
  }) {
    final tasks = StartupInitializationTasks(
      initializeRuntimeConfiguration: () async {
        calls.add('runtime');
      },
      runDataMigration: (_) async {
        calls.add('migration');
        return MigrationResult()
          ..hiveMigrated = true
          ..vibeMigrated = true
          ..imageMigrated = true;
      },
      initializeDatabase: () async {
        calls.add('database');
      },
      initializeCriticalServices: () {
        calls.add('services');
        return services?.call(container.read(startupStagesProvider).services) ??
            Future<void>.value();
      },
      initializeMainShellData: () {
        calls.add('shell');
        return shell?.call() ?? Future<void>.value();
      },
      runDeferredDataMaintenance: () async {},
    );
    container = ProviderContainer(
      overrides: [startupInitializationTasksProvider.overrideWithValue(tasks)],
    );
    addTearDown(dispose);
    container.listen(warmupNotifierProvider, (_, _) {});
    notifier = container.read(warmupNotifierProvider.notifier)..start();
  }

  final calls = <String>[];
  late final ProviderContainer container;
  late final WarmupNotifier notifier;
  bool _disposed = false;
  WarmupState get state => container.read(warmupNotifierProvider);

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    container.dispose();
  }
}
