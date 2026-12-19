import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../core/database/database_manager.dart';
import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/decoded_image_size.dart';
import '../../../core/utils/isolate_pool.dart';
import '../../repositories/gallery_folder_repository.dart';
import 'tiled_upscale_backend.dart';
import 'tiled_upscale_exception.dart';
import 'tiled_upscale_plan.dart';
import 'tiled_upscale_request.dart';
import 'tiled_upscale_resampler.dart';
import 'tiled_upscale_stitcher.dart';

bool _isSafeLocalPath(String path) =>
    p.isAbsolute(path) &&
    !path.replaceAll('\\', '/').startsWith('//') &&
    !path.contains('\x00');

/// Immutable, validated snapshot of the user-selected tiled upscale source.
///
/// The bytes inspected during preview are the exact bytes resampled on start;
/// mutable filesystem paths are never reopened after inspection.
final class TiledUpscaleSource {
  const TiledUpscaleSource._({
    required this.bytes,
    required this.width,
    required this.height,
    required this.digest,
    required this.hasLfnMarker,
  });

  static const int maxBytes = 128 * 1024 * 1024;
  static const int maxSourceDimension = 16384;
  static const int maxSourcePixels = 32 * 1024 * 1024;

  final Uint8List bytes;
  final int width;
  final int height;
  final String digest;
  final bool hasLfnMarker;

  double get aspectRatio => width / height;

  TiledUpscalePlan plan(
    int scale, {
    int maxTileEdge = TiledUpscalePlan.maxTileEdge,
    int minOverlap = TiledUpscalePlan.defaultMinOverlap,
  }) => TiledUpscalePlan.create(
    sourceWidth: width,
    sourceHeight: height,
    scale: scale,
    maxTileEdge: maxTileEdge,
    minOverlap: minOverlap,
  );

  static Future<TiledUpscaleSource> fromBytes(Uint8List input) {
    _checkLength(input.length);
    return ComputeGate().runCompute(
      inspectSync,
      Uint8List.fromList(input),
      debugLabel: 'tiled-upscale-source-bytes',
    );
  }

  static Future<TiledUpscaleSource> fromFile(File file) => ComputeGate()
      .runCompute(_readFileSync, file.path, debugLabel: 'tiled-upscale-source');

  static void _checkLength(int length) {
    if (length < 1) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
    if (length > maxBytes) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSize);
    }
  }

  static TiledUpscaleSource _readFileSync(String path) {
    if (!_isSafeLocalPath(path)) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
    try {
      final handle = File(path).openSync();
      try {
        final length = handle.lengthSync();
        _checkLength(length);
        final data = handle.readSync(length);
        if (data.length != length || handle.lengthSync() != length) {
          throw const TiledUpscaleException(
            TiledUpscaleException.invalidSource,
          );
        }
        return inspectSync(data);
      } finally {
        handle.closeSync();
      }
    } on FileSystemException {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
  }

  static TiledUpscaleSource inspectSync(Uint8List bytes) {
    _checkLength(bytes.length);
    final container = LfnImageContainer.inspect(bytes);
    final size = DecodedImageSize.readHeader(bytes);
    if (container == LfnImageContainer.unknown || size == null) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
    final width = size.$1;
    final height = size.$2;
    if (width < 1 ||
        height < 1 ||
        width > maxSourceDimension ||
        height > maxSourceDimension ||
        width > maxSourcePixels ~/ height) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSize);
    }
    try {
      final info = img.findDecoderForData(bytes)?.startDecode(bytes);
      if (info == null ||
          info.numFrames > 1 ||
          info.width * info.height != width * height) {
        throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
      }
    } on TiledUpscaleException {
      rethrow;
    } on Object {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }

    return TiledUpscaleSource._(
      bytes: bytes.asUnmodifiableView(),
      width: width,
      height: height,
      digest: sha256.convert(bytes).toString(),
      hasLfnMarker: container.hasMarker,
    );
  }
}

/// Lifecycle stages reported during a tiled upscale execution.
enum TiledUpscaleStage {
  preparing,
  rendering,
  stitching,
  watermarking,
  saving,
  completed,
}

