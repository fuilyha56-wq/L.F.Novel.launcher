import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/lfn/lfn_image_container.dart';
import '../../core/platform/platform_capabilities.dart';
import '../../core/save_naming/image_save_naming.dart';
import '../../core/services/file_export_service.dart';
import '../../core/services/image_save_as_service.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/localization_extension.dart';
import '../../data/services/lfn/artifacts/lfn_artifacts.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../../l10n/app_localizations.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/image_card_action.dart';
import '../widgets/common/themed_confirm_dialog.dart';

/// Save-as flows shared by generation cards, batch actions and the detail view.
class ImageSaveAsWorkflow {
  const ImageSaveAsWorkflow._();

  static const String _logTag = 'ImageSaveAs';

  static Future<void> saveOne(
    BuildContext context,
    ImageSaveAsSource source, {
    required ImageSaveNaming naming,
    required bool preventOverwrite,
  }) async {
    final l10n = context.l10n;
    // The native dialog can outlive a card rebuilt by its list.
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    try {
      final location = await ImageSaveAsService.saveOne(
        source,
        dialogTitle: l10n.image_saveAsDialogTitle,
        naming: naming,
        preventOverwrite: preventOverwrite,
        verifyForExport: (bytes) => _verifyForExport(context, bytes),
      );
      if (location == null) return;
      AppToast.successOnOverlay(
        overlay,
        _returnsDocumentUris
            ? l10n.image_savedAsToChosenLocation
            : l10n.image_savedAs(location),
      );
    } on LfnProtectedImageException {
      AppToast.warningOnOverlay(overlay, l10n.lfnArtifactsUnverified);
    } on LfnException {
      AppToast.warningOnOverlay(overlay, l10n.lfnArtifactsUnverified);
    } on Object catch (error, stackTrace) {
      // Filesystem and picker exceptions often contain private paths.
      AppLogger.e('Save-as failed', error.runtimeType, stackTrace, _logTag);
      AppToast.errorOnOverlay(overlay, l10n.lfnArtifactsFailed);
    }
  }

  static Future<Uint8List?> _verifyForExport(
    BuildContext context,
    Uint8List bytes,
  ) async {
    if (!context.mounted) return null;
    final container = ProviderScope.containerOf(context, listen: false);
    final session = container.read(lfnSessionProvider);
    if (session == null || !session.isCurrent) {
      throw const LfnProtectedImageException();
    }
    final l10n = context.l10n;
    final confirmed = await ThemedConfirmDialog.show(
      context: context,
      title: l10n.lfnArtifactsVerify,
      content: '${l10n.lfnArtifactsSendOriginal}\n\n${session.origin}',
      confirmText: l10n.settings_confirmExternalSend,
    );
    if (!confirmed ||
        !context.mounted ||
        !session.isCurrent ||
        !identical(container.read(lfnSessionProvider), session)) {
      return null;
    }
    final result = await LfnArtifacts.verifyOriginal(session, bytes);
    if (!context.mounted ||
        !session.isCurrent ||
        !identical(container.read(lfnSessionProvider), session)) {
      return null;
    }
    return result;
  }

  /// Returns null when nothing was attempted, e.g. the folder dialog was
  /// cancelled.
  static Future<ImageCardBatchResult<ImageSaveAsSource>?> saveAllToFolder(
    BuildContext context,
    List<ImageSaveAsSource> sources, {
    required ImageSaveNaming naming,
  }) async {
    if (sources.isEmpty) return null;
    final l10n = context.l10n;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final directory = await _pickFolder(l10n, overlay);
    if (directory == null) return null;

    final positions = {
      for (final (index, source) in sources.indexed) source: index,
    };
    final result = await ImageCardBatchResult.execute<ImageSaveAsSource>(
      sources,
      (source) => ImageSaveAsService.writeToDirectory(
        source,
        directory: directory,
        naming: naming,
        index: positions[source]!,
      ),
    );
    for (final failure in result.failures.values) {
      if (failure.error is LfnProtectedImageException ||
          failure.error is LfnException) {
        continue;
      }
      AppLogger.e(
        'Save-as to folder failed',
        failure.error.runtimeType,
        failure.stackTrace,
        _logTag,
      );
    }

    final saved = result.succeeded.length;
    final failed = result.failures.length;
    if (failed == 0) {
      AppToast.successOnOverlay(
        overlay,
        _returnsDocumentUris
            ? l10n.image_savedAsToChosenFolder(saved)
            : l10n.image_savedAsToFolder(saved, directory),
      );
    } else {
      final firstError =
          result.failures.values.any(
            (failure) =>
                failure.error is LfnProtectedImageException ||
                failure.error is LfnException,
          )
          ? l10n.lfnArtifactsUnverified
          : l10n.lfnArtifactsFailed;
      if (saved == 0) {
        AppToast.errorOnOverlay(overlay, l10n.image_saveFailed(firstError));
      } else {
        AppToast.warningOnOverlay(
          overlay,
          l10n.image_savedAsPartial(saved, failed, firstError),
        );
      }
    }
    return result;
  }

  static Future<String?> _pickFolder(
    AppLocalizations l10n,
    OverlayState? overlay,
  ) async {
    try {
      final directory = await FileExportService.pickExportDirectory(
        dialogTitle: l10n.image_saveAsFolderDialogTitle,
      );
      return directory == null || directory.isEmpty ? null : directory;
    } catch (error, stackTrace) {
      AppLogger.e(
        'Save-as folder selection failed',
        error,
        stackTrace,
        _logTag,
      );
      AppToast.errorOnOverlay(overlay, l10n.image_saveFailed('$error'));
      return null;
    }
  }

  // Android returns content:// URIs, which mean nothing to users as paths.
  static bool get _returnsDocumentUris =>
      PlatformCapabilities.current.supportsDocumentFileExport;
}
