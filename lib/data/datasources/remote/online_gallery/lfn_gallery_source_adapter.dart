import 'dart:convert';

import 'package:dio/dio.dart';

import '../../../../core/lfn/lfn_model_migration.dart';
import '../../../models/online_gallery/gallery_item.dart';
import '../../../models/online_gallery/gallery_source.dart';
import '../../../models/online_gallery/lfn_discovery_filter.dart';
import '../../../models/online_gallery/lfn_gallery.dart';
import '../../../services/lfn/lfn_client.dart';
import '../../../services/online_gallery/lfn_gallery_access.dart';
import 'gallery_source_adapter.dart';
import 'lfn_activity_api.dart';

class LfnGallerySourceAdapter extends GallerySourceAdapter {
  LfnGallerySourceAdapter(this.access);
  // Fallback for direct adapter callers without a browsing session.
  late final String _fallbackSeed = const LfnDiscoveryFilter().reseed().seed;
  final LfnGalleryAccess Function() access;
  @override
  GallerySourceId get sourceId => GallerySourceId.lfn;

  @override
  Future<GalleryPage> search(
    GallerySearchRequest request, {
    CancelToken? cancelToken,
  }) => _guard(cancelToken, (a, token) async {
    final expected = a.scope;
    final page = galleryCursorPage(request.cursor);
    final activity = request.activity;
    if (activity != null) {
      final response = await LfnActivityApi(a).fetch(
        activity.campaigns,
        activity.campaign,
        token: token,
        page: page,
        period: activity.period,
        boardId: activity.boardId,
      );
      if (activity.key != response.header.key) throw const FormatException();
      return boardPage(a, response.board, page);
    }
    final filter =
        request.lfnFilter ?? const LfnDiscoveryFilter(sort: 'newest');
    if (filter.tags.length > LfnDiscoveryFilter.maxTags ||
        !LfnDiscoveryFilter.sorts.contains(filter.sort) ||
        !LfnDiscoveryFilter.categories.contains(filter.category)) {
      throw const FormatException('Invalid discovery filters');
    }
    final rating = filter.rating == 'all'
        ? a.policy.queryRating
        : filter.rating;
    if (filter.rating != 'all' && !a.policy.allows(rating)) {
      return GalleryPage(
        items: const [],
        cursor: '$page',
        nextCursor: null,
        hasMore: false,
        total: 0,
      );
    }
    final data = await a.client.get(
      '/api/gallery',
      query: {
        'page': page,
        'pageSize': 60,
        'sort': filter.sort,
        if (filter.sort == 'random')
          'seed': filter.seed.isEmpty ? _fallbackSeed : filter.seed,
        if (filter.category != 'all') 'category': filter.category,
        if (filter.tags.isNotEmpty) 'tags': filter.tags.join(','),
        // LFN accepts one exact rating or `all`; for a multi-selection keep
        // its native pagination/order, then apply the same filter as boards.
        'rating': rating,
        if (request.query.trim().isNotEmpty) 'q': request.query.trim(),
      },
      cancelToken: token,
    );
    a.check(expected, token);
    a.updateServerPolicy(data['policy'] as LfnJson);
    final result = _page(a, data, page, board: false);
    if (a.scope == expected) a.updateTagSuggestions(data['tags']);
    return result;
  });

  GalleryPage boardPage(LfnGalleryAccess a, LfnJson board, int page) =>
      _page(a, board, page, board: true);

  GalleryPage _page(
    LfnGalleryAccess a,
    LfnJson data,
    int requested, {
    required bool board,
  }) {
    final rows = (data[board ? 'rows' : 'items'] as List).cast<LfnJson>();
    final page = data['page'] as int;
    final count = data['pageCount'] as int;
    final total = data['total'] as int;
    if (page < 1 ||
        total < 0 ||
        count < 0 ||
        rows.length > (board ? 50 : 100)) {
      throw const FormatException();
    }
    final forward = page == requested && rows.isNotEmpty;
    final more = forward && page < count;
    final ids = <String>[];
    final items = <GalleryItem>[];
    for (final row in rows) {
      // Board rows can omit status; an explicit non-approved status is never public.
      final approved =
          row['status'] == 'approved' || (board && !row.containsKey('status'));
      final allowed =
          approved &&
          row['unavailable'] != true &&
          a.policy.allows(row['rating'] as String? ?? '');
      final id = board && !allowed
          ? 'slot:${row['rank']}'
          : row['id'] as String;
      ids.add(id);
      if (!forward || !board && !allowed) continue;
      if (!allowed) {
        items.add(
          GalleryItem(
            id: 0,
            sourceId: sourceId,
            site: 'lfn',
            workId: id,
            rating: null,
            cover: GalleryMedia.noImage,
            rank: row['rank'] as int,
            rawSourceMetadata: {
              'unavailable': true,
              'accessScope': a.scope,
              ..._ranking(row),
            },
          ),
        );
      } else {
        items.add(_item(a, row, board: board));
      }
    }
    return GalleryPage(
      items: items,
      cursor: '$page',
      nextCursor: more ? '${page + 1}' : null,
      hasMore: more,
      total: total,
      rawItemCount: ids.length,
      rawPageIdentity: jsonEncode(ids),
    );
  }

