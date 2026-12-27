import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart' show InputFileStream, ZipFileEncoder;
import 'package:path/path.dart' as path;

import 'image_file_signature.dart';
import 'image_share_sanitizer.dart';
import 'isolate_pool.dart';
import 'verified_zip_decoder.dart';

class ZipCreationProgress {
  const ZipCreationProgress({
    required this.current,
    required this.total,
    required this.currentFileName,
  });

  final int current;
  final int total;
  final String currentFileName;

  double get fraction => total == 0 ? 0 : current / total;
}

class ZipCreationFailure {
  const ZipCreationFailure({required this.path, required this.error});

  final String path;
  final String error;
}

class ZipCreationResult {
  const ZipCreationResult({
    required this.requestedCount,
    required this.exportedCount,
    required this.failures,
    this.error,
  });

  final int requestedCount;
  final int exportedCount;
  final List<ZipCreationFailure> failures;
  final String? error;

  bool get succeeded => error == null && exportedCount > 0;
  bool get isPartial => succeeded && failures.isNotEmpty;
}

class _ZipWorkerRequest {
  const _ZipWorkerRequest({
    required this.sendPort,
    required this.imagePaths,
    required this.temporaryPath,
    required this.stripMetadata,
    required this.stripOnCaller,
  });

  final SendPort sendPort;
  final List<String> imagePaths;
  final String temporaryPath;
  final bool stripMetadata;
  final bool stripOnCaller;
}

typedef _StripRequest = ({TransferableTypedData input, SendPort reply});

class _ExportCancelled implements Exception {
  const _ExportCancelled();

  @override
  String toString() => 'ZIP export cancelled';
}

/// ZIP 工具类 - 处理 NovelAI 返回的 ZIP 响应
class ZipUtils {
  ZipUtils._();

  static bool hasZipSignature(Uint8List bytes) =>
      bytes.length > 4 && bytes[0] == 0x50 && bytes[1] == 0x4b;

  /// 从 ZIP 中提取所有图片；不是 ZIP 时返回空列表。
  ///
  /// 任一成员损坏或图片为空时整批抛 [FormatException]，不返回残缺结果。
  static List<Uint8List> extractAllImages(Uint8List zipBytes) {
    if (!hasZipSignature(zipBytes)) return const [];

    final images = <Uint8List>[];
    for (final file in decodeVerifiedZip(zipBytes).files) {
      if (!file.isFile || !_isImageName(file.name)) continue;
      final bytes = file.content;
      if (bytes.isEmpty) {
        throw FormatException('ZIP image is empty: ${file.name}');
      }
      images.add(Uint8List.fromList(bytes));
    }
    return images;
  }

  static bool _isImageName(String fileName) {
    final name = fileName.toLowerCase();
    return name.endsWith('.png') ||
        name.endsWith('.jpg') ||
        name.endsWith('.jpeg');
  }

  /// [extractAllImages] 的后台 isolate 版本，经 [ComputeGate] 排队。
  static Future<List<Uint8List>> extractAllImagesAsync(Uint8List zipBytes) {
    return ComputeGate().runIsolate(() => extractAllImages(zipBytes));
  }

  /// 将多个图片文件流式打包成 ZIP，避免保留整批图片和完整 ZIP 的内存副本。
  static Future<bool> createZipFromImages(
    List<String> imagePaths,
    String outputPath, {
    bool stripMetadata = false,
    void Function(int current, int total)? onProgress,
  }) async {
    final result = await createZipFromImagesDetailed(
      imagePaths,
      outputPath,
      stripMetadata: stripMetadata,
      onProgress: onProgress == null
          ? null
          : (progress) => onProgress(progress.current, progress.total),
    );
    return result.succeeded;
  }

