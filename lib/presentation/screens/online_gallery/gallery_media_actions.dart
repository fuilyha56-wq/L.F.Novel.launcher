import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/file_export_service.dart';
import '../../../core/utils/byte_content.dart';
import '../../../core/utils/display_thumbnail_utils.dart';
import '../../../core/utils/file_name_sanitizer.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/models/online_gallery/gallery_item.dart';
import '../../../data/models/online_gallery/gallery_source.dart';
import '../../../data/models/vibe/vibe_library_entry.dart';
import '../../../data/models/vibe/vibe_reference.dart';
import '../../../data/services/precise_ref_library_storage_service.dart';
import '../../../data/services/vibe_library_storage_service.dart';
import '../../providers/online_gallery_dependencies.dart'
    show lfnGalleryAccessProvider;
import '../../providers/online_gallery_provider.dart';
import '../../providers/precise_ref_library_provider.dart';
import '../../providers/vibe_library_provider.dart';
import '../../utils/precise_ref_library_import_helper.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/settings/lfn_account_entry.dart';
import '../vibe_library/widgets/vibe_image_encode_dialog.dart';
import 'gallery_original_reader.dart';

enum _Destination { precise, vibe, characterDownload }

/// Menu commands for the selected original, never the painted card thumbnail.
abstract final class GalleryMediaActions {
  static final _pending = <(_Destination, String, String)>{};

  static bool canUseOriginal(GalleryItem post, {GalleryMedia? media}) =>
      GalleryOriginalReader.canResolve(post, media: media);

  static Future<void> addToPreciseLibrary(
    BuildContext context,
    WidgetRef ref,
    GalleryItem post, {
    GalleryMedia? media,
    bool Function()? isCurrent,
  }) => _run(context, ref, post, media, isCurrent, _Destination.precise);

  static Future<void> addToVibeLibrary(
    BuildContext context,
    WidgetRef ref,
    GalleryItem post, {
    GalleryMedia? media,
    bool Function()? isCurrent,
  }) => _run(context, ref, post, media, isCurrent, _Destination.vibe);

  /// Other sources keep their existing download flows, especially the LFN
  /// original store and its separate single-use guest download lease.
  static Future<void> download(
    BuildContext context,
    WidgetRef ref,
    GalleryItem post, {
    GalleryMedia? media,
    bool Function()? isCurrent,
  }) => _run(
    context,
    ref,
    post,
    media,
    isCurrent,
    _Destination.characterDownload,
  );

  static String characterAssetFileName(GalleryItem post) =>
      FileNameSanitizer.segment(
        '${_name(post, post.cover)}.png',
        fallback: 'character',
        protectedSuffix: '.png',
      );

  static String _name(GalleryItem item, GalleryMedia media) {
    final title = item.title?.trim() ?? '';
    return FileNameSanitizer.segment(
      [
        item.sourceId.key,
        item.sourceWorkId,
        if (item.mediaCount > 1 || media.id != item.cover.id) media.id,
        if (title.isNotEmpty) title,
      ].join('_'),
      fallback: 'image',
    );
  }

  static Future<void> _run(
    BuildContext context,
    WidgetRef ref,
    GalleryItem post,
    GalleryMedia? media,
    bool Function()? isCurrent,
    _Destination destination,
  ) async {
    final owner = ref.context;
    bool active() =>
        context.mounted && owner.mounted && (isCurrent?.call() ?? true);
    if (!active()) return;
    final l10n = context.l10n;
    final lfn = post.sourceId == GallerySourceId.lfn;
    final key = (destination, post.detailStableKey, media?.id ?? post.cover.id);
    if (!_pending.add(key)) {
      AppToast.info(context, l10n.lfnArtifactsBusy);
      return;
    }
    try {
      if (!canUseOriginal(post, media: media) ||
          destination == _Destination.characterDownload &&
              post.sourceId != GallerySourceId.characterAssets) {
        throw const GalleryOriginalUnavailable();
      }
      final container = ProviderScope.containerOf(owner, listen: false);
      final access = lfn ? container.read(lfnGalleryAccessProvider) : null;
      if (access != null && access.session == null && access.allows(post)) {
        AppToast.info(context, l10n.lfnGalleryGuest);
        await showLfnAccountEntry(context);
        return; // A sign-in must never submit an earlier guest's request.
      }
      final reader = GalleryOriginalReader(
        access: access,
        isCurrent: () =>
            active() &&
            (access == null ||
                (access.allows(post) &&
                    container.read(onlineGalleryNotifierProvider).lfnScope ==
                        access.scope &&
                    identical(
                      container.read(lfnGalleryAccessProvider),
                      access,
                    ))),
        loadDetail: (item) => container
            .read(onlineGalleryNotifierProvider.notifier)
            .loadDetail(item),
        readCharacterAsset: (item) => container
            .read(onlineGalleryRepositoryProvider)
            .downloadCharacterAsset(item),
      );
      final original = await reader.read(post, media: media);
      if (!context.mounted || !original.isCurrent) return;
      switch (destination) {
        case _Destination.precise:
          await _precise(context, container, original);
        case _Destination.vibe:
          await _vibe(context, container, original);
        case _Destination.characterDownload:
          await _download(context, original);
      }
    } catch (error) {
      if (!context.mounted || !active()) return;
      final message = switch (error) {
        _ when lfn => l10n.lfnGalleryUnavailable,
        GalleryOriginalUnavailable() => l10n.onlineGallery_noImageUrl,
        InvalidPreciseRefImageException() => preciseRefImportErrorMessage(
          context,
          error,
        ),
        _ when destination == _Destination.characterDownload =>
          l10n.onlineGallery_downloadFailed(
            l10n.onlineGallery_sourceRequestFailed,
          ),
        _ => l10n.toast_saveEntryFailed,
      };
      AppToast.error(context, message);
    } finally {
      _pending.remove(key);
    }
  }