/// Progress snapshot emitted while running a tiled upscale job.
final class TiledUpscaleProgress {
  const TiledUpscaleProgress({
    required this.stage,
    required this.completedTiles,
    required this.totalTiles,
    this.failedIndices = const <int>[],
    this.retryingAfterSeconds,
  });

  final TiledUpscaleStage stage;
  final int completedTiles;
  final int totalTiles;
  final List<int> failedIndices;
  final int? retryingAfterSeconds;

  double get fraction =>
      totalTiles <= 0 ? 0.0 : (completedTiles / totalTiles).clamp(0.0, 1.0);

  int get remainingTiles =>
      math.max(0, totalTiles - completedTiles - failedIndices.length);
}

/// Final result of a completed tiled upscale run.
final class TiledUpscaleRunResult {
  const TiledUpscaleRunResult({
    required this.savedPath,
    required this.width,
    required this.height,
    required this.seed,
    required this.plan,
    required this.watermarkSigned,
    this.outputBytes,
  });

  final String savedPath;
  final Uint8List? outputBytes;
  final int width;
  final int height;
  final int seed;
  final TiledUpscalePlan plan;
  final bool watermarkSigned;
}

/// Disk-backed temporary cache of completed tile PNGs for one logical upscale
/// run, preserving paid tile results across explicit user retries without
/// double-charging.
final class TiledUpscaleSessionCache {
  TiledUpscaleSessionCache._({
    required this.runId,
    required this.signature,
    required this.seed,
    required this.directory,
  });

  static const _uuid = Uuid();

  final String runId;
  final String signature;
  final int seed;
  final Directory directory;
  final Set<int> _completedIndices = <int>{};
  final Set<int> _failedIndices = <int>{};
  bool _disposed = false;

  Set<int> get completedIndices => Set<int>.unmodifiable(_completedIndices);
  Set<int> get failedIndices => Set<int>.unmodifiable(_failedIndices);
  bool get isDisposed => _disposed;

  static Future<TiledUpscaleSessionCache> create({
    required String signature,
    required int seed,
    Directory? baseDirectory,
    String? runId,
  }) async {
    final id = runId ?? _uuid.v4();
    final parent = baseDirectory ?? Directory.systemTemp;
    final dir = Directory(p.join(parent.path, 'lfn_tiled_upscale_$id'));
    await dir.create(recursive: true);
    return TiledUpscaleSessionCache._(
      runId: id,
      signature: signature,
      seed: seed,
      directory: dir,
    );
  }

  File tileFile(int index) => File(p.join(directory.path, 'tile_$index.png'));

  bool hasCompletedTile(int index) =>
      !_disposed &&
      _completedIndices.contains(index) &&
      tileFile(index).existsSync();