  // A generation size is not the published image size. Never combine axes
  // from different representations, generation parameters or a previous row.
  static (int, int) _publicDimensions(LfnJson row) {
    for (final (w, h) in const [
      ('imageWidth', 'imageHeight'),
      ('mediaWidth', 'mediaHeight'),
      ('width', 'height'),
    ]) {
      final width = _integer(row[w]);
      final height = _integer(row[h]);
      if (width != null && width > 0 && height != null && height > 0) {
        return (width, height);
      }
    }
    return (0, 0);
  }

  static int? _integer(Object? value) {
    if (value is! num || !value.isFinite) return null;
    final integer = value.toInt();
    return integer == value ? integer : null;
  }

  static String? _label(Object? value) {
    if (value is! String) return null;
    final label = value.trim();
    return label.isEmpty ? null : label;
  }

  LfnJson _stats(LfnJson row) => {
    if (row['score'] case final num score when score.isFinite) 'score': score,
    if (_integer(row['likes']) case final int likes when likes >= 0)
      'likes': likes,
  };

  LfnJson _ranking(LfnJson row) => {
    ..._stats(row),
    for (final key in [
      'rank',
      'imports',
      'rewardRank',
      'reward',
      'awardStatus',
      'consolation',
    ])
      if (row[key] is num || row[key] is String || row[key] is bool)
        key: row[key],
  };

  GalleryItem _item(
    LfnGalleryAccess a,
    LfnJson row, {
    bool board = false,
    GalleryItem? previous,
  }) {
    final id = row['id'] as String;
    final base = '${a.client.origin}${LfnGalleryAccess.path(id)}/image';
    final version = lfnPublicationVersion(row);
    final thumbnail =
        '$base?variant=thumbnail${version.isEmpty ? '' : '&v=${Uri.encodeComponent(version)}'}';
    final parametersLocked = row['parametersLocked'] == true;
    final download =
        '$base?variant=download${version.isEmpty ? '' : '&v=${Uri.encodeComponent(version)}'}${parametersLocked ? '&locked=1' : ''}';
    final (width, height) = _publicDimensions(row);
    final owner = _label(row['ownerName']);
    final rating = row['rating'] as String;
    final approvedDetail =
        previous != null && version.isNotEmpty && row['hasOriginal'] != false;
    final exportable = approvedDetail && a.policy.allows(rating);
    final metadata = <String, dynamic>{
      'origin': a.client.origin,
      'favoriteScope': a.favoriteScope,
      'accessScope': a.scope,
      'publicationVersion': version,
      'approvedDetail': approvedDetail,
      'hasOriginal': exportable,
      if (row['parametersLocked'] is bool)
        'parametersLocked': row['parametersLocked'],
      if (row['requireLikeForParameters'] is bool)
        'requireLikeForParameters': row['requireLikeForParameters'],
      'ownerName': ?owner,
      for (final key in ['status', 'source', 'promptMode', 'downloads', 'uses'])
        if (row[key] is String || row[key] is num) key: row[key],
      if (board) ..._ranking(row) else ..._stats(row),
      if (previous != null && previous.rank != null) ...{
        ..._ranking(previous.rawSourceMetadata),
        if (_integer(row['likes']) case final int likes when likes >= 0)
          'likes': likes,
      },
    };
    return GalleryItem(
      id: int.tryParse(id) ?? 0,
      workId: id,
      sourceId: sourceId,
      site: 'lfn',
      title: _label(row['title']),
      author: _label(row['authorName']) ?? owner,
      width: width,
      height: height,
      source: row['source'] as String? ?? '',
      rating: rating,
      createdAt: row['createdAt'] as String? ?? '',
      tags: (row['tags'] as List? ?? const []).whereType<String>().toList(
        growable: false,
      ),
      searchTerms: [?owner],
      favoriteCount: metadata['likes'] as int?,
      // GalleryItem.score is integral; keep fractional board scores verbatim
      // in the metadata rather than rounding a participant's score.
      score: _integer(metadata['score']),
      rank: board ? row['rank'] as int : previous?.rank,
      cover: GalleryMedia(
        id: id,
        width: width,
        height: height,
        previewUrl: thumbnail,
        displayUrl: download,
        downloadUrl: exportable ? download : '',
        mediaType: 'image',
        metadata: metadata,
      ),
      rawSourceMetadata: metadata,
    );
  }

