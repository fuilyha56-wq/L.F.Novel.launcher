import 'dart:math';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as path;

import '../../core/cache/gallery_image_request.dart';
import '../../core/cache/online_gallery_image_cache_manager.dart';
import '../../core/cache/online_gallery_prefetch_coordinator.dart';
import '../../core/utils/app_logger.dart';
import '../../core/services/file_export_service.dart';
import '../../core/utils/localization_extension.dart';
import '../../core/utils/media_mime_type.dart';
import '../../data/models/character/character_prompt.dart';
import '../../data/models/online_gallery/danbooru_post.dart';
import '../../data/models/queue/replication_task.dart';
import '../../core/autocomplete/tag_translation_lookup.dart';
import '../adaptive/interaction_policy.dart';
import '../providers/replication_queue_provider.dart';
import '../screens/online_gallery/gallery_media_actions.dart';
import '../screens/online_gallery/online_gallery_detail_launcher.dart';
import '../screens/online_gallery/online_gallery_masonry_layout.dart';
import '../selection/card_selection_scope.dart';
import '../services/generation_prompt_transfer_service.dart';
import 'common/card_action_buttons.dart';
import 'common/image_card_frame.dart';
import 'common/image_card_actions.dart';
import 'common/image_card_action_region.dart';
import 'common/image_card_hover_motion.dart';
import 'common/image_hover_preview.dart';
import 'common/image_hover_preview_controller.dart';
import 'online_gallery/online_gallery_card_status_overlays.dart';
import 'online_gallery/lfn_gallery_image.dart';
import 'online_gallery/coordinated_gallery_image.dart';
import 'online_gallery/gallery_generation_transfer_dialog.dart';
import 'online_gallery/online_gallery_image_placeholder.dart';
import 'online_gallery/progressive_gallery_image.dart';

import 'common/app_toast.dart';
import 'queue/enqueue_result_toast.dart';

/// 图片卡片组件
///
/// 性能优化：
/// - 使用 RepaintBoundary 减少不必要的重绘
/// - memCacheWidth 限制内存占用
/// - 使用统一缓存管理器与按显示尺寸解码
class DanbooruPostCard extends ConsumerStatefulWidget {
  final DanbooruPost post;
  final double itemWidth;

  /// The ratio of this slot in the current masonry snapshot.
  final double? layoutAspectRatio;
  final ValueChanged<Size>? onDecodedSize;
  final bool isFavorited;
  final bool isFavoriteLoading;
  final bool showFavoriteAction;
  final bool favoriteReadOnly;
  final IconData? secondaryFavoriteIcon;
  final String? secondaryFavoriteTooltip;
  final bool selectionMode;
  final bool isSelected;
  final bool canSelect;
  final String? tagPrompt;
  final String? promptOverride;
  final String? negativePromptOverride;
  final List<GalleryCharacterPrompt> characterPrompts;
  final String? copyTextOverride;
  final String? copyTooltip;
  final String? badgeLabel;
  final bool badgeUsesModelColor;
  final GenerationTransferOptions? generationTransferOptions;
  final String? emptyTitle;
  final VoidCallback onTap;
  final Function(String) onTagTap;
  final VoidCallback? onFavoriteToggle;
  final VoidCallback? onSelectionToggle;
  final VoidCallback? onLongPress;
  final ImageHoverPreviewController? hoverController;
  final VoidCallback? onHoverIntent;
  final VoidCallback? onHoverDismiss;
  final OnlineGalleryPrefetchCoordinator? imageCoordinator;
  final bool loadMedia;
  final bool mediaRequestActive;

  const DanbooruPostCard({
    super.key,
    required this.post,
    required this.itemWidth,
    this.layoutAspectRatio,
    this.onDecodedSize,
    required this.isFavorited,
    this.isFavoriteLoading = false,
    this.showFavoriteAction = true,
    this.favoriteReadOnly = false,
    this.secondaryFavoriteIcon,
    this.secondaryFavoriteTooltip,
    this.selectionMode = false,
    this.isSelected = false,
    this.canSelect = true,
    this.tagPrompt,
    this.promptOverride,
    this.negativePromptOverride,
    this.characterPrompts = const [],
    this.copyTextOverride,
    this.copyTooltip,
    this.badgeLabel,
    this.badgeUsesModelColor = false,
    this.generationTransferOptions,
    this.emptyTitle,
    required this.onTap,
    required this.onTagTap,
    this.onFavoriteToggle,
    this.onSelectionToggle,
    this.onLongPress,
    this.hoverController,
    this.onHoverIntent,
    this.onHoverDismiss,
    this.imageCoordinator,
    this.loadMedia = true,
    this.mediaRequestActive = true,
  });

  @override
  ConsumerState<DanbooruPostCard> createState() => _DanbooruPostCardState();
}

class _DanbooruPostCardState extends ConsumerState<DanbooruPostCard> {
  bool _isHovering = false;
  bool _isFocused = false;
  late final ImageHoverPreviewController _ownedHoverController;
  final _layerLink = LayerLink();

  bool get _privateMedia => widget.post.sourceId == GallerySourceId.lfn;
  bool get _unavailable =>
      _privateMedia && widget.post.rawSourceMetadata['unavailable'] == true;
  bool get _active => widget.loadMedia && widget.mediaRequestActive;
  bool get _canSelect => !_unavailable && widget.canSelect;
  double get _aspectRatio => OnlineGalleryMasonryLayoutSnapshot.aspectRatioFor(
    widget.post,
    layoutAspectRatio: widget.layoutAspectRatio,
  );

