import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:nai_png_codec/nai_png_codec.dart';
import 'package:path/path.dart' as p;

import '../lfn/lfn_image_carrier.dart';
import '../lfn/lfn_image_container.dart';
import 'decoded_image_size.dart';
import 'exif_orientation.dart';
import 'file_name_sanitizer.dart';
import 'image_file_signature.dart';
import 'isolate_pool.dart';
import 'png_share_source.dart';
import 'share_temp_directories.dart';

typedef ShareImagePrepareFunction =
    Future<SanitizedShareImage> Function(
      Uint8List bytes, {
      required String fileName,
      required bool stripMetadata,
    });
typedef ShareImageWriteTempFileFunction =
    Future<File> Function(SanitizedShareImage image);
typedef ShareImageWritePreparedFileFunction =
    Future<File> Function(String cacheKey, SanitizedShareImage image);

class SanitizedShareImage {
  const SanitizedShareImage({
    required this.bytes,
    required this.fileName,
    required this.mimeType,
  });

  final Uint8List bytes;
  final String fileName;
  final String mimeType;
}

class ImageSanitizeException implements Exception {
  const ImageSanitizeException(this.message);

  final String message;

  @override
  String toString() => 'ImageSanitizeException: $message';
}

/// A copy/drag post-processing step with a stable cache identity.
class ShareImageTransform {
  const ShareImageTransform({required this.cacheKey, required this.apply});

  final String cacheKey;
  final Future<SanitizedShareImage> Function(
    SanitizedShareImage image, {
    required bool stripMetadata,
  })
  apply;
}

String _shareVariantKey(bool stripMetadata, ShareImageTransform? transform) =>
    '${stripMetadata ? 'strip' : 'raw'}_${transform?.cacheKey ?? 'original'}';

// Preheating deliberately has no strip callback. A cached memory image may be
// a preview; prefer the actual source when preparing a file-backed variant.
Future<SanitizedShareImage> _prepareLocalVariant(
  Uint8List bytes, {
  required File? sourceFile,
  required String fileName,
  required bool stripMetadata,
  required ShareImageTransform? transform,
  required ShareImagePrepareFunction prepareImage,
}) async => ImageShareSanitizer._prepare(
  sourceFile == null ? bytes : await sourceFile.readAsBytes(),
  fileName: fileName,
  stripMetadata: stripMetadata,
  transform: transform,
  prepareImage: prepareImage,
);

typedef _FileRevision = ({int size, DateTime modified});
typedef _TempShareFile = ({File file, _FileRevision? revision});

class ShareImageTransferCache {
  ShareImageTransferCache({
    required this.imageBytes,
    required this.fileName,
    this.sourceFilePath,
    ShareImagePrepareFunction? prepareImage,
    ShareImageWriteTempFileFunction? writeTempFile,
  }) : _prepareImage =
           prepareImage ?? ImageShareSanitizer._prepareLocalInBackground,
       _writeTempFile = writeTempFile ?? ImageShareSanitizer.writeTempShareFile;

  final Uint8List imageBytes;
  final String fileName;
  final String? sourceFilePath;
  final ShareImagePrepareFunction _prepareImage;
  final ShareImageWriteTempFileFunction _writeTempFile;

  final Map<String, Future<SanitizedShareImage>> _preparedImages = {};
  final Map<String, Future<_TempShareFile>> _preparedFiles = {};
  final List<Future<_TempShareFile>> _retiredFiles = [];
  _FileRevision? _sourceRevision;

  Future<SanitizedShareImage> prepareImage({
    required bool stripMetadata,
    ShareImageTransform? transform,
  }) {
    final source = _resolveSourceFile();
    final key = _shareVariantKey(stripMetadata, transform);
    return _preparedImages.putIfAbsent(
      key,
      () => _prepareLocalVariant(
        imageBytes,
        sourceFile: source,
        fileName: fileName,
        stripMetadata: stripMetadata,
        transform: transform,
        prepareImage: _prepareImage,
      ),
    );
  }

