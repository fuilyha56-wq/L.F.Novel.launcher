import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../data/models/gallery/nai_image_metadata.dart';
import '../lfn/lfn_image_container.dart';
import '../lfn/lfn_original_store.dart';
import '../platform/platform_capabilities.dart';
import '../save_naming/image_save_naming.dart';
import '../save_naming/save_name_context.dart';
import '../utils/image_file_signature.dart';
import '../utils/image_save_utils.dart';
import '../utils/media_mime_type.dart';
import 'file_export_service.dart';

/// An image to export. A copy already saved to the gallery is exported as the
/// file itself; the bytes are only loaded when that file is unavailable.
class ImageSaveAsSource {
  ImageSaveAsSource({
    required Uint8List bytes,
    String? filePath,
    NaiImageMetadata? metadata,
    bool preserveOriginalBytes = false,
    DateTime? createdAt,
    String? imageId,
    String fileNameSuffix = '',
  }) : this.deferred(
         loadBytes: () async => bytes,
         // A recorded gallery path may now point at a different file.
         filePath: LfnImageContainer.inspect(bytes).hasMarker ? null : filePath,
         metadata: metadata,
         preserveOriginalBytes: preserveOriginalBytes,
         createdAt: createdAt,
         imageId: imageId,
         fileNameSuffix: fileNameSuffix,
       );

  const ImageSaveAsSource.deferred({
    required this.loadBytes,
    this.filePath,
    this.metadata,
    this.preserveOriginalBytes = false,
    this.createdAt,
    this.imageId,
    this.fileNameSuffix = '',
  });

  final Future<Uint8List> Function() loadBytes;
  final String? filePath;
  final NaiImageMetadata? metadata;
  final bool preserveOriginalBytes;

  /// Generation time used by date fields of the suggested file name; the
  /// export time stands in when unknown.
  final DateTime? createdAt;
  final String? imageId;

  /// Appended to the suggested name like a gallery save of the same image.
  final String fileNameSuffix;
}

/// Exports copies to user-chosen locations without touching the gallery or
/// the image's saved path. Unsaved images are written exactly as the gallery
/// Save would write them, and named by the same [ImageSaveNaming] rule.
class ImageSaveAsService {
  ImageSaveAsService._();

  static const String mimeType = 'image/png';
  static const List<String> _allowedExtensions = ['png'];

  static ({String mime, List<String> extensions}) _imageFormat(String path) {
    final extension = p.extension(path).toLowerCase();
    final mime = mediaMimeTypeForExtension(extension);
    if (!mime.startsWith('image/')) {
      return (mime: mimeType, extensions: _allowedExtensions);
    }
    return (mime: mime, extensions: [extension.substring(1)]);
  }

  /// Returns the saved location, or null when the user cancels the dialog.
  static Future<String?> saveOne(
    ImageSaveAsSource source, {
    required String dialogTitle,
    required ImageSaveNaming naming,
    bool preventOverwrite = false,
  }) async {
    final file = await _existingFile(source);
    if (file != null) {
      final format = _imageFormat(file.name);
      return FileExportService.saveFileFromPath(
        sourcePath: file.path,
        fileName: file.name,
        dialogTitle: dialogTitle,
        mimeType: format.mime,
        allowedExtensions: format.extensions,
        preventOverwrite: preventOverwrite,
      );
    }
    final prepared = await _prepareBytes(source, naming: naming);
    final format = _imageFormat(prepared.fileName);
    return FileExportService.saveBytes(
      bytes: prepared.bytes,
      fileName: prepared.fileName,
      dialogTitle: dialogTitle,
      mimeType: format.mime,
      allowedExtensions: format.extensions,
      preventOverwrite: preventOverwrite,
    );
  }