  ImageHoverPreviewController get _hoverController =>
      widget.hoverController ?? _ownedHoverController;

  @override
  void initState() {
    super.initState();
    _ownedHoverController = ImageHoverPreviewController();
  }

  @override
  void didUpdateWidget(covariant DanbooruPostCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectionMode) _hoverController.dismiss();
    final becameUnavailable =
        _unavailable && oldWidget.post.rawSourceMetadata['unavailable'] != true;
    final becameInactive =
        _privateMedia &&
        !_active &&
        oldWidget.loadMedia &&
        oldWidget.mediaRequestActive;
    if (oldWidget.post.detailStableKey != widget.post.detailStableKey ||
        oldWidget.post.cover.id != widget.post.cover.id ||
        becameUnavailable ||
        becameInactive) {
      (oldWidget.hoverController ?? _ownedHoverController).dismissFor(
        oldWidget.post.stableKey,
      );
      _isHovering = false;
    }
  }

  @override
  void dispose() {
    _hoverController.dismissFor(widget.post.stableKey);
    _ownedHoverController.dispose();
    super.dispose();
  }

  void _scheduleOverlay() {
    if (!widget.loadMedia || _unavailable || (_privateMedia && !_active)) {
      return;
    }
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return;
    final viewport = MediaQuery.sizeOf(context);
    final previewSize = Size(
      min(320.0, max(0.0, viewport.width - 20)),
      max(0.0, viewport.height - 20),
    );
    if (previewSize.isEmpty) return;
    final targetRect =
        renderObject.localToGlobal(Offset.zero) & renderObject.size;
    _hoverController.schedule(
      context: context,
      stableKey: widget.post.stableKey,
      layerLink: _layerLink,
      targetRect: targetRect,
      previewSize: previewSize,
      onIntent: _privateMedia ? null : widget.onHoverIntent,
      onDismissIntent: _privateMedia ? null : widget.onHoverDismiss,
      builder: (_) => _HoverPreviewCardInner(
        post: widget.post,
        aspectRatio: _aspectRatio,
        maxWidth: previewSize.width,
        maxHeight: previewSize.height,
        imageCoordinator: widget.imageCoordinator,
      ),
    );
  }

  void _removeOverlay() {
    _hoverController.dismissFor(widget.post.stableKey);
  }

  String get _actionPrompt =>
      widget.promptOverride ?? widget.tagPrompt ?? widget.post.tags.join(', ');

  String? _promptForAction() {
    final prompt = _actionPrompt.trim();
    if (prompt.isNotEmpty) return prompt;
    AppToast.info(context, context.l10n.onlineGallery_noTagInfo);
    return null;
  }

  String? _promptForGenerationAction() {
    final prompt = _actionPrompt.trim();
    final negativePrompt = widget.negativePromptOverride?.trim() ?? '';
    final hasCharacterPrompt = widget.characterPrompts.any(
      (character) =>
          character.prompt.trim().isNotEmpty ||
          character.negativePrompt.trim().isNotEmpty,
    );
    if (prompt.isNotEmpty || negativePrompt.isNotEmpty || hasCharacterPrompt) {
      return prompt;
    }
    AppToast.info(context, context.l10n.onlineGallery_noTagInfo);
    return null;
  }

  Future<void> _handleSendToGeneration(WidgetRef ref) async {
    final prompt = _promptForGenerationAction();
    if (prompt == null) return;

    final transferOptions = widget.generationTransferOptions;
    Set<GenerationTransferSetting>? selectedSettings;
    if (transferOptions != null) {
      selectedSettings = await GalleryGenerationTransferDialog.show(
        context,
        configuration: transferOptions.configuration,
      );
      if (selectedSettings == null || !mounted) return;
    }

    ref.read(generationPromptTransferServiceProvider)
      ..replaceCharacterPrompts([
        for (var index = 0; index < widget.characterPrompts.length; index++)
          CharacterPrompt(
            id: 'gallery-${widget.post.stableKey}-$index',
            name: widget.characterPrompts[index].label,
            prompt: widget.characterPrompts[index].prompt,
            negativePrompt: widget.characterPrompts[index].negativePrompt,
            positionMode: CharacterPositionMode.aiChoice,
          ),
      ])
      ..replaceMainPrompt(
        prompt: prompt,
        negativePrompt: widget.negativePromptOverride,
        configuration: transferOptions?.configuration,
        configurationSettings: selectedSettings,
      );
    if (!mounted) return;
    context.go('/');
    AppToast.info(context, context.l10n.onlineGallery_sentToTextToImage);
  }

  Future<void> _handleDownload(GalleryItem post) async {
    if (!mounted || !identical(widget.post, post)) return;
    _removeOverlay();
    if (post.sourceId == GallerySourceId.characterAssets) {
      return GalleryMediaActions.download(
        context,
        ref,
        post,
        isCurrent: () => mounted && identical(widget.post, post),
      );
    }
    if (post.sourceId == GallerySourceId.lfn) return;
    final url = post.bestQualityUrl;
    if (url.isEmpty) return;

    try {
      AppToast.info(context, context.l10n.onlineGallery_downloadStarted);

      final file = await OnlineGalleryImageCacheManager.instance.getSingleFile(
        url,
        key: onlineGalleryImageCacheKeyForUrl(url),
        headers: onlineGalleryImageHeadersForUrl(url),
      );
      if (!mounted) return;
      final urlPath = Uri.parse(url).path;
      final extension = path.extension(urlPath).replaceFirst('.', '');
      final resolvedExtension = extension.isEmpty ? 'webp' : extension;
      final urlFileName = path.basename(urlPath);
      final fileName = urlFileName.isNotEmpty
          ? urlFileName
          : '${widget.post.sourceId.key}_${widget.post.sourceWorkId}.$resolvedExtension';
      final savedLocation = await FileExportService.saveFileFromPath(
        sourcePath: file.path,
        fileName: fileName,
        dialogTitle: context.l10n.onlineGallery_chooseDownloadDirectory,
        mimeType: mediaMimeTypeForExtension(resolvedExtension),
        allowedExtensions: [resolvedExtension],
      );
      if (savedLocation == null) return;

      if (mounted) {
        AppToast.success(context, context.l10n.onlineGallery_savedFiles(1));
      }
    } catch (e) {
      if (mounted) {
        AppToast.error(
          context,
          context.l10n.onlineGallery_downloadFailed('$e'),
        );
      }
    }
  }

  Widget _buildNoImageContent(ThemeData theme) {
    final postTitle = widget.post.title?.trim() ?? '';
    final title = postTitle.isEmpty
        ? widget.emptyTitle?.trim() ?? ''
        : postTitle;
    final prompt = _actionPrompt.trim();
    return ColoredBox(
      color: theme.colorScheme.surfaceContainerHigh,
      child: LayoutBuilder(
        builder: (context, outerConstraints) {
          final totalVerticalReserve = (outerConstraints.maxHeight - 64)
              .clamp(16.0, 96.0)
              .toDouble();
          return Padding(
            padding: EdgeInsets.fromLTRB(
              14,
              totalVerticalReserve * 44 / 96,
              14,
              totalVerticalReserve * 52 / 96,
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final compact = constraints.maxHeight < 96;
                final scaledBodySize = MediaQuery.textScalerOf(
                  context,
                ).scale(14);
                final showIcon =
                    constraints.maxHeight >= 52 && scaledBodySize < 28;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (showIcon) ...[
                      Icon(
                        Icons.notes_rounded,
                        color: theme.colorScheme.primary,
                        size: compact ? 18 : 22,
                      ),
                      SizedBox(height: compact ? 4 : 10),
                    ],
                    if (title.isNotEmpty)
                      Flexible(
                        child: Text(
                          title,
                          maxLines: compact ? 1 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    if (title.isNotEmpty &&
                        prompt.isNotEmpty &&
                        constraints.maxHeight >= scaledBodySize * 2)
                      SizedBox(height: compact ? 4 : 8),
                    if (prompt.isNotEmpty)
                      Expanded(
                        child: Text(
                          prompt,
                          maxLines: compact ? 2 : 7,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            height: compact ? 1.2 : 1.45,
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ImageCardActionRegion(
    resourceId: widget.post.stableKey,
    actions: _buildActions(),
    onMenuOpened: _removeOverlay,
    menuOnLongPress: true,
    builder: _buildCard,
  );

  List<ImageCardAction> _buildActions() {
    final post = widget.post;
    final launcher = OnlineGalleryDetailLauncher(context: context, ref: ref);
    bool current() => mounted && identical(widget.post, post);
    return [
      if (!_unavailable)
        ImageCardAction(
          id: ImageCardActionId.viewDetail,
          icon: Icons.open_in_full,
          label: context.l10n.image_viewDetail,
          invoke: widget.onTap,
          showOnHover: false,
        ),
      if (_canSelect && widget.onLongPress != null)
        ImageCardAction(
          id: ImageCardActionId.select,
          icon: Icons.check_circle_outline,
          label: context.l10n.common_multiSelect,
          invoke: widget.onLongPress!,
          showOnHover: false,
        ),
      if (!_privateMedia && post.sourceId != GallerySourceId.characterAssets)
        ImageCardAction(
          id: ImageCardActionId.sendToGeneration,
          icon: Icons.send,
          label: context.l10n.onlineGallery_sendToTextToImage,
          invoke: () => _handleSendToGeneration(ref),
        ),
      if ((!_unavailable || widget.isFavorited) &&
          widget.showFavoriteAction &&
          !widget.favoriteReadOnly &&
          widget.onFavoriteToggle != null)
        ImageCardAction(
          id: ImageCardActionId.favorite,
          icon: widget.isFavorited ? Icons.favorite : Icons.favorite_border,
          label: [
            widget.isFavorited
                ? context.l10n.common_unfavorite
                : context.l10n.common_favorite,
            if (widget.secondaryFavoriteTooltip != null)
              widget.secondaryFavoriteTooltip!,
          ].join(' · '),
          iconColor: widget.isFavorited ? Colors.red : Colors.white,
          isLoading: widget.isFavoriteLoading,
          invoke: widget.onFavoriteToggle!,
        ),
      if (_privateMedia && !_unavailable)
        ...launcher.lfnCardActions(post, isCurrent: current)
      else if (!_privateMedia) ...[
        ..._publicActions(launcher, post),
        ...launcher.libraryActions(post, isCurrent: current),
      ],
    ];
  }

  List<ImageCardAction> _publicActions(
    OnlineGalleryDetailLauncher launcher,
    GalleryItem post,
  ) {
    final onAddToAgent = ImageCardActionScope.maybeOf(context)?.onAddToAgent;
    return [
      if (onAddToAgent != null)
        ImageCardAction(
          id: ImageCardActionId.addToAgent,
          icon: Icons.auto_awesome_outlined,
          label: context.l10n.agentChat_addResource,
          invoke: onAddToAgent,
        ),
      if (post.sourceId == GallerySourceId.characterAssets
          ? GalleryMediaActions.canUseOriginal(post)
          : post.bestQualityUrl.isNotEmpty)
        ImageCardAction(
          id: ImageCardActionId.export,
          icon: Icons.download,
          label: context.l10n.onlineGallery_downloadOriginal,
          invoke: () => _handleDownload(post),
        ),
      if (post.sourceId != GallerySourceId.characterAssets)
        ImageCardAction(
          id: ImageCardActionId.addToQueue,
          icon: Icons.playlist_add,
          label: context.l10n.onlineGallery_addToQueue,
          invoke: () async {
            final prompt = _promptForGenerationAction();
            if (prompt == null) return;
            final negativePrompt = widget.negativePromptOverride ?? '';
            final task = ReplicationTask.create(
              prompt: prompt,
              negativePrompt: negativePrompt,
              applyNegativePrompt: negativePrompt.trim().isNotEmpty,
              thumbnailUrl: post.sourceId == GallerySourceId.characterAssets
                  ? null
                  : post.previewUrl,
              source: ReplicationTaskSource.online,
              characterPrompts:
                  widget.post.sourceId == GallerySourceId.quickTagCloud ||
                      widget.characterPrompts.isNotEmpty
                  ? [
                      for (final character in widget.characterPrompts)
                        ReplicationCharacterPromptSnapshot(
                          prompt: character.prompt,
                          negativePrompt: character.negativePrompt,
                        ),
                    ]
                  : null,
            );
            final EnqueueResult result;
            try {
              result = await ref
                  .read(replicationQueueNotifierProvider.notifier)
                  .add(task);
            } catch (error, stackTrace) {
              AppLogger.e(
                'Failed to add a gallery post to the queue',
                '${error.runtimeType}',
                stackTrace,
                'OnlineGallery',
              );
              if (mounted) showEnqueueErrorToast(context);
              return;
            }
            if (mounted) {
              final count = ref.read(
                replicationQueueNotifierProvider.select((state) => state.count),
              );
              showEnqueueResultToast(
                context,
                result,
                successMessage: context.l10n
                    .onlineGallery_addedToQueueWithCount(count),
              );
            }
          },
        ),
      if (post.mediaCapability.isFlutterImage &&
          post.mediaCapability.imageDisplayUrl.isNotEmpty)
        ImageCardAction(
          id: ImageCardActionId.reversePrompt,
          icon: Icons.manage_search_rounded,
          label: context.l10n.onlineGallery_sendToReversePrompt,
          invoke: () => launcher.sendCardToReverse(
            post,
            isCurrent: () => mounted && identical(widget.post, post),
          ),
        ),
      if (post.sourceId != GallerySourceId.characterAssets)
        ImageCardAction(
          id: ImageCardActionId.copyPrompt,
          icon: Icons.copy,
          label:
              widget.copyTooltip ??
              (widget.promptOverride != null
                  ? context.l10n.localGallery_copyPrompt
                  : context.l10n.onlineGallery_copyTags),
          invoke: () async {
            final prompt = widget.copyTextOverride == null
                ? _promptForAction()
                : widget.copyTextOverride!.trim();
            if (prompt == null) return;
            if (prompt.isEmpty) {
              AppToast.info(context, context.l10n.onlineGallery_noTagInfo);
              return;
            }
            try {
              await Clipboard.setData(ClipboardData(text: prompt));
              if (mounted) {
                AppToast.success(context, context.l10n.onlineGallery_copied);
              }
            } catch (e) {
              rethrow;
            }
          },
        ),
    ];
  }

  Widget _buildMedia(ThemeData theme) {
    if (_unavailable) {
      return Center(
        child: Icon(
          Icons.visibility_off_outlined,
          semanticLabel: context.l10n.lfnGalleryUnavailable,
        ),
      );
    }
    if (!widget.loadMedia || (_privateMedia && !_active)) {
      return const OnlineGalleryImagePlaceholder(loading: true);
    }
    final post = widget.post;
    final decodeWidth = GalleryImageSizing.gridTargetWidth(
      layoutWidth: widget.itemWidth,
      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
      naturalWidth: post.width,
      naturalHeight: post.height,
    );
    if (_privateMedia) {
      return LfnGalleryImage(
        item: post,
        decodeWidth: decodeWidth,
        onDecodedSize: widget.onDecodedSize,
      );
    }
    if (!post.mediaCapability.canPrefetchPreview || post.previewUrl.isEmpty) {
      return _buildNoImageContent(theme);
    }
    final request = GalleryImageRequest.forUrl(
      sourceId: post.sourceId,
      url: post.previewUrl,
      tier: GalleryImageTier.thumbnail,
      targetDecodeWidth: decodeWidth,
    );
    if (widget.imageCoordinator case final coordinator?) {
      return CoordinatedGalleryImage(
        request: request,
        coordinator: coordinator,
        fit: BoxFit.contain,
        placeholder: const OnlineGalleryImagePlaceholder(loading: true),
        enabled: widget.mediaRequestActive,
        fadeIn: false,
        errorBuilder: (context, retry) =>
            OnlineGalleryImagePlaceholder(failed: true, onRetry: retry),
      );
    }
    return CachedNetworkImage(
      imageUrl: request.url,
      httpHeaders: request.headers,
      cacheKey: request.cacheKey,
      fit: BoxFit.contain,
      memCacheWidth: request.targetDecodeWidth,
      cacheManager: OnlineGalleryImageCacheManager.instance,
      errorListener: (_) {},
      placeholder: (_, _) => const OnlineGalleryImagePlaceholder(loading: true),
      errorWidget: (_, _, _) =>
          const OnlineGalleryImagePlaceholder(failed: true),
    );
  }

  // Panoramas can be shorter than a single control. Scale the overlay, never
  // the slot, and keep Wrap/ellipsis laid out at the actual card width.
  Widget _fitOverlay(Size bounds, Widget child) => ConstrainedBox(
    constraints: BoxConstraints.loose(bounds),
    child: FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: bounds.width),
        child: child,
      ),
    ),
  );

  Widget _buildFooter(String title, String author, double itemHeight) {
    final post = widget.post;
    final data = post.rawSourceMetadata;
    final score = (_privateMedia ? data['score'] : null) ?? post.score;
    final views = _unavailable ? null : post.viewCount;
    final likes = _unavailable
        ? null
        : post.favCount ?? (_privateMedia ? data['likes'] : null);
    final awards = [
      if (data['rewardRank'] != null)
        '${context.l10n.lfnGalleryAward} ${data['rewardRank']}',
      if (data['reward'] != null)
        '${context.l10n.lfnGalleryReward} ${data['reward']}',
      if (data['consolation'] == true) context.l10n.lfnGalleryConsolation,
      if (data['awardStatus'] != null) '${data['awardStatus']}',
    ].join(' · ');
    final footer = Container(
      key: const ValueKey('online-gallery-card-footer'),
      constraints: BoxConstraints(maxHeight: itemHeight),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Colors.black.withValues(alpha: 0.7), Colors.transparent],
        ),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.bottomLeft,
        child: SizedBox(
          width: widget.itemWidth,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 16, 6, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (title.isNotEmpty)
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                if (author.isNotEmpty)
                  Text(
                    author,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 9),
                  ),
                if (score != null || views != null || likes != null)
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 12,
                      children: [
                        if (score != null)
                          _OverlayStatItem(
                            icon: Icons.arrow_upward,
                            value: '$score',
                          ),
                        if (views != null)
                          _OverlayStatItem(
                            icon: Icons.visibility_outlined,
                            value: '$views',
                          ),
                        if (likes != null)
                          _OverlayStatItem(
                            icon: Icons.favorite,
                            value: '$likes',
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    return awards.isEmpty
        ? IgnorePointer(child: footer)
        : Tooltip(message: awards, child: footer);
  }

  Widget _buildCard(BuildContext context, List<ImageCardAction> actions) {
    final theme = Theme.of(context);
    final activation = widget.selectionMode
        ? (_canSelect ? widget.onSelectionToggle : null)
        : _unavailable
        ? null
        : widget.onTap;
    final interactionPolicy = context.interactionPolicy;
    final hoverEnabled =
        interactionPolicy.precisePointerAvailable &&
        (!widget.selectionMode || _canSelect);
    final showHover = _isHovering && hoverEnabled;
    final title = _unavailable
        ? context.l10n.lfnGalleryUnavailable
        : widget.post.title?.trim() ?? '';
    final author = _unavailable ? '' : widget.post.author?.trim() ?? '';
    final semanticLabel = title.isNotEmpty
        ? title
        : author.isNotEmpty
        ? author
        : widget.post.sourceWorkId;
    final aspectRatio = _aspectRatio;
    final itemHeight = OnlineGalleryMasonryLayoutSnapshot.mainAxisExtentFor(
      itemWidth: widget.itemWidth,
      aspectRatio: aspectRatio,
    );
    final isLandscapeCard = aspectRatio > 1.3;
    final usesTouchActionMenu = interactionPolicy.usesTouchActionMenu;
    final hasDownloadShortcut =
        widget.post.sourceId == GallerySourceId.characterAssets &&
        actions.any((action) => action.id == ImageCardActionId.export);
    final showStatusOverlays =
        usesTouchActionMenu || (!_isHovering && !_isFocused);
    final showsCodexBadgeOnLeft =
        widget.post.sourceId == GallerySourceId.quickTagCloud &&
        widget.badgeLabel != null;
    final showsRatingBadge =
        !_unavailable &&
        !widget.favoriteReadOnly &&
        widget.post.rating != null &&
        widget.post.mediaCount <= 1 &&
        widget.badgeLabel == null;

    final inset = min(4.0, itemHeight / 8);
    final actionSize = Size(
      max(0.0, widget.itemWidth - 2 * inset),
      itemHeight - 2 * inset,
    );
    final card = RepaintBoundary(
      child: CompositedTransformTarget(
        link: _layerLink,
        child: MouseRegion(
          onEnter: (_) {
            if (!hoverEnabled) return;
            setState(() => _isHovering = true);
            if (!widget.selectionMode) _scheduleOverlay();
          },
          onExit: (_) {
            setState(() => _isHovering = false);
            _removeOverlay();
          },
          child: GestureDetector(
            onTap: () {
              if (_canSelect &&
                  CardSelectionScope.handleTap(
                    context,
                    widget.post.stableKey,
                  )) {
                return;
              }
              activation?.call();
            },
            child: ImageCardHoverMotion(
              hovered: showHover,
              enabled: hoverEnabled,
              child: Stack(
                // A resized sliver slot is authoritative immediately, even if
                // the frame is still animating its hover decoration.
                fit: StackFit.passthrough,
                clipBehavior: Clip.none,
                children: [
                  ImageCardFrame(
                    key: const ValueKey('online-gallery-card-layout'),
                    width: widget.itemWidth,
                    hovered: showHover,
                    focused: _isFocused,
                    selected: widget.isSelected,
                    height: itemHeight,
                    radius: 8,
                    hoverScaleEnabled: false,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _buildMedia(theme),
                        if (widget.selectionMode) ...[
                          if (widget.isSelected)
                            ColoredBox(
                              color: theme.colorScheme.primary.withValues(
                                alpha: 0.2,
                              ),
                            ),
                          if (!_canSelect)
                            ColoredBox(
                              color: Colors.grey.withValues(alpha: 0.7),
                              child: const Center(
                                child: Icon(Icons.block, color: Colors.white54),
                              ),
                            )
                          else
                            Positioned(
                              top: inset * 2,
                              right: inset * 2,
                              child: _fitOverlay(
                                Size(actionSize.width, itemHeight - 4 * inset),
                                DecoratedBox(
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: widget.isSelected
                                        ? theme.colorScheme.primary
                                        : Colors.black.withValues(alpha: 0.4),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      Icons.check,
                                      size: 16,
                                      color: widget.isSelected
                                          ? theme.colorScheme.onPrimary
                                          : Colors.transparent,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ] else ...[
                          if (showStatusOverlays)
                            Positioned(
                              top: usesTouchActionMenu ? 56 : inset,
                              right: inset,
                              child: _fitOverlay(
                                Size(
                                  actionSize.width,
                                  usesTouchActionMenu
                                      ? max(0.0, itemHeight - 56 - inset)
                                      : actionSize.height,
                                ),
                                OnlineGalleryCardStatusOverlays(
                                  favoriteReadOnly: widget.favoriteReadOnly,
                                  favoriteReadOnlyTooltip: context
                                      .l10n
                                      .onlineGallery_gelbooruReadOnly,
                                  secondaryFavoriteIcon:
                                      widget.secondaryFavoriteIcon,
                                  secondaryFavoriteTooltip:
                                      widget.secondaryFavoriteTooltip,
                                  badgeLabel: showsCodexBadgeOnLeft
                                      ? null
                                      : widget.badgeLabel,
                                  badgeUsesModelColor:
                                      widget.badgeUsesModelColor,
                                  mediaCount: widget.post.mediaCount,
                                ),
                              ),
                            ),
                          if (widget.post.rank != null ||
                              showsCodexBadgeOnLeft ||
                              showsRatingBadge ||
                              widget.post.isVideo ||
                              widget.post.isAnimated)
                            Positioned(
                              top: inset,
                              left: inset,
                              child: _fitOverlay(
                                Size(
                                  usesTouchActionMenu
                                      ? max(
                                          0.0,
                                          actionSize.width -
                                              (hasDownloadShortcut ? 104 : 52),
                                        )
                                      : actionSize.width,
                                  actionSize.height,
                                ),
                                OnlineGalleryCardLeftStatusOverlays(
                                  rank: widget.post.rank,
                                  codexBadgeLabel: showsCodexBadgeOnLeft
                                      ? widget.badgeLabel
                                      : null,
                                  ratingLabel: showsRatingBadge
                                      ? _getRatingLabel(
                                          context,
                                          widget.post.rating,
                                        )
                                      : null,
                                  ratingColor: showsRatingBadge
                                      ? _getRatingColor(widget.post.rating)
                                      : null,
                                  isVideo: widget.post.isVideo,
                                  isAnimated: widget.post.isAnimated,
                                  videoLabel: context.l10n.mediaType_video,
                                  animatedLabel: context.l10n.mediaType_gif,
                                ),
                              ),
                            ),
                          Positioned(
                            bottom: 0,
                            left: 0,
                            right: 0,
                            child: _buildFooter(title, author, itemHeight),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (!widget.selectionMode && actions.isNotEmpty)
                    Positioned(
                      top: inset,
                      right: inset,
                      child: _fitOverlay(
                        actionSize,
                        SizedBox(
                          width: !usesTouchActionMenu && isLandscapeCard
                              ? actionSize.width
                              : null,
                          child: CardActionButtons(
                            availableSize: actionSize,
                            key: const ValueKey(
                              'online-gallery-card-action-buttons',
                            ),
                            visible: _isHovering || _isFocused,
                            showPointerMenu: true,
                            pointerExtent: 40,
                            menuKey: const ValueKey('online-gallery-card-more'),
                            touchShortcuts: hasDownloadShortcut
                                ? const {ImageCardActionId.export}
                                : const {},
                            touchDirection: Axis.horizontal,
                            direction: isLandscapeCard
                                ? Axis.horizontal
                                : Axis.vertical,
                            buttons: actions,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return Semantics(
      label: semanticLabel,
      button: true,
      enabled: activation != null,
      selected: widget.selectionMode ? widget.isSelected : null,
      child: FocusableActionDetector(
        enabled: activation != null,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              activation?.call();
              return null;
            },
          ),
        },
        onFocusChange: (focused) {
          if (_isFocused != focused) setState(() => _isFocused = focused);
        },
        child: card,
      ),
    );
  }

  Color _getRatingColor(String? rating) {
    switch (rating) {
      case 'g':
        return Colors.green;
      case 's':
        return Colors.amber.shade700;
      case 'q':
        return Colors.orange;
      case 'e':
        return Colors.red;
      default:
        return Colors.grey;
    }
  }

  String _getRatingLabel(BuildContext context, String? rating) {
    switch (rating) {
      case 'g':
        return context.l10n.onlineGallery_ratingGeneral;
      case 's':
        return context.l10n.onlineGallery_ratingSensitive;
      case 'q':
        return context.l10n.onlineGallery_ratingQuestionable;
      case 'e':
        return context.l10n.onlineGallery_ratingExplicit;
      default:
        return rating?.toUpperCase() ?? '';
    }
  }
}

/// 悬浮预览卡片（内部实现）
class _HoverPreviewCardInner extends ConsumerStatefulWidget {
  final DanbooruPost post;
  final double? aspectRatio;
  final double maxWidth;
  final double maxHeight;
  final OnlineGalleryPrefetchCoordinator? imageCoordinator;

  const _HoverPreviewCardInner({
    required this.post,
    required this.aspectRatio,
    required this.maxWidth,
    required this.maxHeight,
    required this.imageCoordinator,
  });

  @override
  ConsumerState<_HoverPreviewCardInner> createState() =>
      _HoverPreviewCardInnerState();
}

class _HoverPreviewCardInnerState
    extends ConsumerState<_HoverPreviewCardInner> {
  @override
  Widget build(BuildContext context) {
    final post = widget.post;
    final maxWidth = widget.maxWidth;
    final maxHeight = widget.maxHeight;
    final imageCoordinator = widget.imageCoordinator;
    final translationService = ref.watch(tagTranslationLookupProvider);

    final capability = post.mediaCapability;
    final imageUrl = capability.isVideo
        ? (capability.hasStaticThumbnail ? capability.previewUrl : '')
        : capability.imageDisplayUrl;

    final maxMetadataHeight = min(240.0, max(80.0, maxHeight * 0.4));
    return ImageHoverPreviewSurface(
      key: const ValueKey('online-gallery-hover-preview'),
      sourceAspectRatio: widget.aspectRatio ?? 1,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      mediaBuilder: (context, layout) => SizedBox(
        key: const ValueKey('online-gallery-hover-media'),
        width: layout.size.width,
        height: layout.size.height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (post.sourceId == GallerySourceId.lfn)
              LfnGalleryImage(
                item: post,
                decodeWidth: (maxWidth * MediaQuery.devicePixelRatioOf(context))
                    .round(),
              )
            else if (imageUrl.isEmpty)
              Center(
                child: Icon(
                  post.isVideo
                      ? Icons.play_circle_outline
                      : Icons.image_not_supported_outlined,
                  color: Colors.white70,
                  size: 48,
                ),
              )
            else if (imageCoordinator != null)
              ProgressiveGalleryImage(
                thumbnail: GalleryImageRequest.forUrl(
                  sourceId: post.sourceId,
                  url: post.previewUrl,
                  tier: GalleryImageTier.thumbnail,
                  targetDecodeWidth: GalleryImageSizing.hoverTargetWidth(
                    MediaQuery.devicePixelRatioOf(context),
                    naturalWidth: post.width,
                    naturalHeight: post.height,
                  ),
                ),
                sample: GalleryImageRequest.forUrl(
                  sourceId: post.sourceId,
                  url: imageUrl,
                  tier: GalleryImageTier.sample,
                  targetDecodeWidth: GalleryImageSizing.hoverTargetWidth(
                    MediaQuery.devicePixelRatioOf(context),
                    naturalWidth: post.width,
                    naturalHeight: post.height,
                  ),
                ),
                coordinator: imageCoordinator,
                fit: layout.fit,
                alignment: layout.alignment,
              )
            else
              CachedNetworkImage(
                imageUrl: imageUrl,
                httpHeaders: onlineGalleryImageHeadersForUrl(imageUrl),
                cacheKey: onlineGalleryImageCacheKeyForUrl(imageUrl),
                fit: layout.fit,
                alignment: layout.alignment,
                cacheManager: OnlineGalleryImageCacheManager.instance,
                memCacheWidth: GalleryImageSizing.hoverTargetWidth(
                  MediaQuery.devicePixelRatioOf(context),
                ),
                errorWidget: (_, __, ___) => CachedNetworkImage(
                  imageUrl: post.previewUrl,
                  httpHeaders: onlineGalleryImageHeadersForUrl(post.previewUrl),
                  cacheKey: onlineGalleryImageCacheKeyForUrl(post.previewUrl),
                  fit: layout.fit,
                  alignment: layout.alignment,
                  cacheManager: OnlineGalleryImageCacheManager.instance,
                  memCacheWidth: GalleryImageSizing.hoverTargetWidth(
                    MediaQuery.devicePixelRatioOf(context),
                  ),
                ),
              ),
            if (post.isVideo || post.isAnimated)
              Center(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    post.isVideo ? Icons.play_arrow : Icons.gif,
                    color: Colors.white,
                    size: 32,
                  ),
                ),
              ),
          ],
        ),
      ),
      footer: ConstrainedBox(
        key: const ValueKey('online-gallery-hover-metadata'),
        constraints: BoxConstraints(maxHeight: maxMetadataHeight),
        child: SingleChildScrollView(
          child: Padding(
            key: const ValueKey('online-gallery-hover-metadata-content'),
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          ImageHoverPreviewMetric(
                            icon: Icons.photo_size_select_actual,
                            value: '${post.width}×${post.height}',
                            tone: ImageHoverPreviewTone.primary,
                          ),
                          if (post.score != null)
                            ImageHoverPreviewMetric(
                              icon: Icons.thumb_up,
                              value: '${post.score}',
                              tone: ImageHoverPreviewTone.secondary,
                            ),
                          if (post.viewCount != null)
                            ImageHoverPreviewMetric(
                              icon: Icons.visibility_outlined,
                              value: '${post.viewCount}',
                              tone: ImageHoverPreviewTone.neutral,
                            ),
                          if (post.favCount != null)
                            ImageHoverPreviewMetric(
                              icon: Icons.favorite,
                              value: '${post.favCount}',
                              tone: ImageHoverPreviewTone.tertiary,
                            ),
                        ],
                      ),
                    ),
                    if (post.rating != null) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: _getRatingColor(post.rating),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          _getRatingLabel(context, post.rating),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 10),
                if (post.artistTags.isNotEmpty) ...[
                  _TranslatedPreviewTagRow(
                    icon: Icons.brush,
                    tone: ImageHoverPreviewTone.secondary,
                    tags: post.artistTags,
                    maxVisibleTags: 3,
                    translationService: translationService,
                  ),
                  const SizedBox(height: 6),
                ],
                if (post.characterTags.isNotEmpty) ...[
                  _TranslatedPreviewTagRow(
                    icon: Icons.person,
                    tone: ImageHoverPreviewTone.tertiary,
                    tags: post.characterTags,
                    maxVisibleTags: 4,
                    translationService: translationService,
                  ),
                  const SizedBox(height: 6),
                ],
                if (post.copyrightTags.isNotEmpty)
                  _TranslatedPreviewTagRow(
                    icon: Icons.movie,
                    tone: ImageHoverPreviewTone.primary,
                    tags: post.copyrightTags,
                    maxVisibleTags: 2,
                    translationService: translationService,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Color _getRatingColor(String? rating) {
    switch (rating) {
      case 'g':
        return Colors.green;
      case 's':
        return Colors.amber.shade700;
      case 'q':
        return Colors.orange;
      case 'e':
        return Colors.red;
      default:
        return Colors.grey;
    }
  }

  String _getRatingLabel(BuildContext context, String? rating) {
    switch (rating) {
      case 'g':
        return context.l10n.onlineGallery_ratingGeneral;
      case 's':
        return context.l10n.onlineGallery_ratingSensitive;
      case 'q':
        return context.l10n.onlineGallery_ratingQuestionable;
      case 'e':
        return context.l10n.onlineGallery_ratingExplicit;
      default:
        return rating?.toUpperCase() ?? '';
    }
  }
}

class _OverlayStatItem extends StatelessWidget {
  final IconData icon;
  final String value;

  const _OverlayStatItem({required this.icon, required this.value});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Icon(icon, size: 10, color: Colors.white70),
        const SizedBox(width: 4),
        Text(
          value,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 10,
            height: 1,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class _TranslatedPreviewTagRow extends StatefulWidget {
  final IconData icon;
  final ImageHoverPreviewTone tone;
  final List<String> tags;
  final int maxVisibleTags;
  final TagTranslationLookup translationService;

  const _TranslatedPreviewTagRow({
    required this.icon,
    required this.tone,
    required this.tags,
    required this.maxVisibleTags,
    required this.translationService,
  });

  @override
  State<_TranslatedPreviewTagRow> createState() =>
      _TranslatedPreviewTagRowState();
}

class _TranslatedPreviewTagRowState extends State<_TranslatedPreviewTagRow> {
  Map<String, String>? _translations;

  List<String> get _visibleTags =>
      widget.tags.take(widget.maxVisibleTags).toList(growable: false);

  @override
  void initState() {
    super.initState();
    _loadTranslations();
  }

  @override
  void didUpdateWidget(_TranslatedPreviewTagRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.tags != oldWidget.tags ||
        widget.maxVisibleTags != oldWidget.maxVisibleTags) {
      _translations = null;
      _loadTranslations();
    }
  }

  Future<void> _loadTranslations() async {
    final translations = await widget.translationService.translateBatch(
      _visibleTags,
    );
    if (mounted) {
      setState(() => _translations = translations);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ImageHoverPreviewTagRow(
      icon: widget.icon,
      tone: widget.tone,
      tags: _visibleTags
          .map((tag) {
            final translation = _translations?[tag];
            final displayText = tag.replaceAll('_', ' ');
            return translation == null
                ? displayText
                : '$displayText ($translation)';
          })
          .toList(growable: false),
      maxVisibleTags: widget.maxVisibleTags,
      totalCount: widget.tags.length,
      prefix: '',
    );
  }
}
