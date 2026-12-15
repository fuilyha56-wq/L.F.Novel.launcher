import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player_media_kit/video_player_media_kit.dart';

import '../../core/constants/storage_keys.dart';
import '../../core/database/database_providers.dart';
import '../../core/database/services/service_providers.dart';
import '../../core/services/avatar_image_cache.dart';
import '../../core/network/startup_proxy_resolver.dart';
import '../../core/network/system_proxy_http_overrides.dart';
import '../../core/platform/platform_capabilities.dart';
import '../../core/services/data_migration_service.dart';
import '../../core/services/file_export_service.dart';
import '../../core/services/warmup/startup_stage.dart';
import '../../core/shortcuts/shortcut_storage.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/hive_startup_box_opener.dart';
import '../../core/utils/hive_storage_helper.dart';
import '../../core/utils/log_url_redaction.dart';
import '../../core/database/datasources/gallery_data_source.dart';
import '../../core/storage/local_storage_service.dart';
import '../../core/storage/replication_queue_blob_store_provider.dart';
import '../../data/datasources/local/random_tag_library_data_source.dart';
import '../../data/datasources/local/tag_group_cache_service.dart';
import '../../data/repositories/collection_repository.dart';
import '../../data/services/gallery/gallery_album_import_coordinator.dart';
import '../../data/services/gallery/scan_state_manager.dart';
import '../../data/services/image_metadata_service.dart';
import '../../data/services/replication_queue_snapshot_migration.dart';
import '../../data/services/vibe_library_migration_service.dart';
import '../../data/services/wordlist_service.dart';
import '../../data/services/account_manager_provider.dart';
import '../../data/services/auth_provider.dart';
import 'character_prompt_provider.dart';
import 'fixed_tags_provider.dart';
import 'image_generation_provider.dart';
import 'layout_state_provider.dart';
import 'online_gallery_provider.dart';
import 'precise_ref_library_provider.dart';
import 'random_preset_provider.dart';
import 'tag_library_page_provider.dart';
import 'tag_library_provider.dart';
import 'vibe_library_provider.dart';
import '../agent_chat/providers/agent_chat_dock_provider.dart';
import '../agent_chat/providers/agent_chat_notifier.dart';

export '../../core/network/startup_proxy_resolver.dart'
    show resolveStartupProxyAddress;

/// 可替换的启动关键任务边界，便于验证 Splash 与真实初始化的时序。
class StartupInitializationTasks {
  const StartupInitializationTasks({
    required this.initializeRuntimeConfiguration,
    required this.runDataMigration,
    required this.initializeDatabase,
    required this.initializeCriticalServices,
    required this.initializeMainShellData,
    required this.runDeferredDataMaintenance,
  });

  final Future<void> Function() initializeRuntimeConfiguration;
  final Future<MigrationResult> Function(
    void Function(String stage, double progress) onProgress,
  )
  runDataMigration;
  final Future<void> Function() initializeDatabase;
  final Future<void> Function() initializeCriticalServices;
  final Future<void> Function() initializeMainShellData;
  final Future<void> Function() runDeferredDataMaintenance;
}

// 生命周期与启动容器一致，Splash 重建或重试不会重复启动未结束的服务。
final startupStagesProvider = Provider(
  (ref) => (
    services: StartupStage('criticalServices'),
    shell: StartupStage('mainShellData'),
  ),
);

