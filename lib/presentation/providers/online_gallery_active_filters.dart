import '../../data/datasources/remote/danbooru_api_service.dart';
import '../../data/datasources/remote/online_gallery/quick_tag_cloud_gallery_query.dart';
import '../../data/models/online_gallery/gallery_source.dart';
import 'online_gallery_state.dart';

/// Only browsing conditions belong here. Ratings, blacklists, output settings
/// and the random browsing mode have their own global controls.
enum OnlineGalleryFilter {
  query,
  prompt,
  fuzzy,
  dateRange,
  rankScale,
  rankDate,
  aiTime,
  aiPeriod,
  artistHunt,
  game,
  category,
  codex,
  codexCategory,
  codexScope,
  codexUpdate,
  codexMedia,
}

extension OnlineGalleryActiveFilters on OnlineGalleryState {
  String get activeQuery => switch (viewMode) {
    GalleryViewMode.search => searchQuery,
    GalleryViewMode.popular => popularQuery,
    GalleryViewMode.favorites => favoriteSearchQuery,
  };

  String get activePrompt => switch (viewMode) {
    GalleryViewMode.search => promptQuery,
    GalleryViewMode.popular => popularPromptQuery,
    GalleryViewMode.favorites => '',
  };

  QuickTagCloudGalleryQuery? get activeCodexQuery =>
      activeSourceId == GallerySourceId.quickTagCloud
      ? QuickTagCloudGalleryQuery.tryParseStableKey(quickTagCloudFilterKey)
      : null;

  Set<OnlineGalleryFilter> get activeFilters {
    if (activeSourceId == GallerySourceId.lfn) return const {};
    final searching = viewMode == GalleryViewMode.search;
    final popular = viewMode == GalleryViewMode.popular;
    final ai = activeSourceId == GallerySourceId.aiTag;
    final codex = activeCodexQuery;
    final assets = activeCharacterAssetsFilter;
    return {
      if (activeQuery.trim().isNotEmpty) OnlineGalleryFilter.query,
      if (activeCapabilities.supportsPromptQuery &&
          activePrompt.trim().isNotEmpty)
        OnlineGalleryFilter.prompt,
      if (searching &&
          activeCapabilities.supportsFuzzySearch &&
          fuzzySearchEnabled)
        OnlineGalleryFilter.fuzzy,
      if (searching &&
          activeCapabilities.supportsDateRange &&
          (dateRangeStart != null || dateRangeEnd != null))
        OnlineGalleryFilter.dateRange,
      if (popular && !ai && popularScale != PopularScale.day)
        OnlineGalleryFilter.rankScale,
      if (popular && !ai && popularDate != null) OnlineGalleryFilter.rankDate,
      if (ai && searching && aiTagTimeRange != 'all')
        OnlineGalleryFilter.aiTime,
      if (ai && popular && aiTagPopularPeriod != 'current')
        OnlineGalleryFilter.aiPeriod,
      if (isArtistHuntActive) OnlineGalleryFilter.artistHunt,
      if (assets != null && assets.game.isNotEmpty) OnlineGalleryFilter.game,
      if (assets != null && assets.category.isNotEmpty)
        OnlineGalleryFilter.category,
      if (codex != null) ...[
        if (codex.codexId != 'all') OnlineGalleryFilter.codex,
        if (codex.categoryPath.isNotEmpty) OnlineGalleryFilter.codexCategory,
        if (searching && codex.scope != QuickTagCloudBrowseScope.catalog)
          OnlineGalleryFilter.codexScope,
        if (searching && codex.updateFilterId.isNotEmpty)
          OnlineGalleryFilter.codexUpdate,
        if (codex.mediaFilter != QuickTagCloudMediaFilter.all)
          OnlineGalleryFilter.codexMedia,
      ],
    };
  }
}
