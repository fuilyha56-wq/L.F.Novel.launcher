import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/cache/online_gallery_image_cache_manager.dart';
import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/services/file_export_service.dart';
import '../../../core/services/image_save_as_service.dart';
import '../../../data/services/lfn/artifacts/lfn_artifacts.dart';
import '../../../data/services/online_gallery/artist_chain_parser.dart';
import '../../../data/services/online_gallery/lfn_gallery_access.dart';
import '../../providers/online_gallery_dependencies.dart'
    show lfnGalleryAccessProvider;
import '../../widgets/lfn/lfn_image_outputs.dart';
import '../../widgets/settings/lfn_account_entry.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../core/utils/media_mime_type.dart';
import '../../../core/utils/nai_multi_character_prompt_codec.dart';
import '../../../data/models/character/character_prompt.dart';
import '../../../data/models/online_gallery/ai_tag_generation_info.dart';
import '../../../data/models/online_gallery/gallery_item.dart';
import '../../../data/models/online_gallery/gallery_prompt_projection.dart';
import '../../../data/models/online_gallery/gallery_source.dart';
import '../../../data/models/queue/replication_task.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../providers/online_gallery_output_filter_provider.dart';
import '../../providers/online_gallery_prompt_tag_settings_provider.dart';
import '../../providers/online_gallery_provider.dart';
import '../../providers/replication_queue_provider.dart';
import '../../providers/reverse_prompt_provider.dart';
import '../../providers/derivative_tools_settings_provider.dart';
import '../../providers/tag_library_page_provider.dart';
import '../../services/gallery_prompt_projection_service.dart';
import '../../services/generation_prompt_transfer_service.dart';
import '../../agent_chat/widgets/agent_image_attachment.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/image_card_action.dart';
import 'gallery_media_actions.dart';
import 'gallery_original_reader.dart';
import '../../widgets/queue/enqueue_result_toast.dart';
import '../../widgets/online_gallery/gallery_detail_dialog.dart';
import '../../widgets/online_gallery/gallery_generation_transfer_dialog.dart';
import '../../widgets/online_gallery/gallery_prompt_copy_dialog.dart';
import '../derivatives/derivative_editor_launcher.dart';
import '../tag_library_page/widgets/entry_add_dialog.dart';
import 'online_gallery_detail_loading_dialog.dart';
import 'online_gallery_screen_controller.dart';
import 'online_gallery_utils.dart';

class OnlineGalleryDetailLauncher {
  OnlineGalleryDetailLauncher({
    required this.context,
    required this.ref,
    this.controller,
  });

  final BuildContext context;
  final WidgetRef ref;
  final OnlineGalleryScreenController? controller;
  static final Set<String> _standalonePendingDetails = <String>{};

  List<ImageCardAction> libraryActions(
    GalleryItem item, {
    required bool Function() isCurrent,
    GalleryMedia? media,
  }) {
    if (!GalleryMediaActions.canUseOriginal(item, media: media)) {
      return const [];
    }
    return [
      ImageCardAction(
        id: ImageCardActionId.saveToPreciseRefLibrary,
        icon: Icons.bookmark_add_outlined,
        label: context.l10n.galleryAddToPreciseLibrary,
        showOnHover: false,
        invoke: () async {
          if (!isCurrent()) return;
          await GalleryMediaActions.addToPreciseLibrary(
            context,
            ref,
            item,
            media: media,
            isCurrent: isCurrent,
          );
        },
      ),
      ImageCardAction(
        id: ImageCardActionId.saveToVibeLibrary,
        icon: Icons.palette_outlined,
        label: context.l10n.galleryAddToVibeLibrary,
        showOnHover: false,
        invoke: () async {
          if (!isCurrent()) return;
          await GalleryMediaActions.addToVibeLibrary(
            context,
            ref,
            item,
            media: media,
            isCurrent: isCurrent,
          );
        },
      ),
    ];
  }

  /// An LFN summary is not an original or a prompt. Resolve a newly approved
  /// detail only on activation, without publishing a public URL or thumbnail.
  List<ImageCardAction> lfnCardActions(
    GalleryItem post, {
    required bool Function() isCurrent,
  }) {
    final info = post.rawSourceMetadata;
    if (info['accessScope'] is! String) return const [];
    final access = ref.watch(lfnGalleryAccessProvider);
    bool current() => isCurrent() && access.allows(post);
    if (!current()) return const [];
    final canRead =
        GalleryMediaActions.canUseOriginal(post) &&
        (info['approvedDetail'] != true || access.canExport(post));
    final mode = info['promptMode'];
    final canPrompt =
        info['parametersLocked'] != true &&
        (mode == null || mode == 'full' || mode == 'partial');
    ImageCardAction promptAction(
      ImageCardActionId id,
      IconData icon,
      String label,
    ) => ImageCardAction(
      id: id,
      icon: icon,
      label: label,
      invoke: () => _runLfnCardAction(post, access, id, current),
    );
    return [
      if (canPrompt) ...[
        promptAction(
          ImageCardActionId.sendToGeneration,
          Icons.send,
          context.l10n.onlineGallery_sendToTextToImage,
        ),
        promptAction(
          ImageCardActionId.addToQueue,
          Icons.playlist_add,
          context.l10n.onlineGallery_addToQueue,
        ),
        promptAction(
          ImageCardActionId.copyPrompt,
          Icons.copy,
          context.l10n.onlineGallery_copyPrompt,
        ),
      ],
      if (canRead) ...[
        agentImageAttachmentAction(
          ref: ref,
          fileName: 'LFN',
          isCurrent: current,
          loadOriginal: () async {
            final detail = await _lfnCardDetail(post, access, current);
            if (!context.mounted || !current()) {
              throw const GalleryOriginalUnavailable();
            }
            _checkLfnOriginal(detail, access);
            return _verifiedLfnBytes(
              context,
              access,
              detail.item,
              isCurrent: current,
            );
          },
        ),
        ImageCardAction(
          id: ImageCardActionId.export,
          icon: Icons.download,
          label: context.l10n.onlineGallery_downloadOriginal,
          invoke: () => _runLfnCardAction(
            post,
            access,
            ImageCardActionId.export,
            current,
          ),
        ),
        ImageCardAction(
          id: ImageCardActionId.reversePrompt,
          icon: Icons.manage_search_rounded,
          label: context.l10n.onlineGallery_sendToReversePrompt,
          invoke: () => sendCardToReverse(post, isCurrent: current),
        ),
        ...libraryActions(post, isCurrent: current),
      ],
    ];
  }

