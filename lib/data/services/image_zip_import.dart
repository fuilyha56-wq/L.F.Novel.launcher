import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;

import '../../core/platform/platform_capabilities.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/file_system_error_summary.dart';
import 'image_zip_archive.dart';

/// 选择一个图片库包。移动端自定义扩展名没有可靠的 MIME 映射，
/// 使用文档选择器，再校验显示文件名（缓存路径可能没有原始扩展名）。
class ImageZipImport {
  const ImageZipImport({this.extensions = const ['zip']});

  final List<String> extensions;

  bool accepts(String name) => extensions.any(
    (extension) => p.extension(name).toLowerCase() == '.$extension',
  );

  Future<PlatformFile?> pick(String title) async {
    final mobile = PlatformCapabilities.current.isMobile;
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: title,
      type: mobile ? FileType.any : FileType.custom,
      allowedExtensions: mobile ? null : extensions,
      allowCompression: false,
      compressionQuality: 0,
      withData: false,
      withReadStream: true,
    );
    if (result == null || result.files.isEmpty) return null;
    return result.files.single;
  }

  Future<T> withFile<T>(
    PlatformFile file,
    Future<T> Function(String path) consume,
  ) async {
    if (!accepts(file.name) || file.size > ImageZipArchive.maxArchiveBytes) {
      throw const FormatException('Invalid image package name or size');
    }
    final path = file.path;
    if (path != null && p.isAbsolute(path) && await File(path).exists()) {
      return consume(path);
    }
    final bytes = file.bytes;
    final stream =
        file.readStream ??
        (bytes == null ? null : Stream<List<int>>.value(bytes));
    if (stream == null) {
      throw const FileSystemException('Image package unavailable');
    }
    final root = await Directory.systemTemp.createTemp('image_package_');
    try {
      final copy = File(p.join(root.path, 'package.zip'));
      final output = await copy.open(mode: FileMode.write);
      try {
        var total = 0;
        await for (final chunk in stream) {
          total += chunk.length;
          if (total > ImageZipArchive.maxArchiveBytes) {
            throw const FormatException('Image package too large');
          }
          await output.writeFrom(chunk);
        }
      } finally {
        await output.close();
      }
      return await consume(copy.path);
    } finally {
      try {
        await root.delete(recursive: true);
      } on FileSystemException catch (error) {
        AppLogger.w(
          'Package cleanup failed: ${fileSystemErrorSummary(error)}',
          'ImageZipImport',
        );
      }
    }
  }
}
