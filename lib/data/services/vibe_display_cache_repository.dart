import 'dart:async';
import 'dart:typed_data';

import '../../core/database/utils/lru_cache.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/async_work_pool.dart';
import '../../core/utils/byte_content.dart';
import '../../core/utils/display_thumbnail_utils.dart';
import '../../core/utils/vibe_performance_diagnostics.dart';
import '../models/vibe/vibe_library_entry.dart';
import 'vibe_library_storage_protocol.dart';

/// Owns the lightweight display-entry and thumbnail caches.
///
/// Cache failures never alter full Hive entries; callers can rebuild both
/// caches solely from the repository's source entries.
class VibeDisplayCacheRepository {
  VibeDisplayCacheRepository(this._repository);

  static const _tag = 'VibeLibrary';

  final VibeLibraryRepositoryProtocol _repository;
  final AsyncWorkPool _thumbnailReadPool = AsyncWorkPool(4);
  final Map<String, Future<Uint8List?>> _loadsById = {};
  final _thumbnailWrites = VibeEntryWriteQueue();

  // 重建先取键快照再逐条读；排在它后面的镜像写入才不会被重建结果覆盖或漏掉
  Future<void> _maintenance = Future<void>.value();

  // 缩略图 ≤256px/64KB，256 条上限最多约 16MB
  final LRUCache<String, Uint8List> _memoryThumbnails = LRUCache(maxSize: 256);

  Future<List<VibeLibraryEntry>> getEntries() => _serialized(() async {
    if (await _repository.isDisplayCacheReady()) {
      return _repository.readDisplayEntries();
    }
    return _rebuild();
  });

  Future<List<VibeLibraryEntry>> rebuild() => _serialized(_rebuild);

  Future<List<VibeLibraryEntry>> _rebuild() async {
    final span = VibePerformanceDiagnostics.start(
      'storage.rebuildDisplayEntriesCache',
    );
    final entries = <VibeLibraryEntry>[];
    try {
      await _repository.forEachEntry((entry) async {
        entries.add(entry.toDisplayEntry());
        await Future<void>.delayed(Duration.zero);
      });
      // 展示表替换失败时，下次读取会重新构建。
      await _repository.setDisplayCacheReady(false);
      await _repository.replaceDisplayEntries(entries);
      await _repository.setDisplayCacheReady(true);
      return List.unmodifiable(entries);
    } finally {
      span.finish(details: {'entries': entries.length});
    }
  }

  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _maintenance.then((_) => operation());
    _maintenance = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// 同步读取内存缓存的缩略图；未命中返回 null。
  ///
  /// 卡片重建时先走这里，避免异步读盘期间渲染占位符造成闪烁。
  Uint8List? peekThumbnail(String id) => _memoryThumbnails.get(id);

  Future<Uint8List?> getThumbnail(
    String id, {
    bool Function()? isCancelled,
  }) {
    final memory = _memoryThumbnails.get(id);
    if (memory != null) return Future.value(memory);

    final active = _loadsById[id];
    if (active != null) return active;

    // 用在途请求本身作令牌；失效后同 ID 可立即发起新请求，旧请求不能移除它。
    late final Future<Uint8List?> load;
    bool isCurrent() => identical(_loadsById[id], load);
    load = _thumbnailWrites._pending(id).then<Uint8List?>((_) async {
      if (!isCurrent()) return null;
      try {
        final bytes = await _thumbnailReadPool.run<Uint8List>(
          () => _loadThumbnail(id, isCurrent),
          isCancelled: () => !isCurrent() || (isCancelled?.call() ?? false),
        );
        if (!isCurrent() || bytes == null) return null;
        _memoryThumbnails.put(id, bytes);
        return bytes;
      } finally {
        if (isCurrent()) _loadsById.remove(id);
      }
    });
    _loadsById[id] = load;
    return load;
  }

  void cancelPendingThumbnailLoads() => _loadsById.clear();

