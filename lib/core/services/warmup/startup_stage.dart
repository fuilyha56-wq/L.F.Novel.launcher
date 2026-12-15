import 'dart:async';

import '../../utils/app_logger.dart';

/// 一个启动阶段只运行一次。超时只结束 Splash 的等待，不能取消正在读写的 Hive
/// 或迁移任务；下次等待复用原 Future。只有所有子任务都结束且失败才允许重做。
class StartupStage {
  StartupStage(this.name);

  final String name;
  Future<void>? _operation;
  final _pending = <String>{};
  int _completed = 0;
  int _total = 0;
  void Function(int completed, int total)? _report;

  Future<void> waitFor(
    Future<void> Function() start, {
    required Duration timeout,
    required Future<void> disposed,
    required void Function(int completed, int total) report,
  }) async {
    _report = report;
    try {
      final operation = _operation ??= _run(start);
      final waiting = Future.any<void>([operation, disposed]);
      if (_total != 0) report(_completed, _total);
      await waiting.timeout(
        timeout,
        onTimeout: () {
          AppLogger.w(
            'Startup stage $name still pending after ${timeout.inSeconds}s: '
                '${_pending.isEmpty ? 'setup' : _pending.join(', ')} ($_completed/$_total)',
            'Warmup',
          );
          throw const StartupWaitTimeout();
        },
      );
    } finally {
      if (identical(_report, report)) _report = null;
    }
  }

  Future<void> _run(Future<void> Function() start) async {
    _completed = _total = 0;
    try {
      // 先把同步异常转换为 Future 错误，确保 _operation 赋值后才会清空。
      await Future<void>.sync(start);
    } catch (error, stack) {
      _operation = null;
      AppLogger.e(
        'Startup stage $name failed',
        error.runtimeType,
        stack,
        'Warmup',
      );
      rethrow;
    }
  }

  /// 使用惰性回调而非预先构造的 Future 列表。即便某个 provider 同步抛错，
  /// 其他已启动的任务也各自有错误监听，且全部结束后才把首个错误交还调用方。
  Future<void> runParallel(Map<String, Future<void> Function()> tasks) async {
    _total = tasks.length;
    _completed = 0;
    _pending.addAll(tasks.keys);
    await Future.wait<void>(
      tasks.entries.map((entry) async {
        final watch = Stopwatch()..start();
        try {
          await entry.value();
          _completed++;
          _report?.call(_completed, _total);
        } catch (error, stack) {
          AppLogger.e(
            'Startup task $name.${entry.key} failed',
            error.runtimeType,
            stack,
            'Warmup',
          );
          rethrow;
        } finally {
          _pending.remove(entry.key);
          final ms = watch.elapsedMilliseconds;
          if (ms >= 1000) {
            AppLogger.w(
              'Slow startup task $name.${entry.key}: ${ms}ms',
              'Warmup',
            );
          } else {
            AppLogger.d('Startup task $name.${entry.key}: ${ms}ms', 'Warmup');
          }
        }
      }),
    );
  }
}

/// 区分 Splash 等待超时与任务自身抛出的 TimeoutException。
class StartupWaitTimeout implements Exception {
  const StartupWaitTimeout();
}
