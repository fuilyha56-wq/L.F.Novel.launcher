import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, ScrollCacheExtent;
import 'package:visibility_detector/visibility_detector.dart';

import '../../widgets/common/image_viewport_surface.dart';
import '../../../core/cache/online_gallery_preload_policy.dart';
import '../../../data/models/online_gallery/danbooru_post.dart';
import '../../providers/online_gallery_provider.dart';
import 'online_gallery_masonry_layout.dart';
import 'widgets/online_gallery_toolbar/lfn_gallery_controls.dart';
import 'online_gallery_screen_controller.dart';

typedef OnlineGalleryGridItemBuilder =
    Widget Function(
      BuildContext context,
      int index,
      double itemWidth,
      int columnCount,
    );

typedef OnlineGalleryVisibilityItemBuilder =
    Widget Function(
      BuildContext context,
      bool hasBeenVisible,
      bool isScrolling,
      bool isVisible,
    );

void _revealImmediately(VoidCallback reveal) => reveal();

typedef OnlineGalleryGridFooterBuilder =
    Widget Function(BuildContext context, double itemWidth, int columnCount);

typedef _MediaKey = (String, String);

/// Responsive masonry grid. Only geometry, never decoded images, survives the
/// lifetime of a visible tile.
class OnlineGalleryGrid extends StatefulWidget {
  const OnlineGalleryGrid({
    super.key,
    required this.state,
    required this.controller,
    required this.itemBuilder,
    this.footerBuilder,
  });

  final OnlineGalleryState state;
  final OnlineGalleryScreenController controller;
  final OnlineGalleryGridItemBuilder itemBuilder;
  final OnlineGalleryGridFooterBuilder? footerBuilder;

  @override
  OnlineGalleryGridState createState() => OnlineGalleryGridState();
}

class OnlineGalleryGridState extends State<OnlineGalleryGrid> {
  OnlineGalleryState get state => widget.state;
  OnlineGalleryScreenController get controller => widget.controller;
  OnlineGalleryMasonryLayoutSnapshot? _layout;
  List<GalleryItem> _layoutPosts = const [];
  final _decoded = <_MediaKey, double>{};
  final _pending = <_MediaKey, double>{};
  Object _lifetime = Object();

  static String _scope(OnlineGalleryState state) => state.randomEnabled
      ? 'random:${state.randomSession.scopeKey}'
      : state.currentCacheKey;

  @override
  void initState() {
    super.initState();
    controller.scrolling.addListener(_onScrollChanged);
  }

