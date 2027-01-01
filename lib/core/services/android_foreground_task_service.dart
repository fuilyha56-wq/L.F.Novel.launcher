import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart' as ph;

import '../constants/storage_keys.dart';
import '../storage/local_storage_service.dart';
import '../utils/app_logger.dart';

final androidEnhancedKeepAliveProvider =
    NotifierProvider<AndroidEnhancedKeepAlive, bool>(
      AndroidEnhancedKeepAlive.new,
    );

class AndroidEnhancedKeepAlive extends Notifier<bool> {
  @override
  bool build() =>
      ref
          .watch(localStorageServiceProvider)
          .getSetting<bool>(
            StorageKeys.androidEnhancedKeepAlive,
            defaultValue: false,
          ) ??
      false;

  Future<void> set(bool enabled) async {
    await ref
        .read(localStorageServiceProvider)
        .setSetting(StorageKeys.androidEnhancedKeepAlive, enabled);
    if (ref.mounted) state = enabled;
  }
}

final androidForegroundTaskServiceProvider = Provider((ref) {
  // Watching the preference here would dispose active owners on every toggle.
  final service = AndroidForegroundTaskService(
    enhanced: () => ref.read(androidEnhancedKeepAliveProvider),
  );
  ref.onDispose(() => unawaited(service.close()));
  return service;
});

/// What the notification of the service names.
enum AndroidForegroundTask { ai, imageProcessing, cloudBackup }

/// Shares Android's foreground execution between generation, Agent runs, image
/// processing and cloud backups.
class AndroidForegroundTaskService {
  AndroidForegroundTaskService({
    bool? supported,
    bool Function()? enhanced,
    MethodChannel channel = const MethodChannel(
      'com.lfn.launcher/generation_service',
    ),
    Future<void> Function()? requestNotificationPermission,
    Duration permissionTimeout = defaultPermissionTimeout,
    Duration channelTimeout = const Duration(seconds: 5),
    Duration updateThrottle = defaultUpdateThrottle,
    DateTime Function()? now,
  }) : _supported = supported ?? (!kIsWeb && Platform.isAndroid),
       _enhanced = enhanced ?? (() => false),
       _channel = channel,
       _requestNotificationPermission =
           requestNotificationPermission ?? _requestPermission,
       _permissionTimeout = permissionTimeout,
       _channelTimeout = channelTimeout,
       _updateThrottle = updateThrottle,
       _now = now ?? DateTime.now {
    if (_supported) _channel.setMethodCallHandler(_onPlatformCall);
  }

  static const Duration defaultPermissionTimeout = Duration(seconds: 5);
  static const Duration defaultUpdateThrottle = Duration(milliseconds: 500);
  static const String _tag = 'ForegroundTask';

  final bool _supported;
  final bool Function() _enhanced;
  final MethodChannel _channel;
  final Future<void> Function() _requestNotificationPermission;
  final Duration _permissionTimeout;
  final Duration _channelTimeout;
  final Duration _updateThrottle;
  final DateTime Function() _now;
  Future<void> _pending = Future<void>.value();
  Future<void>? _closing;

  /// The task of each owner.
  final List<AndroidForegroundTask> _tasks = [];

  /// The tasks that the notification names, none while the service is down.
  Set<AndroidForegroundTask> _shownTasks = const {};
  int _session = 0;
  bool _activeEnhanced = false;
  DateTime? _lastUpdateAt;

  Future<void> _invoke(String method, [Object? arguments]) async {
    final call = _channel.invokeMethod<void>(method, arguments);
    await (_activeEnhanced ? call.timeout(_channelTimeout) : call);
  }

  /// Close once when the provider is disposed. Late releases are harmless.
  Future<void> close() => _closing ??= _serialize(() async {
    if (_tasks.isEmpty) return;
    _tasks.clear();
    _shownTasks = const {};
    _lastUpdateAt = null;
    try {
      await _invoke('stop');
    } catch (error) {
      AppLogger.w('Foreground service shutdown failed: $error', _tag);
    }
  });

  /// The returned release is idempotent and belongs to this invocation only.
  Future<Future<void> Function()> acquire([
    AndroidForegroundTask task = AndroidForegroundTask.ai,
  ]) => _acquire(task, extended: false);

  Future<Future<void> Function()> _acquire(
    AndroidForegroundTask task, {
    required bool extended,
  }) async {
    if (!_supported || _closing != null) return () async {};
    final enhanced = _enhanced();
    if (extended && !enhanced) return () async {};
    await _serialize(() async {
      if (_closing != null) return;
      if (_tasks.isEmpty) {
        // Pin the mode until the last lease ends, even across settings sync.
        _activeEnhanced = enhanced;
        if (enhanced) {
          await _safeRequestPermission();
        } else {
          await _requestNotificationPermission();
        }
        if (_closing != null) return;
      }
      final tasks = {..._tasks, task};
      await (_shownTasks.isEmpty ? _start(tasks) : _update(tasks));
      _tasks.add(task);
    });
    Future<void>? released;
    return () => released ??= _serialize(() async {
      if (!_tasks.remove(task)) return;
      if (_tasks.isEmpty) {
        _shownTasks = const {};
        _lastUpdateAt = null;
        await _invoke('stop');
      } else if (_shownTasks.isNotEmpty) {
        await _update(_tasks.toSet());
      }
    });
  }

