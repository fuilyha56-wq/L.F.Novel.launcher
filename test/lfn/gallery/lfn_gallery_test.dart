import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/gallery_source_adapter.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/lfn_activity_api.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/lfn_gallery_source_adapter.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_item.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/models/online_gallery/lfn_discovery_filter.dart';
import 'package:lfn_launcher/data/models/online_gallery/lfn_gallery.dart';
import 'package:lfn_launcher/data/models/online_gallery/online_gallery_favorite_record.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/data/services/online_gallery/lfn_gallery_access.dart';
import 'package:lfn_launcher/data/services/online_gallery/online_gallery_search_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/adaptive/interaction_policy.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_dependencies.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_lfn_activity_service.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_output_filter_provider.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_prompt_tag_settings_provider.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_provider.dart'
    show OnlineGalleryNotifier, onlineGalleryNotifierProvider;
import 'package:lfn_launcher/presentation/providers/online_gallery_state.dart';
import 'package:lfn_launcher/presentation/services/gallery_prompt_projection_service.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_action.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_action_region.dart';
import 'package:lfn_launcher/presentation/widgets/danbooru_post_card.dart';
import 'package:lfn_launcher/presentation/widgets/online_gallery/lfn_gallery_image.dart';

import '../artifacts/artifact_fixtures.dart';

const _eligible = <String, dynamic>{
  'signedIn': true,
  'restrictedAvailable': true,
};
const _detailPath = '/api/gallery/work%3A1%2F2';
const _first = GallerySearchRequest(cursor: '1', pageSize: 60, query: 'blue');
const _period = '2026-08-09T00:00:00.000Z';
const _work = <String, dynamic>{
  'id': 'work:1/2',
  'title': 'Blue bells',
  'authorName': '',
  'ownerName': 'Owner',
  'status': 'approved',
  'publicationVersion': 3,
  'rating': 'general',
  'likes': 5,
  'tags': ['flowers'],
  'promptMode': 'full',
  'prompt': 'private text',
  'parameters': {'seed': 12, 'extra': 'private'},
  'imageUrl': 'https://ignored.test/image',
};

void _expectDimensions(GalleryItem item, int width, int height) {
  expect((item.imageWidth, item.imageHeight), (width, height));
  expect((item.width, item.height), (width, height));
  expect((item.cover.width, item.cover.height), (width, height));
  expect(item.cover.hasKnownDimensions, width > 0 && height > 0);
}

class _CardGallery extends OnlineGalleryNotifier {
  _CardGallery(this.scope);
  final String scope;

  @override
  OnlineGalleryState build() =>
      OnlineGalleryState(sourceId: GallerySourceId.lfn, lfnScope: scope);
}

class _Session extends Fake implements LfnSession {
  _Session(this.client, this.ownerId, this.epoch);
  @override
  final _Client client;
  @override
  final String ownerId;
  @override
  final int epoch;
  @override
  String get origin => client.origin;
  @override
  bool isCurrent = true;
  @override
  void checkCurrent() {
    if (!isCurrent) throw const LfnException('session_changed');
  }
}

class _Storage extends Fake implements LocalStorageService {
  final values = <String, Object?>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      values[key] as T? ?? defaultValue;
  @override
  Future<void> setSetting<T>(String key, T value) async => values[key] = value;
}

class _Client extends Fake implements LfnClient {
  final saved = <LfnJson>[];
  Future<LfnJson> Function(LfnJson, CancelToken)? onSave;
  @override
  final origin = 'https://gallery.test';
  @override
  void close() {}
  Uint8List? immediateImage;
  bool shaMatches = true;
  void Function()? duringVerification;
  final verified = <Uint8List>[];

  @override
  Future<LfnJson> post(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    if (path == '/api/gallery/preference') {
      final input = data! as LfnJson;
      saved.add(input);
      if (onSave != null) return onSave!(input, cancelToken!);
      final response = <String, dynamic>{
        ..._eligible,
        ...responses[path]! as LfnJson,
        ...input,
      }..remove('adultConfirmed');
      responses[path] = response;
      (responses['/api/gallery'] as LfnJson)['policy'] = response;
      return response;
    }
    expect(path, '/api/images/verify-watermark');
    verified.add(data! as Uint8List);
    duringVerification?.call();
    return {'valid': true, 'shaMatch': shaMatches};
  }

  final requests = <(String, LfnJson)>[];
  final responses = <String, Object>{
    '/api/gallery': <String, dynamic>{
      'items': [_work],
      'page': 1,
      'pageCount': 1,
      'total': 1,
      'policy': <String, dynamic>{},
    },
    '/api/gallery/preference': <String, dynamic>{},
    '/api/gallery/work%3A1%2F2': <String, dynamic>{
      'item': {..._work, 'parametersLocked': false},
    },
    '/api/activities': <String, dynamic>{
      'page': 1,
      'pageCount': 1,
      'items': [
        {'id': 'later', 'name': 'Later', 'phase': '未开始'},
        {'id': 'now', 'name': 'Now', 'phase': '进行中'},
      ],
    },
    '/api/activities/now': _event(),
  };
  final transfers = <(CancelToken, Completer<Uint8List>)>[];

  @override
  Future<LfnJson> get(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    requests.add((path, query ?? {}));
    final value = responses[path];
    if (value is LfnException) throw value;
    if (value is Future<LfnJson>) return value;
    return value as LfnJson;
  }

  @override
  Future<Uint8List> bytes(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) {
    requests.add((path, query ?? {}));
    final response = Completer<Uint8List>();
    transfers.add((cancelToken!, response));
    if (immediateImage case final bytes?) response.complete(bytes);
    return response.future;
  }
}

LfnJson _event({num score = 1.25, bool legacy = false}) => {
  'campaign': {
    'id': 'now',
    'enabled': true,
    'weeklyMetric': 'downloads',
    'minWeeklyMetric': 2,
  },
  'legacy': legacy,
  'ranking': {
    'scoring': {'likes': 1, 'imports': 0.25},
    'minimumScore': 0.5,
  },
  'periods': [
    {'label': 'Week 1', 'endsAt': _period, 'status': '进行中'},
  ],
  'week': {'endsAt': _period},
  'boards': [
    {
      'id': 'overall',
      'name': 'Overall',
      'page': 1,
      'pageCount': 2,
      'total': 51,
      'rewards': [100, 40],
      'rows': [
        {
          'id': 'unavailable-overall-1',
          'rank': 1,
          'unavailable': true,
          'score': 10,
          'title': 'omit',
          'authorName': 'omit',
          'width': 900,
          'height': 600,
        },
        {
          'id': 'restricted',
          'rank': 2,
          'rating': 'r18',
          'title': 'omit',
          'imageWidth': 600,
          'imageHeight': 900,
        },
        {
          ..._work,
          'mediaWidth': 800,
          'mediaHeight': 1200,
          'rank': 3,
          'rewardRank': 1,
          'score': score,
          'imports': 1,
          'reward': 100,
        },
      ],
    },
    {
      'id': 'new',
      'name': 'New',
      'page': 1,
      'pageCount': 1,
      'total': 0,
      'rows': [],
    },
  ],
};

