import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../../core/utils/app_logger.dart';
import '../../../core/utils/file_system_error_summary.dart';
import '../../../core/utils/image_file_signature.dart';
import '../../../core/utils/isolate_pool.dart';
import '../image_zip_archive.dart';
import 'gallery_image_files.dart';

/// 对应 ZipUtils.createZipFromImagesDetailed：平铺的图库原图或去参副本，
/// 没有清单、子目录或侧车文件。整包核验通过后才发布到图库根目录。
class LocalGalleryZipImportService {
  const LocalGalleryZipImportService();

  Future<int> importFromPath(String archivePath, {required String rootPath}) =>
      ComputeGate().runCompute(_import, (
        archive: archivePath,
        root: rootPath,
      ), debugLabel: 'local-gallery-zip-import');

  static Future<int> _import(({String archive, String root}) request) async {
    if (!p.isAbsolute(request.root)) {
      throw const FileSystemException('Gallery directory unavailable');
    }
    return ImageZipArchive.read(request.archive, (files) async {
      if (files.isEmpty || files.length > ImageZipArchive.maxImages) {
        throw const FormatException('Invalid gallery ZIP file count');
      }
      for (final entry in files.entries) {
        _validateName(request.root, entry.key);
        if (entry.value.size == 0) {
          throw const FormatException('Empty gallery image');
        }
      }
      final root = Directory(request.root)..createSync(recursive: true);
      // 同卷、隐藏且不含图片扩展名，避免扫描器看见尚未校验完成的内容。
      final staging = root.createTempSync('.gallery-import-');
      final staged = <String, File>{};
      try {
        for (final entry in files.entries) {
          final file = File(p.join(staging.path, '${staged.length}.part'));
          final header = await entry.value.stage(file);
          _validateImage(entry.key, header, entry.value.size);
          staged[entry.key] = file;
        }
        return _commit(root, staged);
      } finally {
        try {
          staging.deleteSync(recursive: true);
        } on FileSystemException catch (error) {
          _logCleanupError(error);
        }
      }
    });
  }

  static final _invalidName = RegExp(r'[\x00-\x1f<>:"/\\|?*]');
  static final _device = RegExp(
    r'^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³]) *\.',
    caseSensitive: false,
  );

  static void _validateName(String root, String name) {
    if (name.startsWith('.') ||
        _invalidName.hasMatch(name) ||
        _device.hasMatch(name) ||
        p.basenameWithoutExtension(name).trim().isEmpty ||
        !GalleryImageFiles.accepts(root, p.join(root, name))) {
      throw const FormatException('Invalid gallery ZIP filename');
    }
  }

  static void _validateImage(String name, Uint8List header, int length) {
    final extension = p.extension(name).toLowerCase();
    final actual = detectImageExtensionFromHeader(header);
    final bytes = ByteData.sublistView(header);
    final valid = switch (actual) {
      '.png' =>
        length >= 45 &&
            bytes.getUint32(8) == 13 &&
            bytes.getUint32(12) == 0x49484452 && // IHDR
            bytes.getUint32(16) > 0 &&
            bytes.getUint32(20) > 0,
      '.jpg' => length >= 12 && header[3] != 0 && header[3] != 0xd9,
      '.webp' =>
        length >= 20 &&
            bytes.getUint32(4, Endian.little) + 8 == length &&
            const {
              'VP8 ',
              'VP8L',
              'VP8X',
            }.contains(String.fromCharCodes(header, 12, 16)),
      _ => false,
    };
    if (!valid || actual != (extension == '.jpeg' ? '.jpg' : extension)) {
      throw const FormatException('Invalid gallery image format');
    }
  }

  static int _commit(Directory root, Map<String, File> staged) {
    final created = <File>[];
    try {
      for (final entry in staged.entries) {
        final target = _reserve(root, entry.key);
        created.add(target);
        entry.value.renameSync(target.path);
      }
      return created.length;
    } catch (_) {
      for (final file in created.reversed) {
        try {
          file.deleteSync();
        } on FileSystemException catch (error) {
          _logCleanupError(error);
        }
      }
      rethrow;
    }
  }

  // 只替换本次独占创建的占位文件；文件、目录和悬空链接均视为已占用。
  static File _reserve(Directory root, String name) {
    final stem = p.basenameWithoutExtension(name);
    final extension = p.extension(name);
    for (var n = 1; ; n++) {
      final candidate = n == 1 ? name : '$stem ($n)$extension';
      final file = File(p.join(root.path, candidate));
      try {
        return file..createSync(exclusive: true);
      } on FileSystemException {
        if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
            FileSystemEntityType.notFound) {
          rethrow;
        }
      }
    }
  }

  static void _logCleanupError(FileSystemException error) => AppLogger.w(
    'Gallery ZIP cleanup failed: ${fileSystemErrorSummary(error)}',
    'LocalGallery',
  );
}
