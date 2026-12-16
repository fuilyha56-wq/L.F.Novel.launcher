import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/datasources/remote/danbooru_api_service.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/character_assets_gallery_source_adapter.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/gallery_source_adapter.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/quick_tag_cloud_gallery_source_adapter.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_item.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/models/online_gallery/lfn_discovery_filter.dart';
import 'package:lfn_launcher/data/repositories/online_gallery_local_favorites_repository.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_active_filters.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_local_favorites_provider.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_provider.dart';
import 'package:lfn_launcher/presentation/providers/quick_tag_cloud_gallery_provider.dart';

void main() {
  test('browsing session restores choices but resets viewport position', () {
    const base = OnlineGalleryState(
      viewMode: GalleryViewMode.popular,
      sourceId: GallerySourceId.gelbooru,
      popularSourceId: GallerySourceId.aiTag,
      favoritesSourceId: GallerySourceId.gelbooru,
      searchQuery: '1girl sky',
      promptQuery: 'artist:foo',
      popularQuery: 'landscape',
      popularPromptQuery: 'cinematic',
      fuzzySearchEnabled: true,
      selectedRatings: {'g', 's'},
      popularScale: PopularScale.month,
      aiTagTimeRange: 'month',
      aiTagPopularPeriod: '2026-02',
      quickTagCloudFilterKey:
          'book%2Fone|%E4%BA%BA%E7%89%A9/%25|update%2F1|recent|withoutImages|true|false|false',
      randomEnabled: true,
      randomSession: RandomGallerySession(
        cache: ModeCache(
          scrollOffset: 512,
          anchorStableKey: 'ai_tag:88',
          anchorLocalOffset: 12,
        ),
      ),
      artistHuntEnabled: true,
    );
    final state = base.updateCurrentCache(
      const ModeCache(
        page: 7,
        scrollOffset: 2048,
        anchorStableKey: 'ai_tag:42',
        anchorLocalOffset: 16,
      ),
    );

    final restored = decodeOnlineGalleryBrowsingSession(
      encodeOnlineGalleryBrowsingSession(state),
    );

    expect(restored.viewMode, GalleryViewMode.popular);
    expect(restored.sourceId, GallerySourceId.gelbooru);
    expect(restored.popularSourceId, GallerySourceId.aiTag);
    expect(restored.favoritesSourceId, GallerySourceId.gelbooru);
    expect(restored.searchQuery, '1girl sky');
    expect(restored.promptQuery, 'artist:foo');
    expect(restored.popularQuery, 'landscape');
    expect(restored.popularPromptQuery, 'cinematic');
    expect(restored.fuzzySearchEnabled, isTrue);
    expect(restored.selectedRatings, {'g', 's'});
    expect(restored.popularScale, PopularScale.month);
    expect(restored.aiTagTimeRange, 'month');
    expect(restored.aiTagPopularPeriod, '2026-02');
    expect(
      restored.quickTagCloudFilterKey,
      'book%2Fone|%E4%BA%BA%E7%89%A9/%25|update%2F1|recent|withoutImages|true|false|false',
    );
    expect(restored.randomEnabled, isTrue);
    expect(restored.artistHuntEnabled, isTrue);
    expect(restored.currentCache.page, 1);
    expect(restored.currentCache.nextCursor, '1');
    expect(restored.currentCache.scrollOffset, 0);
    expect(restored.currentCache.anchorStableKey, isNull);
    expect(restored.randomSession.cache.scrollOffset, 0);
    final encoded = encodeOnlineGalleryBrowsingSession(state);
    expect(encoded, isNot(contains('positions')));
    expect(encoded, isNot(contains('randomPosition')));
  });

  test('legacy favorite position is ignored', () {
    final restored = decodeOnlineGalleryBrowsingSession(
      jsonEncode({
        'version': 1,
        'viewMode': 'favorites',
        'favoritesSourceId': 'gelbooru',
        'favoritesScope': 'remote',
        'positions': {
          'favorites:gelbooru:remote||egqs|codex:|blacklist:0': {
            'page': 4,
            'offset': 96,
          },
        },
      }),
    );

    expect(restored.viewMode, GalleryViewMode.favorites);
    expect(restored.currentCache.page, 1);
    expect(restored.currentCache.scrollOffset, 0);
    expect(
      encodeOnlineGalleryBrowsingSession(restored),
      isNot(contains('favoritesScope')),
    );
  });

  test('all legacy favorite positions are ignored', () {
    final restored = decodeOnlineGalleryBrowsingSession(
      jsonEncode({
        'version': 1,
        'viewMode': 'favorites',
        'favoritesSourceId': 'danbooru',
        'favoritesScope': 'remote',
        'positions': {
          'favorites:danbooru:local||egqs|codex:|blacklist:0': {
            'page': 2,
            'offset': 20,
          },
          'favorites:danbooru:remote||egqs|codex:|blacklist:0': {
            'page': 8,
            'offset': 80,
          },
        },
      }),
    );

    expect(restored.currentCache.page, 1);
    expect(restored.currentCache.scrollOffset, 0);
  });

  test('invalid or obsolete session safely falls back to defaults', () {
    expect(
      decodeOnlineGalleryBrowsingSession('{"version":99}').viewMode,
      GalleryViewMode.search,
    );
    expect(
      decodeOnlineGalleryBrowsingSession('not json').sourceId,
      GallerySourceId.danbooru,
    );
    expect(
      decodeOnlineGalleryBrowsingSession(
        '{"version":1,"quickTagCloudFilterKey":"invalid"}',
      ).quickTagCloudFilterKey,
      'suozhang|||catalog|all|false|false|false',
    );
  });

  test('legacy persisted page always reloads from page one', () async {
    final storage = _MemoryStorage();
    await storage.setSetting(
      StorageKeys.onlineGalleryBrowsingSessionV1,
      jsonEncode({
        'version': 2,
        'searchQuery': 'restored',
        'positions': {
          'search:danbooru|restored|egqs|blacklist:0': {
            'page': 19,
            'scrollOffset': 12000,
          },
        },
      }),
    );
    final adapter = _CursorAdapter(
      GallerySourceId.danbooru,
      returnsItems: true,
    );
    final container = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        onlineGallerySourceAdaptersProvider.overrideWithValue({
          for (final source in GallerySourceId.values)
            source: source == GallerySourceId.danbooru
                ? adapter
                : _CursorAdapter(source),
        }),
      ],
    );
    addTearDown(container.dispose);

    final notifier = container.read(onlineGalleryNotifierProvider.notifier);
    await notifier.loadPosts();

    final restored = container.read(onlineGalleryNotifierProvider);
    expect(adapter.lastSearchCursor, '1');
    expect(restored.currentCache.page, 1);
    expect(restored.currentCache.scrollOffset, 0);
  });

  test(
    'restores the complete QuickTagCloud filter before first load',
    () async {
      final storage = _MemoryStorage();
      const filter = QuickTagCloudGalleryQuery(
        codexId: 'book/one',
        categoryPath: ['人物', '%'],
        updateFilterId: 'update/1',
        scope: QuickTagCloudBrowseScope.recent,
        mediaFilter: QuickTagCloudMediaFilter.withoutImages,
      );
      await storage.setSetting(
        StorageKeys.onlineGalleryBrowsingSessionV1,
        encodeOnlineGalleryBrowsingSession(
          OnlineGalleryState(
            sourceId: GallerySourceId.quickTagCloud,
            quickTagCloudFilterKey: filter.stableKey,
          ),
        ),
      );
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWithValue(storage),
          onlineGallerySourceAdaptersProvider.overrideWithValue({
            for (final source in GallerySourceId.values)
              source: _CursorAdapter(source),
          }),
        ],
      );
      addTearDown(container.dispose);

      await container.read(onlineGalleryNotifierProvider.notifier).loadPosts();

      final restored = container.read(quickTagCloudFilterProvider);
      expect(restored.codexId, 'book/one');
      expect(restored.categoryPath, ['人物', '%']);
      expect(restored.updateFilterId, 'update/1');
      expect(restored.scope, QuickTagCloudBrowseScope.recent);
      expect(restored.mediaFilter, QuickTagCloudMediaFilter.withoutImages);
    },
  );

  test('favorite caches never leak across sources or queries', () {
    const aiItem = GalleryItem(
      id: 1,
      sourceId: GallerySourceId.aiTag,
      workId: 'ai-1',
    );
    var state = const OnlineGalleryState(
      viewMode: GalleryViewMode.favorites,
      favoritesSourceId: GallerySourceId.aiTag,
    );
    state = state.updateFavoritesCache(
      GallerySourceId.aiTag,
      const ModeCache(posts: [aiItem], hasMore: false),
    );

    expect(state.favoritesCacheFor(GallerySourceId.aiTag).posts, [aiItem]);
    expect(state.favoritesCacheFor(GallerySourceId.danbooru).posts, isEmpty);
    expect(state.favoritesCacheFor(GallerySourceId.gelbooru).posts, isEmpty);

    state = state.copyWith(favoriteSearchQuery: 'different query');
    expect(state.favoritesCacheFor(GallerySourceId.aiTag).posts, isEmpty);
  });

  test('mode changes keep the currently selected source', () async {
    final storage = _MemoryStorage();
    final container = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        onlineGallerySourceAdaptersProvider.overrideWithValue({
          for (final source in GallerySourceId.values)
            source: _CursorAdapter(source),
        }),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(onlineGalleryNotifierProvider.notifier);

    await notifier.setSource(GallerySourceId.aiTag);
    var state = container.read(onlineGalleryNotifierProvider);
    expect(state.sourceId, GallerySourceId.aiTag);
    expect(state.popularSourceId, GallerySourceId.aiTag);
    expect(state.favoritesSourceId, GallerySourceId.aiTag);

    await notifier.switchToPopular();
    state = container.read(onlineGalleryNotifierProvider);
    expect(state.viewMode, GalleryViewMode.popular);
    expect(state.activeSourceId, GallerySourceId.aiTag);

    await notifier.switchToSearch();
    state = container.read(onlineGalleryNotifierProvider);
    expect(state.viewMode, GalleryViewMode.search);
    expect(state.activeSourceId, GallerySourceId.aiTag);
  });

  test('popular mode does not silently change an unsupported source', () async {
    final storage = _MemoryStorage();
    final container = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        onlineGallerySourceAdaptersProvider.overrideWithValue({
          for (final source in GallerySourceId.values)
            source: _CursorAdapter(source),
        }),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(onlineGalleryNotifierProvider.notifier);

    await notifier.setSource(GallerySourceId.gelbooru);
    await notifier.switchToPopular();

    final state = container.read(onlineGalleryNotifierProvider);
    expect(state.viewMode, GalleryViewMode.search);
    expect(state.activeSourceId, GallerySourceId.gelbooru);
  });

  test(
    'empty catalog refresh and local favorites share the asset filter',
    () async {
      final assets = _EmptyAssets();
      final favorites = _LocalFavorites();
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWithValue(_MemoryStorage()),
          characterAssetsGallerySourceAdapterProvider.overrideWithValue(assets),
          onlineGalleryLocalFavoritesProvider.overrideWith(() => favorites),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(onlineGalleryNotifierProvider.notifier);
      const filter = CharacterAssetsFilter(game: 'game', category: 'portrait');
      await notifier.setSource(GallerySourceId.characterAssets);
      await notifier.setCharacterAssetsFilter(filter);
      expect(container.read(onlineGalleryNotifierProvider).hasMore, isFalse);
      expect(assets.invalidations, 0);
      await notifier.refreshWithDraft(query: 'blue', prompt: 'ignored');
      expect(assets.invalidations, 1);
      expect(assets.requests.last.query, 'blue');
      expect(assets.requests.last.characterAssetsFilter, filter);
      await notifier.switchToFavorites();
      await notifier.searchFavorites('蓝');
      final count = favorites.queries.length;
      expect(favorites.queries.last.searchText, '蓝');
      expect(favorites.queries.last.characterAssetsFilter, filter);
      await notifier.setRandomEnabled(true);
      expect(favorites.queries, hasLength(count + 1));
      expect(favorites.queries.last.searchText, '蓝');
      expect(favorites.queries.last.characterAssetsFilter, filter);
      expect(favorites.queries.last.ratings, isEmpty);
      await notifier.setFavoritesSource(GallerySourceId.aiTag, draftQuery: '');
      expect(
        container.read(onlineGalleryNotifierProvider).randomEnabled,
        isFalse,
      );
      expect(favorites.queries.last.characterAssetsFilter, isNull);
    },
  );

  test(
    'character assets preserve free text, filters and paging scope',
    () async {
      final adapter = _PagedAdapter(GallerySourceId.characterAssets);
      final container = _galleryWith(adapter);
      final notifier = container.read(onlineGalleryNotifierProvider.notifier);
      const text = 'Zelda A B C D E F 作者:春日 -red';
      const filter = CharacterAssetsFilter(game: 'game/a', category: 'art|A');
      await notifier.setSource(adapter.sourceId, draftQuery: text);
      await notifier.setCharacterAssetsFilter(filter);
      await notifier.loadMore();
      expect(adapter.requests.map((r) => r.cursor), ['1', '1', '2']);
      expect(adapter.requests.last.query, text);
      expect(adapter.requests.last.characterAssetsFilter, filter);
      expect(adapter.requests.last.lfnFilter, isNull);
      final state = container.read(onlineGalleryNotifierProvider);
      expect(state.posts.map((item) => item.id), [1, 2]);
      expect(state.hasMore, isFalse);
      final restored = decodeOnlineGalleryBrowsingSession(
        encodeOnlineGalleryBrowsingSession(state),
      );
      expect(restored.characterAssetsFilter, filter);
      expect(restored.posts, isEmpty);
      expect(restored.currentCacheKey, state.currentCacheKey);
      expect(
        state.copyWith(selectedRatings: {'g'}).currentCacheKey,
        state.currentCacheKey,
      );
      await notifier.switchToPopular();
      expect(
        container.read(onlineGalleryNotifierProvider).viewMode,
        GalleryViewMode.search,
      );
      await notifier.setRandomEnabled(true);
      expect(adapter.randomRequest?.query, text);
      expect(adapter.randomRequest?.characterAssetsFilter, filter);
      expect(container.read(onlineGalleryNotifierProvider).hasMore, isFalse);
      await notifier.setRandomEnabled(false);
      await notifier.resetSourceFilters(only: OnlineGalleryFilter.category);
      expect(adapter.requests.last.cursor, '1');
      expect(
        adapter.requests.last.characterAssetsFilter,
        filter.copyWith(category: ''),
      );
      expect(adapter.requests.last.query, text);
      await notifier.resetSourceFilters();
      expect(
        adapter.requests.last.characterAssetsFilter,
        const CharacterAssetsFilter(),
      );
      expect(adapter.requests.last.query, isEmpty);
      await notifier.setSource(GallerySourceId.safebooru);
      final other = container.read(onlineGalleryNotifierProvider);
      expect(other.activeCharacterAssetsFilter, isNull);
      expect(other.posts, isEmpty);
      await notifier.setCharacterAssetsFilter(filter);
      expect(
        container.read(onlineGalleryNotifierProvider).currentCacheKey,
        other.currentCacheKey,
      );
    },
  );

  test(
    'discovery reseeds only new searches, not appends or page jumps',
    () async {
      final adapter = _PagedAdapter(GallerySourceId.lfn);
      final container = _galleryWith(adapter);
      final notifier = container.read(onlineGalleryNotifierProvider.notifier);
      const text = 'Z A C D E F G user:name -blue';
      await notifier.setSource(adapter.sourceId, draftQuery: text);
      final first = adapter.requests.single;
      expect(first.query, text);
      expect(first.characterAssetsFilter, isNull);
      expect(first.lfnFilter!.seed, isNotEmpty);
      const filter = LfnDiscoveryFilter(tags: ['sky'], rating: 'general');
      await notifier.applyLfnFilter(filter, query: text);
      final seed = adapter.requests.last.lfnFilter!.seed;
      expect(seed, isNot(first.lfnFilter!.seed));
      expect(adapter.requests.last.lfnFilter!.tags, ['sky']);
      await notifier.goToPage(2);
      expect(adapter.requests.last.cursor, '2');
      expect(adapter.requests.last.lfnFilter!.seed, seed);
      expect(container.read(onlineGalleryNotifierProvider).page, 2);
      await notifier.refreshWithDraft(query: text, prompt: 'ignored');
      expect(adapter.requests.last.cursor, '1');
      expect(adapter.requests.last.lfnFilter!.seed, isNot(seed));
      expect(adapter.requests.last.lfnFilter!.rating, 'general');
      final state = container.read(onlineGalleryNotifierProvider);
      expect(
        state.caches.keys.where((k) => k.startsWith('search:lfn:')),
        hasLength(1),
      );
      expect(state.resetLfn('new-owner').lfnFilter, const LfnDiscoveryFilter());
      expect(state.resetLfn('new-owner').posts, isEmpty);
      expect(
        state.copyWith(viewMode: GalleryViewMode.favorites).activeLfnFilter,
        isNull,
      );
      expect(
        encodeOnlineGalleryBrowsingSession(state),
        isNot(contains(state.lfnFilter.seed)),
      );
    },
  );

  test(
    'source reset keeps global ratings and unrelated filter settings',
    () async {
      final adapter = _PagedAdapter(GallerySourceId.danbooru);
      final container = _galleryWith(adapter);
      final notifier = container.read(onlineGalleryNotifierProvider.notifier);
      await notifier.setRatings({'g'});
      await notifier.setDateRange(DateTime(2025), null);
      await notifier.setFuzzySearchEnabled(true);
      final count = adapter.requests.length;
      await notifier.resetSourceFilters();
      expect(adapter.requests, hasLength(count + 1));
      final reset = container.read(onlineGalleryNotifierProvider);
      expect(reset.selectedRatings, {'g'});
      expect(reset.activeFilters, isEmpty);
      expect(reset.dateRangeStart, isNull);
      expect(reset.fuzzySearchEnabled, isFalse);
      final ai = reset.copyWith(
        sourceId: GallerySourceId.aiTag,
        artistHuntEnabled: true,
        aiTagTimeRange: 'older',
        promptQuery: 'night',
        fuzzySearchEnabled: true,
        dateRangeStart: DateTime(2025),
      );
      expect(ai.activeFilters, {
        OnlineGalleryFilter.aiTime,
        OnlineGalleryFilter.prompt,
        OnlineGalleryFilter.artistHunt,
      });
    },
  );

  test(
    'codex resets browsing filters without changing content access',
    () async {
      final adapter = _PagedAdapter(GallerySourceId.quickTagCloud);
      final container = _galleryWith(adapter);
      final notifier = container.read(onlineGalleryNotifierProvider.notifier);
      final filter = container.read(quickTagCloudFilterProvider.notifier);
      await filter.initializeContentAccess();
      filter.selectCodex('book');
      filter.selectCategory(['page']);
      filter.selectScope(QuickTagCloudBrowseScope.recent);
      filter.selectUpdateFilter('batch');
      filter.selectMediaFilter(QuickTagCloudMediaFilter.withImages);
      final before = container.read(quickTagCloudFilterProvider);
      await notifier.setSource(adapter.sourceId);
      final search = container.read(onlineGalleryNotifierProvider);
      expect(search.activeFilters, {
        OnlineGalleryFilter.codex,
        OnlineGalleryFilter.codexCategory,
        OnlineGalleryFilter.codexScope,
        OnlineGalleryFilter.codexUpdate,
        OnlineGalleryFilter.codexMedia,
      });
      expect(
        search.copyWith(viewMode: GalleryViewMode.favorites).activeFilters,
        {
          OnlineGalleryFilter.codex,
          OnlineGalleryFilter.codexCategory,
          OnlineGalleryFilter.codexMedia,
        },
      );
      final requests = adapter.requests.length;
      await notifier.resetSourceFilters();
      final after = container.read(quickTagCloudFilterProvider);
      expect(after.codexId, 'all');
      expect(after.allowNsfw, before.allowNsfw);
      expect(after.allowR18g, before.allowR18g);
      expect(
        container.read(onlineGalleryNotifierProvider).activeFilters,
        isEmpty,
      );
      expect(adapter.requests, hasLength(requests + 1));
    },
  );

  test('notifier persists browsing intent but not location changes', () async {
    final storage = _MemoryStorage();
    final initial = const OnlineGalleryState(
      searchQuery: 'restored',
    ).updateCurrentCache(const ModeCache(page: 3, scrollOffset: 120));
    await storage.setSetting(
      StorageKeys.onlineGalleryBrowsingSessionV1,
      encodeOnlineGalleryBrowsingSession(initial),
    );
    final container = ProviderContainer(
      overrides: [localStorageServiceProvider.overrideWithValue(storage)],
    );
    addTearDown(container.dispose);

    final restored = container.read(onlineGalleryNotifierProvider);
    expect(restored.searchQuery, 'restored');
    expect(restored.currentCache.page, 1);

    container
        .read(onlineGalleryNotifierProvider.notifier)
        .saveScrollOffset(
          456,
          anchorStableKey: 'danbooru:9',
          anchorLocalOffset: 8,
        );
    await Future<void>.delayed(Duration.zero);

    final persisted = decodeOnlineGalleryBrowsingSession(
      storage.getSetting<String>(StorageKeys.onlineGalleryBrowsingSessionV1),
    );
    expect(persisted.currentCache.scrollOffset, 0);
    expect(persisted.currentCache.anchorStableKey, isNull);
    expect(persisted.currentCache.anchorLocalOffset, 0);
  });
}