  Future<void> putTile(int index, Uint8List pngBytes) async {
    if (_disposed) {
      throw StateError('TiledUpscaleSessionCache has been disposed');
    }
    final target = tileFile(index);
    final temp = File(p.join(directory.path, '.tile_$index.${_uuid.v4()}.part'));
    try {
      await temp.writeAsBytes(pngBytes, flush: true);
      if (await target.exists()) {
        await target.delete();
      }
      await temp.rename(target.path);
      _completedIndices.add(index);
      _failedIndices.remove(index);
    } catch (_) {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<Uint8List?> readTile(int index) async {
    if (!hasCompletedTile(index)) return null;
    return tileFile(index).readAsBytes();
  }

  Map<int, String> completedTilePaths() {
    final paths = <int, String>{};
    for (final index in _completedIndices) {
      final file = tileFile(index);
      if (file.existsSync()) {
        paths[index] = file.path;
      }
    }
    return Map<int, String>.unmodifiable(paths);
  }

  void markFailed(int index) {
    if (!_disposed && !_completedIndices.contains(index)) {
      _failedIndices.add(index);
    }
  }

  void clearFailed(int index) => _failedIndices.remove(index);

  void clearAllFailed() => _failedIndices.clear();

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _completedIndices.clear();
    _failedIndices.clear();
    try {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } on FileSystemException {
      // Best-effort temp cleanup.
    }
  }
}

/// Orchestrates zero-cloud-storage tiled upscaling:
/// 1. Guards source & validates parameters
/// 2. Slices global-phase Catmull-Rom tiles
/// 3. Dispatches tiles up to effective concurrency with strict anti-double-charge
///    retry policy (ONLY `429` up to 2 retries; never `5xx` or timeouts)
/// 4. Caches completed tile PNGs on disk so partial failures support safe retries
/// 5. Stitches via 2-stage seam-free row-strip stitcher into a streaming PNG
/// 6. Optionally watermarks via LFN `/api/images/editor-export` (`<= 128 MiB`)
/// 7. Atomically commits to local gallery folder and updates gallery index
final class TiledUpscaleService {
  TiledUpscaleService({
    Future<String?> Function()? resolveGalleryRoot,
    Future<void> Function(String path, int width, int height)? indexSavedImage,
    Future<void> Function(Duration duration)? delay,
    Directory? tempBaseDirectory,
    void Function()? onRunStart,
    void Function()? onRunEnd,
  }) : _resolveGalleryRoot =
           resolveGalleryRoot ?? GalleryFolderRepository.instance.getRootPath,
       _indexSavedImage = indexSavedImage ?? _defaultIndexSavedImage,
       _delay = delay ?? Future<void>.delayed,
       _tempBaseDirectory = tempBaseDirectory,
       _onRunStart = onRunStart,
       _onRunEnd = onRunEnd;

  static const int maxRateLimitRetries = 2;
  static const int defaultMaxInMemoryOutputBytes = 16 * 1024 * 1024;
  static const _uuid = Uuid();

  final Future<String?> Function() _resolveGalleryRoot;
  final Future<void> Function(String path, int width, int height)
  _indexSavedImage;
  final Future<void> Function(Duration duration) _delay;
  final Directory? _tempBaseDirectory;
  final void Function()? _onRunStart;
  final void Function()? _onRunEnd;

  /// Resolves a deterministic non-zero base seed for a run.
  static int resolveRunSeed(TiledUpscaleRequest request, {math.Random? rng}) {
    final explicit = request.seed;
    if (explicit != null && explicit > 0) return explicit;
    return (rng ?? math.Random()).nextInt(0x7FFFFFFE) + 1;
  }

  /// Derives a deterministic non-zero per-tile seed from [baseSeed] and [tileIndex].
  static int tileSeedFor(int baseSeed, int tileIndex) {
    final raw = (baseSeed + tileIndex) % 0xFFFFFFFF;
    return raw <= 0 ? 1 : raw;
  }

  /// Creates a caller-owned [TiledUpscaleSessionCache] whose seed and
  /// signature match [run], enabling zero-double-charge retry of failed tiles
  /// if [run] throws [TiledUpscaleException.partialFailure].
  Future<TiledUpscaleSessionCache> createSessionCache({
    required TiledUpscaleSource source,
    required TiledUpscaleRequest request,
    required TiledUpscaleTileBackend backend,
    int? seed,
  }) {
    request.validate();
    final resolvedSeed = seed ?? resolveRunSeed(request);
    final signature = request.cacheSignature(
      sourceDigest: source.digest,
      sourceWidth: source.width,
      sourceHeight: source.height,
      resolvedSeed: resolvedSeed,
      backend: backend.kind,
    );
    return TiledUpscaleSessionCache.create(
      signature: signature,
      seed: resolvedSeed,
      baseDirectory: _tempBaseDirectory,
    );
  }

