import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/services/android_exit_history.dart';

void main() {
  test('exit diagnostics only include bounded numeric system fields', () {
    final sanitized = AndroidExitHistory.numericRecords([
      for (var i = 0; i < 20; i++)
        {
          'timestampMs': i,
          'reason': 3,
          'importance': 100,
          'status': 0,
          'pssKb': 6000,
          'rssKb': 'private',
          'description': 'private',
          'pid': 12345,
        },
    ]);
    expect(sanitized, hasLength(12));
    expect(sanitized.first, {
      'timestampMs': 0,
      'reason': 3,
      'importance': 100,
      'status': 0,
      'pssKb': 6000,
    });
  });

  test('missing or malformed exit data does not block an export', () {
    expect(AndroidExitHistory.numericRecords(null), isEmpty);
    expect(AndroidExitHistory.numericRecords('unavailable'), isEmpty);
    expect(
      AndroidExitHistory.numericRecords([
        null,
        {'timestampMs': 1},
        {'timestampMs': 1, 'reason': 'unavailable'},
      ]),
      isEmpty,
    );
  });
}
