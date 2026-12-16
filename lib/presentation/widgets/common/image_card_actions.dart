import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/mosaic/mosaic_derivative_registry.dart';
import '../lfn/lfn_image_outputs.dart';
import '../../../core/platform/platform_capabilities.dart';
import '../../../core/storage/local_storage_service.dart';
import '../../../core/utils/image_share_sanitizer.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../core/watermark/watermark_derivative_registry.dart';
import '../../../l10n/app_localizations.dart';
import '../../agent_chat/widgets/agent_image_attachment.dart';
import '../../providers/mosaic_settings_provider.dart';
import '../../providers/share_image_settings_provider.dart';
import '../../providers/copy_drag_watermark_provider.dart';
import '../../providers/watermark_settings_provider.dart';
import '../../screens/mosaic/mosaic_editor_launcher.dart';
import '../../screens/dlss/dlss_enhancement_panel.dart';
import '../../screens/dlss/dlss_error_view.dart';
import '../../screens/watermark/watermark_editor_launcher.dart';
import '../../services/social_image_share.dart';
import '../../utils/clipboard_image.dart';
import 'app_toast.dart';
import 'image_card_controller.dart';
import 'image_card_action.dart';
export 'image_card_action.dart';
import 'image_card_models.dart';

typedef ImageClipboardWriter = Future<void> Function(Uint8List bytes);

/// Overrides only the final PNG write, never the preparation or session guard.
final imageClipboardWriterProvider = Provider<ImageClipboardWriter?>(
  (ref) => null,
);

class ImageCardActionScope extends InheritedWidget {
  const ImageCardActionScope({
    super.key,
    required this.onAddToAgent,
    required super.child,
  });

  final ImageCardCallback onAddToAgent;

  static ImageCardActionScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ImageCardActionScope>();

  @override
  bool updateShouldNotify(ImageCardActionScope oldWidget) =>
      onAddToAgent != oldWidget.onAddToAgent;
}

class ImageCardActionCatalog {
  const ImageCardActionCatalog._();

