import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:synchronized/synchronized.dart';

import '../../../core/constants/storage_keys.dart';
import '../../../core/utils/app_logger.dart';
import '../../models/fixed_tag/fixed_tag_usage_snapshot.dart';
import '../metadata/hash_calculator.dart';

/// 图片内容哈希到固定词使用快照的旁路记录库。
///
/// 结果图字节保持 NovelAI 原样，快照只存在这里；快照按指纹去重。
class FixedTagUsageRecordStore {
  FixedTagUsageRecordStore._internal();

  static final FixedTagUsageRecordStore _instance =
      FixedTagUsageRecordStore._internal();

  factory FixedTagUsageRecordStore() => _instance;

  static final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');

  /// 逐条写入每条都要等一次磁盘；上万条一次写完又会多占几十 MB 内存。
  static const _entriesPerWrite = 256;

  LazyBox<String>? _usageBox;
  LazyBox<String>? _snapshotBox;
  Future<void>? _opening;
  final _access = Lock();
  // 仅供已经预取过元数据的同步 L1 入口，未命中时由异步入口查盘。
  final _recent = <String, FixedTagUsageSnapshot>{};
  static const _maxRecent = 128;

  bool get isReady =>
      (_usageBox?.isOpen ?? false) && (_snapshotBox?.isOpen ?? false);

  Future<void> initialize() {
    if (isReady) return Future.value();
    return _opening ??= _open().whenComplete(() => _opening = null);
  }

  Future<void> _open() async {
    _recent.clear();
    _usageBox = await _openBox(StorageKeys.fixedTagUsageRecordsBox);
    _snapshotBox = await _openBox(StorageKeys.fixedTagUsageSnapshotsBox);
  }

  /// 记录一张图片实际使用的固定词；空 entries 快照同样是权威信号。
  Future<void> record({
    required String contentHash,
    required FixedTagUsageSnapshot snapshot,
    DateTime? recordedAt,
  }) async {
    _requireHash(contentHash, 'contentHash');
    await initialize();
    final fingerprint = snapshot.fingerprint;
    await _writeSnapshot(fingerprint, snapshot.toJson());
    await _writeUsageIfNewer(
      FixedTagUsageRecord(
        contentHash: contentHash,
        fingerprint: fingerprint,
        recordedAt: recordedAt ?? DateTime.now().toUtc(),
      ),
    );
  }

  /// 只读近期命中。首次读取、缓存淘汰后或重启时请使用 [lookupAsync]。
  FixedTagUsageSnapshot? lookup(String contentHash) =>
      isReady ? _recent[contentHash] : null;

  Future<FixedTagUsageSnapshot?> lookupAsync(String contentHash) async {
    if (!_hex64.hasMatch(contentHash)) return null;
    await initialize();
    return _access.synchronized(() async {
      final cached = lookup(contentHash);
      if (cached != null) return cached;
      final usage = _decodeUsage(
        contentHash,
        await _usageBox!.get(contentHash),
      );
      if (usage == null) return null;
      return _remember(usage);
    });
  }

  Future<FixedTagUsageSnapshot?> _remember(FixedTagUsageRecord record) async {
    final snapshot = await snapshotOf(record.fingerprint);
    _recent.remove(record.contentHash);
    if (snapshot != null) {
      if (_recent.length >= _maxRecent) _recent.remove(_recent.keys.first);
      _recent[record.contentHash] = snapshot;
    }
    return snapshot;
  }

  /// 派生副本传播：源图没有记录时不写入。
  Future<void> copy({required String fromHash, required String toHash}) async {
    _requireHash(fromHash, 'fromHash');
    _requireHash(toHash, 'toHash');
    if (fromHash == toHash) return;
    await initialize();
    final usage = _decodeUsage(fromHash, await _usageBox!.get(fromHash));
    if (usage == null) return;
    if (!_snapshotBox!.containsKey(usage.fingerprint)) return;
    await _writeUsageIfNewer(
      FixedTagUsageRecord(
        contentHash: toHash,
        fingerprint: usage.fingerprint,
        recordedAt: DateTime.now().toUtc(),
      ),
    );
  }

  /// 水印、马赛克、DLSS 等重编码副本的传播入口。
  ///
  /// 副本此时已经落盘，记录库未就绪或写入失败都不把这次保存报成失败。
  Future<void> copyForDerivative({
    required Uint8List sourceBytes,
    required Uint8List outputBytes,
  }) async {
    final calculator = FileHashCalculator();
    try {
      await initialize();
      if (_usageBox!.isEmpty) return;
      final hashes = await Future.wait([
        calculator.calculateFromBytesInBackground(sourceBytes),
        calculator.calculateFromBytesInBackground(outputBytes),
      ]);
      await copy(fromHash: hashes[0], toHash: hashes[1]);
    } catch (error, stack) {
      AppLogger.e(
        'Failed to propagate fixed-tag usage to a derivative copy',
        error,
        stack,
        'FixedTagUsageRecordStore',
      );
    }
  }

