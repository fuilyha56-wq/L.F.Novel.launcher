import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../../core/cache/online_gallery_character_assets.dart';
import '../../../models/online_gallery/character_assets_catalog.dart';
import '../../../models/online_gallery/gallery_item.dart';
import '../../../models/online_gallery/gallery_source.dart';
import '../../../services/online_gallery/online_gallery_query.dart';
import 'character_assets_catalog_loader.dart';
import 'gallery_random_sampler.dart';
import 'gallery_source_adapter.dart';

export '../../../models/online_gallery/character_assets_catalog.dart'
    show CharacterAssetsCatalog, CharacterAssetsFilter;

class CharacterAssetsGallerySourceAdapter extends GallerySourceAdapter {
  CharacterAssetsGallerySourceAdapter({required Dio dio})
    : _dio = dio,
      _loader = CharacterAssetsCatalogLoader(dio);

  final Dio _dio;
  final CharacterAssetsCatalogLoader _loader;

  @override
  GallerySourceId get sourceId => GallerySourceId.characterAssets;

  CharacterAssetsCatalog? get currentCatalog => _loader.current;

  Future<CharacterAssetsCatalog> getCatalog({
    bool forceRefresh = false,
    CancelToken? cancelToken,
  }) => _loader.load(forceRefresh: forceRefresh, cancelToken: cancelToken);

  void invalidateCatalog() => _loader.invalidate();

  Future<List<CharacterAssetEntry>> _matching(
    String query,
    CharacterAssetsFilter? filter,
    Set<String> blacklist,
    CancelToken? token,
  ) async {
    final entries = (await getCatalog(cancelToken: token)).entries;
    CharacterAssetTransport.checkCancelled(token);
    final selection = filter ?? const CharacterAssetsFilter();
    final terms = OnlineGalleryQuery.favoriteSearchTerms(query);
    if (!selection.isActive && terms.isEmpty && blacklist.isEmpty) {
      return entries;
    }
    final excluded = blacklist
        .map(const OnlineGalleryQuery().normalizePolicyTag)
        .whereType<String>()
        .toSet();
    return entries
        .where((entry) {
          return selection.accepts(entry.game, entry.category) &&
              CharacterAssetsFilter.matchesText(
                entry.searchText,
                terms,
                excluded,
              );
        })
        .toList(growable: false);
  }

  @override
  Future<GalleryPage> search(
    GallerySearchRequest request, {
    CancelToken? cancelToken,
  }) async {
    final entries = await _matching(
      request.query,
      request.characterAssetsFilter,
      request.blacklistTags,
      cancelToken,
    );
    final page = galleryCursorPage(request.cursor);
    final count = max(1, request.pageSize);
    final offset = page > entries.length ? entries.length : (page - 1) * count;
    return _page(
      entries.skip(offset).take(count),
      total: entries.length,
      offset: offset,
      cursor: '$page',
      nextCursor: '${page + 1}',
    );
  }

  @override
  Future<GalleryPage> random(
    GalleryRandomRequest request, {
    CancelToken? cancelToken,
  }) async {
    // Favorites are sampled from the local repository by the gallery provider.
    if (request is! GalleryRandomSearchRequest) {
      return super.random(request, cancelToken: cancelToken);
    }
    final entries = await _matching(
      request.query,
      request.characterAssetsFilter,
      request.blacklistTags,
      cancelToken,
    );
    final parts = request.cursor?.split(':');
    final seed =
        (parts?.length == 2 ? int.tryParse(parts!.first) : null) ??
        randomGenerator.nextInt(0x7fffffff);
    final offset = (parts?.length == 2 ? int.tryParse(parts!.last) : null) ?? 0;
    final start = offset.clamp(0, entries.length);
    final slice = GalleryRandomSampler().permutationSlice(
      entries,
      seed: seed,
      offset: start,
      count: max(1, request.pageSize),
    );
    return _page(
      slice,
      total: entries.length,
      offset: start,
      cursor: '$seed:$start',
      nextCursor: '$seed:${start + slice.length}',
    );
  }

  GalleryPage _page(
    Iterable<CharacterAssetEntry> entries, {
    required int total,
    required int offset,
    required String cursor,
    required String nextCursor,
  }) {
    final items = entries
        .map((entry) => entry.toItem())
        .toList(growable: false);
    final hasMore = offset + items.length < total;
    return GalleryPage(
      items: items,
      cursor: cursor,
      nextCursor: hasMore ? nextCursor : null,
      hasMore: hasMore,
      total: total,
      rawItemCount: items.length,
      rawPageIdentity: const OnlineGalleryQuery().rawPageIdentity(items),
    );
  }

  @override
  Future<GalleryDetail> detail(
    GalleryItem item, {
    CancelToken? cancelToken,
  }) async {
    CharacterAssetTransport.checkCancelled(cancelToken);
    if (item.sourceId != sourceId) {
      throw GallerySourceException(
        GallerySourceErrorCode.detailNotFound,
        source: sourceId,
      );
    }
    var resolved = item;
    final cached = currentCatalog?.find(item.sourceWorkId);
    if (cached != null) {
      resolved = cached.toItem();
    } else if (!canDownloadOriginal(item)) {
      final catalog = await getCatalog(cancelToken: cancelToken);
      final entry = catalog.find(item.sourceWorkId);
      if (entry == null) {
        throw GallerySourceException(
          GallerySourceErrorCode.detailNotFound,
          source: sourceId,
        );
      }
      resolved = entry.toItem();
    }
    final data = resolved.rawSourceMetadata;
    return GalleryDetail(
      item: resolved,
      media: [resolved.cover],
      description: resolved.description,
      categoryPath: [
        if (data['game'] case final String game) game,
        if (data['category'] case final String category) category,
      ],
      sourceUrl: sourceId.baseUrl,
      rawSourceMetadata: data,
    );
  }

  static bool canDownloadOriginal(GalleryItem item) =>
      CharacterAssetEntry.imageFor(item) != null;

  Future<Uint8List> downloadOriginal(
    GalleryItem item, {
    CancelToken? cancelToken,
  }) => _download(item, false, cancelToken);

  Future<Uint8List> downloadThumbnail(
    GalleryItem item, {
    CancelToken? cancelToken,
  }) => _download(item, true, cancelToken);

  Future<Uint8List> _download(
    GalleryItem item,
    bool thumbnail,
    CancelToken? token,
  ) async {
    CharacterAssetTransport.checkCancelled(token);
    var resolved = item;
    if (item.sourceId == sourceId && item.fileSize == null) {
      resolved = (await detail(item, cancelToken: token)).item;
    }
    final image = CharacterAssetEntry.imageFor(resolved, thumbnail: thumbnail);
    if (image == null) {
      throw GallerySourceException(
        GallerySourceErrorCode.imageUnavailable,
        source: sourceId,
      );
    }
    try {
      return await image.download(_dio, cancelToken: token);
    } on DioException catch (error) {
      if (CancelToken.isCancel(error)) rethrow;
      throw mapGalleryDioException(error, sourceId);
    } on Exception catch (error) {
      throw GallerySourceException(
        GallerySourceErrorCode.imageUnavailable,
        source: sourceId,
        cause: error,
      );
    }
  }
}