  static List<ImageCardAction> build({
    required BuildContext context,
    required ImageCardViewData data,
    required ImageCardCapabilities capabilities,
    required ImageCardActionCoordinator coordinator,
    ImageCardCallback? onAddToAgent,
    String? agentAttachmentName,
  }) {
    final l10n = AppLocalizations.of(context);
    if (l10n == null) return const <ImageCardAction>[];
    final actions = <ImageCardAction>[];
    void add(
      ImageCardActionId id,
      IconData icon,
      String label,
      ImageCardCallback? callback, {
      bool hover = true,
      bool primary = false,
      bool danger = false,
      String? menuLabel,
    }) {
      if (callback == null) return;
      actions.add(
        ImageCardAction(
          id: id,
          icon: icon,
          label: label,
          menuLabel: menuLabel ?? label,
          invoke: callback,
          showOnHover: hover,
          isPrimary: primary,
          isDanger: danger,
        ),
      );
    }

    add(
      ImageCardActionId.viewDetail,
      Icons.open_in_full,
      l10n.image_viewDetail,
      capabilities.onFullscreen,
      hover: false,
    );
    if (capabilities.enableSelection &&
        capabilities.onSelectionChanged != null) {
      add(
        ImageCardActionId.select,
        Icons.check_circle_outline,
        l10n.common_multiSelect,
        () => capabilities.onSelectionChanged!(true),
        hover: false,
      );
    }
    add(
      ImageCardActionId.save,
      Icons.save_alt_rounded,
      l10n.image_save,
      capabilities.onSave,
      primary: true,
      menuLabel: l10n.shortcut_action_save_image,
    );
    add(
      ImageCardActionId.saveAs,
      Icons.save_as_rounded,
      l10n.image_saveAs,
      capabilities.onSaveAs,
      hover: false,
    );
    if (capabilities.enableCopyAction) {
      add(
        ImageCardActionId.copy,
        Icons.copy_rounded,
        l10n.image_copy,
        coordinator.createCopyImageAction(),
        menuLabel: l10n.shortcut_action_copy_image,
      );
      final source = data.sourceFilePath;
      final bytes = data.imageBytes;
      final hasFile = source != null && source.isNotEmpty;
      final primary =
          bytes != null &&
          bytes.isNotEmpty &&
          LfnImageContainer.inspect(bytes).hasMarker;
      // isPreviewActive marks the selected history tile, not a draft.
      // Actual drafts have enableCopyAction == false (image.canSave).
      if (!data.isGenerating &&
          data.postprocessPhase == null &&
          !capabilities.selectionMode &&
          (hasFile || (bytes != null && bytes.isNotEmpty))) {
        LfnImageOutputs.watchScope(coordinator.ref);
        final outputs = LfnImageOutputs(
          context: context,
          ref: coordinator.ref,
          media: hasFile && !primary ? source : bytes!,
          fileName: hasFile && !primary ? source : 'image.png',
          loadBytes: () => hasFile && !primary
              ? LfnImageOutputs.readFile(source)
              : Future<Uint8List>.value(bytes!),
          isCurrent: () {
            final now = coordinator.controller.data;
            return !now.isGenerating &&
                now.postprocessPhase == null &&
                coordinator.controller.capabilities.enableCopyAction &&
                !coordinator.controller.capabilities.selectionMode &&
                now.imageIdentity == data.imageIdentity &&
                now.sourceFilePath == source &&
                identical(now.imageBytes, bytes);
          },
        );
        actions.addAll(outputs.extraActions);
        if (agentAttachmentName != null && bytes != null && bytes.isNotEmpty) {
          actions.add(
            agentImageAttachmentAction(
              ref: coordinator.ref,
              fileName: agentAttachmentName,
              loadOriginal: () async => bytes,
              isCurrent: outputs.isCurrent,
            ),
          );
        }
      }
    }
    if (agentAttachmentName == null) {
      add(
        ImageCardActionId.addToAgent,
        Icons.smart_toy_outlined,
        l10n.agentChat_addResource,
        onAddToAgent,
      );
    }
    add(
      ImageCardActionId.shareDiscord,
      Icons.send_rounded,
      l10n.discordShare_action,
      capabilities.onShareToDiscord,
      hover: false,
    );
    add(
      ImageCardActionId.shareX,
      Icons.ios_share_rounded,
      l10n.socialShare_x,
      capabilities.onShareToX,
      hover: false,
    );
    if (coordinator.watermarkEnabled &&
        (data.imageBytes != null ||
            (data.sourceFilePath?.isNotEmpty ?? false))) {
      add(
        ImageCardActionId.createWatermark,
        Icons.branding_watermark_outlined,
        coordinator.isWatermarkDerivative
            ? l10n.watermark_actionRegenerate
            : l10n.watermark_actionCreate,
        coordinator.openWatermarkEditor,
      );
    }
    if (coordinator.mosaicEnabled &&
        (data.imageBytes != null ||
            (data.sourceFilePath?.isNotEmpty ?? false))) {
      add(
        ImageCardActionId.createMosaic,
        Icons.grid_on_rounded,
        coordinator.isMosaicDerivative
            ? l10n.mosaic_actionRegenerate
            : l10n.mosaic_actionCreate,
        coordinator.openMosaicEditor,
      );
    }
    add(
      ImageCardActionId.saveToLibrary,
      Icons.bookmark_add_rounded,
      l10n.image_saveToLibrary,
      capabilities.onSaveToLibrary == null ? null : coordinator.saveToLibrary,
    );
    add(
      ImageCardActionId.openFolder,
      Icons.folder_open,
      l10n.shortcut_action_open_folder,
      capabilities.onOpenInExplorer,
      hover: false,
    );
    add(
      ImageCardActionId.reversePrompt,
      Icons.manage_search_rounded,
      l10n.drop_reversePrompt,
      capabilities.onReversePrompt,
    );
    add(
      ImageCardActionId.imageToImage,
      Icons.image_outlined,
      l10n.drop_img2img,
      capabilities.onImageToImage,
    );
    add(
      ImageCardActionId.vibeTransfer,
      Icons.palette_outlined,
      l10n.drop_vibeTransfer,
      capabilities.onVibeTransfer,
    );
    add(
      ImageCardActionId.preciseReference,
      Icons.center_focus_strong,
      l10n.drop_characterReference,
      capabilities.onPreciseReference,
    );
    add(
      ImageCardActionId.saveToPreciseRefLibrary,
      Icons.bookmark_add_outlined,
      l10n.drop_saveToPreciseRefLibrary,
      capabilities.onSaveToPreciseRefLibrary,
    );
    add(
      ImageCardActionId.editImage,
      Icons.edit_outlined,
      l10n.img2img_editImage,
      capabilities.onEditImage,
    );
    add(
      ImageCardActionId.inpaint,
      Icons.draw_outlined,
      l10n.img2img_inpaint,
      capabilities.onInpaint,
    );
    add(
      ImageCardActionId.generateVariations,
      Icons.auto_awesome_motion_outlined,
      l10n.img2img_generateVariations,
      capabilities.onGenerateVariations,
    );
    add(
      ImageCardActionId.directorTools,
      Icons.auto_fix_high_outlined,
      l10n.img2img_directorTools,
      capabilities.onDirectorTools,
    );
    add(
      ImageCardActionId.enhance,
      Icons.auto_awesome_outlined,
      l10n.img2img_enhance,
      capabilities.onEnhance,
    );
    if (capabilities.onSave != null &&
        PlatformCapabilities.current.supportsDlssEnhancement &&
        (data.imageBytes != null || data.sourceFilePath != null)) {
      add(
        ImageCardActionId.dlssEnhance,
        Icons.tonality_outlined,
        l10n.dlss_menu,
        coordinator.openDlss,
      );
    }
    add(
      ImageCardActionId.upscale,
      Icons.zoom_out_map_rounded,
      l10n.image_upscale,
      capabilities.onUpscale,
    );
    add(
      ImageCardActionId.sendToKrita,
      Icons.brush_outlined,
      l10n.gallery_sendToKritaAction,
      capabilities.onSendToKrita,
    );
    add(
      ImageCardActionId.favorite,
      data.isFavorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
      data.isFavorite ? l10n.common_unfavorite : l10n.common_favorite,
      capabilities.onFavoriteToggle,
      hover: false,
    );
    add(
      ImageCardActionId.delete,
      Icons.delete_outline,
      l10n.common_delete,
      capabilities.onDelete,
      danger: true,
    );
    return actions;
  }
}