  /// 只有显式去参才会调用 [stripImage]。回调和会话检查始终留在调用端，
  /// worker 每次只请求一张图，完成校验后由调用端决定是否提交临时文件。
  static Future<ZipCreationResult> createZipFromImagesDetailed(
    List<String> imagePaths,
    String outputPath, {
    bool stripMetadata = false,
    Future<Uint8List> Function(Uint8List)? stripImage,
    bool Function()? isCurrent,
    void Function(ZipCreationProgress progress)? onProgress,
  }) async {
    if (imagePaths.isEmpty) {
      return const ZipCreationResult(
        requestedCount: 0,
        exportedCount: 0,
        failures: [],
        error: 'No images were selected',
      );
    }

    final paths = List<String>.of(imagePaths);
    final output = File(outputPath);
    final suffix = '${DateTime.now().microsecondsSinceEpoch}';
    final temporary = File(
      path.join(output.parent.path, '.${path.basename(outputPath)}.$suffix.part'),
    );
    var created = false;
    var failures = const <ZipCreationFailure>[];
    try {
      _checkCurrent(isCurrent);
      await temporary.create(exclusive: true);
      created = true;
      final result = await _runZipWorker(
        paths,
        temporary.path,
        stripMetadata: stripMetadata,
        stripImage: stripMetadata ? stripImage : null,
        isCurrent: isCurrent,
        onProgress: onProgress,
      );
      if (!result.succeeded) return result;
      failures = result.failures;
      await _commitZipAtomically(temporary, output, suffix, isCurrent);
      created = false;
      return result;
    } on Object catch (error) {
      return ZipCreationResult(
        requestedCount: paths.length,
        exportedCount: 0,
        failures: failures,
        error: error.toString(),
      );
    } finally {
      if (created) {
        try {
          await temporary.delete();
        } on FileSystemException {
          // Preserve the export error if removal of the temporary file fails.
        }
      }
    }
  }

  /// 无法报告部分失败的内存版本：去参失败时返回 null，不回退到原图。
  static Future<Uint8List?> createZipBytesFromImages(
    List<String> imagePaths, {
    bool stripMetadata = false,
    Future<Uint8List> Function(Uint8List)? stripImage,
    bool Function()? isCurrent,
  }) async {
    try {
      final archive = Archive();
      final usedNames = <String>{};
      for (final imagePath in List<String>.of(imagePaths)) {
        _checkCurrent(isCurrent);
        final file = File(imagePath);
        if (!await file.exists()) continue;
        var bytes = await file.readAsBytes();
        var name = path.basename(imagePath);
        if (stripMetadata) {
          _checkCurrent(isCurrent);
          final image = await ImageShareSanitizer.sanitizeForShare(
            bytes,
            fileName: name,
            stripImage: stripImage,
          );
          bytes = image.bytes;
          name = image.fileName;
        } else {
          name = _originalName(name, bytes);
        }
        final uniqueName = _allocateUniqueArchiveName(name, usedNames);
        archive.addFile(ArchiveFile(uniqueName, bytes.length, bytes));
      }
      _checkCurrent(isCurrent);
      if (archive.isEmpty) return null;
      final zipData = ZipEncoder().encode(archive);
      return Uint8List.fromList(zipData);
    } on Object {
      return null;
    }
  }
}

void _checkCurrent(bool Function()? isCurrent) {
  if (isCurrent?.call() == false) throw const _ExportCancelled();
}

Future<ZipCreationResult> _runZipWorker(
  List<String> paths,
  String temporaryPath, {
  required bool stripMetadata,
  required Future<Uint8List> Function(Uint8List)? stripImage,
  required bool Function()? isCurrent,
  required void Function(ZipCreationProgress)? onProgress,
}) async {
  final events = ReceivePort();
  Isolate? worker;
  try {
    worker = await Isolate.spawn(
      _createZipWorker,
      _ZipWorkerRequest(
        sendPort: events.sendPort,
        imagePaths: paths,
        temporaryPath: temporaryPath,
        stripMetadata: stripMetadata,
        stripOnCaller: stripImage != null,
      ),
      onExit: events.sendPort,
      onError: events.sendPort,
      debugName: 'local-gallery-zip-export',
    );
    await for (final message in events) {
      if (message is ZipCreationResult) return message;
      if (message is ZipCreationProgress) {
        onProgress?.call(message);
      } else if (message is _StripRequest) {
        try {
          _checkCurrent(isCurrent);
          final input = message.input.materialize().asUint8List();
          final bytes = await stripImage!(input);
          _checkCurrent(isCurrent);
          message.reply.send(TransferableTypedData.fromList([bytes]));
        } on _ExportCancelled catch (cancelled) {
          message.reply.send(cancelled);
        } on Object catch (error) {
          // Do not send an exception with a client or session back to the worker.
          message.reply.send(error.toString());
        }
      } else {
        break;
      }
    }
    throw StateError('ZIP worker exited without a result');
  } finally {
    events.close();
    worker?.kill();
  }
}

Future<Uint8List> _requestStrip(SendPort caller, Uint8List input) async {
  final reply = ReceivePort();
  try {
    caller.send((
      input: TransferableTypedData.fromList([input]),
      reply: reply.sendPort,
    ));
    final result = await reply.first;
    if (result is TransferableTypedData) {
      return result.materialize().asUint8List();
    }
    if (result is _ExportCancelled) throw result;
    throw ImageSanitizeException(result as String);
  } finally {
    reply.close();
  }
}

