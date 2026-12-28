import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:synchronized/synchronized.dart';

import '../constants/storage_keys.dart';
import '../utils/app_logger.dart';
import '../utils/hive_startup_box_opener.dart';

/// 队列和执行器必须同步看到同一份迁移后的索引。缓存归启动容器所有，
/// 不随自动释放的 storage provider 一起销毁。
final queueIndexBoxesProvider = Provider((ref) => QueueIndexBoxes());

class QueueIndexBoxes {
  final queue = QueueIndexBox(StorageKeys.replicationQueueBox);
  final state = QueueIndexBox(StorageKeys.queueExecutionStateBox);

  Future<void> openLazy(String path) async {
    await queue.openLazy(path, const [StorageKeys.replicationQueueData]);
    await state.openLazy(path, const [
      StorageKeys.queueExecutionStateData,
      StorageKeys.queueFailedTasksData,
    ]);
  }
}

/// 移动端只保留队列、失败池和执行状态的当前值。Hive 仍管理文件、校验、
/// 索引和写入，避免普通 box 在打开时把被替换的旧版内联图片也逐条解码。
class QueueIndexBox {
  QueueIndexBox(this.name);
  QueueIndexBox.opened(Box<String> box) : name = box.name, _box = box;

  final String name;
  BoxBase<String>? _box;
  Map<String, String?>? _values;
  int _revision = 0;
  final _writes = Lock();
  final _unreadable = <String>{};
  int _writesSinceMaintenance = 0;
  bool _replacing = false;

  /// 索引发生变化后，启动时记录的图片引用不能再用于清扫。
  int get revision => _revision;

  BoxBase<String> get _storage => _box ?? Hive.box<String>(name);

  Future<void> openLazy(String path, List<String> keys) async {
    if (_box?.isOpen ?? false) return;
    await HiveStartupBoxOpener.openLazyBox<String>(
      name,
      hivePath: path,
      openBoxOverride: () => _open(path),
    );
    final box = Hive.lazyBox<String>(name);
    final values = <String, String?>{};
    _unreadable.clear();
    for (final key in keys) {
      try {
        values[key] = await box.get(key);
      } catch (error) {
        // 单项损坏不能卡住整个应用，也不能当作空队列保存或清扫。
        _unreadable.add(key);
        AppLogger.w('Cannot read $name.$key: ${error.runtimeType}', 'Queue');
      }
    }
    _revision++;
    _box = box;
    _values = values;
  }

  // Hive 默认在写入期间自动压缩。旧版内联图片会让连续废帧大到
  // 无法一次装入内存，移动端改用下面受控的维护入口。
  Future<LazyBox<String>> _open(String path) => Hive.openLazyBox<String>(
    name,
    path: path,
    compactionStrategy: (_, _) => false,
  );

  void _checkReadable(String key) {
    if (_unreadable.contains(key)) throw HiveError('Unreadable queue index');
  }

  String? get(String key) {
    final values = _values;
    if (values == null) return (_storage as Box<String>).get(key);
    _checkReadable(key);
    if (!_replacing && !_storage.isOpen) throw HiveError('Queue box is closed');
    return values[key];
  }

  Future<void> put(String key, String value) => _write(key, value);

  Future<void> delete(String key) => _write(key, null);

  Future<void> _write(String key, String? value) async {
    _checkReadable(key);
    _revision++;
    final values = _values;
    Future<void> commit() async {
      if (value == null) {
        await _storage.delete(key);
      } else {
        await _storage.put(key, value);
      }
      values?[key] = value;
    }

    if (values == null) return commit();
    await _writes.synchronized(() async {
      await commit();
      if (++_writesSinceMaintenance >= 60) {
        try {
          await _compactMobile();
        } catch (error) {
          AppLogger.w(
            'Queue maintenance failed: ${error.runtimeType}',
            'Queue',
          );
        }
      }
    });
  }

  Future<void> compact() => _values == null
      ? _storage.compact()
      : _writes.synchronized(_compactMobile);

  Future<void> _compactMobile() async {
    _writesSinceMaintenance = 0;
    final box = _storage;
    final path = box.path;
    if (path == null || !box.isOpen || _unreadable.isNotEmpty) return;
    final file = File(path);
    if (await file.length() <= 8 << 20) return box.compact();

    // Hive CE 的 compact 会按被跳过的连续字节数分配缓冲。只在当前
    // 小索引涵盖所有键时重建大文件，遇到未知键或大活跃任务保留原文件。
    final live = <String, String>{};
    for (final key in box.keys) {
      final value = _values![key];
      if (key is! String || value == null || value.length > 1 << 20) return;
      if (await (box as LazyBox<String>).get(key) != value) return;
      live[key] = value;
    }
    final temp = await file.parent.createTemp('queue_compaction_');
    final scratch = '${name}_compacted';
    try {
      final copy = await Hive.openLazyBox<String>(scratch, path: temp.path);
      try {
        await copy.putAll(live);
        await copy.flush();
      } finally {
        await copy.close();
      }
      final check = await Hive.openLazyBox<String>(
        scratch,
        path: temp.path,
        crashRecovery: false,
      );
      final replacement = File(check.path!);
      try {
        if (check.length != live.length) {
          throw HiveError('Incomplete queue copy');
        }
        for (final entry in live.entries) {
          if (await check.get(entry.key) != entry.value) {
            throw HiveError('Invalid queue copy');
          }
        }
      } finally {
        await check.close();
      }

      // 同一目录下验证通过后才原子替换。写入在锁外等待，同步读取
      // 始终使用同一份已提交值。重命名失败时重新打开原文件。
      _replacing = true;
      try {
        await box.close();
        try {
          await replacement.rename(path);
        } finally {
          _box = await _open(file.parent.path);
        }
      } finally {
        _replacing = false;
      }
    } finally {
      await temp.delete(recursive: true);
    }
  }
}