  Future<GalleryDetail> _lfnCardDetail(
    GalleryItem post,
    LfnGalleryAccess access,
    bool Function() current,
  ) async {
    if (!current()) throw const GalleryOriginalUnavailable();
    final detail = await ref
        .read(onlineGalleryNotifierProvider.notifier)
        .loadDetail(post, forceRefresh: true);
    final item = detail.item;
    final version = post.rawSourceMetadata['publicationVersion'];
    if (!context.mounted ||
        !current() ||
        item.stableKey != post.stableKey ||
        item.rating != post.rating ||
        (version != null &&
            version != '' &&
            version != item.rawSourceMetadata['publicationVersion']) ||
        !access.allows(item) ||
        !identical(ref.read(lfnGalleryAccessProvider), access) ||
        ref.read(onlineGalleryNotifierProvider).lfnScope != access.scope) {
      throw const GalleryOriginalUnavailable();
    }
    return detail;
  }

  void _checkLfnOriginal(GalleryDetail detail, LfnGalleryAccess access) {
    final media = detail.media.singleOrNull;
    if (media == null ||
        media.downloadUrl.isEmpty ||
        !access.canExport(detail.item) ||
        !GalleryMediaActions.canUseOriginal(detail.item, media: media)) {
      throw const GalleryOriginalUnavailable();
    }
  }

  Future<void> _runLfnCardAction(
    GalleryItem post,
    LfnGalleryAccess access,
    ImageCardActionId id,
    bool Function() current,
  ) async {
    if (!current()) return;
    final l10n = context.l10n;
    try {
      final detail = await _lfnCardDetail(post, access, current);
      final item = detail.item;
      if (!context.mounted || !current() || !access.allows(item)) return;
      final media = detail.media.singleOrNull;
      if (id == ImageCardActionId.export) {
        _checkLfnOriginal(detail, access);
        await _saveLfn(context, access, item, isCurrent: current);
        return;
      }
      final projection = _projectionFor(item, detail, media);
      if (!projection.hasUsableOutput) {
        AppToast.info(context, l10n.onlineGallery_noTagInfo);
        return;
      }
      switch (id) {
        case ImageCardActionId.copyPrompt:
          await _showPromptCopy(
            context,
            item,
            detail,
            media,
            isCurrentMedia: current,
          );
        case ImageCardActionId.addToQueue:
          await _addCodexDetailToQueue(context, item, projection);
        case ImageCardActionId.sendToGeneration:
          await _sendDetailToGenerationWithOptions(
            context,
            item,
            projection,
            media,
            closeDetail: false,
            isCurrent: current,
          );
        default:
          return;
      }
    } catch (_) {
      if (context.mounted && current()) {
        AppToast.error(context, l10n.lfnGalleryUnavailable);
      }
    }
  }