// A null byte buffer tells the encoder to stream the unchanged source file.
typedef _ZipEntry = ({String name, Uint8List? bytes});

Future<_ZipEntry> _prepareZipEntry(
  File source,
  _ZipWorkerRequest request,
) async {
  if (!await source.exists()) throw const FileSystemException('File not found');
  final name = path.basename(source.path);
  if (request.stripMetadata) {
    final image = await ImageShareSanitizer.sanitizeForShare(
      await source.readAsBytes(),
      fileName: name,
      stripImage: request.stripOnCaller
          ? (bytes) => _requestStrip(request.sendPort, bytes)
          : null,
    );
    return (name: image.fileName, bytes: image.bytes);
  }
  final file = await source.open();
  try {
    return (name: _originalName(name, await file.read(12)), bytes: null);
  } finally {
    await file.close();
  }
}

Future<void> _createZipWorker(_ZipWorkerRequest request) async {
  final failures = <ZipCreationFailure>[];
  var exportedCount = 0;
  void sendResult({String? error}) {
    request.sendPort.send(
      ZipCreationResult(
        requestedCount: request.imagePaths.length,
        exportedCount: error == null ? exportedCount : 0,
        failures: failures,
        error: error,
      ),
    );
  }

  try {
    final encoder = ZipFileEncoder()
      ..create(request.temporaryPath, level: ZipFileEncoder.store);
    try {
      final usedNames = <String>{};
      for (var index = 0; index < request.imagePaths.length; index++) {
        final source = File(request.imagePaths[index]);
        final _ZipEntry entry;
        try {
          entry = await _prepareZipEntry(source, request);
        } on _ExportCancelled {
          rethrow;
        } on Object catch (error) {
          failures.add(ZipCreationFailure(path: source.path, error: '$error'));
          _sendZipProgress(request, index, path.basename(source.path));
          continue;
        }

        final name = _allocateUniqueArchiveName(entry.name, usedNames);
        final bytes = entry.bytes;
        if (bytes == null) {
          await encoder.addFile(source, name, ZipFileEncoder.store);
        } else {
          encoder.addArchiveFile(
            ArchiveFile.noCompress(name, bytes.length, bytes),
          );
        }
        exportedCount++;
        _sendZipProgress(request, index, name);
      }
    } finally {
      await encoder.close();
    }
    if (exportedCount == 0) {
      sendResult(error: 'No readable images were available for export');
      return;
    }
    final input = InputFileStream(request.temporaryPath);
    try {
      final archive = decodeVerifiedZipStream(input);
      if (archive.files.length != exportedCount) {
        throw const FormatException('ZIP entry count verification failed');
      }
    } finally {
      await input.close();
    }
    sendResult();
  } on Object catch (error) {
    sendResult(error: error.toString());
  }
}

void _sendZipProgress(
  _ZipWorkerRequest request,
  int zeroBasedIndex,
  String fileName,
) {
  request.sendPort.send(
    ZipCreationProgress(
      current: zeroBasedIndex + 1,
      total: request.imagePaths.length,
      currentFileName: fileName,
    ),
  );
}

String _originalName(String name, Uint8List header) {
  final actual = detectImageExtensionFromHeader(header);
  final extension = path.extension(name).toLowerCase();
  if (actual == null || extension == actual ||
      (actual == '.jpg' && extension == '.jpeg')) {
    return name;
  }
  return path.setExtension(name, actual);
}

String _allocateUniqueArchiveName(String requestedName, Set<String> usedNames) {
  final safeName = path.basename(requestedName).isEmpty
      ? 'image.png'
      : path.basename(requestedName);
  var candidate = safeName;
  var suffix = 2;
  while (!usedNames.add(candidate.toLowerCase())) {
    final extension = path.extension(safeName);
    final stem = path.basenameWithoutExtension(safeName);
    candidate = '$stem ($suffix)$extension';
    suffix++;
  }
  return candidate;
}

Future<void> _commitZipAtomically(
  File temporaryFile,
  File outputFile,
  String suffix,
  bool Function()? isCurrent,
) async {
  File? backupFile;
  if (await outputFile.exists()) {
    _checkCurrent(isCurrent);
    backupFile = File('${outputFile.path}.$suffix.backup');
    await outputFile.rename(backupFile.path);
  }

  try {
    _checkCurrent(isCurrent);
    await temporaryFile.rename(outputFile.path);
    if (backupFile != null && await backupFile.exists()) {
      await backupFile.delete();
    }
  } on Object {
    if (backupFile != null && await backupFile.exists()) {
      if (await outputFile.exists()) {
        await outputFile.delete();
      }
      await backupFile.rename(outputFile.path);
    }
    rethrow;
  }
}