  /// Runs a full tiled upscale job (or resumes failed/missing tiles from
  /// [sessionCache] without re-requesting completed tiles).
  Future<TiledUpscaleRunResult> run({
    required TiledUpscaleSource source,
    required TiledUpscaleRequest request,
    required TiledUpscaleTileBackend backend,
    CancelToken? cancelToken,
    bool Function()? isCancelled,
    void Function(TiledUpscaleProgress progress)? onProgress,
    TiledUpscaleSessionCache? sessionCache,
    String? outputDirectory,
    bool includeOutputBytes = false,
    int maxInMemoryOutputBytes = defaultMaxInMemoryOutputBytes,
  }) async {
    bool cancelled() =>
        (cancelToken?.isCancelled ?? false) || (isCancelled?.call() ?? false);

    void checkCancelled() {
      if (cancelled()) {
        throw const TiledUpscaleException(TiledUpscaleException.cancelled);
      }
    }

    _onRunStart?.call();
    TiledUpscaleSessionCache? ownedCache;
    File? partFile;
    File? wmPartFile;
    var ownsPart = false;
    var ownsWmPart = false;

    try {
      checkCancelled();
      request.validate();
      backend.guardSource(source.bytes);

      final plan = source.plan(request.scale);
      final rootDir = outputDirectory ?? await _resolveGalleryRoot();
      if (rootDir == null || !_isSafeLocalPath(rootDir)) {
        throw const TiledUpscaleException(
          TiledUpscaleException.saveFailed,
          detail: 'gallery_root_unavailable',
        );
      }

      final resolvedSeed = sessionCache != null && !sessionCache.isDisposed
          ? sessionCache.seed
          : resolveRunSeed(request);
      final expectedSignature = request.cacheSignature(
        sourceDigest: source.digest,
        sourceWidth: source.width,
        sourceHeight: source.height,
        resolvedSeed: resolvedSeed,
        backend: backend.kind,
      );

      final TiledUpscaleSessionCache cache;
      if (sessionCache != null &&
          !sessionCache.isDisposed &&
          sessionCache.signature == expectedSignature) {
        cache = sessionCache;
        cache.clearAllFailed();
      } else {
        ownedCache = await TiledUpscaleSessionCache.create(
          signature: expectedSignature,
          seed: resolvedSeed,
          baseDirectory: _tempBaseDirectory,
        );
        cache = ownedCache;
      }

      onProgress?.call(
        TiledUpscaleProgress(
          stage: TiledUpscaleStage.preparing,
          completedTiles: cache.completedIndices.length,
          totalTiles: plan.tileCount,
        ),
      );

      checkCancelled();
      final decodedSource = await TiledUpscaleDecodedSource.decodeAsync(
        source.bytes,
      );
      checkCancelled();

      final concurrency = await backend.resolveConcurrency(
        request,
        cancelToken: cancelToken,
      );
      final effectiveConcurrency = concurrency.clamp(
        TiledUpscaleRequest.minConcurrency,
        backend.kind == TiledUpscaleBackendKind.nai
            ? TiledUpscaleRequest.naiFixedConcurrency
            : TiledUpscaleRequest.maxLfnConcurrency,
      );
      checkCancelled();

      // Determine pending tiles that are not yet cached.
      final pending = ListQueue<TiledUpscaleTile>();
      for (final tile in plan.tiles) {
        if (!cache.hasCompletedTile(tile.index)) {
          pending.add(tile);
        }
      }

      onProgress?.call(
        TiledUpscaleProgress(
          stage: TiledUpscaleStage.rendering,
          completedTiles: cache.completedIndices.length,
          totalTiles: plan.tileCount,
        ),
      );

      if (pending.isNotEmpty) {
        await _executePendingTiles(
          plan: plan,
          pending: pending,
          decodedSource: decodedSource,
          request: request,
          backend: backend,
          cache: cache,
          baseSeed: resolvedSeed,
          concurrency: effectiveConcurrency,
          cancelToken: cancelToken,
          isCancelled: cancelled,
          onProgress: onProgress,
        );
      }

      checkCancelled();

      // Stage: Stitching
      onProgress?.call(
        TiledUpscaleProgress(
          stage: TiledUpscaleStage.stitching,
          completedTiles: plan.tileCount,
          totalTiles: plan.tileCount,
        ),
      );

      final saveDir = Directory(p.join(rootDir, 'Upscale'));
      await saveDir.create(recursive: true);
      if (await FileSystemEntity.type(saveDir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const TiledUpscaleException(
          TiledUpscaleException.saveFailed,
          detail: 'invalid_save_directory',
        );
      }

      final id = _uuid.v4();
      partFile = File(p.join(saveDir.path, '.$id.part'));
      await partFile.create(exclusive: true);
      ownsPart = true;

      await TiledUpscaleStitcher.stitchTileFilesToFile(
        plan: plan,
        tilePaths: cache.completedTilePaths(),
        outputPath: partFile.path,
      );
      checkCancelled();

      // Stage: Optional lossless watermarking (LFN /api/images/editor-export)
      var watermarkSigned = false;
      onProgress?.call(
        TiledUpscaleProgress(
          stage: TiledUpscaleStage.watermarking,
          completedTiles: plan.tileCount,
          totalTiles: plan.tileCount,
        ),
      );
      final watermarked = await backend.watermarkStitchedPng(
        partFile,
        cancelToken: cancelToken,
      );
      checkCancelled();
      if (watermarked.bytes != null && watermarked.signed) {
        wmPartFile = File(p.join(saveDir.path, '.$id.wm.part'));
        await wmPartFile.create(exclusive: true);
        ownsWmPart = true;
        await wmPartFile.writeAsBytes(watermarked.bytes!, flush: true);
        if (await partFile.exists()) {
          await partFile.delete();
        }
        await wmPartFile.rename(partFile.path);
        ownsWmPart = false;
        watermarkSigned = true;
      }

      // Stage: Atomic local save & gallery index
      onProgress?.call(
        TiledUpscaleProgress(
          stage: TiledUpscaleStage.saving,
          completedTiles: plan.tileCount,
          totalTiles: plan.tileCount,
        ),
      );
      checkCancelled();

      final finalPath = p.join(
        saveDir.path,
        'tiled_${request.scale}x_$id.png',
      );
      if (FileSystemEntity.typeSync(finalPath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const TiledUpscaleException(
          TiledUpscaleException.saveFailed,
          detail: 'output_path_collision',
        );
      }
      await partFile.rename(finalPath);
      ownsPart = false;

      await _indexSavedImage(finalPath, plan.outputWidth, plan.outputHeight);

      Uint8List? outputBytes;
      if (includeOutputBytes) {
        final finalFile = File(finalPath);
        final fileSize = await finalFile.length();
        if (fileSize <= maxInMemoryOutputBytes) {
          outputBytes = await finalFile.readAsBytes();
        }
      }

      // Clean up tile cache on full completion.
      await cache.dispose();
      ownedCache = null;

      onProgress?.call(
        TiledUpscaleProgress(
          stage: TiledUpscaleStage.completed,
          completedTiles: plan.tileCount,
          totalTiles: plan.tileCount,
        ),
      );

      return TiledUpscaleRunResult(
        savedPath: finalPath,
        outputBytes: outputBytes,
        width: plan.outputWidth,
        height: plan.outputHeight,
        seed: resolvedSeed,
        plan: plan,
        watermarkSigned: watermarkSigned,
      );
    } on FileSystemException {
      throw const TiledUpscaleException(TiledUpscaleException.saveFailed);
    } finally {
      try {
        if (ownsWmPart && wmPartFile != null && await wmPartFile.exists()) {
          await wmPartFile.delete();
        }
      } catch (_) {}
      try {
        if (ownsPart && partFile != null && await partFile.exists()) {
          await partFile.delete();
        }
      } catch (_) {}
      try {
        // Dispose any internal cache (caller-supplied caches stay alive on
        // failure so the UI can retry failed tiles without double-charging).
        if (ownedCache != null) {
          await ownedCache.dispose();
        }
      } finally {
        _onRunEnd?.call();
      }
    }
  }

  Future<void> _executePendingTiles({
    required TiledUpscalePlan plan,
    required ListQueue<TiledUpscaleTile> pending,
    required TiledUpscaleDecodedSource decodedSource,
    required TiledUpscaleRequest request,
    required TiledUpscaleTileBackend backend,
    required TiledUpscaleSessionCache cache,
    required int baseSeed,
    required int concurrency,
    required CancelToken? cancelToken,
    required bool Function() isCancelled,
    required void Function(TiledUpscaleProgress progress)? onProgress,
  }) async {
    final workerCount = math.min(concurrency, pending.length);
    var stopDispatch = false;
    TiledUpscaleException? fatalError;
    TiledUpscaleException? firstTileError;
    final failedIndices = <int>{};

    void emitProgress({int? retryingAfterSeconds}) {
      if (isCancelled()) return;
      final sortedFailed = failedIndices.toList()..sort();
      onProgress?.call(
        TiledUpscaleProgress(
          stage: TiledUpscaleStage.rendering,
          completedTiles: cache.completedIndices.length,
          totalTiles: plan.tileCount,
          failedIndices: sortedFailed,
          retryingAfterSeconds: retryingAfterSeconds,
        ),
      );
    }

    Future<void> worker() async {
      while (!stopDispatch && !isCancelled() && pending.isNotEmpty) {
        final tile = pending.removeFirst();
        if (cache.hasCompletedTile(tile.index)) continue;

        try {
          final tilePng = await TiledUpscaleResampler.sliceTilePngAsync(
            source: decodedSource,
            plan: plan,
            tile: tile,
          );
          if (isCancelled()) {
            stopDispatch = true;
            return;
          }

          final tileInput = TiledUpscaleTileInput(
            tile: tile,
            pngBytes: tilePng,
            request: request,
            seed: tileSeedFor(baseSeed, tile.index),
          );

          final renderedPng = await _renderTileWithRateLimitRetry(
            tileInput: tileInput,
            backend: backend,
            cancelToken: cancelToken,
            isCancelled: isCancelled,
            onRateLimitWait: (seconds) =>
                emitProgress(retryingAfterSeconds: seconds),
          );

          // Persist paid tile result even if another sibling worker failed
          // while this request was already in flight, so retries never double-charge.
          await cache.putTile(tile.index, renderedPng);
          failedIndices.remove(tile.index);
          emitProgress();
        } on TiledUpscaleException catch (error) {
          if (error.isCancelled || isCancelled()) {
            stopDispatch = true;
            return;
          }
          failedIndices.add(tile.index);
          cache.markFailed(tile.index);
          firstTileError ??= error;
          stopDispatch = true;
          if (_isFatalError(error)) {
            fatalError ??= error;
          }
          emitProgress();
          return;
        } on Object catch (error) {
          if (isCancelled()) {
            stopDispatch = true;
            return;
          }
          failedIndices.add(tile.index);
          cache.markFailed(tile.index);
          firstTileError ??= TiledUpscaleException(
            TiledUpscaleException.failed,
            detail: error.runtimeType.toString(),
          );
          stopDispatch = true;
          emitProgress();
          return;
        }
      }
    }

    await Future.wait(
      List<Future<void>>.generate(workerCount, (_) => worker()),
    );

    if (isCancelled()) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }

    if (fatalError != null) {
      final sortedFailed = failedIndices.toList()..sort();
      throw TiledUpscaleException(
        fatalError!.code,
        detail: fatalError!.detail,
        status: fatalError!.status,
        retryAfter: fatalError!.retryAfter,
        failedTileIndices: sortedFailed,
      );
    }

    if (failedIndices.isNotEmpty ||
        cache.completedIndices.length < plan.tileCount) {
      final sortedFailed = failedIndices.toList()..sort();
      final err = firstTileError;
      if (cache.completedIndices.isNotEmpty) {
        throw TiledUpscaleException(
          TiledUpscaleException.partialFailure,
          detail: err?.code ?? TiledUpscaleException.failed,
          status: err?.status,
          retryAfter: err?.retryAfter,
          failedTileIndices: sortedFailed,
        );
      }
      throw TiledUpscaleException(
        err?.code ?? TiledUpscaleException.failed,
        detail: err?.detail,
        status: err?.status,
        retryAfter: err?.retryAfter,
        failedTileIndices: sortedFailed,
      );
    }
  }

  /// Anti-double-charge execution policy:
  /// - ONLY auto-retries `429` (`TiledUpscaleException.rateLimit`), honoring
  ///   `Retry-After`, at most [maxRateLimitRetries] (2) times.
  /// - Pre-charge `401 invalid_api_key` is already handled once inside `LfnApiClient`.
  /// - NEVER auto-retries `5xx`, timeouts, network errors, `402`, or unknown outcomes!
  Future<Uint8List> _renderTileWithRateLimitRetry({
    required TiledUpscaleTileInput tileInput,
    required TiledUpscaleTileBackend backend,
    required CancelToken? cancelToken,
    required bool Function() isCancelled,
    required void Function(int seconds) onRateLimitWait,
  }) async {
    for (var attempt = 0; attempt <= maxRateLimitRetries; attempt++) {
      if (isCancelled()) {
        throw const TiledUpscaleException(TiledUpscaleException.cancelled);
      }
      try {
        return await backend.renderTile(tileInput, cancelToken: cancelToken);
      } on TiledUpscaleException catch (error) {
        if (error.code == TiledUpscaleException.rateLimit &&
            attempt < maxRateLimitRetries) {
          final waitSeconds = (error.retryAfter ?? (2 * (attempt + 1))).clamp(
            1,
            60,
          );
          onRateLimitWait(waitSeconds);
          await _cancellableDelay(
            Duration(seconds: waitSeconds),
            cancelToken: cancelToken,
            isCancelled: isCancelled,
          );
          continue;
        }
        rethrow;
      }
    }
    throw const TiledUpscaleException(TiledUpscaleException.rateLimit);
  }

  Future<void> _cancellableDelay(
    Duration duration, {
    required CancelToken? cancelToken,
    required bool Function() isCancelled,
  }) async {
    if (isCancelled()) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    if (cancelToken == null) {
      await _delay(duration);
      if (isCancelled()) {
        throw const TiledUpscaleException(TiledUpscaleException.cancelled);
      }
      return;
    }
    final completer = Completer<void>();
    cancelToken.whenCancel.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(
          const TiledUpscaleException(TiledUpscaleException.cancelled),
        );
      }
    });
    _delay(duration).then(
      (_) {
        if (!completer.isCompleted) completer.complete();
      },
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    await completer.future;
    if (isCancelled()) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
  }