  /// Writes into [directory] from [FileExportService.pickExportDirectory];
  /// name conflicts get a `(n)` suffix instead of overwriting.
  ///
  /// [index] is the source's position in a multi-image export.
  static Future<String> writeToDirectory(
    ImageSaveAsSource source, {
    required String directory,
    required ImageSaveNaming naming,
    int index = 0,
  }) async {
    final file = await _existingFile(source);
    if (file != null) {
      return FileExportService.writeFileToDirectory(
        directory: directory,
        sourcePath: file.path,
        fileName: file.name,
        mimeType: _imageFormat(file.name).mime,
      );
    }
    final prepared = await _prepareBytes(source, naming: naming, index: index);
    return FileExportService.writeBytesToDirectory(
      directory: directory,
      bytes: prepared.bytes,
      fileName: prepared.fileName,
      mimeType: _imageFormat(prepared.fileName).mime,
    );
  }

  /// Online gallery downloads are distinct from copies of local files. Only
  /// the exact buffer admitted for a one-use guest export can be committed.
  static Future<String?> saveGuestDownload(
    Uint8List bytes, {
    required String dialogTitle,
  }) async {
    if (PlatformCapabilities.operatingSystem.isAndroid ||
        LfnImageContainer.inspect(bytes) != LfnImageContainer.carrier) {
      // The SAF destination has no pending readback transaction.
      throw const LfnProtectedImageException();
    }
    final lease = await LfnOriginalLease.require(bytes);
    if (!lease.guest) throw const LfnProtectedImageException();
    final ext = detectImageExtensionFromHeader(bytes)!;
    final selected = await FilePicker.platform.saveFile(
      dialogTitle: dialogTitle,
      fileName: 'LFN-${const Uuid().v4()}$ext',
      type: FileType.custom,
      allowedExtensions: [ext.substring(1)],
    );
    if (selected == null) return null;
    final path = await FileExportService.resolveNonOverwritingPath(
      p.setExtension(selected, ext),
    );
    return lease.commit(bytes, path);
  }

  // A gallery copy deleted after generation still exports from memory.
  static Future<({String path, String name})?> _existingFile(
    ImageSaveAsSource source,
  ) async {
    final path = source.filePath;
    if (path == null || path.isEmpty) return null;
    final file = File(path);
    if (!await file.exists()) return null;
    // Read only the signature. A renamed original may have the wrong suffix.
    final handle = await file.open();
    try {
      final name = p.basename(path);
      final ext = detectImageExtensionFromHeader(await handle.read(12));
      if (ext != null &&
          mediaMimeTypeForExtension(ext) !=
              mediaMimeTypeForExtension(p.extension(name))) {
        return (path: path, name: p.setExtension(name, ext));
      }
      return (path: path, name: name);
    } finally {
      await handle.close();
    }
  }

  static Future<({Uint8List bytes, String fileName})> _prepareBytes(
    ImageSaveAsSource source, {
    required ImageSaveNaming naming,
    int index = 0,
  }) async {
    final original = await source.loadBytes();
    if (original.isEmpty) {
      throw StateError('Image bytes are unavailable for export');
    }
    if (LfnImageContainer.inspect(original).hasMarker) {
      final ext = detectImageExtensionFromHeader(original) ?? '.png';
      return (bytes: original, fileName: 'LFN-${const Uuid().v4()}$ext');
    }
    final prepared = await ImageSaveUtils.prepareResultBytes(
      imageBytes: original,
      preserveOriginalBytes: source.preserveOriginalBytes,
      metadata: source.metadata,
    );
    final filePath = source.filePath;
    final fileName = filePath != null && filePath.isNotEmpty
        ? p.basename(filePath)
        : await ImageSaveUtils.galleryFileName(
            bytes: prepared.bytes,
            naming: naming,
            context: prepared.namingContext(
              SaveNameContext(
                createdAt: source.createdAt ?? DateTime.now(),
                imageId: source.imageId,
                index: index,
                fileNameSuffix: source.fileNameSuffix,
              ),
            ),
          );
    return (bytes: prepared.bytes, fileName: fileName);
  }
}
