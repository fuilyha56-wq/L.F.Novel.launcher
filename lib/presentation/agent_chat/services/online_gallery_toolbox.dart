import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/resources/agent_chat_resource_reference_codec.dart';
import '../../../core/online_gallery/gallery_tag_query.dart';
import '../../../data/datasources/remote/danbooru_api_service.dart';
import '../../../data/datasources/remote/online_gallery/gallery_source_adapter.dart';
import '../../../data/models/online_gallery/character_assets_catalog.dart';
import '../../../data/models/online_gallery/gallery_item.dart';
import '../../../data/models/online_gallery/gallery_source.dart';
import '../../providers/online_gallery_command_service.dart';
import '../../providers/online_gallery_provider.dart';
import 'defined_agent_tool.dart';
import 'online_gallery_item_lookup.dart';
import 'online_gallery_resource_identity.dart';
import 'online_gallery_view_json.dart';
import 'toolbox_json.dart';

/// Source-capability-aware tools for browsing and resolving online gallery works.
class OnlineGalleryToolbox {
  OnlineGalleryToolbox(this._ref);

  // The registry may rebuild tools between turns. Keep pagination local to
  // the owning Ref, not shared between unrelated Agent and MCP callers.
  static final _histories = Expando<_BrowseHistory>();
  final Ref _ref;
  late final _history = _histories[_ref] ??= _BrowseHistory();

  List<AgentTool> tools() => [
    _listSources(),
    _browse(),
    _searchCompatibility(),
    _browseCharacterAssets(),
    _detail(),
    _toggleFavorite(),
  ];

  DefinedAgentTool _listSources() => DefinedAgentTool(
    name: 'list_online_gallery_sources',
    label: 'List Online Gallery Sources',
    description:
        'List gallery sources and their verified feed and tag-search capabilities, including per-account server limits and client residual filtering.',
    parameters: toolboxObject(),
    executeFn: (_, __) async => agentToolJsonResult({
      'ok': true,
      'sources': [
        for (final source in agentGallerySources) _capabilitiesJson(source),
      ],
    }),
  );

  DefinedAgentTool _browse() => DefinedAgentTool(
    name: 'browse_online_gallery',
    label: 'Browse Online Gallery',
    description:
        'Browse an online gallery and return structured stable resource_ref objects only; this tool never displays images. '
        'When source is omitted, the request uses danbooru; an explicit valid source is always respected. '
        'New searches use default filters rather than inheriting the visible gallery. For load_more, repeat the source and mode; omitted filters retain their previous values. '
        'Use browse_character_assets to filter character_assets by game or category. '
        'quick_tag_cloud is the exception: it browses the codex, category and filters currently selected in the gallery and returns them as quick_tag_cloud. '
        'A query may contain at most 6 ordinary tags globally. Sources can enforce lower server limits, so the client pushes down a supported seed and applies remaining tags as residual local filters. '
        'When random=true, limit=N means randomly sample exactly N items from the matching feed (when available); never fetch a larger page and choose items yourself. '
        'To show returned media, pass 1-12 resource_ref objects to display_images. '
        'media_id is null when the listing has no real cover yet; that resource_ref resolves to the first media of the work.',
    parameters: toolboxObject(
      properties: {
        'source': {
          'type': 'string',
          'enum': agentGallerySources.map((value) => value.key).toList(),
          'description':
              'Defaults to danbooru when omitted; explicit valid values select their matching adapter.',
        },
        'mode': {
          'type': 'string',
          'enum': ['search', 'ranking', 'favorites'],
        },
        'query': {
          'type': 'string',
          'maxLength': 1000,
          'description':
              'Space/comma-separated query with at most 6 ordinary tags; metatags do not count toward this global cap. Character assets use multilingual aliases.',
        },
        'prompt': {
          'type': 'string',
          'maxLength': 4000,
          'description': 'Prompt filter; no prompt filter when omitted.',
        },
        'ratings': {
          'type': 'array',
          'items': {
            'type': 'string',
            'enum': ['g', 's', 'q', 'e'],
          },
          'maxItems': 4,
        },
        'fuzzy': {'type': 'boolean'},
        'random': {
          'type': 'boolean',
          'description':
              'If true, sample from the matching source/feed. Requires that source to advertise this mode in random_feeds.',
        },
        'ranking_scale': {
          'type': 'string',
          'enum': PopularScale.values.map((value) => value.name).toList(),
          'description':
              'Defaults to ${_browseDefaults.popularScale.name} when omitted.',
        },
        'ranking_date': {
          'type': 'string',
          'description': 'Defaults to the latest ranking when omitted.',
        },
        'ai_tag_time_range': {
          'type': 'string',
          'description':
              'Defaults to ${_browseDefaults.aiTagTimeRange} when omitted.',
        },
        'ai_tag_period': {
          'type': 'string',
          'description':
              'Defaults to ${_browseDefaults.aiTagPopularPeriod} when omitted.',
        },
        'load_more': {
          'type': 'boolean',
          'description':
              'Continue the previous source and mode. Omitted filters carry over; conflicting filters or a changed gallery return pagination_scope_changed.',
        },
        'limit': {
          'type': 'integer',
          'minimum': 1,
          'maximum': 100,
          'description':
              'Maximum returned items. With random=true this is the requested random sample size, not a candidate-page size.',
        },
      },
      required: const ['mode'],
    ),
    executeWithControl: (_, params, signal, __) =>
        _executeBrowse(params, signal),
  );

