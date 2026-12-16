import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart' as ph;

import '../utils/app_logger.dart';

final androidForegroundTaskServiceProvider = Provider((ref) {
  final service = AndroidForegroundTaskService();
  ref.onDispose(() => unawaited(service.close()));
  return service;
});

/// Shares Android's foreground execution between generation and Agent runs.
class AndroidForegroundTaskService {
  AndroidForegroundTaskService({
    bool? supported,
    MethodChannel channel = const MethodChannel(
      'com.lfn.launcher/generation_service',
    ),
    Future<void> Function()? requestNotificationPermission,
    Duration permissionTimeout = defaultPermissionTimeout,
    Duration channelTimeout = const Duration(seconds: 5),
    Duration updateThrottle = defaultUpdateThrottle,
    DateTime Function()? now,
  }) : _supported = supported ?? (!kIsWeb && Platform.isAndroid),
       _channel = channel,
       _requestNotificationPermission =
           requestNotificationPermission ??
           (() => _requestPermission(timeout: permissionTimeout)),
       _permissionTimeout = permissionTimeout,
       _channelTimeout = channelTimeout,
       _updateThrottle = updateThrottle,
       _now = now ?? DateTime.now;

  static const Duration defaultPermissionTimeout = Duration(seconds: 5);
  static const Duration defaultUpdateThrottle = Duration(milliseconds: 500);
  static const String _tag = 'AndroidForeground';

  final bool _supported;
  final MethodChannel _channel;
  final Future<void> Function() _requestNotificationPermission;
  final Duration _permissionTimeout;
  final Duration _channelTimeout;
  final Duration _updateThrottle;
  final DateTime Function() _now;
  Future<void> _pending = Future<void>.value();
  Future<void>? _closing;
  int _owners = 0;
  int _session = 0;
  DateTime? _lastUpdateAt;

  Future<void> _invoke(String method, [Object? arguments]) async {
    await _channel.invokeMethod<void>(method, arguments).timeout(_channelTimeout);
  }

  /// Avoid an async gap before starting work on platforms without this service.
  Future<T> run<T>(Future<T> Function() work, {required String context}) async {
    if (!_supported) return work();
    final release = await tryAcquire(context: context);
    try {
      return await work();
    } finally {
      await release();
    }
  }

  /// Close once when the provider is disposed. Late releases are harmless.
  Future<void> close() => _closing ??= _serialize(() async {
    if (_owners == 0) return;
    _owners = 0;
    _lastUpdateAt = null;
    try {
      await _invoke('stop');
    } catch (error) {
      AppLogger.w('Foreground service shutdown failed: $error', _tag);
    }
  });

  /// The returned release is idempotent and belongs to this invocation only.
  Future<Future<void> Function()> acquire() async {
    if (!_supported || _closing != null) return () async {};
    await _serialize(() async {
      if (_closing != null) return;
      if (_owners == 0) {
        await _safeRequestPermission();
        if (_closing != null) return;
        try {
          await _invoke('start');
        } on TimeoutException {
          // The native start may already have run. Stop it before the next
          // queued owner starts, never from a late completion callback.
          try {
            await _invoke('stop');
          } catch (error) {
            AppLogger.w('Foreground start cleanup failed: $error', _tag);
          }
          rethrow;
        }
        _session++;
        _lastUpdateAt = null;
      }
      _owners++;
    });
    Future<void>? released;
    return () => released ??= _serialize(() async {
      if (_owners <= 0) return;
      _owners--;
      if (_owners == 0) {
        _lastUpdateAt = null;
        await _invoke('stop');
      }
    });
  }

  /// Acquires the foreground service and degrades to a no-op release on error.
  Future<Future<void> Function()> tryAcquire({String? context}) async {
    try {
      final release = await acquire();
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
    if (!_supported || _owners <= 0 || _closing != null) return;
    final session = _session;
    final payload = <String, dynamic>{
      if (title != null) 'title': title,
      if (text != null) 'text': text,
      if (progress != null) 'progress': progress,
      if (max != null) 'max': max,
      if (indeterminate != null) 'indeterminate': indeterminate,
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
        if (_owners <= 0 || _closing != null || session != _session) return;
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
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  static Future<void> _requestPermission({
    Duration timeout = defaultPermissionTimeout,
  }) async {
    try {
      final notificationStatus = await ph.Permission.notification.status
          .timeout(timeout);
      if (notificationStatus.isDenied) {
        await ph.Permission.notification.request().timeout(timeout);
      }
    } on TimeoutException catch (error) {
      AppLogger.w(
        'Notification permission request timed out after ${timeout.inMilliseconds}ms: $error',
        _tag,
      );
    } catch (error) {
      AppLogger.w(
        'Notification permission check failed; continuing: $error',
        _tag,
      );
    }
  }
}
