import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:lfn_launcher/core/cache/online_gallery_character_assets.dart';
import 'package:lfn_launcher/core/cache/online_gallery_image_cache_manager.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/datasources/remote/danbooru_api_service.dart';
import 'package:lfn_launcher/data/datasources/remote/gelbooru_api_service.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/character_assets_catalog_loader.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/character_assets_gallery_source_adapter.dart';
import 'package:lfn_launcher/data/datasources/remote/online_gallery/gallery_source_adapter.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/models/online_gallery/online_gallery_favorite_record.dart';
import 'package:lfn_launcher/data/repositories/online_gallery_local_favorites_repository.dart';
import 'package:lfn_launcher/data/repositories/online_gallery_repository.dart';
import 'package:mocktail/mocktail.dart';

const _source = GallerySourceId.characterAssets;
const _media =
    'https://media.githubusercontent.com/media/2786886095/'
    'novelai-reference-assets/main';
const _mirror =
    'https://gitee.com/langbai666/novelai-ref-genshin-impact/raw/main';
const _part =
    'https://raw.githubusercontent.com/2786886095/'
    'novelai-reference-assets/main/catalog/part.json';
const _query = GallerySearchRequest(cursor: '1', pageSize: 3);
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
  '+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);

void main() {
  late _Http http;
  late Dio dio;
  late CharacterAssetsGallerySourceAdapter adapter;
  late OnlineGalleryRepository repository;

  setUp(() {
    http = _Http();
    dio = Dio()..httpClientAdapter = http;
    adapter = CharacterAssetsGallerySourceAdapter(dio: dio);
    repository = OnlineGalleryRepository(
      adapters: {_source: adapter},
      danbooruApi: _Danbooru(),
      gelbooruApi: _Gelbooru(),
    );
  });
  tearDown(() => dio.close(force: true));

  test('source identity and local-only capabilities are independent', () {
    expect(GallerySourceId.fromKey('character_assets'), _source);
    expect(_source.label, 'Character Assets');
    expect(GallerySourceId.fromKey('lfn').label, 'Love for nai');
    expect(repository.adapter(_source), same(adapter));
    expect(adapter.capabilities.supportsLocalFavorites, isTrue);
    expect(adapter.capabilities.supportsRatings, isFalse);
    expect(adapter.capabilities.supportsRanking, isFalse);
    expect(adapter.capabilities.supportsPromptQuery, isFalse);
    expect(
      adapter.capabilities.remoteFavorites,
      GalleryRemoteFavoritesCapability.none,
    );
  });

  test(
    'v1 concurrent readers share projection, paging and translations',
    () async {
      final first = adapter.getCatalog();
      final page = await repository.search(
        _source,
        const GallerySearchRequest(cursor: '1', pageSize: 1),
        cancelToken: CancelToken(),
      );
      final catalog = await first;
      expect(http.urls, [CharacterAssetsCatalogLoader.endpoints.first]);
      expect(catalog.games, ['原神', '鸣潮']);
      expect(catalog.gameLabel('原神', 'en'), 'Genshin Impact');
      expect(catalog.categoriesFor('原神'), ['游戏内角色图', '角色立绘']);
      expect(catalog.categoriesFor('鸣潮'), ['角色立绘']);
      expect(page.total, 3);
      expect(page.rawItemCount, 1);
      expect(page.nextCursor, '2');
      final item = page.items.single;
      expect(item.stableKey, 'character_assets:原神/游戏内角色图/Aino [game]');
      expect(item.author, isNull);
      expect(item.tags, isEmpty);
      expect(item.title, '爱诺');
      expect(item.width, 1);
      expect(item.height, 1);
      expect(item.rating, isNull);
      expect(item.downloadUrl, '$_media/assets/a.png');
      expect(item.previewUrl, '$_media/thumbnails/a.webp');
      expect(item.cover.metadata['sha256'], sha256.convert(_png).toString());
      final detail = await repository.detail(item, cancelToken: CancelToken());
      expect(detail.prompt, isNull);
      expect(detail.categoryPath, ['原神', '游戏内角色图']);
      expect(detail.media.single.downloadUrl, item.downloadUrl);
      final second = await adapter.search(
        const GallerySearchRequest(cursor: '2', pageSize: 1),
      );
      expect(second.items.single.stableKey, isNot(item.stableKey));
      await adapter.getCatalog(forceRefresh: true);
      adapter.invalidateCatalog();
      expect(adapter.currentCatalog, isNull);
      await adapter.getCatalog();
      expect(http.urls, hasLength(3));
    },
  );

  test(
    'search, exclusion and game/category run before paging and random',
    () async {
      const filter = CharacterAssetsFilter(game: '原神', category: '游戏内角色图');
      for (final query in ['Genshin_Impact 愛諾', 'アイノ', 'aIN', '아이노', '小诺']) {
        final page = await adapter.search(
          GallerySearchRequest(
            cursor: '1',
            pageSize: 1,
            query: query,
            characterAssetsFilter: filter,
          ),
        );
        expect(page.items.single.title, '爱诺');
        expect(page.hasMore, isFalse);
      }
      final blocked = await adapter.search(
        const GallerySearchRequest(
          cursor: '1',
          pageSize: 2,
          blacklistTags: {'アイノ'},
          characterAssetsFilter: filter,
        ),
      );
      expect(blocked.items, isEmpty);
      final ids = <String>{};
      String? cursor;
      for (var i = 0; i < 2; i++) {
        final page = await adapter.random(
          GalleryRandomSearchRequest(
            pageSize: 1,
            cursor: cursor,
            characterAssetsFilter: const CharacterAssetsFilter(game: '原神'),
          ),
        );
        expect(page.total, 2);
        ids.add(page.items.single.stableKey);
        cursor = page.nextCursor;
      }
      expect(cursor, isNull);
      expect(ids, hasLength(2));
      expect(http.urls, hasLength(1));
    },
  );

  test(
    'bad root falls back to federated gzip catalog with pinned chunk',
    () async {
      final compressed = utf8.encode(
        jsonEncode({
          'encoding': 'gzip-base64',
          'payload': base64Encode(
            gzip.encode(utf8.encode(jsonEncode(_catalog()))),
          ),
        }),
      );
      http.handler = (url) {
        if (url == _part) return ResponseBody.fromBytes(compressed, 200);
        if (url == CharacterAssetsCatalogLoader.endpoints.first) {
          return _json({'schema': 'wrong'});
        }
        return _json({
          'schema': 'langbai-reference-catalog/federated-v1',
          'chunks': [
            {'url': _part, 'sha256': sha256.convert(compressed).toString()},
          ],
        });
      };
      expect((await adapter.getCatalog()).total, 3);
      expect(http.urls, [...CharacterAssetsCatalogLoader.endpoints, _part]);
      expect(http.requests.every((r) => !r.followRedirects), isTrue);
    },
  );

  test('untrusted, oversized and invalid rows are not presented', () async {
    http.handler = (_) => _json({
      'schema': 'langbai-reference-catalog/v1',
      'assets': [
        {..._asset(), 'id': 'bad-size', 'width': 90000},
        {..._asset(), 'id': 'bad-length', 'bytes': 50000000},
        {..._asset(), 'id': 'bad-sha', 'files': {}, 'sha256': 'broken'},
        {
          ..._asset(),
          'id': 'unsafe',
          'files': {},
          'downloadMirrors': {},
          'downloadUrl': 'https://untrusted.invalid/file.png',
        },
        _asset(),
        _asset(),
      ],
    });
    final page = await adapter.search(_query);
    expect(page.total, 1);
    expect(page.items.single.title, '爱诺');
    for (final bad in [
      'http://media.githubusercontent.com/media/2786886095/novelai-reference-assets/main/assets/x.png',
      '$_media/assets/x.png?token=bad',
      '$_media/assets/x.png#bad',
      '$_media/assets/x%2fy.png',
      'https://media.githubusercontent.com.example.net/media/2786886095/novelai-reference-assets/main/assets/x.png',
      'https://gitee.com/other/novelai-ref-test/raw/main/assets/a.png',
    ]) {
      expect(CharacterAssetTransport.trusted(bad), isFalse, reason: bad);
    }
  });

  test(
    'rejects untrusted chunk URL and declared oversized responses',
    () async {
      http.handler = (url) {
        if (url == CharacterAssetsCatalogLoader.endpoints.first) {
          return _json({
            'schema': 'langbai-reference-catalog/federated-v1',
            'chunks': [
              {'url': 'https://example.org/part.json'},
            ],
          });
        }
        return ResponseBody.fromString(
          '{}',
          200,
          headers: {
            Headers.contentLengthHeader: [
              '${CharacterAssetTransport.catalogLimit + 1}',
            ],
          },
        );
      };
      await expectLater(
        adapter.getCatalog(),
        throwsA(isA<GallerySourceException>()),
      );
      expect(adapter.currentCatalog, isNull);
      expect(http.urls, CharacterAssetsCatalogLoader.endpoints);
    },
  );

  test('verified repository and shared cache retry corrupt mirrors', () async {
    final item = (await adapter.search(_query)).items.first;
    final damaged = Uint8List.fromList(_png)..[45] ^= 1;
    http.handler = (url) {
      if (url == item.previewUrl) return ResponseBody.fromString('error', 502);
      return ResponseBody.fromBytes(
        url == item.downloadUrl ? damaged : _png,
        200,
      );
    };
    expect(await repository.downloadCharacterAsset(item), _png);
    expect(
      await repository.downloadCharacterAsset(item, thumbnail: true),
      _png,
    );
    final service = OnlineGalleryFileService(dio: dio);
    final cached = await service.get(item.downloadUrl);
    expect(await cached.content.single, _png);
    expect(cached.fileExtension, '.png');
    expect(
      onlineGalleryImageCacheKeyForUrl(item.downloadUrl),
      contains('character-assets-v1'),
    );
    expect(http.urls.skip(1), [
      item.downloadUrl,
      '$_mirror/assets/a.png',
      item.previewUrl,
      '$_mirror/thumbnails/a.webp',
      item.downloadUrl,
      '$_mirror/assets/a.png',
    ]);
    http.handler = (_) => ResponseBody.fromBytes(damaged, 200);
    await expectLater(
      adapter.downloadOriginal(item),
      throwsA(isA<GallerySourceException>()),
    );
  });

  test(
    'rejects overlong body, wrong image dimensions, and pre-cancelled calls',
    () async {
      final item = (await adapter.search(_query)).items.first;
      http.handler = (_) => ResponseBody.fromBytes([..._png, 1], 200);
      await expectLater(
        adapter.downloadOriginal(item),
        throwsA(isA<GallerySourceException>()),
      );
      http.handler = (_) => ResponseBody.fromBytes(_png, 200);
      final wrong = item.copyWith(cover: item.cover.copyWith(width: 2));
      await expectLater(
        adapter.downloadOriginal(wrong),
        throwsA(isA<GallerySourceException>()),
      );
      final calls = http.urls.length;
      final token = CancelToken()..cancel();
      await expectLater(
        adapter.getCatalog(cancelToken: token),
        throwsA(isA<DioException>()),
      );
      await expectLater(
        adapter.downloadOriginal(item, cancelToken: token),
        throwsA(isA<DioException>()),
      );
      expect(http.urls, hasLength(calls));
    },
  );

  test(
    'favorite snapshot retains aliases and filtered pagination without HTTP',
    () async {
      final items = (await adapter.search(_query)).items;
      final records = <dynamic, dynamic>{};
      for (final item in items) {
        final detail = await adapter.detail(item);
        final record = OnlineGalleryFavoriteRecord.fromDetail(detail);
        records[record.stableKey] = record.toMap();
      }
      final box = _Box();
      final storage = _Storage();
      when(() => box.keys).thenReturn(records.keys);
      when(() => box.toMap()).thenReturn(records);
      when(() => box.get(any())).thenAnswer(
        (invocation) => records[invocation.positionalArguments.first],
      );
      when(
        () => box.get(
          OnlineGalleryLocalFavoritesRepository.quickTagCloudMigrationMarkerKey,
        ),
      ).thenReturn(true);
      when(() => storage.getSetting<String>(any())).thenReturn(null);
      final favorites = OnlineGalleryLocalFavoritesRepository(
        box: box,
        legacyStorage: storage,
      );
      await favorites.ensureInitialized();
      final page = favorites.query(
        const OnlineGalleryFavoriteQuery(
          sourceId: _source,
          searchText: '小诺 アイノ',
          characterAssetsFilter: CharacterAssetsFilter(
            game: '原神',
            category: '游戏内角色图',
          ),
          limit: 1,
        ),
      );
      expect(page.total, 1);
      final restored = page.items.single;
      expect(restored.stableKey, items.first.stableKey);
      expect(
        CharacterAssetsGallerySourceAdapter.canDownloadOriginal(restored),
        isTrue,
      );
      expect(http.urls, hasLength(1));
      http.handler = (_) => ResponseBody.fromBytes(_png, 200);
      expect(await adapter.downloadOriginal(restored), _png);
    },
  );
}