  @override
  void didUpdateWidget(OnlineGalleryGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != controller) {
      oldWidget.controller.scrolling.removeListener(_onScrollChanged);
      controller.scrolling.addListener(_onScrollChanged);
    }
    if (oldWidget.controller != controller ||
        _scope(oldWidget.state) != _scope(state) ||
        oldWidget.state.lfnScope != state.lfnScope) {
      _lifetime = Object();
      _decoded.clear();
      _pending.clear();
      _layout = null;
      _layoutPosts = const [];
    } else if (!identical(oldWidget.state.posts, state.posts) &&
        (_decoded.isNotEmpty || _pending.isNotEmpty)) {
      final live = {
        for (final post in state.posts)
          if (_mediaKey(post) case final key?) key,
      };
      _decoded.removeWhere((key, _) => !live.contains(key));
      _pending.removeWhere((key, _) => !live.contains(key));
    }
  }

  @override
  void dispose() {
    controller.scrolling.removeListener(_onScrollChanged);
    super.dispose();
  }

  void _onScrollChanged() {
    if (!controller.isScrolling &&
        controller.viewportAvailable &&
        _pending.isNotEmpty) {
      setState(() {});
    }
  }

  _MediaKey? _mediaKey(GalleryItem post) {
    if (post.sourceId != GallerySourceId.lfn ||
        post.cover.hasKnownDimensions ||
        post.rawSourceMetadata['unavailable'] == true ||
        post.rawSourceMetadata['accessScope'] != state.lfnScope) {
      return null;
    }
    // detailStableKey includes the account, access scope and publication version.
    return (post.detailStableKey, post.cover.id);
  }

  double aspectRatioFor(GalleryItem post) =>
      OnlineGalleryMasonryLayoutSnapshot.aspectRatioFor(
        post,
        decodedAspectRatio: _decoded[_mediaKey(post)],
      );

  ValueChanged<Size>? sizeReporterFor(int index) {
    final key = _mediaKey(state.posts[index]);
    if (key == null || _decoded.containsKey(key)) return null;
    final lifetime = _lifetime;
    final generation = controller.viewportGeneration;
    return (size) {
      if (!mounted ||
          lifetime != _lifetime ||
          generation != controller.viewportGeneration ||
          !size.isFinite ||
          size.isEmpty ||
          index >= state.posts.length ||
          _mediaKey(state.posts[index]) != key ||
          _decoded.containsKey(key) ||
          _pending.containsKey(key)) {
        return;
      }
      final ratio = size.aspectRatio;
      if (!ratio.isFinite || ratio <= 0) return;
      if (ratio == 1) {
        _decoded[key] = ratio;
        return;
      }
      final schedule = _pending.isEmpty && !controller.isScrolling;
      _pending[key] = ratio;
      if (schedule) setState(() {});
    };
  }

  /// A jump can precede the frame that inserts a new page. Reuse the current
  /// column geometry and measured ratios, but place the *new* list of posts.
  OnlineGalleryMasonryLayoutSnapshot? layoutForJump(OnlineGalleryState next) {
    final layout = _layout;
    if (layout == null ||
        _scope(next) != _scope(state) ||
        next.lfnScope != state.lfnScope) {
      return null;
    }
    if (identical(_layoutPosts, next.posts) &&
        layout.loadedCount == next.posts.length) {
      return layout;
    }
    return OnlineGalleryMasonryLayoutSnapshot(
      aspectRatios: [for (final post in next.posts) aspectRatioFor(post)],
      placeholderCount: 0,
      columnCount: layout.columnCount,
      itemWidth: layout.itemWidth,
      mainAxisSpacing: layout.mainAxisSpacing,
      crossAxisSpacing: layout.crossAxisSpacing,
    );
  }

  // Corrections are consumed by OwnedScrollController during layout, before
  // paint. VisibilityDetector need not fire when a fully visible tile moves.
  void _preserveAnchor(OnlineGalleryMasonryLayoutSnapshot next) {
    final previous = _layout;
    final scroll = controller.scrollController;
    if (previous == null ||
        previous.loadedCount == 0 ||
        previous.itemWidth != next.itemWidth ||
        !controller.viewportAvailable ||
        !scroll.hasClients ||
        !scroll.position.hasContentDimensions) {
      return;
    }
    final tracker = controller.viewportTracker;
    final origin = controller.activityHeaderHeight + 12;
    final pixels = scroll.position.pixels;
    if (pixels > origin) {
      final anchor = tracker.resolveLeadingAnchor(
        posts: _layoutPosts,
        metrics: scroll.position,
      );
      final oldIndex = anchor?.index ??
          previous.maxIndexForScrollOffset(pixels - origin);
      if (oldIndex < previous.loadedCount) {
        final index = tracker.indexOfStableKey(
          state.posts,
          _layoutPosts[oldIndex].stableKey,
        );
        if (index != null) {
          final delta = next.placementFor(index).scrollOffset -
              previous.placementFor(oldIndex).scrollOffset;
          if (delta.abs() >= 0.5) scroll.restoreDuringLayout(pixels + delta);
        }
      }
    }
    for (final entry in tracker.resolveVisibleItems(state.posts)) {
      tracker.recordVisibleItem(
        index: entry.index,
        item: entry.item,
        itemWidth: next.itemWidth,
        leadingScrollOffset: origin + next.placementFor(entry.index).scrollOffset,
        viewportGeneration: controller.viewportGeneration,
        tokenSequence: entry.tokenSequence,
        thumbnailRequest: entry.thumbnailRequest,
      );
    }
  }

  int _placeholderCount({
    required double viewportHeight,
    required double itemWidth,
    required int columnCount,
    required double spacing,
  }) {
    if (!state.hasMore) return 0;
    // Keep the runway in the same geometry snapshot as loaded cards so page
    // appends replace stable slots instead of moving the viewport between
    // independently measured slivers.
    return controller.paginationDemand.placeholderCount(
      viewportDimension: viewportHeight,
      itemWidth: itemWidth,
      columnCount: columnCount,
      spacing: spacing,
      pageSize: onlineGalleryPageSize,
    );
  }

  Widget _buildFooterSliver(
    BuildContext context,
    double itemWidth,
    int columnCount,
  ) {
    final buildFooter = widget.footerBuilder!;
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate(
          (context, _) => buildFooter(context, itemWidth, columnCount),
          childCount: 1,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        const padding = 24.0;
        const spacing = 6.0;
        final availableWidth = (constraints.maxWidth - padding).clamp(
          0.0,
          double.infinity,
        );
        final viewportScope = _scope(state);
        final activeCache = state.randomEnabled
            ? state.randomSession.cache
            : state.currentCache;
        if (availableWidth <= 0 || constraints.maxHeight <= 0) {
          controller.markViewportUnavailable(
            scope: viewportScope,
            posts: state.posts,
          );
          return const SizedBox.shrink();
        }
        const minimumTileWidth = 140.0;
        final columnCount =
            ((availableWidth + spacing) / (minimumTileWidth + spacing))
                .floor()
                .clamp(1, 8);
        final itemWidth =
            (availableWidth - (columnCount - 1) * spacing) / columnCount;
        final viewportHeight = controller.scrollController.hasClients
            ? controller.scrollController.position.viewportDimension
            : constraints.maxHeight;

        final storageScope = state.randomEnabled
            ? 'random:${state.randomSession.scopeKey}'
            : 'normal';
        final showFooterBeforeRunway = activeCache.appendErrorCode != null;
        final placeholderCount = showFooterBeforeRunway
            ? 0
            : _placeholderCount(
                viewportHeight: viewportHeight,
                itemWidth: itemWidth,
                columnCount: columnCount,
                spacing: spacing,
              );
        controller.traceGridLayout(
          constraints: constraints,
          columnCount: columnCount,
          itemWidth: itemWidth,
          postCount: state.posts.length,
          placeholderCount: placeholderCount,
          cacheKey: state.currentCacheKey,
        );
        final layoutStopwatch = kDebugMode ? (Stopwatch()..start()) : null;
        final applySizes = _pending.isNotEmpty && !controller.isScrolling;
        if (applySizes) {
          _decoded.addAll(_pending);
          _pending.clear();
        }
        final masonryLayout = OnlineGalleryMasonryLayoutSnapshot(
          aspectRatios: [for (final post in activeCache.posts) aspectRatioFor(post)],
          placeholderCount: placeholderCount,
          columnCount: columnCount,
          itemWidth: itemWidth,
          mainAxisSpacing: spacing,
          crossAxisSpacing: spacing,
        );
        layoutStopwatch?.stop();
        controller.traceMasonrySnapshot(
          childCount: masonryLayout.childCount,
          maxScrollExtent: masonryLayout.maxScrollExtent,
          elapsed: layoutStopwatch?.elapsed ?? Duration.zero,
        );
        final headerHeight = state.activeLfnActivity == null
            ? 0.0
            : LfnActivityHeader.height(context);
        if (applySizes) _preserveAnchor(masonryLayout);
        _layout = masonryLayout;
        _layoutPosts = activeCache.posts;
        controller.prepareGridViewport(
          headerHeight: headerHeight,
          scope: viewportScope,
          cache: activeCache,
          posts: state.posts,
          layout: masonryLayout,
          columnCount: columnCount,
          itemWidth: itemWidth,
        );
        final slotKeyPrefix =
            'gallery-slot:$storageScope:${state.currentCacheKey}:';
        int? findSlotIndex(Key key) {
          if (key is! ValueKey<String> ||
              !key.value.startsWith(slotKeyPrefix)) {
            return null;
          }
          final index = int.tryParse(key.value.substring(slotKeyPrefix.length));
          final childCount = state.posts.length + placeholderCount;
          return index != null && index >= 0 && index < childCount
              ? index
              : null;
        }

        Widget buildSlot(BuildContext context, int index) {
          final pending = index >= state.posts.length;
          controller.recordGridSlotBuild(pending: pending);
          final slotKey = ValueKey<String>('$slotKeyPrefix$index');
          if (!pending) {
            return KeyedSubtree(
              key: slotKey,
              child: widget.itemBuilder(context, index, itemWidth, columnCount),
            );
          }
          return OnlineGalleryPendingCard(key: slotKey, itemWidth: itemWidth);
        }

        return CustomScrollView(
          key: ValueKey<String>('online-gallery-scroll:$viewportScope'),
          controller: controller.scrollController,
          scrollCacheExtent: ScrollCacheExtent.pixels(
            OnlineGalleryPreloadPolicy.cacheExtent(viewportHeight),
          ),
          slivers: [
            if (state.activeLfnActivity case final activity?)
              SliverToBoxAdapter(child: LfnActivityHeader(activity: activity)),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                12,
                12,
                12,
                state.posts.isEmpty && placeholderCount == 0 ? 0 : 6,
              ),
              sliver: SliverGrid(
                gridDelegate: OnlineGalleryMasonryGridDelegate(
                  snapshot: masonryLayout,
                ),
                delegate: SliverChildBuilderDelegate(
                  buildSlot,
                  childCount: state.posts.length + placeholderCount,
                  findChildIndexCallback: findSlotIndex,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
            if (widget.footerBuilder != null)
              _buildFooterSliver(context, itemWidth, columnCount),
          ],
        );
      },
    );
  }
}