  @override
  Future<GalleryDetail> detail(GalleryItem item, {CancelToken? cancelToken}) =>
      _guard(cancelToken, (a, token) async {
        if (!a.allows(item)) throw _missing;
        final current = await a.readPublished(item, token);
        if (token.isCancelled || !a.allows(item)) throw _missing;
        final updated = _item(a, current, previous: item);
        final mode = current['promptMode'];
        final published =
            current['parametersLocked'] == false &&
            (mode == 'full' || mode == 'partial');
        final params = published
            ? (current['parameters'] as LfnJson? ?? const <String, dynamic>{})
            : const <String, dynamic>{};
        final details = <String, dynamic>{
          ...updated.rawSourceMetadata,
          'parametersLocked': !published,
        };
        final media = GalleryMedia(
          id: updated.cover.id,
          width: updated.cover.width,
          height: updated.cover.height,
          previewUrl: updated.cover.previewUrl,
          displayUrl: updated.cover.displayUrl,
          downloadUrl: updated.cover.downloadUrl,
          mediaType: 'image',
          metadata: {
            ...details,
            if (published && mode == 'full') 'parameters': _parameters(params),
          },
        );
        return GalleryDetail(
          item: updated,
          media: [media],
          sourceUrl: updated.postUrl,
          prompt: published ? current['prompt'] as String? : null,
          negativePrompt: published
              ? current['negativePrompt'] as String?
              : null,
          characterPrompts: _characters(params, full: mode == 'full'),
          rawSourceMetadata: details,
        );
      });

  static const _missing = GallerySourceException(
    GallerySourceErrorCode.detailNotFound,
    source: GallerySourceId.lfn,
  );

  /// Rebuild cards, never a prompt snapshot. Removed or inaccessible works
  /// retain a removable reference. Transient failures remain retryable.
  Future<List<GalleryItem>> resolveFavorites(
    List<GalleryItem> refs,
    CancelToken token,
  ) => _guard(token, (a, t) async {
    final expected = a.scope;
    final result = <GalleryItem>[];
    for (var i = 0; i < refs.length; i += 4) {
      a.check(expected, t);
      result.addAll(
        await Future.wait(
          refs.skip(i).take(4).where(a.ownsReference).map((item) async {
            try {
              final row = await a.readPublished(item, t);
              return _item(a, row);
            } on LfnException catch (e) {
              if (e.status != 403 && e.status != 404 && e.status != 410) {
                rethrow;
              }
            }
            return lfnFavoriteReference(a.favoriteScope, item.sourceWorkId);
          }),
        ),
      );
    }
    a.check(expected, t);
    return result;
  });

  LfnJson _parameters(LfnJson data) => {
    if (data['model'] case final String id when !isRetiredLfnModel(id))
      'model': id,
    for (final key in [
      'sampler',
      'noise_schedule',
      'width',
      'height',
      'steps',
      'seed',
      'scale',
      'cfg_rescale',
      'sm',
      'sm_dyn',
      'dynamic_thresholding',
      'qualityToggle',
      'ucPreset',
      'use_coords',
    ])
      if (data[key] is String || data[key] is num || data[key] is bool)
        key: data[key],
  };

  List<GalleryCharacterPrompt> _characters(
    LfnJson params, {
    required bool full,
  }) {
    List<LfnJson> captions(String key) {
      final payload = params[key];
      if (!full || payload is! LfnJson || payload['caption'] is! LfnJson) {
        return const [];
      }
      return (payload['caption']['char_captions'] as List? ?? const [])
          .whereType<LfnJson>()
          .toList();
    }

    final characters = (params['characterPrompts'] as List? ?? const [])
        .whereType<LfnJson>()
        .toList();
    final negative = captions('v4_negative_prompt');
    if (characters.isEmpty && full) characters.addAll(captions('v4_prompt'));
    return [
      for (final (i, c) in characters.take(6).indexed)
        _character(c, full ? negative.elementAtOrNull(i) : null, full),
    ];
  }

  GalleryCharacterPrompt _character(LfnJson c, LfnJson? negative, bool full) {
    final center =
        c['center'] ?? (full ? (c['centers'] as List?)?.firstOrNull : null);
    return GalleryCharacterPrompt(
      label: '',
      prompt:
          (c['prompt'] ?? (full ? c['char_caption'] : null)) as String? ?? '',
      negativePrompt:
          (c['negativePrompt'] ?? negative?['char_caption']) as String? ?? '',
      positionX: center is LfnJson ? (center['x'] as num?)?.toDouble() : null,
      positionY: center is LfnJson ? (center['y'] as num?)?.toDouble() : null,
    );
  }

  Future<T> _guard<T>(
    CancelToken? cancelToken,
    Future<T> Function(LfnGalleryAccess, CancelToken) callback,
  ) async {
    try {
      final a = access();
      final token = cancelToken ?? CancelToken();
      a.check(a.scope, token);
      return await callback(a, token);
    } on GallerySourceException {
      rethrow;
    } on LfnException catch (e) {
      throw GallerySourceException(
        switch (e.status ?? 0) {
          401 => GallerySourceErrorCode.credentialsInvalid,
          403 || 404 || 410 => GallerySourceErrorCode.detailNotFound,
          429 => GallerySourceErrorCode.rateLimited,
          >= 500 => GallerySourceErrorCode.server,
          _ =>
            e.code == 'timeout'
                ? GallerySourceErrorCode.timeout
                : GallerySourceErrorCode.network,
        },
        source: sourceId,
        statusCode: e.status,
      );
    } catch (_) {
      throw GallerySourceException(
        GallerySourceErrorCode.malformedResponse,
        source: sourceId,
      );
    }
  }
}