Map<String, Object?> _catalog() => {
  'schema': 'langbai-reference-catalog/v1',
  'games': [
    {
      'id': '原神',
      'names': {'en-US': 'Genshin Impact'},
    },
  ],
  'assets': [
    _asset(),
    {..._asset(), 'id': '原神/角色立绘/爱诺', 'category': '角色立绘'},
    {..._asset(), 'id': '鸣潮/角色立绘/露西', 'game': '鸣潮', 'category': '角色立绘'},
  ],
};

Map<String, Object?> _asset() => {
  'id': '原神/游戏内角色图/Aino [game]',
  'game': '原神',
  'category': '游戏内角色图',
  'names': {'zh-CN': '爱诺', 'zh-TW': '愛諾', 'ja-JP': 'アイノ', 'ko-KR': '아이노'},
  'variant': 'Aino [game]',
  'searchAliases': ['Aino', '小诺'],
  'width': 1,
  'height': 1,
  'bytes': _png.length,
  'downloadMirrors': {'github': '$_media/assets/a.png'},
  'downloadUrl': '$_mirror/assets/a.png',
  'thumbnailMirrors': {'github': '$_media/thumbnails/a.webp'},
  'thumbnailUrl': '$_mirror/thumbnails/a.webp',
  'files': {
    'precise': {'sha256': sha256.convert(_png).toString()},
    'original': {'sha256': 'not-the-precise-file'},
  },
};

ResponseBody _json(Object data) =>
    ResponseBody.fromString(jsonEncode(data), 200);

class _Http implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  List<String> get urls => requests.map((o) => o.uri.toString()).toList();
  FutureOr<ResponseBody> Function(String url) handler = (_) =>
      _json(_catalog());

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options.uri.toString());
  }

  @override
  void close({bool force = false}) {}
}

class _Box extends Mock implements Box<dynamic> {}

class _Storage extends Mock implements LocalStorageService {}

class _Danbooru extends Mock implements DanbooruApiService {}

class _Gelbooru extends Mock implements GelbooruApiService {}