  /// Runs [action] as a foreground task. It also runs without the service, only
  /// not for long once the user has left the app.
  Future<T> run<T>(
    AndroidForegroundTask task,
    Future<T> Function() action,
  ) {
    if (!_supported || _closing != null) return action();
    return _runWithService(task, action);
  }

  Future<T> _runWithService<T>(
    AndroidForegroundTask task,
    Future<T> Function() action,
  ) async {
    final release = await _logFailure('start', () => acquire(task));
    try {
      return await action();
    } finally {
      if (release != null) await _logFailure('stop', release);
    }
  }

  /// Acquires the foreground service in enhanced mode and degrades to a no-op
  /// release on error.
  Future<Future<void> Function()> tryAcquire({String? context}) async {
    try {
      final release = await _acquire(AndroidForegroundTask.ai, extended: true);
      return () async {
        try {
          await release();
        } catch (error, stackTrace) {
          AppLogger.e(
            context == null
                ? 'Unable to stop Android foreground service'
                : 'Unable to stop Android foreground service ($context)',
            error,
            stackTrace,
            _tag,
          );
        }
      };
    } catch (error, stackTrace) {
      AppLogger.e(
        context == null
            ? 'Unable to start Android foreground service'
            : 'Unable to start Android foreground service ($context)',
        error,
        stackTrace,
        _tag,
      );
      return () async {};
    }
  }

  /// Updates the active foreground notification with throttling (>= 500ms).
  Future<void> updateProgress({
    String? title,
    String? text,
    int? progress,
    int? max,
    bool? indeterminate,
    bool force = false,
  }) async {
    if (!_supported ||
        !_activeEnhanced ||
        _tasks.isEmpty ||
        _shownTasks.isEmpty ||
        _closing != null) {
      return;
    }
    final session = _session;
    final payload = <String, dynamic>{
      'title': ?title,
      'text': ?text,
      'progress': ?progress,
      'max': ?max,
      'indeterminate': ?indeterminate,
    };
    if (payload.isEmpty) return;

    final current = _now();
    if (!force &&
        _lastUpdateAt != null &&
        current.difference(_lastUpdateAt!) < _updateThrottle) {
      return;
    }
    _lastUpdateAt = current;

    try {
      await _serialize(() async {
        if (_tasks.isEmpty ||
            _shownTasks.isEmpty ||
            _closing != null ||
            session != _session) {
          return;
        }
        await _invoke('update', payload);
      });
    } catch (error, stackTrace) {
      AppLogger.w(
        'Failed to update Android foreground notification: $error',
        _tag,
      );
      AppLogger.d(stackTrace.toString(), _tag);
    }
  }

  Future<void> _start(Set<AndroidForegroundTask> tasks) async {
    // Android may end the service again before this call returns.
    _shownTasks = tasks;
    try {
      await _invoke(
        'start',
        _arguments(tasks, includeEnhanced: _activeEnhanced),
      );
      _session++;
      _lastUpdateAt = null;
    } on TimeoutException {
      _shownTasks = const {};
      // The native start may already have run. Stop it before the next
      // queued owner starts, never from a late completion callback.
      try {
        await _invoke('stop');
      } catch (error) {
        AppLogger.w('Foreground start cleanup failed: $error', _tag);
      }
      rethrow;
    } catch (_) {
      _shownTasks = const {};
      rethrow;
    }
  }

  Future<void> _update(Set<AndroidForegroundTask> tasks) async {
    if (setEquals(tasks, _shownTasks)) return;
    _shownTasks = tasks;
    await _logFailure(
      'update',
      () => _invoke('update', _arguments(tasks)),
    );
  }

  static Map<String, Object> _arguments(
    Set<AndroidForegroundTask> tasks, {
    bool includeEnhanced = false,
  }) => {
    'tasks': [for (final task in tasks) task.name],
    if (includeEnhanced) 'enhanced': true,
  };

  Future<void> _onPlatformCall(MethodCall call) async {
    if (call.method != 'interrupted') throw MissingPluginException();
    AppLogger.w('Android interrupted the foreground service', _tag);
    _shownTasks = const {};
  }

  static Future<T?> _logFailure<T>(
    String step,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } catch (error, stackTrace) {
      AppLogger.e(
        'Android foreground service failed to $step',
        error,
        stackTrace,
        _tag,
      );
      return null;
    }
  }

  Future<void> _safeRequestPermission() async {
    try {
      await _requestNotificationPermission().timeout(_permissionTimeout);
    } catch (error, stackTrace) {
      AppLogger.w(
        'Notification permission request failed; continuing foreground start: $error',
        _tag,
      );
      AppLogger.d(stackTrace.toString(), _tag);
    }
  }

  Future<void> _serialize(Future<void> Function() operation) {
    final result = _pending.then((_) => operation());
    // A failed platform call must reach its caller without poisoning later
    // owners' cleanup or acquisition.
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  static Future<void> _requestPermission() async {
    final status = await ph.Permission.notification.status;
    if (status.isDenied) await ph.Permission.notification.request();
  }
}