final startupInitializationTasksProvider = Provider<StartupInitializationTasks>(
  (ref) {
    MigrationResult? completedMigration;
    return StartupInitializationTasks(
      initializeRuntimeConfiguration: () async {
        final localStorage = ref.read(localStorageServiceProvider);
        final fileLoggingEnabled = localStorage.getFileLoggingEnabled();
        await AppLogger.setFileLoggingEnabled(fileLoggingEnabled);
        try {
          await FileExportService.cleanupTemporaryOutputs();
        } on Object catch (error) {
          AppLogger.w(
            'Unable to clean stale temporary exports: $error',
            'FileExport',
          );
        }

        try {
          final platform = PlatformCapabilities.operatingSystem;
          VideoPlayerMediaKit.ensureInitialized(
            windows: platform.isWindows,
            macOS: platform.isMacOS,
          );
        } catch (error, stackTrace) {
          AppLogger.e(
            'Video player initialization failed; continuing startup',
            error,
            stackTrace,
            'Warmup',
          );
        }

        _configureSystemProxy(localStorage);
      },
      runDataMigration: (onProgress) async {
        final cached = completedMigration;
        if (cached != null) return cached;

        final migrationService = DataMigrationService.instance;
        migrationService.onProgress = onProgress;
        try {
          final result = await migrationService.migrateAll();
          final vibeResult = await VibeLibraryMigrationService()
              .migrateIfNeeded();
          if (!vibeResult.success) {
            throw StateError('Vibe 库迁移失败: ${vibeResult.error ?? '未知错误'}');
          }
          if (result.isSuccess) {
            completedMigration = result;
          }
          return result;
        } finally {
          migrationService.onProgress = null;
        }
      },
      initializeDatabase: () async {
        final manager = await ref.read(databaseManagerProvider.future);
        await manager.initialized;

        try {
          final translationCount = await ref
              .read(translationDataSourceProvider)
              .getCount();
          AppLogger.i(
            '核心数据库状态: translations=$translationCount；'
                '可选共现数据包将在进入主页后初始化',
            'Warmup',
          );
          if (translationCount == 0) {
            AppLogger.w('核心翻译数据为空，请检查数据库', 'Warmup');
          }
        } catch (error, stackTrace) {
          // 资产验证属于数据库初始化契约；失败时不能把健康标记的半成品留给重试。
          try {
            await manager.dispose();
          } catch (cleanupError, cleanupStackTrace) {
            AppLogger.e(
              '数据库验证失败后的清理也失败',
              cleanupError,
              cleanupStackTrace,
              'Warmup',
            );
          }
          Error.throwWithStackTrace(error, stackTrace);
        }
      },
      initializeCriticalServices: () async {
        final services = ref.read(startupStagesProvider).services;
        final blobs = ref.read(replicationQueueBlobStoreProvider);
        final hivePath = await HiveStorageHelper.instance.getPath();
        if (!ref.mounted) return;
        // 旧版 gallery / tags 已无 Hive 消费者；不要把旧文件整箱解码到主 isolate。
        await services.runParallel({
          'history': () => HiveStartupBoxOpener.openLazyBox<dynamic>(
            StorageKeys.historyBox,
            hivePath: hivePath,
          ),
          'localFavorites': () => HiveStartupBoxOpener.openBox(
            StorageKeys.localFavoritesBox,
            hivePath: hivePath,
          ),
          'statisticsCache': () => HiveStartupBoxOpener.openBox(
            StorageKeys.statisticsCacheBox,
            hivePath: hivePath,
          ),
          'collections': () async {
            await HiveStartupBoxOpener.openBox(
              StorageKeys.collectionsBox,
              hivePath: hivePath,
            );
            await CollectionRepository.instance.initialize();
          },
          'replicationQueue': () =>
              prepareReplicationQueue(hivePath: hivePath, blobStore: blobs),
          'metadata': () => ImageMetadataService().initialize(),
          'scanState': () => ScanStateManager.instance.initialize(),
          'shortcuts': () => ShortcutStorage().init(),
        });
      },
      initializeMainShellData: () async {
        // Only create first-view futures here. Local gallery and category
        // enumeration start at gallery entry; statistics load on visibility.
        final shell = ref.read(startupStagesProvider).shell;
        final accountLoad = ref
            .read(accountManagerNotifierProvider.notifier)
            .whenLoaded;
        // 仅头像与认证依赖账号。其他任务创建时就监听异常，不等账号读完才挂 Future.wait。
        await shell.runParallel({
          'avatars': () async {
            await accountLoad;
            if (!ref.mounted) return;
            await AvatarImageCache.instance.preload(
              ref
                  .read(accountManagerNotifierProvider)
                  .accounts
                  .map((account) => account.avatarPath)
                  .whereType<String>()
                  .where((path) => path.isNotEmpty),
            );
          },
          'auth': () async {
            await accountLoad;
            if (!ref.mounted) return;
            await ref.read(authNotifierProvider.notifier).whenInitialized;
          },
          'vibes': () =>
              ref.read(vibeLibraryNotifierProvider.notifier).initialize(),
          'preciseRefs': () =>
              ref.read(preciseRefLibraryNotifierProvider.notifier).initialize(),
          'agentChat': () async {
            final layoutState = ref.read(layoutStateNotifierProvider);
            if (ref
                .read(agentChatDockProvider)
                .chatVisibleAtStartup(
                  rightPanelExpanded: layoutState.rightPanelExpanded,
                )) {
              await ref
                  .read(agentChatNotifierProvider.notifier)
                  .ensureInitialized();
            }
          },
          'generationState': () => ref
              .read(generationParamsNotifierProvider.notifier)
              .restoreGenerationState(),
          'historyPage': () => ref
              .read(imageGenerationNotifierProvider.notifier)
              .restoreFirstHistoryPage(),
          'randomPresets': () =>
              ref.read(randomPresetNotifierProvider.notifier).whenLoaded,
          'tagLibrary': () =>
              ref.read(tagLibraryNotifierProvider.notifier).whenLoaded,
          'officialWordlists': () =>
              ref.read(officialWordlistDataProvider.future),
          'randomTagLibrary': () =>
              ref.read(randomTagLibraryDataProvider.future),
          'tagGroupCache': () => ref.read(tagGroupCacheServiceProvider).init(),
          'viewState': () async {
            // 这些包含同步本地解码；提前创建可避免首次切页时集中占用 UI isolate。
            ref.read(fixedTagsNotifierProvider);
            ref.read(tagLibraryPageNotifierProvider);
            ref.read(characterPromptNotifierProvider);
            ref.read(onlineGalleryNotifierProvider);
          },
        });
      },
      runDeferredDataMaintenance: () async {
        // 索引未就绪的成员路径会进入 pending，由扫描协调器后续补绑。
        await GalleryAlbumImportCoordinator(
          dataSource: GalleryDataSource(),
          localStorage: LocalStorageService(),
        ).importIfNeeded();
      },
    );
  },
);

void _configureSystemProxy(LocalStorageService localStorage) {
  final capabilities = PlatformCapabilities.operatingSystem;
  if (!capabilities.isDesktop && !capabilities.isMobile) return;

  final proxyAddress = resolveStartupProxyAddressFromStorage(
    localStorage,
    capabilities,
  );
  SystemProxyHttpOverrides.applyProxyAddress(proxyAddress);
  if (proxyAddress != null && proxyAddress.isNotEmpty) {
    AppLogger.i(
      () => 'Applied proxy: ${formatProxyAddressForLog(proxyAddress)}',
      'NETWORK',
    );
  } else {
    AppLogger.d('No proxy applied (disabled or no address)', 'NETWORK');
  }
}