  DefinedAgentTool _browseCharacterAssets() => DefinedAgentTool(
    name: 'browse_character_assets',
    label: 'Browse Character Assets',
    description:
        'Search character_assets by multilingual name, game and category, '
        'or browse local favorites. Returns stable resource_ref objects only. '
        'Use load_more to continue the same filters without repeating them.',
    parameters: toolboxObject(
      properties: {
        'mode': {
          'type': 'string',
          'enum': ['search', 'favorites'],
          'default': 'search',
        },
        'query': {'type': 'string', 'maxLength': 1000},
        ..._characterFilterProperties,
        'random': {'type': 'boolean'},
        'load_more': {'type': 'boolean'},
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 100},
      },
    ),
    executeWithControl: (_, params, signal, __) => _executeBrowse(
      {
        ...params,
        'source': GallerySourceId.characterAssets.key,
        'mode': params['mode'] ?? 'search',
      },
      signal,
      characterTool: true,
    ),
  );

  Future<AgentToolResult> _executeBrowse(
    Map<String, dynamic> params,
    AbortSignal? signal, {
    bool characterTool = false,
  }) async {
    if (!characterTool &&
        params.keys.any(_characterFilterProperties.containsKey)) {
      return agentToolError(
        'unsupported_filter',
        'Use browse_character_assets for game or category filters.',
      );
    }
    final source = _browseSource(params['source']);
    if (source == null) {
      return agentToolError('unknown_source', 'Unknown gallery source.');
    }
    final mode = params['mode'] as String;
    final capabilities = source.capabilities;
    if ((mode == 'ranking' && !capabilities.supportsRanking) ||
        (mode == 'favorites' && !capabilities.supportsFavorites)) {
      return agentToolError(
        'unsupported_mode',
        '${source.label} does not support $mode.',
      );
    }
    final query = GalleryTagQueryParser.parse(params['query'] as String? ?? '');
    if (source != GallerySourceId.characterAssets && !query.isValid) {
      return agentToolError(
        'too_many_query_tags',
        'Online gallery queries support at most $maxGallerySearchTags ordinary tags; received ${query.ordinaryTagCount}.',
      );
    }
    final feed = switch (mode) {
      'ranking' => GalleryFeedKind.ranking,
      'favorites' => GalleryFeedKind.favorites,
      _ => GalleryFeedKind.search,
    };
    if (params['random'] == true && !capabilities.supportsRandomFeed(feed)) {
      return agentToolError(
        'unsupported_random_feed',
        '${source.label} does not support random ${feed.name} results.',
      );
    }

    final continuing = params['load_more'] == true;
    final previous = continuing ? _history.page : null;
    if (continuing &&
        (previous == null ||
            previous.scope.source != source ||
            previous.scope.feed != feed ||
            !previous.matches(_ref.read(onlineGalleryNotifierProvider)))) {
      return _scopeChanged();
    }
    final _BrowseScope scope;
    try {
      scope = _BrowseScope(source, feed, params, previous?.scope);
    } on FormatException {
      return agentToolError('invalid_ranking_date', 'Invalid ranking date.');
    }
    if (continuing &&
        !scope.describes(_ref.read(onlineGalleryNotifierProvider))) {
      return _scopeChanged();
    }
    final limit = (params['limit'] as int? ?? previous?.limit ?? 30).clamp(
      1,
      100,
    );
    final revision = ++_history.revision;
    if (!continuing) _history.page = null;
    final notifier = _ref.read(onlineGalleryNotifierProvider.notifier);
    void abortGallery(String? reason) {
      if (revision == _history.revision) {
        notifier.cancelActiveRequests(
          reason: reason ?? 'Agent gallery tool cancelled',
          cancelDetails: true,
        );
      }
    }

    signal?.addListener(abortGallery);
    try {
      throwIfAborted(signal);
      return await notifier.runWithExplicitNetworkAccess(
        () => _loadPage(notifier, scope, previous, limit, revision, signal),
      );
    } finally {
      signal?.removeListener(abortGallery);
    }
  }

  Future<AgentToolResult> _loadPage(
    OnlineGalleryNotifier notifier,
    _BrowseScope scope,
    _BrowsePage? previous,
    int limit,
    int revision,
    AbortSignal? signal,
  ) async {
    final start = previous?.offset ?? 0;
    if (previous == null) {
      await _configureBrowse(notifier, scope, signal);
    } else {
      final current = _ref.read(onlineGalleryNotifierProvider);
      // The gallery accumulates pages, but a tool limit can split one page
      // across several responses. Drain the unread tail before fetching more.
      if (current.posts.length == start && current.hasMore) {
        await notifier.loadMore();
      }
    }
    int? previousCount;
    while (true) {
      throwIfAborted(signal);
      if (!_ref.mounted || revision != _history.revision) {
        return _scopeChanged();
      }
      final state = _ref.read(onlineGalleryNotifierProvider);
      if (!scope.describes(state) ||
          (previous != null && !previous.matches(state)) ||
          state.isLoading ||
          state.isLoadingMore) {
        return _scopeChanged();
      }
      final cache = state.randomEnabled
          ? state.randomSession.cache
          : state.currentCache;
      final errorCode = state.errorCode ?? cache.appendErrorCode;
      if (errorCode != null || state.error != null) {
        return agentToolError(
          errorCode?.name ?? 'gallery_error',
          state.error ?? 'Online gallery request failed.',
        );
      }
      final posts = state.posts;
      if (scope.random && previous == null && posts.length < limit) {
        if (!state.hasMore) {
          return agentToolError(
            'insufficient_random_matches',
            'Only ${posts.length} matching random items are available; $limit were requested.',
          );
        }
        if (previousCount != null && posts.length <= previousCount) {
          return agentToolError(
            'random_sampling_stalled',
            'The gallery could not make progress while sampling matching results.',
          );
        }
        previousCount = posts.length;
        await notifier.loadMore();
        continue;
      }
      final items = posts.skip(start).take(limit).toList(growable: false);
      if (items.any((item) => item.sourceId != scope.source)) {
        return _scopeChanged();
      }
      final end = start + items.length;
      final result = agentToolJsonResult({
        'ok': true,
        'source': scope.source.key,
        'mode': scope.feed.name,
        if (scope.source == GallerySourceId.quickTagCloud)
          'quick_tag_cloud': quickTagCloudFiltersJson(state),
        ...characterAssetsFiltersJson(state),
        'random': scope.random,
        'requested_limit': limit,
        'page': cache.pageForItemIndex(start) ?? state.page,
        'has_more': end < posts.length || state.hasMore,
        'total': cache.total,
        'items': [for (final item in items) _itemJson(item)],
      });
      _history.page = _BrowsePage(scope, state, limit, end);
      return result;
    }
  }

  DefinedAgentTool _searchCompatibility() => DefinedAgentTool(
    name: 'search_online_gallery',
    label: 'Search Online Gallery',
    description:
        'Compatibility search entry point; source defaults to danbooru when omitted. Use browse_online_gallery for all modes and filters.',
    parameters: toolboxObject(
      properties: {
        'source': {
          'type': 'string',
          'enum': agentGallerySources.map((value) => value.key).toList(),
          'description':
              'Defaults to danbooru when omitted; explicit valid values select their matching adapter.',
        },
        'query': {'type': 'string'},
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 100},
      },
      required: const ['query'],
    ),
    executeWithControl: (id, params, signal, onUpdate) =>
        _browse().execute(id, {...params, 'mode': 'search'}, signal, onUpdate),
  );

  DefinedAgentTool _detail() => DefinedAgentTool(
    name: 'get_online_gallery_detail',
    label: 'Get Online Gallery Detail',
    description:
        'Get a work directly by source and work_id without browsing first. '
        'Each image in media[] reports structured generation parameters in '
        'metadata and prompts in prompt, negative_prompt and character_prompts. '
        'Set include_raw_metadata to receive the original text in raw_metadata. '
        'This can add up to $_rawMetadataCharacterLimit Unicode code points per image.',
    parameters: toolboxObject(
      properties: {
        ..._identityProperties,
        'include_raw_metadata': {
          'type': 'boolean',
          'description':
              'Include raw_metadata and its truncation flag for each image. Defaults to false.',
        },
      },
      required: const ['source', 'work_id'],
    ),
    executeWithControl: (_, params, signal, __) =>
        _executeDetail(params, signal),
  );

  Future<AgentToolResult> _executeDetail(
    Map<String, dynamic> params,
    AbortSignal? signal,
  ) async {
    final source = _source(params['source']);
    if (source == null) {
      return agentToolError('unknown_source', 'Unknown gallery source.');
    }
    final identity = OnlineGalleryResourceIdentity(
      source: source,
      workId: params['work_id'] as String,
    );
    final notifier = _ref.read(onlineGalleryNotifierProvider.notifier);
    final lookupToken = CancelToken();
    GalleryItem? loadingItem;
    void abortDetail(String? reason) {
      lookupToken.cancel(reason);
      if (loadingItem case final item?) notifier.cancelDetail(item);
    }

    GalleryDetail? detail;
    signal?.addListener(abortDetail);
    try {
      throwIfAborted(signal);
      detail = await notifier.runWithExplicitNetworkAccess(() async {
        final item = await locateOnlineGalleryItem(
          identity,
          visibleItem: visibleOnlineGalleryItem(_ref, identity),
          adapter: _ref.read(onlineGallerySourceAdaptersProvider)[source]!,
          cancelToken: lookupToken,
        );
        throwIfAborted(signal);
        if (item == null) return null;
        loadingItem = item;
        return notifier.loadDetail(item);
      });
    } on GallerySourceException catch (error) {
      if (error.code != GallerySourceErrorCode.detailNotFound) rethrow;
    } finally {
      signal?.removeListener(abortDetail);
    }
    throwIfAborted(signal);
    if (detail == null || !identity.matches(detail.item)) {
      return agentToolError('not_found', 'The requested work was not found.');
    }
    return agentToolJsonResult(
      _detailJson(
        detail,
        includeRawMetadata: params['include_raw_metadata'] == true,
      ),
    );
  }

  DefinedAgentTool _toggleFavorite() => DefinedAgentTool(
    name: 'toggle_online_gallery_favorite',
    label: 'Toggle Online Gallery Favorite',
    description: 'Toggle the existing device-local favorite for a loaded work.',
    parameters: _favoriteSchema,
    executeFn: (_, params) async {
      if (params['source'] == GallerySourceId.characterAssets.key) {
        return agentToolError('unsupported', 'Character assets are read-only.');
      }
      final item = _find(params);
      if (item == null) {
        return agentToolError('not_loaded', 'Browse the work first.');
      }
      if (!item.sourceId.capabilities.supportsLocalFavorites) {
        return agentToolError(
          'unsupported',
          'This source has no local favorites.',
        );
      }
      final favorite = await _ref
          .read(onlineGalleryNotifierProvider.notifier)
          .toggleFavorite(item);
      return agentToolJsonResult({
        'ok': true,
        'source': item.sourceId.key,
        'work_id': item.sourceWorkId,
        'favorite': favorite,
      });
    },
  );

  Future<void> _configureBrowse(
    OnlineGalleryNotifier notifier,
    _BrowseScope scope,
    AbortSignal? signal,
  ) async {
    await notifier.runWithDeferredLoading(() async {
      // A prior random session belongs to its original query and source. Leave
      // it before configuring a new request so enabling random resamples.
      await notifier.setRandomEnabled(false);
      await notifier.setRatings(scope.ratings);
      await notifier.setFuzzySearchEnabled(scope.fuzzy);
      await notifier.setArtistHuntEnabled(_browseDefaults.artistHuntEnabled);
      // A ranking tab keeps its own source. Leave it before selecting a
      // catalog that has no ranking feed, or the tab will restore its source.
      if (scope.characterFilter != null) await notifier.switchToSearch();
      switch (scope.feed) {
        case GalleryFeedKind.ranking:
          await notifier.setPopularSource(scope.source);
          await notifier.switchToPopular();
          await notifier.setPopularScale(scope.rankingScale);
          await notifier.setPopularDate(scope.rankingDate);
          await notifier.setAiTagPopularPeriod(scope.aiTagPeriod);
          await notifier.searchPopular(
            query: scope.query,
            prompt: scope.prompt,
          );
        case GalleryFeedKind.favorites:
          await notifier.setFavoritesSource(scope.source);
          await notifier.switchToFavorites();
          await notifier.searchFavorites(scope.query);
        case GalleryFeedKind.search:
          await notifier.setSource(scope.source);
          await notifier.switchToSearch();
          await notifier.clearDateRange();
          await notifier.setAiTagTimeRange(scope.aiTagTimeRange);
          await notifier.searchWithPrompt(scope.query, prompt: scope.prompt);
      }
      if (scope.characterFilter case final filter?) {
        await notifier.setCharacterAssetsFilter(filter);
      }
      if (scope.random) await notifier.setRandomEnabled(true);
    });
    throwIfAborted(signal);
    await notifier.loadPosts(refresh: true);
  }

  GalleryItem? _find(Map<String, dynamic> params) {
    final source = _source(params['source']);
    if (source == null) return null;
    final identity = OnlineGalleryResourceIdentity(
      source: source,
      workId: params['work_id'] as String,
    );
    return visibleOnlineGalleryItem(_ref, identity);
  }
}