  Future<File> prepareFile({
    required bool stripMetadata,
    ShareImageTransform? transform,
  }) async {
    final source = _resolveSourceFile();
    if (!stripMetadata && transform == null && source != null) return source;

    final key = _shareVariantKey(stripMetadata, transform);
    final cached = _preparedFiles[key];
    if (cached != null) {
      final item = await cached;
      if (item.revision != null && item.revision == _revision(item.file)) {
        return item.file;
      }
      if (identical(_preparedFiles[key], cached)) {
        _retiredFiles.add(cached);
        _preparedFiles.remove(key);
      }
    }
    final pending = _preparedFiles.putIfAbsent(key, () async {
      final prepared = await prepareImage(
        stripMetadata: stripMetadata,
        transform: transform,
      );
      final file = await _writeTempFile(prepared);
      return (file: file, revision: _revision(file));
    });
    return (await pending).file;
  }

  void warmUp({required bool stripMetadata, ShareImageTransform? transform}) {
    prepareFile(stripMetadata: stripMetadata, transform: transform).ignore();
  }

  Future<void> dispose() async {
    // Include unfinished hover preheats. Direct source files are never placed
    // in _preparedFiles and therefore never participate in cleanup.
    final pending = [..._retiredFiles, ..._preparedFiles.values];
    _retiredFiles.clear();
    _preparedFiles.clear();
    _preparedImages.clear();
    await Future.wait(
      pending.map((future) async {
        try {
          final file = (await future).file;
          if (await file.exists()) await file.delete();
        } catch (_) {
          // A failed prepare or a locked temp file must not break disposal.
        }
      }),
    );
  }

  File? _resolveSourceFile() {
    final path = sourceFilePath?.trim();
    if (path == null || path.isEmpty) return null;
    final source = File(path);
    final revision = _revision(source);
    if (revision != _sourceRevision) {
      _sourceRevision = revision;
      _preparedImages.clear();
      _retiredFiles.addAll(_preparedFiles.values);
      _preparedFiles.clear();
    }
    return revision == null ? null : source;
  }

  static _FileRevision? _revision(File file) {
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file) return null;
    return (size: stat.size, modified: stat.modified);
  }
}

enum ShareImagePreparationStatus { notQueued, preparing, ready, failed }

class ShareImagePreparationSnapshot {
  const ShareImagePreparationSnapshot({
    required this.imageId,
    required this.stripMetadata,
    required this.status,
    this.file,
    this.error,
  });

  final String imageId;
  final bool stripMetadata;
  final ShareImagePreparationStatus status;
  final File? file;
  final Object? error;

  bool get isReady => status == ShareImagePreparationStatus.ready;
}

class ShareImagePreparationService extends ChangeNotifier {
  ShareImagePreparationService({
    ShareImagePrepareFunction? prepareImage,
    ShareImageWritePreparedFileFunction? writePreparedFile,
    this.maxConcurrentPreparations = 1,
  }) : _prepareImage =
           prepareImage ?? ImageShareSanitizer._prepareLocalInBackground,
       _writePreparedFile =
           writePreparedFile ?? ImageShareSanitizer.writeCachedShareFile;

  static final ShareImagePreparationService instance =
      ShareImagePreparationService();

  final ShareImagePrepareFunction _prepareImage;
  final ShareImageWritePreparedFileFunction _writePreparedFile;
  final int maxConcurrentPreparations;

  final Map<String, _SharePreparedImageEntry> _entries = {};
  final Queue<_SharePreparationRequest> _queue =
      Queue<_SharePreparationRequest>();
  final Map<String, List<Completer<File?>>> _readyWaiters = {};
  int _activePreparations = 0;