  static bool _isFatalError(TiledUpscaleException error) =>
      error.code == TiledUpscaleException.authRequired ||
      error.code == TiledUpscaleException.sessionChanged ||
      error.code == TiledUpscaleException.insufficientCredits ||
      error.code == TiledUpscaleException.modelUnavailable ||
      error.code == TiledUpscaleException.protectedSource ||
      error.code == TiledUpscaleException.cancelled;

  static Future<void> _defaultIndexSavedImage(
    String path,
    int width,
    int height,
  ) async {
    try {
      final ds = (await DatabaseManager.initialize()).galleryDataSource;
      if (ds == null) return;
      final stat = await File(path).stat();
      await ds.upsertImage(
        filePath: path,
        fileName: p.basename(path),
        fileSize: stat.size,
        createdAt: stat.modified,
        modifiedAt: stat.modified,
        width: width,
        height: height,
        aspectRatio: width / height,
      );
    } on Object catch (error) {
      // The PNG is already committed on disk; gallery rescan can index it later.
      AppLogger.w(
        'Tiled upscale PNG saved; gallery index pending (${error.runtimeType})',
        'TiledUpscale',
      );
    }
  }
}

/// Lightweight Riverpod activity tracker counting active tiled upscale runs.
///
/// Designed so `update_provider.dart` can safely check
/// `ref.read(tiledUpscaleActivityProvider.exists) && ref.read(tiledUpscaleActivityProvider) > 0`
/// without initializing any heavy subsystem.
final class TiledUpscaleActivityNotifier extends Notifier<int> {
  @override
  int build() => 0;

  bool get isBusy => state > 0;

  void beginRun() {
    state = state + 1;
  }

  void endRun() {
    if (state > 0) {
      state = state - 1;
    }
  }
}

final tiledUpscaleActivityProvider =
    NotifierProvider<TiledUpscaleActivityNotifier, int>(
      TiledUpscaleActivityNotifier.new,
    );

final tiledUpscaleIsRunningProvider = Provider<bool>(
  (ref) => ref.watch(tiledUpscaleActivityProvider) > 0,
);