const _browseDefaults = OnlineGalleryState();

const _characterFilterProperties = <String, dynamic>{
  'game': {
    'type': 'string',
    'maxLength': 256,
    'description': 'character_assets game ID. Omit to search all games.',
  },
  'category': {
    'type': 'string',
    'maxLength': 256,
    'description': 'character_assets category ID. Omit for all categories.',
  },
};

AgentToolResult _scopeChanged() => agentToolError(
  'pagination_scope_changed',
  'The gallery or filters changed. Start a new browse without load_more.',
);

class _BrowseHistory {
  int revision = 0;
  _BrowsePage? page;
}

class _BrowsePage {
  _BrowsePage(this.scope, OnlineGalleryState state, this.limit, this.offset)
    : cacheKey = state.currentCacheKey,
      lastKey = offset == 0 ? null : state.posts[offset - 1].stableKey;

  final _BrowseScope scope;
  final String cacheKey;
  final int limit;
  final int offset;
  final String? lastKey;

  bool matches(OnlineGalleryState state) =>
      scope.describes(state) &&
      state.currentCacheKey == cacheKey &&
      state.posts.length >= offset &&
      (offset == 0 || state.posts[offset - 1].stableKey == lastKey);
}

class _BrowseScope {
  _BrowseScope(
    this.source,
    this.feed,
    Map<String, dynamic> params,
    _BrowseScope? previous,
  ) : query = (params['query'] as String? ?? previous?.query ?? '').trim(),
      characterFilter = source == GallerySourceId.characterAssets
          ? CharacterAssetsFilter(
              game:
                  (params['game'] as String? ??
                          previous?.characterFilter?.game ??
                          '')
                      .trim(),
              category:
                  (params['category'] as String? ??
                          previous?.characterFilter?.category ??
                          '')
                      .trim(),
            )
          : null,
      prompt = (params['prompt'] as String? ?? previous?.prompt ?? '').trim(),
      ratings = previous != null && !params.containsKey('ratings')
          ? previous.ratings
          : OnlineGalleryCommandService.normalizeRatings(
              toolboxStrings(params['ratings']).toSet(),
            ),
      fuzzy =
          params['fuzzy'] as bool? ??
          previous?.fuzzy ??
          _browseDefaults.fuzzySearchEnabled,
      random =
          params['random'] as bool? ??
          previous?.random ??
          _browseDefaults.randomEnabled,
      rankingScale = switch (params['ranking_scale']) {
        final String name when feed == GalleryFeedKind.ranking =>
          PopularScale.values.byName(name),
        _ => previous?.rankingScale ?? _browseDefaults.popularScale,
      },
      rankingDate = switch (params['ranking_date']) {
        final String date when feed == GalleryFeedKind.ranking =>
          DateTime.parse(date),
        _ => previous?.rankingDate ?? _browseDefaults.popularDate,
      },
      aiTagPeriod =
          params['ai_tag_period'] as String? ??
          previous?.aiTagPeriod ??
          _browseDefaults.aiTagPopularPeriod,
      aiTagTimeRange =
          params['ai_tag_time_range'] as String? ??
          previous?.aiTagTimeRange ??
          _browseDefaults.aiTagTimeRange;