class OnlineGalleryPendingCard extends StatelessWidget {
  const OnlineGalleryPendingCard({super.key, required this.itemWidth});

  final double itemWidth;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: itemWidth,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: ImageViewportSurface.background,
          borderRadius: BorderRadius.circular(8),
        ),
      ),
    );
  }
}

class OnlineGalleryVisibilityDrivenItem extends StatefulWidget {
  const OnlineGalleryVisibilityDrivenItem({
    super.key,
    required this.visibilityKey,
    required this.scrolling,
    this.initiallyLoadMedia = false,
    this.releaseWhenHidden = false,
    required this.onVisibilityChanged,
    this.onGeometryMeasured,
    this.onVisibilityTransition,
    this.onVisibilityDrivenRebuild,
    this.scheduleReveal = _revealImmediately,
    required this.builder,
  });

  final Object visibilityKey;
  final ValueListenable<bool> scrolling;
  final bool initiallyLoadMedia;
  final bool releaseWhenHidden;
  final void Function(
    bool visible,
    double leadingScrollOffset,
    Object visibilityToken,
  )
  onVisibilityChanged;
  final ValueChanged<Duration>? onGeometryMeasured;
  final VoidCallback? onVisibilityTransition;
  final VoidCallback? onVisibilityDrivenRebuild;
  final void Function(VoidCallback reveal) scheduleReveal;
  final OnlineGalleryVisibilityItemBuilder builder;