  Future<FixedTagUsageSnapshot?> snapshotOf(String fingerprint) async {
    if (!isReady || !_hex64.hasMatch(fingerprint)) return null;
    final raw = await _snapshotBox!.get(fingerprint);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return FixedTagUsageSnapshot.fromJson(Map<String, dynamic>.from(decoded));
    } on FormatException {
      return null;
    }
  }

  Future<List<FixedTagUsageRecord>> exportUsage() async {
    if (!isReady) return const [];
    final records = <FixedTagUsageRecord>[];
    for (final key in _usageBox!.keys.toList(growable: false)) {
      if (key is! String) continue;
      final usage = _decodeUsage(key, await _usageBox!.get(key));
      if (usage == null) continue;
      if (!_snapshotBox!.containsKey(usage.fingerprint)) continue;
      records.add(usage);
    }
    records.sort((a, b) => a.contentHash.compareTo(b.contentHash));
    return records;
  }

  Future<Map<String, Map<String, dynamic>>> exportSnapshots() async {
    if (!isReady) return const {};
    final snapshots = <String, Map<String, dynamic>>{};
    for (final key in _snapshotBox!.keys.toList(growable: false)) {
      if (key is! String) continue;
      final snapshot = await snapshotOf(key);
      if (snapshot == null) continue;
      snapshots[key] = snapshot.toJson();
    }
    return snapshots;
  }

  /// 云同步落实目标快照：同一哈希无条件覆盖，让本地等于所选备份。
  Future<void> applySync({
    Map<String, Map<String, dynamic>> snapshots = const {},
    Iterable<FixedTagUsageRecord> usage = const [],
  }) async {
    await initialize();
    for (final fingerprint in snapshots.keys) {
      _requireHash(fingerprint, 'fingerprint');
    }
    for (final record in usage) {
      _requireHash(record.contentHash, 'contentHash');
      _requireHash(record.fingerprint, 'fingerprint');
      if (!snapshots.containsKey(record.fingerprint) &&
          !_snapshotBox!.containsKey(record.fingerprint)) {
        throw ArgumentError.value(
          record.fingerprint,
          'fingerprint',
          'Fixed-tag snapshot is missing for this usage record',
        );
      }
    }
    await _access.synchronized(() async {
      await _putAll(_snapshotBox!, {
        for (final MapEntry(key: fingerprint, value: snapshot)
            in snapshots.entries)
          if (!_snapshotBox!.containsKey(fingerprint)) fingerprint: snapshot,
      }, jsonEncode);
      await _putAll(_usageBox!, {
        for (final record in usage) record.contentHash: record,
      }, _encodeUsage);
      for (final record in usage) {
        _recent.remove(record.contentHash);
      }
    });
  }

  Future<void> removeUsage(Iterable<String> contentHashes) async {
    for (final contentHash in contentHashes) {
      _requireHash(contentHash, 'contentHash');
    }
    await initialize();
    await _access.synchronized(() async {
      await _usageBox!.deleteAll(contentHashes);
      for (final contentHash in contentHashes) {
        _recent.remove(contentHash);
      }
    });
  }

  Future<void> _putAll<T>(
    LazyBox<String> box,
    Map<String, T> values,
    String Function(T value) encode,
  ) async {
    for (final batch in values.entries.slices(_entriesPerWrite)) {
      await box.putAll({
        for (final MapEntry(:key, :value) in batch) key: encode(value),
      });
    }
  }

  Future<void> _writeSnapshot(
    String fingerprint,
    Map<String, dynamic> snapshot,
  ) async {
    if (_snapshotBox!.containsKey(fingerprint)) return;
    await _snapshotBox!.put(fingerprint, jsonEncode(snapshot));
  }

  // LazyBox 的 get 是异步的，时间戳比较和写入必须一起排队。
  Future<void> _writeUsageIfNewer(FixedTagUsageRecord record) =>
      _access.synchronized(() async {
        final existing = _decodeUsage(
          record.contentHash,
          await _usageBox!.get(record.contentHash),
        );
        if (existing != null &&
            existing.recordedAt.isAfter(record.recordedAt)) {
          return;
        }
        await _writeUsage(record);
      });

  Future<void> _writeUsage(FixedTagUsageRecord record) async {
    await _usageBox!.put(record.contentHash, _encodeUsage(record));
    await _remember(record);
  }

  String _encodeUsage(FixedTagUsageRecord record) => jsonEncode({
    'fingerprint': record.fingerprint,
    'recordedAt': record.recordedAt.toUtc().millisecondsSinceEpoch,
  });

  FixedTagUsageRecord? _decodeUsage(String contentHash, String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final fingerprint = decoded['fingerprint'];
      final recordedAt = decoded['recordedAt'];
      if (fingerprint is! String ||
          !_hex64.hasMatch(fingerprint) ||
          recordedAt is! int) {
        return null;
      }
      return FixedTagUsageRecord(
        contentHash: contentHash,
        fingerprint: fingerprint,
        recordedAt: DateTime.fromMillisecondsSinceEpoch(
          recordedAt,
          isUtc: true,
        ),
      );
    } on FormatException {
      return null;
    }
  }

  Future<LazyBox<String>> _openBox(String name) async {
    try {
      return await Hive.openLazyBox<String>(name);
    } catch (error, stack) {
      AppLogger.e(
        'Failed to open fixed-tag usage box $name',
        error,
        stack,
        'FixedTagUsageRecordStore',
      );
      rethrow;
    }
  }

  void _requireHash(String value, String name) {
    if (!_hex64.hasMatch(value)) {
      throw ArgumentError.value(
        value,
        name,
        'Expected a lowercase 64-character SHA-256 hex digest',
      );
    }
  }
}

class FixedTagUsageRecord {
  const FixedTagUsageRecord({
    required this.contentHash,
    required this.fingerprint,
    required this.recordedAt,
  });

  final String contentHash;
  final String fingerprint;
  final DateTime recordedAt;
}