  final GallerySourceId source;
  final GalleryFeedKind feed;
  final CharacterAssetsFilter? characterFilter;
  final String query;
  final String prompt;
  final Set<String> ratings;
  final bool fuzzy;
  final bool random;
  final PopularScale rankingScale;
  final DateTime? rankingDate;
  final String aiTagPeriod;
  final String aiTagTimeRange;

  bool describes(OnlineGalleryState state) =>
      state.activeSourceId == source &&
      state.activeFeedKind == feed &&
      state.activeCharacterAssetsFilter == characterFilter &&
      state.randomEnabled == random &&
      state.fuzzySearchEnabled == fuzzy &&
      state.artistHuntEnabled == _browseDefaults.artistHuntEnabled &&
      OnlineGalleryCommandService.setEquals(state.selectedRatings, ratings) &&
      switch (feed) {
        GalleryFeedKind.search =>
          state.searchQuery == query &&
              state.promptQuery == prompt &&
              state.aiTagTimeRange == aiTagTimeRange &&
              state.dateRangeStart == _browseDefaults.dateRangeStart &&
              state.dateRangeEnd == _browseDefaults.dateRangeEnd,
        GalleryFeedKind.ranking =>
          state.popularQuery == query &&
              state.popularPromptQuery == prompt &&
              state.popularScale == rankingScale &&
              state.popularDate == rankingDate &&
              state.aiTagPopularPeriod == aiTagPeriod,
        GalleryFeedKind.favorites => state.favoriteSearchQuery == query,
      };
}