  ShareImagePreparationSnapshot snapshotFor(
    String imageId, {
    required bool stripMetadata,
    ShareImageTransform? transform,
  }) {
    final variant =
        _entries[imageId]?.variants[_shareVariantKey(stripMetadata, transform)];
    if (variant == null) {
      return ShareImagePreparationSnapshot(
        imageId: imageId,
        stripMetadata: stripMetadata,
        status: ShareImagePreparationStatus.notQueued,
      );
    }

    return ShareImagePreparationSnapshot(
      imageId: imageId,
      stripMetadata: stripMetadata,
      status: variant.status,
      file: variant.file,
      error: variant.error,
    );
  }

  File? readyFileFor(
    String imageId, {
    required bool stripMetadata,
    ShareImageTransform? transform,
  }) {
    final snapshot = snapshotFor(
      imageId,
      stripMetadata: stripMetadata,
      transform: transform,
    );
    if (!snapshot.isReady) {
      return null;
    }
    return snapshot.file;
  }

  void enqueue({
    required String imageId,
    required Uint8List imageBytes,
    required String fileName,
    required bool stripMetadata,
    String? sourceFilePath,
    ShareImageTransform? transform,
  }) {
    final previous = _entries[imageId];
    if (previous != null &&
        !previous.matches(imageBytes, fileName, sourceFilePath)) {
      // A history ID can outlive its source. Detach old waiters and all its
      // variants before the replacement starts, irrespective of any marker.
      unawaited(_removeImage(imageId));
    }
    final entry = _entries.putIfAbsent(
      imageId,
      () => _SharePreparedImageEntry(imageBytes, fileName, sourceFilePath),
    );
    final variant = entry.variants.putIfAbsent(
      _shareVariantKey(stripMetadata, transform),
      _SharePreparedVariant.new,
    );

    if (variant.status == ShareImagePreparationStatus.ready ||
        variant.status == ShareImagePreparationStatus.preparing) {
      return;
    }

    variant
      ..status = ShareImagePreparationStatus.preparing
      ..error = null
      ..file = null
      ..ownsFile = false;

    _queue.add(
      _SharePreparationRequest(
        owner: variant,
        imageId: imageId,
        imageBytes: imageBytes,
        fileName: fileName,
        sourceFilePath: sourceFilePath,
        stripMetadata: stripMetadata,
        transform: transform,
      ),
    );
    notifyListeners();
    _pumpQueue();
  }

  Future<File?> waitUntilReady(
    String imageId, {
    required bool stripMetadata,
    ShareImageTransform? transform,
  }) {
    final readyFile = readyFileFor(
      imageId,
      stripMetadata: stripMetadata,
      transform: transform,
    );
    if (readyFile != null) {
      return Future<File?>.value(readyFile);
    }

    final snapshot = snapshotFor(
      imageId,
      stripMetadata: stripMetadata,
      transform: transform,
    );
    if (snapshot.status == ShareImagePreparationStatus.failed ||
        snapshot.status == ShareImagePreparationStatus.notQueued) {
      return Future<File?>.value(null);
    }

    final completer = Completer<File?>();
    _readyWaiters
        .putIfAbsent(
          _variantKey(imageId, _shareVariantKey(stripMetadata, transform)),
          () => [],
        )
        .add(completer);
    return completer.future;
  }

  Future<void> retainHistoryImageIds(Set<String> retainedImageIds) async {
    final removedIds = _entries.keys
        .where((id) => !retainedImageIds.contains(id))
        .toList();
    if (removedIds.isEmpty) {
      return;
    }

    for (final imageId in removedIds) {
      await _removeImage(imageId);
    }
    notifyListeners();
  }

  Future<void> clearAll() async {
    final imageIds = _entries.keys.toList();
    for (final imageId in imageIds) {
      await _removeImage(imageId);
    }
    _queue.clear();
    notifyListeners();
  }

  void _pumpQueue() {
    while (_activePreparations < maxConcurrentPreparations &&
        _queue.isNotEmpty) {
      final request = _queue.removeFirst();
      final variant = _entries[request.imageId]?.variants[request.variantKey];
      if (variant == null ||
          !identical(request.owner, variant) ||
          variant.status != ShareImagePreparationStatus.preparing) {
        continue;
      }

      _activePreparations++;
      unawaited(_runRequest(request));
    }
  }

