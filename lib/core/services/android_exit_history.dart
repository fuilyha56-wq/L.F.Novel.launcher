import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Android can terminate a process before Dart has a chance to write a crash
/// report. Only query this optional history during a user-initiated export.
abstract final class AndroidExitHistory {
  static const _channel = MethodChannel('com.lfn.launcher/diagnostics');

  static Future<List<Map<String, int>>> read() async {
    if (!Platform.isAndroid) return const [];
    try {
      final data = await _channel
          .invokeMethod<Object?>('recentExits')
          .timeout(const Duration(seconds: 2));
      return numericRecords(data);
    } on TimeoutException {
      return const [];
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  static List<Map<String, int>> numericRecords(Object? data) {
    if (data is! List) return const [];
    return [
      for (final item in data.take(12))
        if (item case {
          'timestampMs': final int time,
          'reason': final int reason,
        })
          {
            'timestampMs': time,
            'reason': reason,
            for (final key in ['status', 'pssKb', 'rssKb', 'importance'])
              if (item[key] case final int value) key: value,
          },
    ];
  }
}