GallerySourceId? _browseSource(dynamic value) =>
    value == null ? GallerySourceId.danbooru : _source(value);

GallerySourceId? _source(dynamic value) =>
    agentGallerySources.where((source) => source.key == value).firstOrNull;

Map<String, dynamic> _capabilitiesJson(GallerySourceId source) {
  final value = source.capabilities;
  return {
    'source': source.key,
    'label': source.label,
    'search': value.supportsSearch,
    'fuzzy': value.supportsFuzzySearch,
    'date_range': value.supportsDateRange,
    'ratings': value.supportsRatings,
    'prompt_query': value.supportsPromptQuery,
    'ranking': value.rankingKinds.map((kind) => kind.name).toList(),
    'favorites': value.supportsFavorites,
    'writable_remote_favorites': value.supportsWritableFavorites,
    'details': value.supportsDetails,
    'multiple_media': value.supportsMultipleMedia,
    'random_feeds': value.randomFeeds.map((feed) => feed.name).toList(),
    'tag_search': {
      'strategy': value.tagSearch.strategy.name,
      'max_query_tags': maxGallerySearchTags,
      'server_limits': {
        'anonymous': value.tagSearch.anonymousLimit,
        if (value.tagSearch.authenticatedLimit case final limit?)
          'authenticated': limit,
        if (value.tagSearch.goldLimit case final limit?) 'gold': limit,
        if (value.tagSearch.unlimitedFromLevel case final level?)
          'max_query_tags_from_account_level': level,
      },
      'residual_filtering':
          'Ordinary tags beyond the active server limit are evaluated by the client against returned item tags; the global query cap remains $maxGallerySearchTags.',
    },
  };
}