void main() {
  late _Client client;
  late LfnGalleryAccess access;
  late LfnGallerySourceAdapter adapter;
  setUp(() {
    client = _Client();
    access = LfnGalleryAccess(guest: client);
    adapter = LfnGallerySourceAdapter(() => access);
  });
  tearDown(() {
    access.dispose();
    for (final (_, response) in client.transfers) {
      if (!response.isCompleted) response.complete(Uint8List(0));
    }
  });

  test(
    'existing defaults remain intact; LFN supports local favorites, not ranking or random',
    () {
      expect(const OnlineGalleryState().sourceId, GallerySourceId.danbooru);
      expect(GallerySourceId.lfn.index, 5);
      expect(GallerySourceId.lfn.label, 'Love for nai');
      expect(GallerySourceId.values.last, GallerySourceId.characterAssets);
      expect(adapter.capabilities.supportsLocalFavorites, isTrue);
      expect(
        adapter.capabilities.remoteFavorites,
        GalleryRemoteFavoritesCapability.none,
      );
      expect(adapter.capabilities.supportsRanking, isFalse);
      expect(adapter.capabilities.randomFeeds, isEmpty);
      expect(adapter.capabilities.supportsRatings, isFalse);
    },
  );

  test(
    'discovery sends native text and one random seed across pages',
    () async {
      const filter = LfnDiscoveryFilter(
        category: 'no-original-data',
        tags: ['blue bells', 'flowers'],
        rating: 'general',
        seed: 'stable-order',
      );
      final data = client.responses['/api/gallery']! as LfnJson;
      data.addAll({'pageCount': 2, 'total': 61});
      for (final page in [1, 2]) {
        data['page'] = page;
        final result = await adapter.search(
          GallerySearchRequest(
            cursor: '$page',
            pageSize: 60,
            query: '  Z A -title user:abc 一 二 三 四  ',
            lfnFilter: filter,
          ),
        );
        expect(result.nextCursor, page == 1 ? '2' : null);
        expect(client.requests.last.$2, {
          'page': page,
          'pageSize': 60,
          'sort': 'random',
          'seed': 'stable-order',
          'category': 'no-original-data',
          'tags': 'blue bells,flowers',
          'rating': 'general',
          'q': 'Z A -title user:abc 一 二 三 四',
        });
      }
      expect(access.policy.ratings, LfnGalleryPolicy.defaults);
      expect(client.saved, isEmpty);
    },
  );

  test(
    'temporary rating respects access and leaves preferences intact',
    () async {
      final denied = await adapter.search(
        const GallerySearchRequest(
          cursor: '1',
          pageSize: 60,
          lfnFilter: LfnDiscoveryFilter(rating: 'r18'),
        ),
      );
      expect(denied.items, isEmpty);
      expect(denied.hasMore, isFalse);
      expect(client.requests, isEmpty);
      await adapter.search(
        const GallerySearchRequest(
          cursor: '1',
          pageSize: 60,
          lfnFilter: LfnDiscoveryFilter(sort: 'likes', rating: 'general'),
        ),
      );
      expect(client.requests.single.$2, {
        'page': 1,
        'pageSize': 60,
        'sort': 'likes',
        'rating': 'general',
      });
      await adapter.search(_first);
      expect(client.requests.last.$2['rating'], 'all');
      expect(client.saved, isEmpty);
      expect(access.policy.ratings, LfnGalleryPolicy.defaults);
    },
  );

  test(
    'search uses raw ordered identities, opaque IDs and no remote preview authority',
    () async {
      final data = client.responses['/api/gallery']! as LfnJson;
      data.addAll({
        'pageCount': 2,
        'total': 61,
        'items': [
          {..._work, 'id': 'pending', 'status': 'pending'},
          {..._work, 'id': 'unknown', 'rating': 'future'},
          _work,
        ],
      });
      final page = await adapter.search(_first);
      expect(client.requests.single.$1, '/api/gallery');
      expect(client.requests.single.$2, {
        'page': 1,
        'pageSize': 60,
        'sort': 'newest',
        'rating': 'all',
        'q': 'blue',
      });
      expect(
        page.rawPageIdentity,
        jsonEncode(['pending', 'unknown', 'work:1/2']),
      );
      expect(page.rawItemCount, 3);
      expect(page.nextCursor, '2');
      final item = page.items.single;
      expect(item.id, 0);
      expect(item.sourceWorkId, 'work:1/2');
      expect(item.author, 'Owner');
      expect(item.postUrl, 'https://gallery.test/gallery/work%3A1%2F2');
      expect(
        item.cover.previewUrl,
        'https://gallery.test/api/gallery/work%3A1%2F2/image?variant=thumbnail&v=3',
      );
      expect(item.rawSourceMetadata.containsKey('prompt'), isFalse);
      expect(item.cover.downloadUrl, isEmpty);
      final clamped = await adapter.search(
        const GallerySearchRequest(cursor: '9', pageSize: 60),
      );
      expect(clamped.items, isEmpty);
      expect(clamped.hasMore, isFalse);
      expect(clamped.rawPageIdentity, page.rawPageIdentity);
      data.addAll({'pageCount': 0, 'total': 0, 'items': []});
      expect((await adapter.search(_first)).nextCursor, isNull);
    },
  );

  test(
    'list and detail use their own public size, not generation settings',
    () async {
      final data = client.responses['/api/gallery']! as LfnJson;
      final row = {
        ..._work,
        'title': '  Blue bells  ',
        'authorName': '  Artist  ',
        'parametersLocked': true,
        'parameters': {'width': 512, 'height': 512},
      };
      data['items'] = [
        {...row, 'imageWidth': 960, 'imageHeight': 1440, 'score': 12},
        {
          ...row,
          'id': 'gone',
          'width': 960,
          'height': 1440,
          'status': 'withdrawn',
        },
      ];
      final item = (await adapter.search(_first)).items.single;
      _expectDimensions(item, 960, 1440);
      expect(item.title, 'Blue bells');
      expect(item.author, 'Artist');
      expect(item.favoriteCount, 5);
      expect(item.score, 12);
      expect(item.rank, isNull);
      expect(item.cover.metadata, isNot(contains('parameters')));
      expect(client.requests, hasLength(1));

      client.responses[_detailPath] = <String, dynamic>{
        'item': {...row, 'width': 1800.0, 'height': 1200, 'likes': 0},
      };
      final detail = await adapter.detail(item);
      _expectDimensions(detail.item, 1800, 1200);
      final media = detail.media.single;
      expect((media.width, media.height), (1800, 1200));
      expect(detail.item.favoriteCount, 0);
      expect(detail.item.score, isNull);
      expect(media.generationParametersFor(GallerySourceId.lfn), isEmpty);
      expect(detail.prompt, isNull);
    },
  );

  test(
    'invalid or unmatched public axes leave both dimensions unknown',
    () async {
      final invalid = <LfnJson>[
        {},
        {'width': 900},
        {'imageHeight': 700},
        {'imageWidth': 900, 'height': 700},
        {'mediaWidth': 900, 'imageHeight': 700},
        {'imageWidth': 900, 'imageHeight': 0},
        {'width': -1, 'height': 700},
        {'width': 900.5, 'height': 700},
        {'width': 900, 'height': double.infinity},
        {'width': double.nan, 'height': 700},
        {'width': true, 'height': 700},
        {'width': 900, 'height': 'bad'},
      ];
      final data = client.responses['/api/gallery']! as LfnJson;
      data['items'] = [
        for (final (i, fields) in invalid.indexed)
          {
            ..._work,
            'id': 'work-$i',
            ...fields,
            'parametersLocked': true,
            'parameters': {'width': 640, 'height': 832},
          },
      ];
      data['total'] = invalid.length;
      final page = await adapter.search(_first);
      expect(page.items, hasLength(invalid.length));
      for (final item in page.items) {
        _expectDimensions(item, 0, 0);
      }
    },
  );

  test(
    'title-only positive q stays server-side, tag negatives require no details',
    () async {
      final search = OnlineGallerySearchService();
      final plan = await search.buildPlan(
        sourceId: GallerySourceId.lfn,
        feedKind: GalleryFeedKind.search,
        serverTagLimit: 6,
        fuzzySearchEnabled: true,
        rawQuery: 'blue -blocked',
        metadataLoader: (_) =>
            fail('LFN must not consult a booru alias catalog'),
      );
      expect(plan.serverQuery, 'blue');
      final page = adapter.boardPage(access, {
        'page': 1,
        'total': 2,
        'pageCount': 1,
        'rows': [
          {..._work, 'rank': 1},
          {
            ..._work,
            'id': 'b',
            'rank': 2,
            'tags': ['blocked'],
          },
        ],
      }, 1);
      final result = await search.filterByPlan(
        candidates: page.items,
        plan: plan,
        capabilities: adapter.capabilities.tagSearch,
        feedKind: GalleryFeedKind.search,
        cancelToken: CancelToken(),
        detailLoader: (_, _) =>
            fail('never request details for local tag matching'),
      );
      expect(result.items.single.title, 'Blue bells');
      expect(client.requests, isEmpty);
    },
  );

  test(
    'every locked or unknown mode rejects fallback prompts, parameters and characters',
    () async {
      final item = (await adapter.search(_first)).items.single;
      for (final (mode, locked) in [
        ('hidden', false),
        ('none', false),
        ('future', false),
        ('full', true),
        ('partial', null),
      ]) {
        client.responses['/api/gallery/work%3A1%2F2'] = <String, dynamic>{
          'item': {
            ..._work,
            'promptMode': mode,
            'parametersLocked': locked,
            'parameters': {
              'width': 832,
              'height': 1216,
              'characterPrompts': [
                {'prompt': 'private'},
              ],
            },
          },
        };
        final detail = await adapter.detail(item);
        _expectDimensions(detail.item, 0, 0);
        expect(detail.media.single.hasKnownDimensions, isFalse);
        expect(detail.characterPrompts, isEmpty);
        expect(
          detail.media.single.generationParametersFor(GallerySourceId.lfn),
          isEmpty,
        );
        expect(detail.prompt, isNull);
        final projection = const GalleryPromptProjectionService().project(
          item: item,
          detail: detail,
          currentMedia: const GalleryMedia(id: 'old', prompt: 'private'),
          promptTagSettings: const OnlineGalleryPromptTagSettings(
            categories: {},
          ),
          outputFilter: const OnlineGalleryOutputFilterSettings(tags: {}),
        );
        expect(projection.hasUsableOutput, isFalse);
      }
    },
  );

  test(
    'public settings omit retired IDs but retain seeds and prompts',
    () async {
      final item = (await adapter.search(_first)).items.single;
      const cached = GalleryMedia(
        id: 'old',
        metadata: {
          'promptMode': 'full',
          'parametersLocked': false,
          'parameters': {'model': 'nai-v5-full-LiMiT', 'seed': 63},
        },
      );
      expect(cached.generationParametersFor(GallerySourceId.lfn), {'seed': 63});
      for (final id in ['nai-v5-full-LiMiT', 'nai-v5-full']) {
        client.responses[_detailPath] = <String, dynamic>{
          'item': {
            ..._work,
            'parametersLocked': false,
            'parameters': {'model': id, 'seed': 63},
          },
        };
        final detail = await adapter.detail(item);
        expect(
          detail.media.single.generationParametersFor(GallerySourceId.lfn),
          {if (id == 'nai-v5-full') 'model': id, 'seed': 63},
        );
        expect(detail.prompt, 'private text');
      }
    },
  );

  test(
    'only full exposes allowed settings; partial keeps explicitly published characters',
    () async {
      final item = (await adapter.search(_first)).items.single;
      final full = await adapter.detail(item);
      expect(full.media.single.generationParametersFor(GallerySourceId.lfn), {
        'seed': 12,
      });
      expect(full.prompt, 'private text');
      client.responses['/api/gallery/work%3A1%2F2'] = <String, dynamic>{
        'item': {
          ..._work,
          'publicationVersion': 4,
          'promptMode': 'partial',
          'parametersLocked': false,
          'prompt': 'published',
          'parameters': {
            'seed': 33,
            'characterPrompts': [
              {
                'prompt': 'red',
                'center': {'x': 0.1, 'y': 0.5},
              },
            ],
          },
        },
      };
      final partial = await adapter.detail(item);
      expect(partial.item.detailStableKey, isNot(item.detailStableKey));
      expect(partial.prompt, 'published');
      expect(partial.characterPrompts.single.positionY, 0.5);
      expect(
        partial.media.single.generationParametersFor(GallerySourceId.lfn),
        isEmpty,
      );
      client.responses['/api/gallery/work%3A1%2F2'] = <String, dynamic>{
        'item': {..._work, 'status': 'pending'},
      };
      await expectLater(
        adapter.detail(item),
        throwsA(isA<GallerySourceException>()),
      );
    },
  );

  test('guest and inconsistent server flags cannot elevate a rating', () async {
    final policy = {..._eligible, 'showR18G': true, 'showRestricted': true};
    final data = client.responses['/api/gallery']! as LfnJson;
    data.addAll({
      'policy': policy,
      'items': [
        {..._work, 'rating': 'r18'},
      ],
    });
    await adapter.search(_first);
    access.toggleRating('r18');
    expect((await adapter.search(_first)).items, isEmpty);
    expect(access.policy.available('r18g'), isFalse);
    for (final field in ['signedIn', 'restrictedAvailable']) {
      final narrowed = const LfnGalleryPolicy().withServer({
        ...policy,
        field: false,
      });
      expect(narrowed.available('r18g'), isFalse);
      expect(narrowed.available('r17'), isFalse);
    }
  });

  test(
    'default and mixed filters use raw pagination without opting into R18',
    () async {
      access.dispose();
      access = LfnGalleryAccess(session: _Session(client, '7', 1));
      final data = client.responses['/api/gallery']! as LfnJson;
      data.addAll({
        'items': [
          for (final level in LfnGalleryPolicy.levels)
            {..._work, 'id': level, 'rating': level},
        ],
        'pageCount': 2,
        'total': 10,
        'policy': {..._eligible, 'showRestricted': true, 'showR18G': true},
      });
      final first = await adapter.search(_first);
      expect(first.items.map((e) => e.rating), ['general', 'r13', 'r17']);
      expect(first.rawItemCount, 5);
      expect(first.nextCursor, '2');
      expect(access.policy.ratings, LfnGalleryPolicy.defaults);
      await access.applyRatings({'r17', 'r18g'});
      final mixed = await adapter.search(_first);
      expect(mixed.items.map((e) => e.rating), ['r17', 'r18g']);
      expect(mixed.rawPageIdentity, first.rawPageIdentity);
      expect(client.requests.last.$2['rating'], 'all');
      await access.applyRatings({'r18'});
      expect((await adapter.search(_first)).items.single.rating, 'r18');
      expect(client.requests.last.$2['rating'], 'r18');
      await access.applyRatings(LfnGalleryPolicy.levels.toSet());
      expect(
        (await adapter.search(_first)).items.map((e) => e.rating),
        LfnGalleryPolicy.levels,
      );
      expect(client.saved, isEmpty);
    },
  );

  test('only a confirmed action opens the requested site group', () async {
    expect(access.policy.ratings, LfnGalleryPolicy.defaults);
    expect(access.policy.allows('r17'), isFalse);
    await access.applyRatings({'general', 'r17'});
    await expectLater(
      access.applyRatings({'r18'}, adultConfirmed: true),
      throwsA(isA<LfnException>()),
    );
    expect(client.saved, isEmpty);
    access.dispose();
    access = LfnGalleryAccess(session: _Session(client, '7', 1));
    final current = access.scope;
    var changes = 0;
    access.onPolicyChanged = () => changes++;
    await expectLater(
      access.applyRatings(LfnGalleryPolicy.defaults, enableR17: true),
      throwsA(isA<LfnException>()),
    );
    await expectLater(
      access.applyRatings({'r18g'}),
      throwsA(isA<LfnException>()),
    );
    await expectLater(access.applyRatings({'r15'}), throwsFormatException);
    await expectLater(access.applyRatings({}), throwsFormatException);
    expect(access.scope, current);
    expect(client.saved, isEmpty);
    await access.applyRatings({
      ...LfnGalleryPolicy.defaults,
      'r18g',
    }, adultConfirmed: true);
    expect(client.saved.single, {'showR18G': true, 'adultConfirmed': true});
    expect(access.policy.allows('r18g'), isTrue);
    expect(access.policy.allows('r18'), isFalse);
    expect(access.policy.allows('r17'), isFalse);
    expect(changes, 1);
    await access.applyRatings(
      LfnGalleryPolicy.defaults,
      enableR17: true,
      adultConfirmed: true,
    );
    expect(client.saved.last, {'showRestricted': true, 'adultConfirmed': true});
    expect(access.policy.allows('r17'), isTrue);
    expect(access.policy.allows('r18'), isFalse);
    expect(access.policy.allows('r18g'), isFalse);
    expect(changes, 2);
    await access.applyRatings({'r18'});
    expect(access.policy.allows('r17'), isFalse);
    expect(access.policy.allows('r18'), isTrue);
    expect(client.saved, hasLength(2));
    expect(changes, 3);
  });

  test(
    'all enables both groups once; restore is isolated and needs fresh site policy',
    () async {
      access.dispose();
      final storage = _Storage();
      access = LfnGalleryAccess(
        session: _Session(client, '7', 1),
        storage: storage,
      );
      await access.applyRatings(
        LfnGalleryPolicy.levels.toSet(),
        adultConfirmed: true,
      );
      expect(client.saved.single, {
        'showRestricted': true,
        'showR18G': true,
        'adultConfirmed': true,
      });
      await access.applyRatings({'r18g'});
      expect(storage.values.values.single, 'r18g');
      access.dispose();
      access = LfnGalleryAccess(
        session: _Session(client, '7', 2),
        storage: storage,
      );
      expect(access.policy.ratings, {'r18g'});
      expect(access.policy.allows('r18g'), isFalse);
      await access.refreshPolicy(CancelToken());
      expect(access.policy.allows('r18g'), isTrue);
      expect(access.policy.allows('r18'), isFalse);
      expect(client.saved, hasLength(1));
      access.dispose();
      access = LfnGalleryAccess(
        session: _Session(client, '8', 3),
        storage: storage,
      );
      expect(access.policy.ratings, LfnGalleryPolicy.defaults);
      expect(
        lfnFavoriteScope('https://elsewhere.test', '7'),
        isNot(lfnFavoriteScope(client.origin, '7')),
      );
    },
  );

  test(
    'server failure, missing confirmation, and a stale account never commit a filter',
    () async {
      access.dispose();
      final storage = _Storage();
      access = LfnGalleryAccess(
        session: _Session(client, '7', 1),
        storage: storage,
      );
      final current = access.scope;
      for (final status in [401, 403, 503]) {
        client.onSave = (_, _) async =>
            throw LfnException('http_error', status: status);
        await expectLater(
          access.applyRatings({'r18'}, adultConfirmed: true),
          throwsA(
            isA<LfnException>().having((e) => e.status, 'status', status),
          ),
        );
        expect(access.scope, current);
      }
      client.onSave = (_, _) async => _eligible;
      await expectLater(
        access.applyRatings({'r18'}, adultConfirmed: true),
        throwsA(isA<LfnException>()),
      );
      final response = Completer<LfnJson>();
      late CancelToken token;
      client.onSave = (_, cancel) {
        token = cancel;
        return response.future;
      };
      final pending = access.applyRatings({'r18'}, adultConfirmed: true);
      await expectLater(
        access.applyRatings({'general'}),
        throwsA(isA<LfnException>()),
      );
      access.dispose();
      expect(token.isCancelled, isTrue);
      response.complete({..._eligible, 'showRestricted': true});
      await expectLater(pending, throwsA(isA<LfnException>()));
      expect(storage.values, isEmpty);
      expect(access.policy.ratings, LfnGalleryPolicy.defaults);
    },
  );

  test(
    'each selected grade has a thumbnail and original with a verified signature',
    () async {
      access.dispose();
      access = LfnGalleryAccess(session: _Session(client, '7', 1));
      await access.applyRatings(
        LfnGalleryPolicy.levels.toSet(),
        adultConfirmed: true,
      );
      final data = client.responses['/api/gallery']! as LfnJson;
      client.immediateImage = signedPng();
      for (final level in LfnGalleryPolicy.levels) {
        final row = {..._work, 'rating': level};
        data['items'] = [row];
        client.responses[_detailPath] = <String, dynamic>{'item': row};
        final card = (await adapter.search(_first)).items.single;
        final preview = access.acquire(card, large: false);
        expect(await preview.bytes, client.immediateImage);
        preview.release();
        expect(access.canExport(card), isFalse);
        final detail = await adapter.detail(card);
        expect(access.canExport(detail.item), isTrue);
        expect(
          await access.readImage(
            detail.item,
            CancelToken(),
            large: true,
            outputCurrent: () => true,
          ),
          client.immediateImage,
        );
      }
      expect(client.verified, hasLength(LfnGalleryPolicy.levels.length));
    },
  );

  test(
    'independent site flags contract local ratings, invalidating stale previews',
    () async {
      access.dispose();
      access = LfnGalleryAccess(session: _Session(client, '7', 1));
      final item = (await adapter.search(_first)).items.single;
      access.updateServerPolicy({..._eligible, 'showR18G': true});
      access.toggleRating('r18g');
      expect(access.policy.allows('r18g'), isTrue);
      expect(access.policy.available('r18'), isFalse);
      expect(access.allows(item), isFalse);
      final card = adapter
          .boardPage(access, {
            'page': 1,
            'pageCount': 1,
            'total': 1,
            'rows': [
              {..._work, 'rating': 'r18g', 'rank': 1},
            ],
          }, 1)
          .items
          .single;
      client.immediateImage = signedPng();
      final thumbnail = access.acquire(card, large: false);
      expect(await thumbnail.bytes, client.immediateImage);
      thumbnail.release();
      expect(client.requests.last.$2['variant'], 'thumbnail');
      expect(
        () => access.acquire(card, large: true),
        throwsA(isA<LfnException>()),
      );
      client.responses[_detailPath] = <String, dynamic>{
        'item': {..._work, 'rating': 'r18g'},
      };
      final detail = await adapter.detail(card);
      expect(access.canExport(detail.item), isTrue);
      expect(detail.media.single.downloadUrl, isNotEmpty);
      expect(client.verified, isEmpty);
      final explicit = access.acquire(detail.item, large: true);
      expect(await explicit.bytes, client.immediateImage);
      explicit.release();
      access.updateServerPolicy({..._eligible, 'showRestricted': true});
      expect(
        () => access.acquire(detail.item, large: true),
        throwsA(isA<LfnException>()),
      );
      expect(access.policy.ratings, isNot(contains('r18g')));
      expect(access.policy.allows('r18'), isFalse);
      expect(access.policy.allows('r17'), isTrue);
      expect(access.policy.toggle('r17').allows('r17'), isFalse);
      expect(access.policy.available('unknown'), isFalse);
    },
  );

  test('only a still-approved detail can request original bytes', () async {
    access.dispose();
    access = LfnGalleryAccess(session: _Session(client, '7', 1));
    final card = (await adapter.search(_first)).items.single;
    expect(
      () => access.acquire(card, large: true),
      throwsA(isA<LfnException>()),
    );
    await expectLater(
      access.readImage(card, CancelToken(), large: true),
      throwsA(isA<LfnException>()),
    );
    expect(client.requests, hasLength(1));
    final original = (await adapter.detail(card)).item;
    expect(access.canExport(original), isTrue);
    client.immediateImage = signedPng();
    for (final change in [
      {'status': 'withdrawn'},
      {'status': 'pending'},
      {'unavailable': true},
      {'id': 'other'},
      {'publicationVersion': 4},
      {'rating': 'r13'},
      {'rating': 'r18'},
      {'hasOriginal': false},
    ]) {
      client.responses[_detailPath] = <String, dynamic>{
        'item': {..._work, ...change},
      };
      await expectLater(
        access.readImage(original, CancelToken(), large: true),
        throwsA(isA<LfnException>()),
        reason: '$change',
      );
    }
    expect(client.transfers, isEmpty);
    expect(client.verified, isEmpty);
    final unavailable = (await adapter.detail(card)).item;
    expect(access.canExport(unavailable), isFalse);
    expect(
      () => access.acquire(unavailable, large: true),
      throwsA(isA<LfnException>()),
    );
  });

  test(
    'original bytes require a valid signature, live scope and active output',
    () async {
      final card = (await adapter.search(_first)).items.single;
      final item = (await adapter.detail(card)).item;
      final original = signedPng('gallery');
      client.immediateImage = original;
      final preview = access.acquire(item, large: true);
      expect(await preview.bytes, original);
      preview.release();
      expect(client.requests.last.$1, '$_detailPath/image');
      expect(client.requests.last.$2, {'variant': 'download', 'v': '3'});
      expect(client.verified.single, original);
      client.shaMatches = false;
      await expectLater(
        access.readImage(item, CancelToken(), large: true),
        throwsA(isA<LfnException>()),
      );
      client.shaMatches = true;
      var active = true;
      client.duringVerification = () => active = false;
      await expectLater(
        access.readImage(
          item,
          CancelToken(),
          large: true,
          outputCurrent: () => active,
        ),
        throwsA(isA<LfnException>()),
      );
      client.duringVerification = () => access.toggleRating('r13');
      final token = CancelToken();
      await expectLater(
        access.readImage(item, token, large: true),
        throwsA(isA<LfnException>()),
      );
      expect(token.isCancelled, isTrue);
      expect(access.allows(item), isFalse);
      expect(client.transfers, hasLength(4));
    },
  );

  test(
    'new login retains only same-owner favorites, not a previous detail or transfer',
    () async {
      access.dispose();
      final session = _Session(client, '7', 1);
      access = LfnGalleryAccess(session: session);
      final card = (await adapter.search(_first)).items.single;
      final item = (await adapter.detail(card)).item;
      final lease = access.acquire(card, large: false);
      final cancelled = expectLater(lease.bytes, throwsA(isA<LfnException>()));
      final oldScope = access.favoriteScope;
      final delayed = Completer<LfnJson>();
      client.responses[_detailPath] = delayed.future;
      final rejected = expectLater(
        adapter.detail(card),
        throwsA(isA<GallerySourceException>()),
      );
      session.isCurrent = false;
      access.dispose();
      access = LfnGalleryAccess(session: _Session(client, '7', 2));
      delayed.complete({'item': _work});
      client.transfers.single.$2.complete(Uint8List.fromList([1]));
      await Future.wait([cancelled, rejected]);
      lease.release();
      expect(client.transfers.single.$1.isCancelled, isTrue);
      expect(access.favoriteScope, oldScope);
      expect(access.canExport(item), isFalse);
      expect(access.allows(card), isFalse);
      final ref = lfnFavoriteReference(oldScope, item.sourceWorkId);
      final refreshed = await adapter.resolveFavorites([ref], CancelToken());
      expect(access.allows(refreshed.single), isTrue);
      expect(refreshed.single.detailStableKey, isNot(item.detailStableKey));
      access.dispose();
      access = LfnGalleryAccess(session: _Session(client, '8', 3));
      final requestCount = client.requests.length;
      expect(
        await adapter.resolveFavorites([ref, item], CancelToken()),
        isEmpty,
      );
      expect(client.requests, hasLength(requestCount));
    },
  );

  test(
    'same-version preview is coalesced, cancelled only on last release',
    () async {
      final item = (await adapter.search(_first)).items.single;
      final a = access.acquire(item, large: false);
      final b = access.acquire(item, large: false);
      expect(a.bytes, same(b.bytes));
      expect(client.requests.last.$2, {'variant': 'thumbnail', 'v': '3'});
      final (token, response) = client.transfers.single;
      a.release();
      a.release();
      expect(token.isCancelled, isFalse);
      final rejected = expectLater(b.bytes, throwsA(isA<LfnException>()));
      b.release();
      expect(token.isCancelled, isTrue);
      response.complete(Uint8List.fromList([1]));
      await rejected;
      final retry = access.acquire(item, large: false);
      client.transfers.last.$2.complete(Uint8List.fromList([2]));
      expect(await retry.bytes, [2]);
      retry.release();
      final reopened = access.acquire(item, large: false);
      expect(client.transfers, hasLength(3));
      client.transfers.last.$2.complete(Uint8List.fromList([3]));
      expect(await reopened.bytes, [3]);
      reopened.release();
    },
  );

  test(
    'policy change cancels visible and queued thumbnails without starting stale ones',
    () async {
      final data = client.responses['/api/gallery']! as LfnJson;
      data['items'] = [
        for (var index = 0; index < 6; index++) {..._work, 'id': 'work-$index'},
      ];
      final page = await adapter.search(_first);
      final leases = [
        for (final item in page.items) access.acquire(item, large: false),
      ];
      final cancelled = Future.wait([
        for (final lease in leases)
          expectLater(lease.bytes, throwsA(isA<LfnException>())),
      ]);
      expect(client.transfers, hasLength(4));
      access.toggleRating('general');
      for (final (token, result) in client.transfers) {
        expect(token.isCancelled, isTrue);
        result.complete(Uint8List.fromList([1]));
      }
      await cancelled;
      for (final lease in leases) {
        lease.release();
      }
      expect(client.transfers, hasLength(4));
      expect(client.verified, isEmpty);
    },
  );

  test(
    'favorites persist a scoped reference, ignore injected snapshots and rehydrate',
    () async {
      final item = (await adapter.search(_first)).items.single;
      final detail = await adapter.detail(item);
      final record = OnlineGalleryFavoriteRecord.fromDetail(
        detail,
        savedAt: DateTime.utc(2026),
      );
      final map = record.toMap();
      for (final hidden in [
        'private text',
        'seed',
        'https://',
        'Owner',
        'Blue bells',
        'accessScope',
      ]) {
        expect(jsonEncode(map), isNot(contains(hidden)));
      }
      map['detail'] = {'prompt': 'untrusted', 'item': _work};
      final saved = OnlineGalleryFavoriteRecord.fromMap(map);
      expect(saved.detail.prompt, isNull);
      expect(saved.item.stableKey, item.stableKey);
      expect(saved.item.title, isNull);
      expect(
        lfnFavoriteScope(client.origin, 'owner'),
        isNot(access.favoriteScope),
      );
      expect(
        lfnFavoriteScope('https://elsewhere.test', null),
        isNot(access.favoriteScope),
      );
      expect(
        () =>
            OnlineGalleryFavoriteRecord.fromMap({...map, 'sourceWorkId': 'b'}),
        throwsFormatException,
      );
      final hydrated = await adapter.resolveFavorites([
        saved.item,
      ], CancelToken());
      expect(hydrated.single.title, 'Blue bells');
      expect(
        hydrated.single.rawSourceMetadata.containsKey('parameters'),
        isFalse,
      );
      client.responses[_detailPath] = <String, dynamic>{
        'item': {..._work, 'unavailable': true},
      };
      await expectLater(
        adapter.detail(item),
        throwsA(isA<GallerySourceException>()),
      );
      final hidden = await adapter.resolveFavorites(hydrated, CancelToken());
      expect(hidden.single.title, isNull);
      expect(hidden.single.hasValidPreview, isFalse);
      expect(hidden.single.rawSourceMetadata, {
        'favoriteScope': access.favoriteScope,
        'unavailable': true,
      });
      client.responses[_detailPath] = const LfnException(
        'removed',
        status: 410,
      );
      final removed = await adapter.resolveFavorites([
        saved.item,
      ], CancelToken());
      expect(removed.single.rawSourceMetadata['unavailable'], isTrue);
      expect(removed.single.stableKey, saved.stableKey);
    },
  );

  test(
    'session reset clears both search and favorites without falling back to legacy results',
    () async {
      final item = (await adapter.search(_first)).items.single;
      final cache = ModeCache(posts: [item]);
      final state =
          OnlineGalleryState(
                sourceId: GallerySourceId.lfn,
                favoritesSourceId: GallerySourceId.lfn,
                lfnScope: access.scope,
              )
              .updateCurrentCache(cache)
              .updateFavoritesCache(GallerySourceId.lfn, cache);
      expect(state.favoritesCacheFor(GallerySourceId.lfn).posts, isNotEmpty);
      expect(
        encodeOnlineGalleryBrowsingSession(state),
        isNot(contains(item.sourceWorkId)),
      );
      final next = state.resetLfn('other');
      expect(next.posts, isEmpty);
      expect(next.copyWith(viewMode: GalleryViewMode.favorites).posts, isEmpty);
      expect(next.copyWith(sourceId: GallerySourceId.danbooru).posts, isEmpty);
    },
  );

  test(
    'period and board use upstream keys; unavailable rows stay anonymous without detail requests',
    () async {
      final api = LfnActivityApi(access);
      final token = CancelToken();
      final campaigns = await api.list(token);
      final current = campaigns.where((c) => c.active).single;
      final first = await api.fetch(campaigns, current, token: token);
      expect(client.requests.last.$2.containsKey('period'), isFalse);
      expect(first.header.period, _period);
      expect(first.header.scoring['imports'], 0.25);
      expect(first.header.live, isTrue);
      final page = adapter.boardPage(access, first.board, 1);
      expect(page.nextCursor, '2');
      for (final item in page.items.take(2)) {
        _expectDimensions(item, 0, 0);
        expect(item.title, isNull);
        expect(item.author, isNull);
        expect(item.hasValidPreview, isFalse);
        expect(item.sourceWorkId, startsWith('slot:'));
        await expectLater(
          adapter.detail(item),
          throwsA(isA<GallerySourceException>()),
        );
      }
      expect(client.requests, hasLength(2));
      final ranked = page.items.last;
      _expectDimensions(ranked, 800, 1200);
      expect(ranked.rank, 3);
      expect(ranked.favoriteCount, 5);
      expect(ranked.score, isNull);
      expect(ranked.rawSourceMetadata['rewardRank'], 1);
      expect(ranked.rawSourceMetadata['score'], 1.25);
      client.responses[_detailPath] = <String, dynamic>{
        'item': {
          ..._work,
          'likes': 8,
          'score': 99,
          'parametersLocked': false,
          'parameters': {'width': 512, 'height': 768},
        },
      };
      final detail = await adapter.detail(ranked);
      _expectDimensions(detail.item, 0, 0);
      expect(detail.media.single.hasKnownDimensions, isFalse);
      expect(detail.media.single.generationParametersFor(GallerySourceId.lfn), {
        'width': 512,
        'height': 768,
      });
      expect(detail.item.rank, 3);
      expect(detail.item.score, isNull);
      expect(detail.item.favoriteCount, 8);
      expect(detail.rawSourceMetadata['score'], 1.25);
      expect(detail.rawSourceMetadata['likes'], 8);
      final second = await api.fetch(
        campaigns,
        current,
        token: token,
        period: _period,
        boardId: 'new',
      );
      expect(client.requests.last.$2['period'], _period);
      expect(first.header.key, isNot(second.header.key));
      client.responses['/api/activities/now'] = _event(legacy: true);
      final legacy = await api.fetch(campaigns, current, token: token);
      expect(legacy.header.legacyMetric, 'downloads');
      expect(legacy.header.minimumScore, 2);
      expect(legacy.header.scoring, isEmpty);
    },
  );

  test(
    'explicit non-public board rows are anonymous and excluded from batch favorites',
    () async {
      final page = adapter.boardPage(access, {
        'page': 1,
        'total': 3,
        'pageCount': 1,
        'rows': [
          {..._work, 'id': 'hidden', 'rank': 1, 'status': 'pending'},
          {'id': 'shown', 'rank': 2, 'rating': 'general'},
          {'id': 'removed', 'rank': 3, 'unavailable': true},
        ],
      }, 1);
      expect(page.rawPageIdentity, jsonEncode(['slot:1', 'shown', 'slot:3']));
      expect(page.items.map((item) => item.sourceWorkId), [
        'slot:1',
        'shown',
        'slot:3',
      ]);
      expect(page.items.first.title, isNull);
      await expectLater(
        adapter.detail(page.items.first),
        throwsA(isA<GallerySourceException>()),
      );
      final keys = const GalleryPromptProjectionService().selectableStableKeys(
        items: page.items,
        promptTagSettings: const OnlineGalleryPromptTagSettings(categories: {}),
        outputFilter: const OnlineGalleryOutputFilterSettings(tags: {}),
        detailForItem: (_) => fail('selection must not request a prompt'),
      );
      expect(keys, [page.items[1].stableKey]);
      expect(client.requests, isEmpty);
    },
  );

  testWidgets(
    'shared cards size private previews and keep unavailable slots inert',
    (tester) async {
      final board = (_event()['boards'] as List).first as LfnJson;
      final items = adapter.boardPage(access, board, 1).items;
      final visible = items.last;
      final hidden = items.first;
      final removed = lfnFavoriteReference(access.favoriteScope, 'removed');
      final opened = <GalleryItem>[];
      final toggled = <GalleryItem>[];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            lfnGalleryAccessProvider.overrideWith((ref) => access),
            onlineGalleryNotifierProvider.overrideWith(
              () => _CardGallery(access.scope),
            ),
          ],
          child: InteractionPolicyScope(
            initialPolicy: InteractionPolicy.touchFirst,
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Row(
                  children: [
                    for (final item in [visible, hidden, removed])
                      SizedBox(
                        width: 200,
                        child: DanbooruPostCard(
                          key: ValueKey(item.stableKey),
                          post: item,
                          itemWidth: 200,
                          isFavorited: item == removed,
                          onTap: () => opened.add(item),
                          onTagTap: (_) {},
                          onFavoriteToggle: () => toggled.add(item),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final image = find.byType(LfnGalleryImage);
      expect(tester.widget<LfnGalleryImage>(image).item, same(visible));
      expect(tester.getSize(image), const Size(200, 300));
      expect(find.byType(CachedNetworkImage), findsNothing);
      expect(find.text('Blue bells'), findsOneWidget);
      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('#3'), findsOneWidget);
      expect(find.text('1.25'), findsOneWidget);
      expect(find.text('5'), findsOneWidget);
      expect(find.textContaining('omit'), findsNothing);
      expect(find.byIcon(Icons.visibility_off_outlined), findsNWidgets(2));

      List<ImageCardAction> actions(GalleryItem item) => tester
          .widget<ImageCardActionRegion>(
            find.descendant(
              of: find.byKey(ValueKey(item.stableKey)),
              matching: find.byType(ImageCardActionRegion),
            ),
          )
          .actions;
      expect(
        actions(visible).map((a) => a.id),
        unorderedEquals([
          ImageCardActionId.viewDetail,
          ImageCardActionId.favorite,
          ImageCardActionId.sendToGeneration,
          ImageCardActionId.addToQueue,
          ImageCardActionId.copyPrompt,
          ImageCardActionId.addToAgent,
          ImageCardActionId.export,
          ImageCardActionId.reversePrompt,
          ImageCardActionId.saveToPreciseRefLibrary,
          ImageCardActionId.saveToVibeLibrary,
        ]),
      );
      expect(actions(hidden), isEmpty);
      final remove = actions(removed).single;
      expect(remove.id, ImageCardActionId.favorite);
      for (final item in [visible, hidden, removed]) {
        await tester.tap(find.byKey(ValueKey(item.stableKey)));
      }
      expect(opened, [visible]);
      await tester.tap(
        find.descendant(
          of: find.byKey(ValueKey(removed.stableKey)),
          matching: find.byIcon(Icons.more_vert_rounded),
        ),
      );
      // The pending thumbnail keeps animating while the menu is open.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text(remove.menuLabel));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(toggled, [removed]);
      expect(client.requests.single.$1, '$_detailPath/image');
      expect(client.requests.single.$2, {'variant': 'thumbnail', 'v': '3'});
      await tester.pumpWidget(const SizedBox.shrink());
      expect(client.transfers.single.$1.isCancelled, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'board never runs on other sources or favorites; closing restores ordinary scroll',
    () async {
      var state = const OnlineGalleryState();
      var paused = false;
      late OnlineGalleryLfnActivityService service;
      service = OnlineGalleryLfnActivityService(
        read: () => state,
        reduce: (s) => state = s,
        access: () => access,
        paused: () => paused,
        cancelPage: () => service.cancel(),
        loadNormal: () => fail('ordinary results were already cached'),
        prepareFilter: () async {},
        filter: (items) => items,
      );
      addTearDown(service.cancel);
      for (final source in GallerySourceId.values.where(
        (s) => s != GallerySourceId.lfn,
      )) {
        state = OnlineGalleryState(sourceId: source);
        await service.open();
        await service.close();
        expect(state.activeLfnActivity, isNull);
      }
      state = OnlineGalleryState(
        sourceId: GallerySourceId.lfn,
        favoritesSourceId: GallerySourceId.lfn,
        lfnScope: access.scope,
        viewMode: GalleryViewMode.favorites,
      );
      await service.open();
      paused = true;
      state = state.copyWith(viewMode: GalleryViewMode.search);
      await service.open();
      expect(client.requests, isEmpty);
      paused = false;
      final results = (await adapter.search(_first)).items;
      state = state.updateCurrentCache(
        ModeCache(posts: results, scrollOffset: 321),
      );
      final key = state.currentCacheKey;
      await service.open();
      expect(state.currentCacheKey, isNot(key));
      expect(state.activeLfnActivity, isNotNull);
      expect(
        state.copyWith(viewMode: GalleryViewMode.favorites).activeLfnActivity,
        isNull,
      );
      expect(
        state
            .copyWith(sourceId: GallerySourceId.quickTagCloud)
            .activeLfnActivity,
        isNull,
      );
      expect(state.resetLfn('switched').caches, isEmpty);
      await service.close();
      expect(state.currentCacheKey, key);
      expect(state.scrollOffset, 321);
      expect(state.posts.single.stableKey, results.single.stableKey);
    },
  );

  test(
    'foreground probe flags changes without replacing posts; late responses never cross sources',
    () async {
      var state = OnlineGalleryState(
        sourceId: GallerySourceId.lfn,
        lfnScope: access.scope,
      );
      late OnlineGalleryLfnActivityService service;
      service = OnlineGalleryLfnActivityService(
        read: () => state,
        reduce: (s) => state = s,
        access: () => access,
        paused: () => false,
        cancelPage: () => service.cancel(),
        loadNormal: () async {},
        prepareFilter: () async {},
        filter: (items) => items.skip(1).toList(),
      );
      addTearDown(service.cancel);
      await service.open();
      expect(state.activeLfnActivity?.campaign.id, 'now');
      expect(state.currentCache.pageBoundaries.single.rawItemCount, 3);
      expect(state.currentCache.pageBoundaries.single.endIndex, 2);
      final previous = state.posts;
      client.responses['/api/activities/now'] = _event(score: 3.5);
      await service.open(probe: true);
      expect(state.lfnActivityChanged, isTrue);
      expect(state.posts, same(previous));
      await service.open();
      expect(state.posts.last.rawSourceMetadata['score'], 3.5);
      expect(state.lfnActivityChanged, isFalse);
      final pending = Completer<LfnJson>();
      client.responses['/api/gallery/preference'] = pending.future;
      final old = service.open(probe: true);
      await Future<void>.value();
      state = const OnlineGalleryState();
      service.cancel();
      pending.complete({});
      await old;
      expect(state.sourceId, GallerySourceId.danbooru);
      expect(state.lfnActivity, isNull);
      expect(state.posts, isEmpty);
    },
  );
}