  Future<void> _runRequest(_SharePreparationRequest request) async {
    _PreparedShareFile? prepared;
    try {
      prepared = await _prepareRequest(request);
      final variant = _entries[request.imageId]?.variants[request.variantKey];
      if (variant == null ||
          !identical(variant, request.owner) ||
          variant.status != ShareImagePreparationStatus.preparing) {
        if (prepared.ownsFile && prepared.file.path != variant?.file?.path) {
          await _deleteFileIfExists(prepared.file);
        }
        return;
      }

      variant
        ..status = ShareImagePreparationStatus.ready
        ..file = prepared.file
        ..ownsFile = prepared.ownsFile
        ..error = null;
      _completeWaiters(request.imageId, request.variantKey, prepared.file);
    } catch (error) {
      final variant = _entries[request.imageId]?.variants[request.variantKey];
      if (!identical(variant, request.owner)) return;
      if (variant != null) {
        variant
          ..status = ShareImagePreparationStatus.failed
          ..file = null
          ..ownsFile = false
          ..error = error;
      }
      _completeWaiters(request.imageId, request.variantKey, null);
    } finally {
      _activePreparations--;
      notifyListeners();
      _pumpQueue();
    }
  }

  Future<_PreparedShareFile> _prepareRequest(
    _SharePreparationRequest request,
  ) async {
    File? source;
    final path = request.sourceFilePath?.trim();
    if (path != null && path.isNotEmpty) {
      final file = File(path);
      if (await file.exists()) {
        if (!request.stripMetadata && request.transform == null) {
          return _PreparedShareFile(file: file, ownsFile: false);
        }
        source = file;
      }
    }

    final prepared = await _prepareLocalVariant(
      request.imageBytes,
      sourceFile: source,
      fileName: request.fileName,
      stripMetadata: request.stripMetadata,
      transform: request.transform,
      prepareImage: _prepareImage,
    );
    final file = await _writePreparedFile(_cacheKeyFor(request), prepared);
    return _PreparedShareFile(file: file, ownsFile: true);
  }

  Future<void> _removeImage(String imageId) async {
    final entry = _entries.remove(imageId);
    if (entry == null) {
      return;
    }

    for (final key in entry.variants.keys) {
      _completeWaiters(imageId, key, null);
    }
    for (final variant in entry.variants.values) {
      if (variant.ownsFile && variant.file != null) {
        await _deleteFileIfExists(variant.file!);
      }
    }
  }

  void _completeWaiters(String imageId, String variantKey, File? file) {
    final waiters = _readyWaiters.remove(_variantKey(imageId, variantKey));
    if (waiters == null) {
      return;
    }

    for (final waiter in waiters) {
      if (!waiter.isCompleted) {
        waiter.complete(file);
      }
    }
  }

  static Future<void> _deleteFileIfExists(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // Temporary file cleanup must not break history state updates.
    }
  }

  static String _variantKey(String imageId, String variantKey) {
    return '$imageId|$variantKey';
  }

  static String _cacheKeyFor(_SharePreparationRequest request) {
    final safeImageId = request.imageId.replaceAll(
      RegExp(r'[^A-Za-z0-9_.-]+'),
      '_',
    );
    // A discarded in-flight write must never replace or remove its successor.
    return '${safeImageId}_${request.variantKey}_${request.owner.generation}';
  }
}

class _SharePreparedImageEntry {
  _SharePreparedImageEntry(Uint8List bytes, this.fileName, this.sourceFilePath)
    : _source = WeakReference(bytes);

  // Do not pin every full-size history image just to identify cache hits.
  final WeakReference<Uint8List> _source;
  final String fileName;
  final String? sourceFilePath;
  final Map<String, _SharePreparedVariant> variants = {};