Map<String, dynamic> _itemJson(GalleryItem item) => {
  'source': item.sourceId.key,
  'work_id': item.sourceWorkId,
  'media_id': item.coverMediaId,
  'resource_ref': AgentChatResourceReferenceCodec.encodeJsonMap(
    OnlineGalleryResourceIdentity.coverOf(item).toReference(
      display: {
        'source_label': item.sourceId.label,
        if (item.title?.trim().isNotEmpty == true) 'title': item.title!.trim(),
        if (item.author?.trim().isNotEmpty == true)
          'author': item.author!.trim(),
      },
    ),
  ),
  'title': item.title,
  'author': item.author,
  'rating': item.rating,
  'width': item.width,
  'height': item.height,
  'media_count': item.mediaCount,
  'tags': item.tags,
};

Map<String, dynamic> _detailJson(
  GalleryDetail detail, {
  required bool includeRawMetadata,
}) => {
  'ok': true,
  'item': _itemJson(detail.item),
  'prompt': detail.prompt,
  'negative_prompt': detail.negativePrompt,
  'description': detail.description,
  'tags': detail.rawTags,
  'character_prompts': [
    for (final character in detail.characterPrompts) _characterJson(character),
  ],
  'contributors': [
    for (final contributor in detail.contributors)
      {'name': contributor.name, 'role': contributor.role},
  ],
  'media': [
    for (final media in detail.media)
      _mediaJson(
        media,
        source: detail.item.sourceId,
        workId: detail.item.sourceWorkId,
        title: detail.item.title,
        includeRawMetadata: includeRawMetadata,
      ),
  ],
};