  @override
  State<OnlineGalleryVisibilityDrivenItem> createState() =>
      OnlineGalleryVisibilityDrivenItemState();
}

class OnlineGalleryVisibilityDrivenItemState
    extends State<OnlineGalleryVisibilityDrivenItem> {
  final Object _visibilityToken = Object();
  bool _hasBeenVisible = false;
  bool _isVisible = false;
  late bool _isScrolling;
  bool _listensForScrolling = false;
  bool _revealQueued = false;

  @override
  void initState() {
    super.initState();
    _isScrolling = widget.scrolling.value;
    _hasBeenVisible = widget.initiallyLoadMedia && !_isScrolling;
    _startListeningForScrolling();
  }

  @override
  void didUpdateWidget(covariant OnlineGalleryVisibilityDrivenItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scrolling == widget.scrolling) return;
    if (_listensForScrolling) {
      oldWidget.scrolling.removeListener(_handleScrollingChanged);
      _listensForScrolling = false;
    }
    _isScrolling = widget.scrolling.value;
    _startListeningForScrolling();
  }

  void _startListeningForScrolling() {
    if (_hasBeenVisible || _listensForScrolling) return;
    widget.scrolling.addListener(_handleScrollingChanged);
    _listensForScrolling = true;
  }

  void _stopListeningForScrolling() {
    if (!_listensForScrolling) return;
    widget.scrolling.removeListener(_handleScrollingChanged);
    _listensForScrolling = false;
  }

  void _handleScrollingChanged() {
    final value = widget.scrolling.value;
    if (_isScrolling == value) return;
    _isScrolling = value;
    if (_hasBeenVisible || !mounted) return;
    if (!value && _isVisible) {
      _queueReveal();
    }
  }

  void _queueReveal() {
    if (_hasBeenVisible || _revealQueued || !mounted) return;
    _revealQueued = true;
    widget.scheduleReveal(() {
      _revealQueued = false;
      if (!mounted || _hasBeenVisible) return;
      if (!_isVisible || _isScrolling) {
        _startListeningForScrolling();
        return;
      }
      _stopListeningForScrolling();
      widget.onVisibilityDrivenRebuild?.call();
      setState(() => _hasBeenVisible = true);
    });
  }

  @override
  void dispose() {
    _stopListeningForScrolling();
    if (_isVisible) {
      widget.onVisibilityChanged(false, 0, _visibilityToken);
    }
    super.dispose();
  }

  double _leadingScrollOffset() {
    final stopwatch = kDebugMode ? (Stopwatch()..start()) : null;
    try {
      final renderObject = context.findRenderObject();
      if (renderObject == null || !renderObject.attached) return 0;
      final viewport = RenderAbstractViewport.maybeOf(renderObject);
      return viewport?.getOffsetToReveal(renderObject, 0).offset ?? 0;
    } finally {
      if (stopwatch != null) {
        stopwatch.stop();
        widget.onGeometryMeasured?.call(stopwatch.elapsed);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return VisibilityDetector(
      key: ValueKey(('gallery-visibility', widget.visibilityKey)),
      onVisibilityChanged: (info) {
        final visible = info.visibleFraction > 0;
        if (visible) {
          widget.onVisibilityChanged(
            true,
            _leadingScrollOffset(),
            _visibilityToken,
          );
        } else if (_isVisible) {
          widget.onVisibilityChanged(false, 0, _visibilityToken);
        }
        if (_isVisible == visible) return;
        _isVisible = visible;
        widget.onVisibilityTransition?.call();
        // Unlike shared thumbnails, private pixels belong to a visible card.
        if (widget.releaseWhenHidden && _hasBeenVisible && mounted) {
          widget.onVisibilityDrivenRebuild?.call();
          setState(() {});
        }
        if (visible && !_hasBeenVisible && !_isScrolling && mounted) {
          _queueReveal();
        }
      },
      child: widget.builder(context, _hasBeenVisible, _isScrolling, _isVisible),
    );
  }
}
