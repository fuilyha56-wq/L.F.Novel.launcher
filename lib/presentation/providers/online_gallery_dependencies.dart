import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/autocomplete/tag_catalog_repository.dart';
import '../../core/network/network_failure_diagnostics.dart';
import '../../core/network/online_gallery_retry_interceptor.dart';
import '../../core/storage/local_storage_service.dart';
import '../../data/datasources/remote/danbooru_api_service.dart';
import '../../data/datasources/remote/gelbooru_api_service.dart';
import '../../data/datasources/remote/online_gallery/ai_tag_gallery_source_adapter.dart';
import '../../data/datasources/remote/online_gallery/character_assets_gallery_source_adapter.dart';
import '../../data/datasources/remote/online_gallery/donmai_gallery_source_adapter.dart';
import '../../data/datasources/remote/online_gallery/gallery_source_adapter.dart';
import '../../data/datasources/remote/online_gallery/lfn_gallery_source_adapter.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../../data/services/online_gallery/lfn_gallery_access.dart';
import '../../data/datasources/remote/online_gallery/gelbooru_gallery_source_adapter.dart';
import '../../data/datasources/remote/online_gallery/quick_tag_cloud_gallery_source_adapter.dart';
import '../../data/models/online_gallery/gallery_source.dart';
import '../../data/models/online_gallery/quick_tag_cloud_catalog.dart';
import '../../data/models/online_gallery/quick_tag_cloud_codex.dart';
import '../../data/repositories/online_gallery_repository.dart';
import '../../data/services/danbooru_auth_service.dart';
import '../../data/services/gelbooru_auth_service.dart';
import '../../data/services/online_gallery/online_gallery_query.dart';
import 'quick_tag_cloud_gallery_provider.dart';

Dio onlineGalleryHttpClient(Ref ref) {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(seconds: 30),
      sendTimeout: const Duration(seconds: 30),
    ),
  );
  addNetworkFailureDiagnostics(dio, scope: 'Online gallery');
  dio.interceptors.add(OnlineGalleryRetryInterceptor(dio: dio));
  ref.onDispose(dio.close);
  return dio;
}

final onlineGalleryHttpClientProvider = Provider<Dio>(
  onlineGalleryHttpClient,
  name: 'onlineGalleryHttpClientProvider',
);

typedef OnlineGalleryHttpClientRef = Ref;

typedef GalleryTagMetadataLoader =
    Future<Map<String, TagCatalogRecord>> Function(Iterable<String> terms);

final onlineGalleryTagCatalogProvider = Provider<TagCatalogRepository>((ref) {
  final repository = TagCatalogRepository();
  ref.onDispose(repository.dispose);
  return repository;
});

final onlineGalleryTagMetadataLoaderProvider =
    Provider<GalleryTagMetadataLoader>((ref) {
      return ref.watch(onlineGalleryTagCatalogProvider).resolveExactTags;
    });

final characterAssetsGallerySourceAdapterProvider =
    Provider<CharacterAssetsGallerySourceAdapter>((ref) {
      return CharacterAssetsGallerySourceAdapter(
        dio: ref.watch(onlineGalleryHttpClientProvider),
      );
    });

final characterAssetsCatalogProvider =
    FutureProvider.autoDispose<CharacterAssetsCatalog>((ref) {
      final token = CancelToken();
      ref.onDispose(() => token.cancel());
      return ref
          .watch(characterAssetsGallerySourceAdapterProvider)
          .getCatalog(cancelToken: token);
    });

final quickTagCloudGallerySourceAdapterProvider =
    Provider<QuickTagCloudGallerySourceAdapter>((ref) {
      return QuickTagCloudGallerySourceAdapter(
        catalogService: ref.watch(quickTagCloudCatalogServiceProvider),
        userService: ref.watch(quickTagCloudUserServiceProvider),
        queryReader: () => ref.read(quickTagCloudFilterProvider),
      );
    });

final quickTagCloudCatalogProvider =
    FutureProvider.autoDispose<QuickTagCloudCatalog>((ref) {
      return ref.watch(quickTagCloudGallerySourceAdapterProvider).getCatalog();
    });

final quickTagCloudCodexProvider = FutureProvider.autoDispose
    .family<QuickTagCloudCodex, String>((ref, id) {
      return ref.watch(quickTagCloudGallerySourceAdapterProvider).getCodex(id);
    });

final lfnGalleryAccessProvider = Provider.autoDispose<LfnGalleryAccess>((ref) {
  final access = LfnGalleryAccess(
    session: ref.watch(lfnSessionProvider),
    storage: ref.watch(localStorageServiceProvider),
  );
  ref.onDispose(access.dispose);
  return access;
});

Map<GallerySourceId, GallerySourceAdapter> onlineGallerySourceAdapters(
  Ref ref,
) {
  final dio = ref.watch(onlineGalleryHttpClientProvider);
  return {
    GallerySourceId.danbooru: DonmaiGallerySourceAdapter(
      sourceId: GallerySourceId.danbooru,
      dio: dio,
      authHeader: () => ref.read(danbooruAuthProvider.notifier).getAuthHeader(),
    ),
    GallerySourceId.safebooru: DonmaiGallerySourceAdapter(
      sourceId: GallerySourceId.safebooru,
      dio: dio,
    ),
    GallerySourceId.gelbooru: GelbooruGallerySourceAdapter(
      dio: dio,
      apiService: ref.watch(gelbooruApiServiceProvider),
      credentials: () async {
        await ref.read(gelbooruAuthProvider.notifier).ensureInitialized();
        return ref.read(gelbooruAuthProvider).credentials;
      },
      markCredentialsInvalid: () {
        ref.read(gelbooruAuthProvider.notifier).markInvalid();
      },
    ),
    GallerySourceId.aiTag: AiTagGallerySourceAdapter(dio: dio),
    GallerySourceId.lfn: LfnGallerySourceAdapter(
      () => ref.read(lfnGalleryAccessProvider),
    ),
    GallerySourceId.characterAssets: ref.watch(
      characterAssetsGallerySourceAdapterProvider,
    ),
    GallerySourceId.quickTagCloud: ref.watch(
      quickTagCloudGallerySourceAdapterProvider,
    ),
  };
}

final onlineGallerySourceAdaptersProvider =
    Provider<Map<GallerySourceId, GallerySourceAdapter>>(
      onlineGallerySourceAdapters,
      name: 'onlineGallerySourceAdaptersProvider',
    );

typedef OnlineGallerySourceAdaptersRef = Ref;

final onlineGalleryRepositoryProvider = Provider<OnlineGalleryRepository>((
  ref,
) {
  return OnlineGalleryRepository(
    adapters: ref.watch(onlineGallerySourceAdaptersProvider),
    danbooruApi: ref.watch(danbooruApiServiceProvider),
    gelbooruApi: ref.watch(gelbooruApiServiceProvider),
  );
});

final onlineGalleryQueryProvider = Provider<OnlineGalleryQuery>(
  (ref) => const OnlineGalleryQuery(),
);