  Future<Uint8List?> _loadThumbnail(String id, bool Function() isCurrent) async {
    try {
      final cached = await _repository.readThumbnail(id);
      if (!isCurrent()) return null;
      if (cached != null && cached.isNotEmpty) return cached;
      final entry = await _repository.readEntry(id);
      if (!isCurrent() || entry == null) return null;
      final source = _pickSource(entry);
      if (source == null) return null;
      final thumbnail = await DisplayThumbnailUtils.normalize(source);
      if (!isCurrent() || thumbnail == null || thumbnail.isEmpty) return null;
      // 已开始的落盘不能取消；换图/删除会排在它后面，新读取等删除完成。
      await _thumbnailWrites.run(id, () async {
        if (isCurrent()) await _repository.putThumbnail(id, thumbnail);
      });
      return thumbnail;
    } catch (_) {
      return null;
    }
  }

  static bool hasSameThumbnailSource(
    VibeLibraryEntry before,
    VibeLibraryEntry after,
  ) =>
      before.id == after.id &&
      ByteContent.equals(_pickSource(before), _pickSource(after));

  static Uint8List? _pickSource(VibeLibraryEntry entry) {
    final sources = <Uint8List?>[
      entry.thumbnail,
      entry.vibeThumbnail,
      if (entry.bundledVibePreviews?.isNotEmpty == true)
        entry.bundledVibePreviews!.first,
      entry.rawImageData,
    ];
    for (final source in sources) {
      if (source != null && source.isNotEmpty) return source;
    }
    return null;
  }

  Future<void> entryChanged(VibeLibraryEntry entry) => _invalidateThumbnail(
    entry.id,
    () => _repository.upsertDisplayEntryIfReady(entry),
  );

  Future<void> mirrorEntry(VibeLibraryEntry entry) => _serialized(
    () => _mirror(() => _repository.upsertDisplayEntryIfReady(entry)),
  );

  Future<void> entryDeleted(String id) => _invalidateThumbnail(
    id,
    () => _repository.deleteDisplayEntryIfReady(id),
  );

  Future<void> _invalidateThumbnail(
    String id,
    Future<void> Function() mirror,
  ) async {
    _loadsById.remove(id);
    _memoryThumbnails.remove(id);
    await Future.wait([
      _thumbnailWrites.run(id, () => _repository.deleteThumbnail(id)),
      _serialized(() => _mirror(mirror)),
    ]);
  }

  Future<void> clear() async {
    cancelPendingThumbnailLoads();
    _memoryThumbnails.clear();
    await Future.wait([
      _thumbnailWrites.run(null, _repository.clearThumbnails),
      _serialized(() async {
        await _repository.replaceDisplayEntries(const []);
        await _repository.setDisplayCacheReady(true);
      }),
    ]);
  }

  // 源条目已经写入；镜像失败却保持就绪，旧行会一直被当成最新数据
  Future<void> _mirror(Future<void> Function() write) async {
    try {
      await write();
    } catch (error, stackTrace) {
      try {
        await _repository.setDisplayCacheReady(false);
      } catch (resetError, resetStackTrace) {
        AppLogger.e(
          'Failed to invalidate Vibe display cache',
          resetError,
          resetStackTrace,
          _tag,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}

/// 同一 ID 的写入按顺序执行，null 表示清空全库，前后的写入都不能跨过它。
class VibeEntryWriteQueue {
  final _tails = <Object?, Future<void>>{};

  Future<void> _pending(Object key) =>
      _tails[key] ?? _tails[null] ?? Future<void>.value();

  Future<T> run<T>(Object? key, Future<T> Function() write) async {
    final previous = key == null ? Future.wait(_tails.values) : _pending(key);
    if (key == null) _tails.clear();
    final done = Completer<void>();
    _tails[key] = done.future;
    try {
      await previous;
      return await write();
    } finally {
      // 只把失败传给本次调用者，不影响后续写入。
      if (identical(_tails[key], done.future)) _tails.remove(key);
      done.complete();
    }
  }
}