  static Future<void> _download(
    BuildContext context,
    GalleryOriginal original,
  ) async {
    final path = await FileExportService.saveBytes(
      bytes: original.bytes,
      fileName: characterAssetFileName(original.item),
      dialogTitle: context.l10n.onlineGallery_chooseDownloadDirectory,
      mimeType: 'image/png',
      allowedExtensions: const ['png'],
      isCurrent: () => original.isCurrent,
    );
    if (path != null &&
        path.isNotEmpty &&
        context.mounted &&
        original.isCurrent) {
      AppToast.success(context, context.l10n.onlineGallery_savedFiles(1));
    }
  }

  static Future<void> _precise(
    BuildContext context,
    ProviderContainer container,
    GalleryOriginal original,
  ) async {
    final storage = container.read(preciseRefLibraryStorageServiceProvider);
    final library = container.read(preciseRefLibraryNotifierProvider.notifier);
    await library.initialize();
    if (!original.isCurrent) return;
    final state = container.read(preciseRefLibraryNotifierProvider);
    if (state.error != null) throw StateError('Library unavailable');
    // The precise library stores separate originals, not content hashes. Only
    // open size matches; equal filenames are not proof of equal content.
    for (final entry in state.entries) {
      if (!original.isCurrent) return;
      if (await storage.getImageLength(entry.id) != original.bytes.length) {
        continue;
      }
      if (ByteContent.equals(
        await storage.readImageBytes(entry.id),
        original.bytes,
      )) {
        if (context.mounted && original.isCurrent) {
          AppToast.info(
            context,
            context.l10n.drop_promptLibraryDuplicate(entry.name),
          );
        }
        return;
      }
    }
    await original.checkBeforeSave();
    if (!original.isCurrent) return;
    // Use the same default type, notifier and feedback as the quick-save
    // helper, retaining the new id to undo a write if access expired during IO.
    final saved = await library.importFromBytes(
      original.bytes,
      name: _name(original.item, original.media),
    );
    if (!original.authorized) {
      await library.deleteEntry(saved.id);
      throw const GalleryOriginalUnavailable();
    }
    if (!context.mounted || !original.isCurrent) return;
    final l10n = context.l10n;
    AppToast.success(
      context,
      '${l10n.preciseRefLib_saved(saved.name)} · ${l10n.preciseRefLib_savedHint}',
    );
  }

  static Future<void> _vibe(
    BuildContext context,
    ProviderContainer container,
    GalleryOriginal original,
  ) async {
    final storage = container.read(vibeLibraryStorageServiceProvider);
    final library = container.read(vibeLibraryNotifierProvider.notifier);
    final preview = await DisplayThumbnailUtils.normalize(original.bytes);
    if (preview == null || preview.isEmpty) {
      throw const InvalidPreciseRefImageException();
    }
    if (!original.isCurrent) return;
    final vibe = VibeReference(
      displayName: _name(original.item, original.media),
      vibeEncoding: '',
      rawImageData: original.bytes,
      thumbnail: preview,
      sourceType: VibeSourceType.rawImage,
    );
    final match = await storage.findMatchingEntry(vibe);
    if (!context.mounted || !original.isCurrent) return;
    if (match != null &&
        (match.rawImageData == null ||
            ByteContent.equals(match.rawImageData, original.bytes))) {
      AppToast.info(
        context,
        context.l10n.drop_promptLibraryDuplicate(match.name),
      );
      return;
    }
    // Store an image-type Vibe. Encoding is a separate, billable operation.
    final config = await VibeImageEncodeDialog.show(
      context: context,
      imageBytes: preview,
      fileName: vibe.displayName,
      encodeImage: false,
    );
    if (config == null || !original.isCurrent) return;
    final selected = container
        .read(vibeLibraryNotifierProvider)
        .selectedCategoryId;
    final entry = VibeLibraryEntry.fromVibeReference(
      name: config.name,
      categoryId: selected == 'favorites' ? null : selected,
      thumbnail: preview,
      vibeData: vibe.copyWith(
        displayName: config.name,
        strength: config.strength,
        infoExtracted: config.infoExtracted,
      ),
    );
    await original.checkBeforeSave();
    if (!original.isCurrent) return;
    final saved = await library.saveImportedEntry(entry);
    if (saved == null) throw StateError('Vibe not saved');
    if (!original.authorized) {
      await library.deleteEntry(saved.id);
      throw const GalleryOriginalUnavailable();
    }
    await library.loadFromCache();
    if (context.mounted && original.isCurrent) {
      AppToast.success(context, context.l10n.toast_savedToVibeLibrary);
    }
  }
}