  bool matches(Uint8List bytes, String name, String? path) =>
      fileName == name &&
      sourceFilePath == path &&
      listEquals(_source.target, bytes);
}

class _SharePreparedVariant {
  static int _nextGeneration = 0;
  final int generation = _nextGeneration++;
  ShareImagePreparationStatus status = ShareImagePreparationStatus.notQueued;
  File? file;
  bool ownsFile = false;
  Object? error;
}

class _SharePreparationRequest {
  final _SharePreparedVariant owner;

  const _SharePreparationRequest({
    required this.owner,
    required this.imageId,
    required this.imageBytes,
    required this.fileName,
    required this.stripMetadata,
    this.sourceFilePath,
    this.transform,
  });

  final String imageId;
  final Uint8List imageBytes;
  final String fileName;
  final String? sourceFilePath;
  final bool stripMetadata;
  final ShareImageTransform? transform;

  String get variantKey => _shareVariantKey(stripMetadata, transform);
}

class _PreparedShareFile {
  const _PreparedShareFile({required this.file, required this.ownsFile});

  final File file;
  final bool ownsFile;
}

// The same transform and source can also be in use by an offline preheat.
// Scope the exception to this render, never to the provider or a cache key.
final class _PendingCarrierReplacement {
  _PendingCarrierReplacement(this.source);

  Uint8List? source;
  (int, int)? renderedSize;

  Future<SanitizedShareImage> render(
    Future<SanitizedShareImage> Function() apply,
  ) async {
    try {
      return await runZoned(
        apply,
        zoneValues: {_PendingCarrierReplacement: this},
      );
    } finally {
      // A detached task may inherit the zone but not the exception.
      source = null;
    }
  }
}

class ImageShareSanitizer {
  ImageShareSanitizer._();

  /// Only a validated, ambiguous source in an explicit final strip may render
  /// without its carrier. In that case the intermediate image is not an output.
  static bool deferAmbiguousCarrier(Uint8List source, (int, int) size) {
    final pending = Zone.current[_PendingCarrierReplacement];
    if (pending is! _PendingCarrierReplacement ||
        !identical(pending.source, source)) {
      return false;
    }
    pending.source = null;
    pending.renderedSize = size;
    return true;
  }

