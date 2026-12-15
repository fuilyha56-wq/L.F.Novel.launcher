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
         // Never substitute a stale gallery path for a verified original.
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

  /// Returns the saved location, or null when the user cancels the dialog.
  static Future<String?> saveOne(
    ImageSaveAsSource source, {
    required String dialogTitle,
    required ImageSaveNaming naming,
    bool preventOverwrite = false,
    Future<Uint8List?> Function(Uint8List bytes)? verifyForExport,
  }) async {
    final sourcePath = await _existingFilePath(source);
    if (sourcePath != null) {
      if (await LfnImageContainer.fileHasMarker(File(sourcePath))) {
        return _saveOriginal(
          await _readOriginal(sourcePath),
          dialogTitle,
          verifyForExport,
        );
      }
      final extension = p.extension(sourcePath).toLowerCase();
      final mime = mediaMimeTypeForExtension(extension, fallback: mimeType);
      return FileExportService.saveFileFromPath(
        sourcePath: sourcePath,
        fileName: p.basename(sourcePath),
        dialogTitle: dialogTitle,
        mimeType: mime.startsWith('image/') ? mime : mimeType,
        allowedExtensions: mime != mimeType && mime.startsWith('image/')
            ? [extension.substring(1)]
            : _allowedExtensions,
        preventOverwrite: preventOverwrite,
      );
    }
    final prepared = await _prepareBytes(source, naming: naming);
    if (LfnImageContainer.inspect(prepared.bytes).hasMarker) {
      return _saveOriginal(prepared.bytes, dialogTitle, verifyForExport);
    }
    return FileExportService.saveBytes(
      bytes: prepared.bytes,
      fileName: prepared.fileName,
      dialogTitle: dialogTitle,
      mimeType: mimeType,
      allowedExtensions: _allowedExtensions,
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
    final sourcePath = await _existingFilePath(source);
    if (sourcePath != null) {
      if (await LfnImageContainer.fileHasMarker(File(sourcePath))) {
        return _writeOriginal(await _readOriginal(sourcePath), directory);
      }
      final mime = mediaMimeTypeForExtension(
        p.extension(sourcePath),
        fallback: mimeType,
      );
      return FileExportService.writeFileToDirectory(
        directory: directory,
        sourcePath: sourcePath,
        fileName: p.basename(sourcePath),
        mimeType: mime.startsWith('image/') ? mime : mimeType,
      );
    }
    final prepared = await _prepareBytes(source, naming: naming, index: index);
    if (LfnImageContainer.inspect(prepared.bytes).hasMarker) {
      return _writeOriginal(prepared.bytes, directory);
    }
    return FileExportService.writeBytesToDirectory(
      directory: directory,
      bytes: prepared.bytes,
      fileName: prepared.fileName,
      mimeType: mimeType,
    );
  }

  static Future<Uint8List> _readOriginal(String path) async {
    final file = File(path);
    if (await file.length() > LfnOriginalLease.maxBytes) {
      throw const LfnProtectedImageException();
    }
    return file.readAsBytes();
  }

  static String _originalExtension(Uint8List bytes) {
    if (PlatformCapabilities.operatingSystem.isAndroid ||
        LfnImageContainer.inspect(bytes) != LfnImageContainer.carrier) {
      // The SAF destination has no pending readback transaction.
      throw const LfnProtectedImageException();
    }
    return detectImageExtensionFromHeader(bytes)!;
  }

  static Future<String?> _saveOriginal(
    Uint8List bytes,
    String title,
    Future<Uint8List?> Function(Uint8List bytes)? verifyForExport,
  ) async {
    final ext = _originalExtension(bytes);
    final snapshot = Uint8List.fromList(bytes).asUnmodifiableView();
    final LfnOriginalLease lease;
    try {
      lease = await LfnOriginalLease.require(bytes);
    } on LfnProtectedImageException {
      if (verifyForExport == null) rethrow;
      final verified = await verifyForExport(snapshot);
      if (verified == null) return null;
      return _saveOriginalChecked(
        snapshot,
        title,
        ext,
        await LfnOriginalLease.require(verified),
      );
    }
    return _saveOriginalChecked(snapshot, title, ext, lease);
  }

  static Future<String?> _saveOriginalChecked(
    Uint8List bytes,
    String title,
    String ext,
    LfnOriginalLease lease,
  ) async {
    final selected = await FilePicker.platform.saveFile(
      dialogTitle: title,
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

  static Future<String> _writeOriginal(
    Uint8List bytes,
    String directory,
  ) async {
    final ext = _originalExtension(bytes);
    final lease = await LfnOriginalLease.require(bytes);
    return lease.commit(
      bytes,
      p.join(directory, 'LFN-${const Uuid().v4()}$ext'),
    );
  }

  // A gallery copy deleted after generation still exports from memory.
  static Future<String?> _existingFilePath(ImageSaveAsSource source) async {
    final filePath = source.filePath;
    if (filePath == null || filePath.isEmpty) return null;
    return await File(filePath).exists() ? filePath : null;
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
      return (bytes: original, fileName: 'LFN${_originalExtension(original)}');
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