Map<String, dynamic> _characterJson(GalleryCharacterPrompt character) => {
  'label': character.label,
  'prompt': character.prompt,
  'negative_prompt': character.negativePrompt,
};

Map<String, dynamic> _mediaJson(
  GalleryMedia media, {
  required GallerySourceId source,
  required String workId,
  required bool includeRawMetadata,
  String? title,
}) => {
  'media_id': media.id,
  'resource_ref': AgentChatResourceReferenceCodec.encodeJsonMap(
    OnlineGalleryResourceIdentity(
      source: source,
      workId: workId,
      mediaId: media.id,
    ).toReference(
      display: {
        'source_label': source.label,
        if (title?.trim().isNotEmpty == true) 'title': title!.trim(),
      },
    ),
  ),
  'width': media.width,
  'height': media.height,
  'mime_type': media.mimeType,
  'media_type': media.mediaType,
  'prompt': media.prompt,
  'negative_prompt': media.negativePrompt,
  'metadata': media.generationParametersFor(source),
  if (media.metadataFormat != null) 'metadata_format': media.metadataFormat,
  if (media.metadataError != null) 'metadata_error': media.metadataError,
  'character_prompts': [
    for (final character in media.characterPrompts)
      {
        ..._characterJson(character),
        if (character.hasCustomPosition) ...{
          'position_x': character.positionX,
          'position_y': character.positionY,
        },
      },
  ],
  if (includeRawMetadata) ..._rawMetadataJson(media.rawMetadata),
};

const _rawMetadataCharacterLimit = 8000;

Map<String, dynamic> _rawMetadataJson(String? raw) {
  final text = raw == null
      ? null
      : String.fromCharCodes(raw.runes.take(_rawMetadataCharacterLimit));
  return {'raw_metadata': text, 'raw_metadata_truncated': text != raw};
}

final _identityProperties = <String, dynamic>{
  'source': {
    'type': 'string',
    'enum': agentGallerySources.map((value) => value.key).toList(),
  },
  'work_id': {'type': 'string'},
};

final _favoriteSchema = toolboxObject(
  properties: {
    ..._identityProperties,
    'source': {
      'type': 'string',
      'enum': [
        for (final source in agentGallerySources)
          if (source != GallerySourceId.characterAssets) source.key,
      ],
    },
  },
  required: const ['source', 'work_id'],
);
