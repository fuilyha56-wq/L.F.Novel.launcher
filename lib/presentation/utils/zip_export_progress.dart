import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/platform/platform_capabilities.dart';
import '../../core/services/file_export_service.dart';
import '../../core/utils/localization_extension.dart';
import '../../core/utils/zip_utils.dart';
import '../../l10n/app_localizations.dart';
import '../services/social_image_share.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/gallery/zip_export_metadata_dialog.dart';
import 'asset_protection_guard.dart';

/// Both batch menus use the same explicit choice. No session or image is
/// prepared while the menu is being built or the selection is changing.
Future<ZipCreationResult?> exportImagesAsZip({
  required BuildContext context,
  required WidgetRef ref,
  required int count,
  required FutureOr<List<String>> Function() preparePaths,
}) async {
  if (count == 0 || !context.mounted) return null;
  final includeMetadata = await ZipExportMetadataDialog.show(context);
  if (includeMetadata == null || !context.mounted) return null;
  final operation = includeMetadata
      ? null
      : ImageShareOperation.capture(
          ProviderScope.containerOf(context, listen: false),
          isCurrent: () => context.mounted,
        );
  final stripImage = operation?.stripImage;
  var stopped = false;
  bool isCurrent() =>
      !stopped && context.mounted && (operation?.isCurrent() ?? true);

  // A system save dialog may temporarily take focus. Only require foreground
  // while processing images; a stopped batch never resumes on a new account.
  bool canProcessImages() {
    if (stripImage != null &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      stopped = true;
    }
    return isCurrent();
  }

  if (stripImage != null) {
    if (!canProcessImages()) return null;
    final confirmed = await AssetProtectionGuard.confirmExternalImageSend(
      context: context,
      ref: ref,
      targetName: 'LFN-launcher',
      imageCount: count,
    );
    if (!confirmed || !context.mounted || !isCurrent()) return null;
  }

  final fileName = 'LFN-launcher_${DateTime.now().millisecondsSinceEpoch}.zip';
  final title = context.l10n.localGallery_saveZipArchive;
  String? desktopPath;
  if (!PlatformCapabilities.current.supportsDocumentFileExport) {
    final picked = await FilePicker.platform.saveFile(
      dialogTitle: title,
      fileName: fileName,
      type: FileType.custom,
      allowedExtensions: const ['zip'],
    );
    if (picked == null || !context.mounted || !isCurrent()) return null;
    final path = picked.toLowerCase().endsWith('.zip') ? picked : '$picked.zip';
    desktopPath = AssetProtectionGuard.shouldPreventOverwrite(ref)
        ? await AssetProtectionGuard.resolveNonOverwritingPath(path)
        : path;
  }
  if (!context.mounted || !isCurrent()) return null;

  final progress = ZipExportProgress(context, count);
  try {
    final paths = await preparePaths();
    final result = await _saveZip(
      fileName: fileName,
      title: title,
      desktopPath: desktopPath,
      isCurrent: isCurrent,
      create: (path) => ZipUtils.createZipFromImagesDetailed(
        paths,
        path,
        stripMetadata: !includeMetadata,
        stripImage: stripImage,
        isCurrent: canProcessImages,
        onProgress: progress.update,
      ),
    );
    if (result == null || !isCurrent()) {
      progress.controller.dismiss();
      return null;
    }
    progress.finish(result);
    return result;
  } on Object {
    progress.controller.dismiss();
    rethrow;
  }
}

Future<ZipCreationResult?> _saveZip({
  required String fileName,
  required String title,
  required String? desktopPath,
  required bool Function() isCurrent,
  required Future<ZipCreationResult> Function(String path) create,
}) async {
  if (!isCurrent()) return null;
  if (desktopPath != null) return create(desktopPath);
  return FileExportService.withTemporaryOutput<ZipCreationResult?>(
    fileName: fileName,
    action: (temporaryPath) async {
      final result = await create(temporaryPath);
      if (!isCurrent()) return null;
      if (!result.succeeded) return result;
      final saved = await FileExportService.saveFileFromPath(
        sourcePath: temporaryPath,
        fileName: fileName,
        dialogTitle: title,
        mimeType: 'application/zip',
        allowedExtensions: const ['zip'],
      );
      return saved == null ? null : result;
    },
  );
}

class ZipExportProgress {
  ZipExportProgress(BuildContext context, int count)
    : _l10n = context.l10n,
      controller = AppToast.showProgress(
        context,
        context.l10n.localGallery_packingImages(count),
      );

  final AppLocalizations _l10n;
  final ToastController controller;

  void finish(ZipCreationResult result) {
    if (!result.succeeded) {
      controller.fail(
        message: _l10n.localGallery_packFailedWithDetails(
          result.error ?? _l10n.localGallery_packFailed,
        ),
      );
    } else if (result.isPartial) {
      controller.dismiss();
    } else {
      controller.complete(
        message: _l10n.localGallery_packedImages(result.exportedCount),
      );
    }
  }

  void update(ZipCreationProgress progress) => controller.updateProgress(
    progress.fraction,
    message: _l10n.localGallery_packingProgress(
      progress.current,
      progress.total,
    ),
    subtitle: progress.currentFileName,
  );
}