ProviderContainer _galleryWith(_PagedAdapter adapter) {
  final container = ProviderContainer(
    overrides: [
      lfnSessionProvider.overrideWithValue(null),
      localStorageServiceProvider.overrideWithValue(_MemoryStorage()),
      onlineGallerySourceAdaptersProvider.overrideWithValue({
        for (final source in GallerySourceId.values)
          source: source == adapter.sourceId ? adapter : _CursorAdapter(source),
      }),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

class _EmptyAssets extends Fake implements CharacterAssetsGallerySourceAdapter {
  final requests = <GallerySearchRequest>[];
  int invalidations = 0;

  @override
  GallerySourceId get sourceId => GallerySourceId.characterAssets;

  @override
  void invalidateCatalog() => invalidations++;

  @override
  Future<GalleryPage> search(
    GallerySearchRequest request, {
    CancelToken? cancelToken,
  }) async {
    requests.add(request);
    return GalleryPage(
      items: const [],
      cursor: request.cursor,
      nextCursor: null,
      hasMore: false,
      total: 0,
    );
  }
}

class _LocalFavorites extends OnlineGalleryLocalFavoritesNotifier {
  final queries = <OnlineGalleryFavoriteQuery>[];

  @override
  OnlineGalleryLocalFavoritesState build() =>
      const OnlineGalleryLocalFavoritesState(isInitialized: true);

  @override
  OnlineGalleryFavoritePage query(OnlineGalleryFavoriteQuery query) {
    queries.add(query);
    return OnlineGalleryFavoritePage(
      records: const [],
      total: 0,
      offset: query.offset,
      limit: query.limit,
    );
  }
}

class _PagedAdapter extends GallerySourceAdapter {
  _PagedAdapter(this.sourceId);

  @override
  final GallerySourceId sourceId;
  final requests = <GallerySearchRequest>[];
  GalleryRandomSearchRequest? randomRequest;

  @override
  Future<GalleryPage> search(
    GallerySearchRequest request, {
    CancelToken? cancelToken,
  }) async {
    requests.add(request);
    final page = int.parse(request.cursor);
    return GalleryPage(
      items: [GalleryItem(id: page, sourceId: sourceId, workId: 'item-$page')],
      cursor: request.cursor,
      nextCursor: page == 1 ? '2' : null,
      hasMore: page == 1,
      rawItemCount: 1,
      total: 2,
    );
  }

  @override
  Future<GalleryPage> random(
    GalleryRandomRequest request, {
    CancelToken? cancelToken,
  }) async {
    randomRequest = request as GalleryRandomSearchRequest;
    return GalleryPage(
      items: [GalleryItem(id: 3, sourceId: sourceId, workId: 'item-3')],
      cursor: 'seed:0',
      nextCursor: null,
      hasMore: false,
      total: 1,
    );
  }
}

class _CursorAdapter extends GallerySourceAdapter {
  _CursorAdapter(this.sourceId, {this.returnsItems = false});

  @override
  final GallerySourceId sourceId;
  final bool returnsItems;

  String? lastSearchCursor;

  @override
  Future<GalleryPage> search(
    GallerySearchRequest request, {
    CancelToken? cancelToken,
  }) async {
    lastSearchCursor = request.cursor;
    return _emptyPage(request.cursor);
  }

  @override
  Future<GalleryPage> ranking(
    GalleryRankingRequest request, {
    CancelToken? cancelToken,
  }) async => _emptyPage(request.cursor);

  GalleryPage _emptyPage(String cursor) => GalleryPage(
    items: returnsItems
        ? [GalleryItem(id: int.tryParse(cursor) ?? 1, sourceId: sourceId)]
        : const [],
    cursor: cursor,
    nextCursor: null,
    hasMore: false,
  );
}

class _MemoryStorage extends LocalStorageService {
  final Map<String, Object?> _values = {};

  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (_values[key] ?? defaultValue) as T?;

  @override
  Future<void> setSetting<T>(String key, T value) async {
    _values[key] = value;
  }

  @override
  Future<void> deleteSetting(String key) async {
    _values.remove(key);
  }
}