class ImageCardActionCoordinator {
  ImageCardActionCoordinator({
    required this.context,
    required this.ref,
    required this.controller,
  });

  final BuildContext context;
  final WidgetRef ref;
  final ImageCardController controller;

  ImageCardViewData get _data => controller.data;
  ImageCardCapabilities get _capabilities => controller.capabilities;

  // Use the displayed generation original even if the gallery file changed.
  Uint8List? get _displayedOriginal {
    final bytes = _data.imageBytes;
    return bytes != null && LfnImageContainer.inspect(bytes).hasMarker
        ? bytes
        : null;
  }

  Future<void> openDlss() async {
    try {
      final path = _data.sourceFilePath;
      final bytes = _displayedOriginal ??
          (path == null || path.isEmpty
              ? _data.imageBytes
              : await File(path).readAsBytes());
      if (bytes != null && context.mounted) {
        await showDlssEnhancement(context, bytes);
      }
    } catch (error) {
      if (context.mounted) {
        AppToast.error(context, dlssErrorLabel(context, error));
      }
    }
  }

  bool get watermarkEnabled =>
      ref.read(watermarkSettingsProvider).configuration.enabled;

  bool get mosaicEnabled =>
      ref.read(mosaicSettingsProvider).configuration.enabled;

  bool get isWatermarkDerivative {
    final path = _data.sourceFilePath;
    if (path == null || path.isEmpty) return false;
    return WatermarkDerivativeRegistry(
      ref.read(localStorageServiceProvider),
    ).isDerivative(path);
  }