  static const Set<String> _clipboardFriendlyExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.bmp',
    '.gif',
    '.webp',
  };

  static Future<SanitizedShareImage> sanitizeForShare(
    Uint8List bytes, {
    required String fileName,
    Future<Uint8List> Function(Uint8List)? stripImage,
  }) async {
    if (stripImage != null) {
      _requireStripSource(bytes);
      return _stripFinalImage(bytes, fileName, stripImage);
    }

    try {
      final png = detectImageExtensionFromHeader(bytes) == '.png'
          ? _sanitizePng(bytes)
          : _sanitizeOther(bytes);
      return _image(LfnImageCarrier.preserve(bytes, png), fileName, '.png');
    } on FormatException catch (error) {
      throw ImageSanitizeException(error.message.toString());
    } on Object {
      throw const ImageSanitizeException('Image bytes could not be decoded');
    }
  }

  static Future<SanitizedShareImage> prepareForCopyOrDrag(
    Uint8List bytes, {
    required String fileName,
    required bool stripMetadata,
    ShareImageTransform? transform,
    Future<Uint8List> Function(Uint8List)? stripImage,
    Future<Uint8List> Function(Uint8List)? signExport,
  }) => _prepare(
    bytes,
    fileName: fileName,
    stripMetadata: stripMetadata,
    transform: transform,
    stripImage: stripImage,
    signExport: signExport,
    prepareImage: _prepareLocal,
  );

  static Future<SanitizedShareImage> prepareForCopyOrDragInBackground(
    Uint8List bytes, {
    required String fileName,
    required bool stripMetadata,
    ShareImageTransform? transform,
    Future<Uint8List> Function(Uint8List)? stripImage,
    Future<Uint8List> Function(Uint8List)? signExport,
  }) => _prepare(
    bytes,
    fileName: fileName,
    stripMetadata: stripMetadata,
    transform: transform,
    stripImage: stripImage,
    signExport: signExport,
    prepareImage: _prepareLocalInBackground,
  );

  // Both the dart:ui transform and an explicit strip request belong to the
  // caller's isolate. Only a local preparation function reaches ComputeGate.
  static Future<SanitizedShareImage> _prepare(
    Uint8List bytes, {
    required String fileName,
    required bool stripMetadata,
    required ShareImageTransform? transform,
    required ShareImagePrepareFunction prepareImage,
    Future<Uint8List> Function(Uint8List)? stripImage,
    Future<Uint8List> Function(Uint8List)? signExport,
  }) async {
    final stripFinal = stripMetadata ? stripImage : null;
    final signFinal = !stripMetadata ? signExport : null;
    if (transform == null) {
      if (stripFinal != null) {
        return sanitizeForShare(
          bytes,
          fileName: fileName,
          stripImage: stripFinal,
        );
      }
      return prepareImage(
        bytes,
        fileName: fileName,
        stripMetadata: stripMetadata,
      );
    }
    _PendingCarrierReplacement? pending;
    if (stripFinal != null) {
      _requireStripSource(bytes);
      if (LfnImageContainer.inspect(bytes) == LfnImageContainer.suspect) {
        pending = _PendingCarrierReplacement(bytes);
      }
    } else {
      _requireImage(bytes, allowOtherFormats: true);
    }
    final input = await prepareImage(
      bytes,
      fileName: fileName,
      stripMetadata: stripMetadata && stripFinal == null,
    );
    Future<SanitizedShareImage> render() =>
        transform.apply(input, stripMetadata: stripMetadata);
    final result = await (pending?.render(render) ?? render());
    if (stripFinal != null) {
      final extension = _requireImage(result.bytes);
      final size = pending?.renderedSize;
      if (size != null &&
          (extension != '.png' ||
              DecodedImageSize.readHeader(result.bytes) != size)) {
        throw const ImageSanitizeException('Invalid rendered PNG');
      }
      final stripped = await _stripFinalImage(
        result.bytes,
        result.fileName,
        stripFinal,
      );
      if (size != null) {
        await _requireCarrierReplacement(stripped.bytes, size);
      }
      return stripped;
    }
    if (signFinal != null) {
      _requireImage(result.bytes);
      return _stripFinalImage(result.bytes, result.fileName, signFinal);
    }
    if (detectImageExtensionFromHeader(result.bytes) != '.png') return result;
    final output = LfnImageCarrier.preserve(bytes, result.bytes);
    return identical(output, result.bytes)
        ? result
        : _image(output, result.fileName, '.png');
  }

  static Future<SanitizedShareImage> _prepareLocal(
    Uint8List bytes, {
    required String fileName,
    required bool stripMetadata,
  }) async {
    if (stripMetadata) return sanitizeForShare(bytes, fileName: fileName);
    final name = _normalizeShareFileName(fileName);
    final extension = detectImageExtensionFromHeader(bytes);
    if (extension == null && !_isClipboardFriendly(name)) {
      return _normalizeWithoutProtection(bytes, fileName: name);
    }
    return _image(bytes, name, extension ?? p.extension(name).toLowerCase());
  }

  static Future<SanitizedShareImage> _prepareLocalInBackground(
    Uint8List bytes, {
    required String fileName,
    required bool stripMetadata,
  }) {
    if (!stripMetadata &&
        (_isClipboardFriendly(fileName) ||
            detectImageExtensionFromHeader(bytes) != null)) {
      return _prepareLocal(bytes, fileName: fileName, stripMetadata: false);
    }
    final data = TransferableTypedData.fromList([bytes]);
    return ComputeGate().runIsolate(
      () => _prepareLocal(
        data.materialize().asUint8List(),
        fileName: fileName,
        stripMetadata: stripMetadata,
      ),
    );
  }

  /// Copy and drag hand back the source bytes untouched, so the source file
  /// itself can stand in for the prepared one.
  static bool preservesSourceBytes(
    String fileName, {
    required bool stripMetadata,
    ShareImageTransform? transform,
  }) => transform == null && !stripMetadata && _isClipboardFriendly(fileName);

  static int _nextTempId = 0;

  static Future<File> writeTempShareFile(SanitizedShareImage image) async {
    final shareDir = await ShareTempDirectories.resolve(
      ShareTempDirectories.share,
    );
    if (!await shareDir.exists()) {
      await shareDir.create(recursive: true);
    }

    final stamp = DateTime.now().millisecondsSinceEpoch;
    final fileName = '${stamp}_${_nextTempId++}_${p.basename(image.fileName)}';
    final file = File(p.join(shareDir.path, fileName));
    await file.writeAsBytes(image.bytes, flush: true);
    return file;
  }

  /// One folder per cache key, so receivers see the image's own file name.
  static Future<File> writeCachedShareFile(
    String cacheKey,
    SanitizedShareImage image,
  ) async {
    final shareDir = await ShareTempDirectories.resolve(
      ShareTempDirectories.shareCache,
    );
    final safeKey = cacheKey.replaceAll(RegExp(r'[^A-Za-z0-9_.-]+'), '_');
    final folder = Directory(p.join(shareDir.path, safeKey));
    await folder.create(recursive: true);

    final extension = p.extension(image.fileName).isEmpty
        ? '.png'
        : p.extension(image.fileName).toLowerCase();
    final target = File(
      p.join(
        folder.path,
        FileNameSanitizer.fileName(
          p.setExtension(image.fileName, extension),
          fallback: 'image',
        ),
      ),
    );
    final temporary = File('${target.path}.tmp');

    await temporary.writeAsBytes(image.bytes);
    if (await target.exists()) {
      await target.delete();
    }
    return temporary.rename(target.path);
  }

  // Only an explicit strip may accept an ambiguous carrier on the source.
  // This neither verifies the carrier nor relaxes checks on generated images.
  static void _requireStripSource(Uint8List bytes) {
    if (!LfnImageContainer.canStripMetadata(bytes) ||
        DecodedImageSize.readHeader(bytes) == null) {
      throw const ImageSanitizeException('Invalid or unsupported strip source');
    }
  }

  // A local cleanup or an echo of the intermediate is not a replacement.
  // Check framing and dimensions before decoding a returned raster.
  static Future<void> _requireCarrierReplacement(
    Uint8List bytes,
    (int, int) size,
  ) async {
    const invalid = ImageSanitizeException('Invalid carrier replacement');
    if (!LfnImageContainer.hasStripResponseCarrier(bytes) ||
        DecodedImageSize.readHeader(bytes) != size) {
      throw invalid;
    }
    try {
      if (await DecodedImageSize.decode(bytes) == size) return;
    } on Object {
      throw invalid;
    }
    throw invalid;
  }

  static Future<SanitizedShareImage> _stripFinalImage(
    Uint8List bytes,
    String fileName,
    Future<Uint8List> Function(Uint8List) stripImage,
  ) async {
    // Preserve the response byte for byte, including any newly issued carrier.
    final output = await stripImage(bytes);
    return _image(output, fileName, _requireImage(output));
  }

  static String _requireImage(
    Uint8List bytes, {
    bool allowOtherFormats = false,
  }) {
    final extension = detectImageExtensionFromHeader(bytes);
    final supported = const {'.png', '.jpg', '.webp'}.contains(extension);
    if (extension == null ||
        (!supported && !allowOtherFormats) ||
        (supported && DecodedImageSize.readHeader(bytes) == null)) {
      throw const ImageSanitizeException('Invalid or unsupported image');
    }
    final container = LfnImageContainer.inspect(bytes);
    if (container != LfnImageContainer.ordinary &&
        container != LfnImageContainer.carrier) {
      throw const ImageSanitizeException('Invalid image container');
    }
    return extension;
  }

  static SanitizedShareImage _image(
    Uint8List bytes,
    String fileName,
    String extension,
  ) {
    final name = _normalizeShareFileName(fileName);
    final current = p.extension(name).toLowerCase();
    final matches =
        current == extension || (current == '.jpeg' && extension == '.jpg');
    return SanitizedShareImage(
      bytes: bytes,
      fileName: matches ? name : p.setExtension(name, extension),
      mimeType: _mimeTypeForExtension(extension),
    );
  }

  static Uint8List _sanitizePng(Uint8List bytes) {
    final source = PngShareSource.parse(bytes);
    if (!source.isAnimated) {
      // Native cleanup handles alpha, including 16-bit and palette sources,
      // and reuses IDAT when there is nothing to erase.
      final clean = sanitizePngPixels(source.bytes);
      if (!source.canCarryRgbStealth) return clean;
      final decoded = img.decodePng(clean);
      if (decoded == null) throw const FormatException('Invalid PNG pixels');
      if (!PngShareSource.hasRgbStealth(decoded)) return clean;
      return _encodePng(PngShareSource.scrubPixels(decoded, clearRgb: true));
    }
    final decoded = img.decodePng(source.bytes);
    if (decoded == null) throw const FormatException('Invalid APNG pixels');
    // The Dart decoder does not restore acTL's loop count onto Image.
    decoded.loopCount = source.animationLoopCount!;
    return _encodePng(PngShareSource.scrubPixels(decoded));
  }

  static Uint8List _sanitizeOther(Uint8List bytes) {
    final extension = detectImageExtensionFromHeader(bytes);
    if (extension == '.jpg' || extension == '.webp') _requireImage(bytes);
    final decoded = ExifOrientation.decodeUpright(bytes);
    if (decoded == null) throw const FormatException('Invalid image pixels');
    return _encodePng(PngShareSource.scrubPixels(decoded));
  }

  static Future<SanitizedShareImage> _normalizeWithoutProtection(
    Uint8List bytes, {
    required String fileName,
  }) async {
    img.Image? decoded;
    try {
      decoded = ExifOrientation.decodeUpright(bytes);
    } on Object {
      decoded = null;
    }
    if (decoded == null) {
      return SanitizedShareImage(
        bytes: bytes,
        fileName: p.setExtension(p.basename(fileName), '.png'),
        mimeType: 'image/png',
      );
    }
    return SanitizedShareImage(
      bytes: Uint8List.fromList(img.encodePng(decoded)),
      fileName: p.setExtension(p.basename(fileName), '.png'),
      mimeType: 'image/png',
    );
  }

  static String _normalizeShareFileName(String fileName) {
    final normalized = p.basename(fileName);
    if (normalized.isEmpty) {
      return 'shared.png';
    }
    return normalized;
  }

  static bool _isClipboardFriendly(String fileName) {
    final extension = p.extension(_normalizeShareFileName(fileName));
    return _clipboardFriendlyExtensions.contains(extension.toLowerCase());
  }

  static String _mimeTypeForExtension(String extension) {
    return switch (extension) {
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.bmp' => 'image/bmp',
      '.gif' => 'image/gif',
      '.webp' => 'image/webp',
      _ => 'image/png',
    };
  }

  static Uint8List _encodePng(img.Image image) {
    if (!image.hasAnimation && image.bitsPerChannel == 8) {
      return encodePngRgba(
        image.getBytes(order: img.ChannelOrder.rgba),
        image.width,
        image.height,
      );
    }
    // The Dart encoder may copy EXIF from decoded animation frames. Keep only
    // rendering and animation chunks before restoring a carrier.
    return PngShareSource.parse(img.encodePng(image, level: 1)).bytes;
  }
}
