import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';

import '../constants/storage_keys.dart';
import '../utils/hive_startup_box_opener.dart';
import '../utils/hive_storage_helper.dart';

final generationHistoryBoxStorageProvider =
    Provider<GenerationHistoryBoxStorage>(
      (ref) => GenerationHistoryBoxStorage(
        isolated: Platform.isAndroid || Platform.isIOS,
      ),
    );

/// Hive box access adapter for [StorageKeys.historyBox] used by generation
/// session history persistence.
class GenerationHistoryBoxStorage {
  const GenerationHistoryBoxStorage({this.isolated = false});

  final bool isolated;
  static const _name = StorageKeys.historyBox;
  static Future<void>? _opening;
  static String? _isolatedInitPath;

  // Opening a LazyBox still verifies every frame in the history file. Use a
  // single owner for the file, including writes made during a cold restore.
  IsolatedLazyBox<dynamic>? get _worker => IsolatedHive.isBoxOpen(_name)
      ? IsolatedHive.lazyBox<dynamic>(_name)
      : null;

  LazyBox<dynamic> get _box => Hive.lazyBox<dynamic>(StorageKeys.historyBox);

  bool get isOpen => Hive.isBoxOpen(_name) || IsolatedHive.isBoxOpen(_name);

  Future<void> ensureOpen() async {
    if (isOpen) return;
    return openAt(await HiveStorageHelper.instance.getPath());
  }

  Future<void> openAt(String path) {
    if (isOpen) return Future.value();
    return _opening ??= _open(path).whenComplete(() => _opening = null);
  }

  Future<void> _open(String path) async {
    if (isolated) {
      if (_isolatedInitPath != path) {
        await IsolatedHive.initFlutter(subDirectory: path);
        _isolatedInitPath = path;
      }
      // Do not treat a worker or transport failure as file corruption. The
      // optional preview can be retried without replacing user history.
      await IsolatedHive.openLazyBox<dynamic>(_name, path: path);
      return;
    }
    await HiveStartupBoxOpener.openLazyBox<dynamic>(_name, hivePath: path);
  }

  static Future<void> close() async {
    await _opening;
    if (IsolatedHive.isBoxOpen(_name)) {
      await IsolatedHive.lazyBox<dynamic>(_name).close();
    }
    if (Hive.isBoxOpen(_name)) await Hive.lazyBox<dynamic>(_name).close();
  }

  Future<Object?> read(String key) => _worker?.get(key) ?? _box.get(key);

  Future<List<String>> keysWithPrefix(String prefix) async {
    if (!isOpen) return const [];
    final worker = _worker;
    final keys = worker == null ? _box.keys : await worker.keys;
    return keys
        .whereType<String>()
        .where((key) => key.startsWith(prefix))
        .toList();
  }

  Future<void> put(String key, Object? value) async {
    if (!isOpen) return;
    await (_worker?.put(key, value) ?? _box.put(key, value));
  }

  Future<void> putAll(Map<String, Object?> entries) async {
    if (!isOpen || entries.isEmpty) return;
    await (_worker?.putAll(entries) ?? _box.putAll(entries));
  }

  Future<void> deleteAll(Iterable<String> keys) async {
    if (!isOpen) return;
    await (_worker?.deleteAll(keys.toList()) ?? _box.deleteAll(keys));
  }
}