  Future<void> openWatermarkEditor() async {
    final bytes = _data.imageBytes;
    final sourcePath = _displayedOriginal == null ? _data.sourceFilePath : null;
    if (sourcePath != null && sourcePath.isNotEmpty) {
      await WatermarkEditorLauncher.openForLocalPath(
        context: context,
        path: sourcePath,
        fallbackBytes: bytes,
      );
      return;
    }
    if (bytes == null) return;
    await WatermarkEditorLauncher.open(
      context: context,
      sourceBytes: bytes,
      sourceFileName: 'image_${(_data.index ?? 0) + 1}.png',
    );
  }

  bool get isMosaicDerivative {
    final path = _data.sourceFilePath;
    if (path == null || path.isEmpty) return false;
    return MosaicDerivativeRegistry(
      ref.read(localStorageServiceProvider),
    ).isDerivative(path);
  }

  Future<void> openMosaicEditor() async {
    final bytes = _data.imageBytes;
    final sourcePath = _displayedOriginal == null ? _data.sourceFilePath : null;
    if (sourcePath != null && sourcePath.isNotEmpty) {
      await MosaicEditorLauncher.openForLocalPath(
        context: context,
        path: sourcePath,
        fallbackBytes: bytes,
      );
      return;
    }
    if (bytes == null) return;
    await MosaicEditorLauncher.open(
      context: context,
      sourceBytes: bytes,
      sourceFileName: 'image_${(_data.index ?? 0) + 1}.png',
    );
  }

  void warmShareTransferCache() {
    // Marked originals export from memory; warming the path could process a
    // replacement that neither copy nor drag will use.
    if (_displayedOriginal != null) return;
    final stripMetadata = ref
        .read(shareImageSettingsProvider)
        .effectiveStripMetadataForCopyAndDrag;
    controller.shareTransferCache?.warmUp(
      stripMetadata: stripMetadata,
      transform: ref.read(copyDragWatermarkProvider),
    );
  }

  ImageCardCallback createCopyImageAction() {
    final l10n = context.l10n;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final cache = controller.shareTransferCache;
    final identity = _data.imageIdentity;
    return () async {
      if (!context.mounted) return;
      final operation = ImageShareOperation.capture(
        ProviderScope.containerOf(context, listen: false),
        isCurrent: () =>
            context.mounted &&
            _capabilities.enableCopyAction &&
            _data.imageIdentity == identity &&
            identical(controller.shareTransferCache, cache),
      );
      if (!operation.isCurrent()) return;
      try {
        if (cache == null) throw StateError(l10n.toast_imageDataUnavailable);
        final strip = ref
            .read(shareImageSettingsProvider)
            .effectiveStripMetadataForCopyAndDrag;
        final transform = ref.read(copyDragWatermarkProvider);
        final writer = ref.read(imageClipboardWriterProvider);
        // Do not take a preheated strip variant from a different operation.
        final path = _displayedOriginal == null ? cache.sourceFilePath : null;
        final file = path == null || path.isEmpty ? null : File(path);
        final original = file != null && await file.exists()
            ? await file.readAsBytes()
            : cache.imageBytes;
        if (!operation.isCurrent()) return;
        final image = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
          original,
          fileName: cache.fileName,
          stripMetadata: strip,
          transform: transform,
          stripImage: strip ? operation.stripImage : null,
        );
        await writeImageBytesToClipboardAsPng(
          image.bytes,
          isCurrent: operation.isCurrent,
          writePng: writer,
        );
        if (operation.isCurrent()) {
          AppToast.successOnOverlay(overlay, l10n.image_copiedToClipboard);
        }
      } on Object {
        if (operation.isCurrent()) {
          AppToast.errorOnOverlay(overlay, l10n.lfnArtifactsFailed);
        }
      }
    };
  }

  void saveToLibrary() {
    final bytes = _data.imageBytes;
    if (bytes != null) _capabilities.onSaveToLibrary?.call(bytes, '');
  }
}