  Future<void> show(
    BuildContext context,
    GalleryItem item, {
    GalleryDetail? preloadedDetail,
  }) async {
    final isLfn = item.sourceId == GallerySourceId.lfn;
    final access = isLfn ? ref.read(lfnGalleryAccessProvider) : null;
    if (access != null && !access.allows(item)) return;
    final pendingDetails =
        controller?.pendingGalleryDetails ?? _standalonePendingDetails;
    if (!pendingDetails.add(item.stableKey)) return;
    final galleryNotifier = ref.read(onlineGalleryNotifierProvider.notifier);
    try {
      final detail =
          (isLfn ? null : preloadedDetail) ??
          await _loadGalleryDetailWithProgress(context, item);
      if (detail == null) return;
      if (access != null) {
        if (!access.allows(detail.item) ||
            detail.item.stableKey != item.stableKey) {
          return;
        }
        item = detail.item;
      } else if (item.sourceId == GallerySourceId.characterAssets) {
        if (item.stableKey != detail.item.stableKey) return;
        item = detail.item;
      }
      if (item.sourceId == GallerySourceId.quickTagCloud) {
        try {
          await galleryNotifier.recordQuickTagCloudViewed(item);
        } catch (error, stack) {
          AppLogger.e(
            'Failed to record QuickTagCloud history',
            error,
            stack,
            'OnlineGallery',
          );
        }
      }
      // 调用方的 context 可能不在持有 ref 的子树里
      if (!context.mounted || !this.context.mounted) return;
      final l10n = context.l10n;
      final galleryState = ref.read(onlineGalleryNotifierProvider);
      final projection = const GalleryPromptProjectionService().project(
        item: item,
        detail: detail,
        promptTagSettings: ref.read(onlineGalleryPromptTagSettingsProvider),
        outputFilter: ref.read(onlineGalleryOutputFilterProvider),
      );
      final stableKey = item.stableKey;
      final isFavorited = galleryNotifier.isFavorited(item);
      final derivativeToolsEnabled = ref
          .read(derivativeToolsSettingsProvider)
          .enabled;
      // A pending swipe can finish while the copy sheet is already open.
      int? mediaPage;
      bool isCurrentMedia(GalleryMedia? media) {
        if (media == null) return detail.media.isEmpty;
        final index = mediaPage ?? detail.media.indexOf(media);
        return index >= 0 &&
            identical(detail.media.elementAtOrNull(index), media);
      }

      await AdaptivePresenter.showForm<void>(
        context: context,
        showHeader: false,
        dialogWidth: 960,
        builder: (dialogContext, _) => Consumer(
          builder: (ctx, dialogRef, _) {
            if (access != null &&
                (dialogRef.watch(
                          onlineGalleryNotifierProvider.select(
                            (s) => s.lfnScope,
                          ),
                        ) !=
                        access.scope ||
                    !access.allows(item))) {
              return TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(l10n.lfnGalleryUnavailable),
              );
            }
            // LFN publishes one original per work. Bind the draft destination
            // in this Consumer, not inside a descendant's menu callback.
            final original = detail.media.singleOrNull;
            final canExport =
                access == null ||
                (original != null &&
                    original.metadata['hasOriginal'] == true &&
                    original.mediaType == 'image' &&
                    original.downloadUrl.isNotEmpty &&
                    access.canExport(item));
            bool current(GalleryMedia media) =>
                ctx.mounted &&
                isCurrentMedia(media) &&
                (access == null ||
                    identical(media, original) && access.canExport(item));
            final outputs = access != null && canExport
                ? LfnImageOutputs.online(
                    context: ctx,
                    ref: dialogRef,
                    isCurrent: () => ctx.mounted && access.canExport(item),
                    loadBytes: () => _verifiedLfnBytes(ctx, access, item),
                  )
                : null;
            final dialog = GalleryDetailDialog(
              embedded: true,
              libraryActions: !canExport
                  ? null
                  : (media) =>
                        OnlineGalleryDetailLauncher(
                          context: ctx,
                          ref: dialogRef,
                        ).libraryActions(
                          item,
                          media: media,
                          isCurrent: () => current(media),
                        ),
              imageOutputs: outputs == null
                  ? null
                  : (media) => identical(media, original) ? outputs : null,
              item: item,
              detail: detail,
              isFavorited: isFavorited,
              favoriteLoading: galleryState.favoriteLoadingPostKeys.contains(
                stableKey,
              ),
              canUseGenerationActions: projection.hasUsableOutput,
              prefetchCoordinator: controller?.prefetchCoordinator,
              canToggleFavorite: true,
              labels: GalleryDetailDialogLabels(
                sourceName: switch (item.sourceId) {
                  GallerySourceId.lfn => l10n.lfnGallerySource,
                  GallerySourceId.characterAssets => l10n.characterAssetsSource,
                  GallerySourceId.quickTagCloud =>
                    l10n.onlineGallery_sourceQuickTagCloud,
                  _ => item.sourceId.label,
                },
                untitled: l10n.onlineGallery_codexUntitled,
                codex: l10n.onlineGallery_codexLabel,
                category: l10n.common_category,
                positivePrompt: l10n.onlineGallery_codexPrompt,
                negativePrompt: l10n.onlineGallery_codexNegativePrompt,
                characterPrompts: l10n.onlineGallery_codexCharacterPrompts,
                note: l10n.onlineGallery_codexNote,
                rawTags: l10n.onlineGallery_tags,
                artists: l10n.onlineGallery_artists,
                characters: l10n.onlineGallery_characters,
                copyrights: l10n.onlineGallery_copyrights,
                general: l10n.onlineGallery_general,
                metadata: l10n.onlineGallery_metadata,
                tagContextMenuTooltip: l10n.onlineGallery_tagContextMenuTooltip,
                outputFilteredTagTooltip:
                    l10n.onlineGallery_outputFilteredTagTooltip,
                author: l10n.onlineGallery_codexAuthor,
                imageFile: l10n.onlineGallery_codexImageFile,
                originalFile: l10n.onlineGallery_codexOriginalFile,
                declaredSource: l10n.onlineGallery_codexDeclaredSource,
                contributors: l10n.onlineGallery_codexContributors,
                noImage: l10n.onlineGallery_codexNoImage,
                noImageDescription: l10n.onlineGallery_codexNoImageDescription,
                imageLoadFailed: l10n.detail_imageLoadFailed,
                retry: l10n.common_retry,
                zoomHint: l10n.onlineGallery_pinchToZoom,
                copyPrompt: l10n.onlineGallery_copyPrompt,
                addFavorite: l10n.common_favorite,
                removeFavorite: l10n.common_unfavorite,
                openSource: l10n.onlineGallery_codexOpenSource,
                sendToGenerate: item.sourceId == GallerySourceId.quickTagCloud
                    ? l10n.onlineGallery_codexSendToGeneration
                    : l10n.onlineGallery_sendToTextToImage,
                addToQueue: item.sourceId == GallerySourceId.quickTagCloud
                    ? l10n.onlineGallery_codexAddToQueue
                    : l10n.onlineGallery_addToQueue,
                downloadOriginal: item.sourceId == GallerySourceId.quickTagCloud
                    ? l10n.onlineGallery_codexDownloadOriginal
                    : l10n.common_download,
                downloadAndWatermark: l10n.derivative_actionDownload,
                previousImage: l10n.onlineGallery_previousPage,
                nextImage: l10n.onlineGallery_nextPage,
                close: l10n.common_close,
                emptyValue: l10n.common_emptyValue,
                imageCounter: (current, total) => '$current / $total',
                multipleImages: l10n.onlineGallery_multipleImages,
                views: l10n.onlineGallery_views,
                favoriteCount: l10n.onlineGallery_favCount,
                rating: l10n.onlineGallery_ratingLabel,
                score: l10n.onlineGallery_score,
                downloadAll: l10n.onlineGallery_downloadAllMedia,
                sendToReverse: l10n.onlineGallery_sendToReversePrompt,
              ),
              onCopyPrompt: (media) => unawaited(
                _showPromptCopy(
                  isLfn ? ctx : context,
                  item,
                  detail,
                  media,
                  isCurrentMedia: () => ctx.mounted && isCurrentMedia(media),
                ),
              ),
              onToggleFavorite: () => toggleFavorite(context, item),
              onOpenSource: () => unawaited(
                _openCodexSource(
                  context,
                  detail.sourceUrl?.trim().isNotEmpty == true
                      ? detail.sourceUrl
                      : item.postUrl,
                ),
              ),
              onSendToGenerate: (media) {
                if (!_current(item)) return;
                unawaited(
                  _sendDetailToGenerationWithOptions(
                    isLfn ? ctx : context,
                    item,
                    _projectionFor(item, detail, media),
                    media,
                  ),
                );
              },
              onAddToQueue: (media) async {
                if (!_current(item)) return;
                await _addCodexDetailToQueue(
                  isLfn ? ctx : context,
                  item,
                  _projectionFor(item, detail, media),
                );
              },
              onDownloadCurrentOriginal: (media) async {
                if (!canExport || !current(media)) return;
                if (access != null) {
                  return _saveLfn(
                    ctx,
                    access,
                    item,
                    isCurrent: () => current(media),
                  );
                }
                if (item.sourceId == GallerySourceId.characterAssets) {
                  return GalleryMediaActions.download(
                    ctx,
                    dialogRef,
                    item,
                    media: media,
                    isCurrent: () => current(media),
                  );
                }
                await _downloadCodexMedia(context, item, media);
              },
              onDownloadAndWatermark: !isLfn && derivativeToolsEnabled
                  ? (media) => _downloadAndWatermark(ctx, item, media)
                  : null,
              onTagSearch: (tag) {
                controller?.searchController.text = tag;
                galleryNotifier.search(tag);
              },
              onBlacklistChanged: () => galleryNotifier.refresh(),
              onDownloadAll:
                  isLfn || item.sourceId == GallerySourceId.characterAssets
                  ? null
                  : (media) => _downloadGalleryMediaBatch(context, item, media),
              onSendToReverse: !canExport
                  ? null
                  : (media) => _sendGalleryMediaToReverse(
                      ctx,
                      item,
                      media,
                      isCurrent: () => current(media),
                    ),
            );
            if (detail.media.length < 2) return dialog;
            return NotificationListener<ScrollUpdateNotification>(
              onNotification: (notification) {
                final metrics = notification.metrics;
                if (metrics is PageMetrics && metrics.axis == Axis.horizontal) {
                  mediaPage = metrics.page?.round();
                }
                return false;
              },
              child: dialog,
            );
          },
        ),
      );
    } catch (error) {
      if (context.mounted) {
        AppToast.error(
          context,
          isLfn
              ? context.l10n.lfnGalleryUnavailable
              : '${context.l10n.onlineGallery_loadFailed}: $error',
        );
      }
    } finally {
      pendingDetails.remove(item.stableKey);
    }
  }

  Future<Uint8List> _verifiedLfnBytes(
    BuildContext ctx,
    LfnGalleryAccess access,
    GalleryItem item, {
    bool export = false,
    bool Function()? isCurrent,
  }) async {
    bool active() =>
        ctx.mounted && access.canExport(item) && (isCurrent?.call() ?? true);
    if (!active()) throw const LfnProtectedImageException();
    final verified = await access.readImage(
      item,
      CancelToken(),
      large: true,
      outputCurrent: active,
      guestExport: export,
    );
    if (!active()) throw const LfnProtectedImageException();
    return verified;
  }

  Future<void> _saveLfn(
    BuildContext ctx,
    LfnGalleryAccess access,
    GalleryItem item, {
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent() || !access.canExport(item)) return;
    final session = access.session;
    final l = ctx.l10n;
    try {
      final verified = await _verifiedLfnBytes(
        ctx,
        access,
        item,
        export: session == null,
        isCurrent: isCurrent,
      );
      if (!ctx.mounted || !isCurrent() || !access.canExport(item)) return;
      final path = session == null
          ? await ImageSaveAsService.saveGuestDownload(
              verified,
              dialogTitle: l.common_download,
            )
          : await LfnArtifacts.saveOriginal(session, verified);
      if (path != null && ctx.mounted && access.allows(item)) {
        AppToast.success(ctx, l.image_savedAsToChosenLocation);
      }
    } on LfnProtectedImageException {
      if (!ctx.mounted || !access.allows(item)) return;
      if (session == null) {
        AppToast.info(ctx, l.lfnGalleryGuest);
        await showLfnAccountEntry(ctx);
      } else {
        AppToast.error(ctx, l.lfnGalleryUnavailable);
      }
    } catch (_) {
      if (ctx.mounted && access.allows(item)) {
        AppToast.error(ctx, l.lfnGalleryUnavailable);
      }
    }
  }

  Future<GalleryDetail?> _loadGalleryDetailWithProgress(
    BuildContext context,
    GalleryItem item,
  ) async {
    final galleryNotifier = ref.read(onlineGalleryNotifierProvider.notifier);
    final shown = Completer<BuildContext>();
    final cancelled = Completer<void>();
    var dismissRequested = false;
    final dialogFuture = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        if (!shown.isCompleted) shown.complete(dialogContext);
        return OnlineGalleryDetailLoadingDialog(
          onCancel: () {
            if (!cancelled.isCompleted) cancelled.complete();
            dismissRequested = true;
            Navigator.of(dialogContext, rootNavigator: true).pop();
          },
        );
      },
    );
    unawaited(
      dialogFuture.whenComplete(() {
        if (!cancelled.isCompleted) cancelled.complete();
      }),
    );

    final dialogContext = await shown.future;
    try {
      final detail = await Future.any<GalleryDetail?>([
        galleryNotifier.loadDetail(item),
        cancelled.future.then<GalleryDetail?>((_) => null),
      ]);
      if (detail == null) galleryNotifier.cancelDetail(item);
      return detail;
    } finally {
      if (!dismissRequested && dialogContext.mounted) {
        dismissRequested = true;
        Navigator.of(dialogContext, rootNavigator: true).pop();
      }
      await dialogFuture;
    }
  }

  bool _current(GalleryItem item) =>
      context.mounted &&
      (item.sourceId != GallerySourceId.lfn ||
          ref.read(lfnGalleryAccessProvider).allows(item));

  GalleryPromptProjection _projectionFor(
    GalleryItem item,
    GalleryDetail detail,
    GalleryMedia? media,
  ) => const GalleryPromptProjectionService().project(
    item: item,
    detail: detail,
    currentMedia: media,
    promptTagSettings: ref.read(onlineGalleryPromptTagSettingsProvider),
    outputFilter: ref.read(onlineGalleryOutputFilterProvider),
  );

  Future<void> _showPromptCopy(
    BuildContext dialogContext,
    GalleryItem item,
    GalleryDetail detail,
    GalleryMedia? media, {
    required bool Function() isCurrentMedia,
  }) async {
    if (!_current(item)) return;
    final projection = _projectionFor(item, detail, media);
    if (item.sourceId == GallerySourceId.lfn && !projection.hasUsableOutput) {
      return;
    }
    final preferredCategories = ref
        .read(onlineGalleryPromptTagSettingsProvider)
        .categories
        .map(_copyCategory)
        .toSet();
    final initialSelection = projection.copy.defaultSelection(
      preferredCategories: preferredCategories,
    );
    final detailKey = item.detailStableKey;
    bool canSaveFromDetail() =>
        isCurrentMedia() &&
        item.detailStableKey == detailKey &&
        detail.item.detailStableKey == detailKey &&
        (item.sourceId != GallerySourceId.lfn ||
            ref.read(onlineGalleryNotifierProvider).lfnScope ==
                ref.read(lfnGalleryAccessProvider).scope);

    final hasArtistChain =
        canSaveFromDetail() &&
        _artistChainFor(detail, media, projection.copy).isNotEmpty;
    var saveArtistChain = false;
    final selection = await GalleryPromptCopyDialog.show(
      dialogContext,
      projection: projection.copy,
      initialSelection: initialSelection,
      onSaveArtistChain: hasArtistChain ? () => saveArtistChain = true : null,
    );
    if (!dialogContext.mounted || !_current(item)) return;
    if (saveArtistChain) {
      if (!canSaveFromDetail()) return;
      final latest = _projectionFor(item, detail, media);
      final formattedText = _artistChainFor(detail, media, latest.copy);
      if (formattedText.isEmpty) return;
      final library = ref.read(tagLibraryPageNotifierProvider);
      final selected = library.selectedCategoryId;
      await EntryAddDialog.show(
        dialogContext,
        categories: library.categories,
        initialCategoryId: library.categories.any((c) => c.id == selected)
            ? selected
            : null,
        initialContent: formattedText,
      );
      return;
    }
    if (selection == null) return;
    final text = projection.copy.buildText(selection);
    if (text.isEmpty) return;
    await _copyCodexText(text, dialogContext.l10n.onlineGallery_copyPrompt);
  }

  String _artistChainFor(
    GalleryDetail detail,
    GalleryMedia? media,
    GalleryPromptCopyProjection copy,
  ) {
    // AI TAG's detail prompt is the first image's prompt. Never use the
    // projection's cover/metadata fallback for a page without a prompt.
    final positive = switch (detail.item.sourceId) {
      GallerySourceId.danbooru || GallerySourceId.safebooru =>
        copy.categorizedPrompts[GalleryPromptCopyCategory.artist] ?? '',
      GallerySourceId.aiTag when media?.prompt?.trim().isNotEmpty != true => '',
      GallerySourceId.quickTagCloud
          when media?.prompt?.trim().isNotEmpty != true &&
              detail.prompt?.trim().isNotEmpty != true =>
        '',
      // LFN Web publication and lock checks are part of the copy projection.
      _ => copy.mainPositive,
    };
    final base =
        NaiMultiCharacterPromptCodec.tryDecode(positive)?.basePrompt ??
        positive;
    final chain = ArtistChainParser.parse(base);
    if (chain.isEmpty) return '';

    // The output filter keeps a weighted group as a single token. Check its
    // individual artist leaves too, without stripping a shared weight.
    final filter = ref.read(onlineGalleryOutputFilterProvider);
    final excluded = chain.artistNames
        .where((name) => filter.contains('artist:$name'))
        .map(RegExp.escape);
    if (excluded.isEmpty) return chain.formattedText;
    final blocked = RegExp(
      r'(^|, |::|[\[{])'
      'artist:(?:${excluded.join('|')})'
      r'(?=, |::|[}\]]|$)',
      caseSensitive: false,
    );
    return ArtistChainParser.parse(
      chain.formattedText.replaceAllMapped(blocked, (match) => match[1]!),
    ).formattedText;
  }

  GalleryPromptCopyCategory _copyCategory(
    OnlineGalleryPromptTagCategory category,
  ) => switch (category) {
    OnlineGalleryPromptTagCategory.general => GalleryPromptCopyCategory.general,
    OnlineGalleryPromptTagCategory.character =>
      GalleryPromptCopyCategory.character,
    OnlineGalleryPromptTagCategory.copyright =>
      GalleryPromptCopyCategory.copyright,
    OnlineGalleryPromptTagCategory.artist => GalleryPromptCopyCategory.artist,
    OnlineGalleryPromptTagCategory.meta => GalleryPromptCopyCategory.meta,
  };

  Future<GalleryOriginal> _lfnOriginal(
    GalleryItem item,
    LfnGalleryAccess access,
    bool Function() isCurrent, {
    GalleryMedia? media,
  }) => GalleryOriginalReader(
    access: access,
    isCurrent: () =>
        context.mounted &&
        isCurrent() &&
        access.allows(item) &&
        identical(ref.read(lfnGalleryAccessProvider), access) &&
        ref.read(onlineGalleryNotifierProvider).lfnScope == access.scope,
    loadDetail: (post) => ref
        .read(onlineGalleryNotifierProvider.notifier)
        .loadDetail(post, forceRefresh: true),
    readCharacterAsset: (post) =>
        ref.read(onlineGalleryRepositoryProvider).downloadCharacterAsset(post),
  ).read(item, media: media);

  Future<void> sendCardToReverse(
    GalleryItem item, {
    required bool Function() isCurrent,
  }) => _sendGalleryMediaToReverse(
    context,
    item,
    null,
    isCurrent: isCurrent,
    closeDetail: false,
  );

  Future<void> _sendGalleryMediaToReverse(
    BuildContext dialogContext,
    GalleryItem item,
    GalleryMedia? media, {
    required bool Function() isCurrent,
    bool closeDetail = true,
  }) async {
    GalleryOriginal? verified;
    bool current() =>
        context.mounted &&
        dialogContext.mounted &&
        isCurrent() &&
        (verified?.isCurrent ?? true);
    if (!current()) return;
    final l10n = dialogContext.l10n;
    final isLfn = item.sourceId == GallerySourceId.lfn;
    try {
      final Uint8List bytes;
      if (isLfn) {
        final access = ref.read(lfnGalleryAccessProvider);
        if (!access.allows(item)) return;
        if (access.session == null) {
          AppToast.info(dialogContext, l10n.lfnGalleryGuest);
          await showLfnAccountEntry(dialogContext);
          return;
        }
        final original = await _lfnOriginal(
          item,
          access,
          isCurrent,
          media: media,
        );
        verified = original;
        bytes = original.bytes;
      } else if (item.sourceId == GallerySourceId.characterAssets) {
        bytes = await ref
            .read(onlineGalleryRepositoryProvider)
            .downloadCharacterAsset(item);
      } else {
        final capability = (media ?? item.cover).capability;
        final url = capability.isFlutterImage ? capability.imageDisplayUrl : '';
        if (url.isEmpty) {
          AppToast.info(dialogContext, l10n.onlineGallery_noImageUrl);
          return;
        }
        final file = await OnlineGalleryImageCacheManager.instance
            .getSingleFile(
              url,
              key: onlineGalleryImageCacheKeyForUrl(url),
              headers: onlineGalleryImageHeadersForUrl(url),
            );
        bytes = await file.readAsBytes();
      }
      if (!current()) return;
      await ref
          .read(reversePromptProvider.notifier)
          .addImage(
            bytes,
            name: '${item.sourceId.key}_${item.sourceWorkId}'.replaceAll(
              RegExp(r'[^A-Za-z0-9._-]'),
              '_',
            ),
            isCurrent: current,
          );
      if (!context.mounted || !dialogContext.mounted || !current()) return;
      if (closeDetail) Navigator.of(dialogContext, rootNavigator: true).pop();
      context.go('/');
      AppToast.success(context, l10n.onlineGallery_sentToReversePrompt);
    } catch (error) {
      if (dialogContext.mounted && current()) {
        AppToast.error(
          dialogContext,
          isLfn
              ? l10n.lfnGalleryUnavailable
              : l10n.onlineGallery_reversePromptSendFailed('$error'),
        );
      }
    }
  }

  Future<void> _downloadGalleryMediaBatch(
    BuildContext dialogContext,
    GalleryItem item,
    List<GalleryMedia> mediaItems,
  ) async {
    final directory = await FileExportService.pickExportDirectory(
      dialogTitle: dialogContext.l10n.onlineGallery_chooseDownloadDirectory,
    );
    if (directory == null) return;
    try {
      for (final media in mediaItems) {
        final url = media.downloadUrl.isNotEmpty
            ? media.downloadUrl
            : (media.displayUrl.isNotEmpty
                  ? media.displayUrl
                  : media.previewUrl);
        if (url.isEmpty) continue;
        final file = await OnlineGalleryImageCacheManager.instance
            .getSingleFile(
              url,
              key: onlineGalleryImageCacheKeyForUrl(url),
              headers: onlineGalleryImageHeadersForUrl(url),
            );
        final safeWorkId = item.sourceWorkId.replaceAll(
          RegExp(r'[^A-Za-z0-9._-]+'),
          '_',
        );
        final safeMediaId = media.id.replaceAll(
          RegExp(r'[^A-Za-z0-9._-]+'),
          '_',
        );
        final extension = resolveGalleryDownloadExtension(media, url);
        await FileExportService.writeFileToDirectory(
          directory: directory,
          sourcePath: file.path,
          fileName:
              '${item.sourceId.key}_${safeWorkId}_$safeMediaId.$extension',
          mimeType: mediaMimeTypeForExtension(extension),
        );
      }
      if (dialogContext.mounted) {
        AppToast.success(
          dialogContext,
          dialogContext.l10n.onlineGallery_savedFiles(mediaItems.length),
        );
      }
    } catch (error) {
      if (dialogContext.mounted) {
        AppToast.error(
          dialogContext,
          dialogContext.l10n.onlineGallery_downloadFailed('$error'),
        );
      }
    }
  }

  Future<void> _copyCodexText(String text, String label) async {
    final value = text.trim();
    if (value.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (context.mounted) AppToast.success(context, '$label ✓');
    } catch (error) {
      if (context.mounted) {
        AppToast.error(context, context.l10n.gallery_copyFailed('$error'));
      }
    }
  }

  Future<void> _openCodexSource(
    BuildContext dialogContext,
    String? rawUrl,
  ) async {
    final url = rawUrl == null ? null : Uri.tryParse(rawUrl.trim());
    if (url == null || url.scheme != 'https' || url.host.isEmpty) {
      if (dialogContext.mounted) {
        AppToast.error(
          dialogContext,
          dialogContext.l10n.onlineGallery_codexOpenSourceFailed,
        );
      }
      return;
    }
    try {
      final opened = await launchUrl(url);
      if (!opened && dialogContext.mounted) {
        AppToast.error(
          dialogContext,
          dialogContext.l10n.onlineGallery_codexOpenSourceFailed,
        );
      }
    } catch (error, stack) {
      AppLogger.e(
        'Failed to open QuickTagCloud source',
        error,
        stack,
        'OnlineGallery',
      );
      if (dialogContext.mounted) {
        AppToast.error(
          dialogContext,
          dialogContext.l10n.onlineGallery_actionFailed('$error'),
        );
      }
    }
  }

  List<CharacterPrompt> _codexCharacters(
    GalleryItem item,
    GalleryPromptProjection projection,
  ) {
    return [
      for (var index = 0; index < projection.characterPrompts.length; index++)
        CharacterPrompt(
          id: 'codex-${item.stableKey}-$index',
          name: projection.characterPrompts[index].label,
          prompt: projection.characterPrompts[index].prompt,
          negativePrompt: projection.characterPrompts[index].negativePrompt,
          positionMode:
              projection.characterPrompts[index].positionX != null &&
                  projection.characterPrompts[index].positionY != null
              ? CharacterPositionMode.custom
              : CharacterPositionMode.aiChoice,
          customPosition:
              projection.characterPrompts[index].positionX != null &&
                  projection.characterPrompts[index].positionY != null
              ? CharacterPosition(
                  mode: CharacterPositionMode.custom,
                  row: projection.characterPrompts[index].positionY!,
                  column: projection.characterPrompts[index].positionX!,
                )
              : null,
        ),
    ];
  }

  void _sendCodexDetailToGeneration(
    BuildContext dialogContext,
    GalleryItem item,
    GalleryPromptProjection projection, {
    required GenerationPromptTransferService promptTransfer,
    required bool closeDetail,
    GenerationTransferConfiguration? configuration,
    Set<GenerationTransferSetting>? configurationSettings,
  }) {
    promptTransfer
      ..replaceCharacterPrompts(_codexCharacters(item, projection))
      ..replaceMainPrompt(
        prompt: projection.positivePrompt,
        negativePrompt: projection.negativePrompt,
        configuration: configuration,
        configurationSettings: configurationSettings,
      );
    if (closeDetail) Navigator.of(dialogContext, rootNavigator: true).pop();
    if (!context.mounted) return;
    context.go('/');
    AppToast.success(context, context.l10n.onlineGallery_sentToTextToImage);
  }

  Future<void> _sendDetailToGenerationWithOptions(
    BuildContext dialogContext,
    GalleryItem item,
    GalleryPromptProjection projection,
    GalleryMedia? media, {
    bool closeDetail = true,
    bool Function()? isCurrent,
  }) async {
    if (item.sourceId == GallerySourceId.lfn && !projection.hasUsableOutput) {
      return;
    }
    final promptTransfer = ref.read(generationPromptTransferServiceProvider);
    final configuration = item.sourceId == GallerySourceId.aiTag
        ? _replacementConfigurationFor(media)
        : item.sourceId == GallerySourceId.lfn
        ? _lfnConfiguration(media)
        : null;
    Set<GenerationTransferSetting>? selectedSettings;
    if (item.sourceId == GallerySourceId.aiTag || configuration != null) {
      selectedSettings = await GalleryGenerationTransferDialog.show(
        dialogContext,
        configuration: configuration,
      );
      if (selectedSettings == null || !dialogContext.mounted) return;
    }
    if (!_current(item) || !(isCurrent?.call() ?? true)) return;
    _sendCodexDetailToGeneration(
      dialogContext,
      item,
      projection,
      closeDetail: closeDetail,
      promptTransfer: promptTransfer,
      configuration: configuration,
      configurationSettings: selectedSettings,
    );
  }

  GenerationTransferConfiguration? _lfnConfiguration(GalleryMedia? media) {
    final params = media?.generationParametersFor(GallerySourceId.lfn);
    if (params == null ||
        params.isEmpty ||
        media?.metadata['parametersLocked'] != false ||
        media?.metadata['promptMode'] != 'full') {
      return null;
    }
    final info = AiTagGenerationInfo.tryFromMediaMetadata({
      'aiTag': {
        'software': 'NovelAI',
        ...params,
        'scheduler': params['noise_schedule'],
        'cfgScale': params['scale'],
        'cfgRescale': params['cfg_rescale'],
        'smea': params['sm'],
        'smeaDyn': params['sm_dyn'],
      },
    });
    return info == null
        ? null
        : GenerationTransferConfiguration.tryFromAiTag(info);
  }

  GenerationTransferConfiguration? _replacementConfigurationFor(
    GalleryMedia? media,
  ) {
    if (media == null) return null;
    final info = AiTagGenerationInfo.tryFromMediaMetadata(media.metadata);
    return info == null
        ? null
        : GenerationTransferConfiguration.tryFromAiTag(info);
  }

  Future<void> _addCodexDetailToQueue(
    BuildContext dialogContext,
    GalleryItem item,
    GalleryPromptProjection projection,
  ) async {
    if (!_current(item)) return;
    final prompt = projection.positivePrompt.trim();
    final negativePrompt = projection.negativePrompt.trim();
    final hasCharacterPrompt = projection.characterPrompts.any(
      (character) =>
          character.prompt.trim().isNotEmpty ||
          character.negativePrompt.trim().isNotEmpty,
    );
    if (prompt.isEmpty && negativePrompt.isEmpty && !hasCharacterPrompt) return;
    final queueNotifier = ref.read(replicationQueueNotifierProvider.notifier);
    try {
      final result = await queueNotifier.add(
        ReplicationTask.create(
          prompt: prompt,
          negativePrompt: negativePrompt,
          applyNegativePrompt: negativePrompt.isNotEmpty,
          thumbnailUrl:
              item.sourceId == GallerySourceId.lfn ||
                  item.sourceId == GallerySourceId.characterAssets
              ? null
              : item.previewUrl,
          source: ReplicationTaskSource.online,
          characterPrompts: [
            for (final character in projection.characterPrompts)
              ReplicationCharacterPromptSnapshot(
                prompt: character.prompt,
                negativePrompt: character.negativePrompt,
                positionX: character.positionX,
                positionY: character.positionY,
              ),
          ],
        ),
      );
      // 对话框挂在根导航器上，可能比持有 ref 的组件存活更久
      if (!dialogContext.mounted || !_current(item)) return;
      final count = ref.read(
        replicationQueueNotifierProvider.select((state) => state.count),
      );
      showEnqueueResultToast(
        dialogContext,
        result,
        successMessage: dialogContext.l10n.onlineGallery_addedToQueueWithCount(
          count,
        ),
      );
    } catch (error, stack) {
      AppLogger.e(
        'Failed to add gallery entry to queue',
        '${error.runtimeType}',
        stack,
        'OnlineGallery',
      );
      if (dialogContext.mounted && _current(item)) {
        showEnqueueErrorToast(dialogContext);
      }
    }
  }

  Future<void> _downloadCodexMedia(
    BuildContext dialogContext,
    GalleryItem item,
    GalleryMedia media,
  ) async {
    try {
      final download = await _resolveDownloadedMedia(item, media);
      if (!dialogContext.mounted) return;
      final savedLocation = await FileExportService.saveFileFromPath(
        sourcePath: download.file.path,
        fileName: download.fileName,
        dialogTitle: dialogContext.l10n.onlineGallery_chooseDownloadDirectory,
        mimeType: mediaMimeTypeForExtension(download.extension),
        allowedExtensions: [download.extension],
      );
      if (savedLocation == null) return;
      if (dialogContext.mounted) {
        AppToast.success(
          dialogContext,
          dialogContext.l10n.onlineGallery_savedFiles(1),
        );
      }
    } catch (error) {
      if (dialogContext.mounted) {
        AppToast.error(
          dialogContext,
          dialogContext.l10n.onlineGallery_downloadFailed(error.toString()),
        );
      }
    }
  }

  Future<void> _downloadAndWatermark(
    BuildContext dialogContext,
    GalleryItem item,
    GalleryMedia media,
  ) async {
    try {
      if (item.sourceId == GallerySourceId.lfn) return;
      if (item.sourceId == GallerySourceId.characterAssets) {
        if (!context.mounted ||
            !GalleryMediaActions.canUseOriginal(item, media: media)) {
          return;
        }
        final bytes = await ref
            .read(onlineGalleryRepositoryProvider)
            .downloadCharacterAsset(item);
        if (!dialogContext.mounted) return;
        await DerivativeEditorLauncher.open(
          context: dialogContext,
          sourceBytes: bytes,
          sourceFileName: GalleryMediaActions.characterAssetFileName(item),
        );
        return;
      }
      final download = await _resolveDownloadedMedia(item, media);
      final bytes = await download.file.readAsBytes();
      if (!dialogContext.mounted) return;
      await DerivativeEditorLauncher.open(
        context: dialogContext,
        sourceBytes: bytes,
        sourceFileName: download.fileName,
        originalPath: download.file.path,
      );
    } catch (error) {
      if (dialogContext.mounted) {
        AppToast.error(
          dialogContext,
          dialogContext.l10n.onlineGallery_downloadFailed(error.toString()),
        );
      }
    }
  }

  Future<({File file, String fileName, String extension})>
  _resolveDownloadedMedia(GalleryItem item, GalleryMedia media) async {
    final url = media.downloadUrl.isNotEmpty
        ? media.downloadUrl
        : (media.displayUrl.isNotEmpty ? media.displayUrl : media.previewUrl);
    if (url.isEmpty) {
      throw StateError('No downloadable media URL is available.');
    }
    final file = await OnlineGalleryImageCacheManager.instance.getSingleFile(
      url,
      key: onlineGalleryImageCacheKeyForUrl(url),
      headers: onlineGalleryImageHeadersForUrl(url),
    );
    final safeWorkId = item.sourceWorkId.replaceAll(
      RegExp(r'[^A-Za-z0-9._-]+'),
      '_',
    );
    final safeMediaId = media.id.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_');
    final extension = resolveGalleryDownloadExtension(media, url);
    return (
      file: file,
      fileName: '${item.sourceId.key}_${safeWorkId}_$safeMediaId.$extension',
      extension: extension,
    );
  }

  /// 处理收藏切换
  Future<bool> toggleFavorite(BuildContext context, GalleryItem post) async {
    final galleryNotifier = ref.read(onlineGalleryNotifierProvider.notifier);
    final wasFavorited = galleryNotifier.isFavorited(post);
    try {
      final success = await galleryNotifier.toggleFavorite(post);
      if (context.mounted) {
        if (success) {
          AppToast.info(
            context,
            wasFavorited
                ? context.l10n.onlineGallery_unfavorited
                : context.l10n.onlineGallery_favorited,
          );
        } else {
          AppToast.error(
            context,
            context.l10n.onlineGallery_actionFailed(
              context.l10n.onlineGallery_sourceRequestFailed,
            ),
          );
        }
      }
      return success;
    } catch (error, stack) {
      AppLogger.e(
        'Failed to toggle online gallery favorite',
        error,
        stack,
        'OnlineGallery',
      );
      if (context.mounted) {
        AppToast.error(
          context,
          context.l10n.onlineGallery_actionFailed('$error'),
        );
      }
      return false;
    }
  }
}
