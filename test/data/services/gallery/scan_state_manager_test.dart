import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:nai_launcher/data/services/gallery/scan_config.dart';
import 'package:nai_launcher/data/services/gallery/scan_state_manager.dart';

void main() {
  test('旧版续扫记录按需读取，并发写入首条日志时保留旧日志', () async {
    final dir = await Directory.systemTemp.createTemp('scan_state_lazy_');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final old = await Hive.openBox<String>('scan_state');
    final checkpoint = ScanCheckpoint(
      rootPath: dir.path,
      scanType: ScanType.incremental,
      processedPaths: const {'one', 'two'},
      createdAt: DateTime.now(),
    );
    final previous = ScanLogEntry(
      timestamp: DateTime.now(),
      level: ScanLogLevel.info,
      message: 'previous',
    );
    await old.put('scan_checkpoint', jsonEncode(checkpoint.toJson()));
    await old.put('scan_logs', jsonEncode([previous.toJson()]));
    await old.close();

    final manager = ScanStateManager.instance;
    expect(Hive.isBoxOpen('scan_state'), isFalse);
    manager.logInfo('first');
    final restored = await manager.loadCheckpoint();
    expect(restored?.processedPaths, checkpoint.processedPaths);
    expect(restored?.scanType, checkpoint.scanType);
    expect(manager.logs.map((entry) => entry.message), ['previous', 'first']);
    final lazy = Hive.lazyBox<String>('scan_state');
    await lazy.flush();
    expect(await lazy.get('scan_logs'), contains('first'));
    await manager.clearCheckpoint();
    expect(await manager.loadCheckpoint(), isNull);
  });
}
