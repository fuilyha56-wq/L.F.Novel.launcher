import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player_media_kit/video_player_media_kit.dart';

import '../../core/constants/storage_keys.dart';
import '../../core/database/database_providers.dart';
import '../../core/database/services/service_providers.dart';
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
import '../../core/storage/queue_index_box.dart';
import '../../core/storage/replication_queue_blob_store_provider.dart';
import '../../data/repositories/collection_repository.dart';
import '../../data/services/gallery/gallery_album_import_coordinator.dart';
import '../../data/services/fixed_tag/fixed_tag_usage_record_store.dart';
import '../../data/services/replication_queue_snapshot_migration.dart';
import '../../data/services/vibe_library_migration_service.dart';
import '../../data/services/account_manager_provider.dart';
import '../../data/services/auth_provider.dart';
import 'character_prompt_provider.dart';
import 'fixed_tags_provider.dart';
import 'image_generation_provider.dart';
import 'layout_state_provider.dart';
import 'online_gallery_provider.dart';
import 'random_preset_provider.dart';
import 'tag_library_page_provider.dart';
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
final startupStagesProvider = Provider((ref) {
  final mobile = PlatformCapabilities.current.isMobile;
  final stages = (
    // 旧队列可能带有内联图片，移动端不与其他文件操作并行。
    services: StartupStage(
      'criticalServices',
      maxConcurrent: mobile ? 1 : null,
    ),
    shell: StartupStage('mainShellData', maxConcurrent: mobile ? 2 : null),
  );
  ref.onDispose(stages.services.dispose);
  ref.onDispose(stages.shell.dispose);
  return stages;
});

final startupInitializationTasksProvider = Provider<StartupInitializationTasks>(
  (ref) {
    MigrationResult? completedMigration;
    Future<void> Function()? queueMaintenance;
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
            if (ref.mounted && PlatformCapabilities.current.isMobile) {
              // 代理、旧账号迁移已完成。恢复中的账号保持 loading，
              // 本地页面不依赖凭据读取或远端验证的耗时。
              ref.read(authNotifierProvider);
            }
          }
          return result;
        } finally {
          migrationService.onProgress = null;
        }
      },
      initializeDatabase: () async {
        final manager = await ref.read(databaseManagerProvider.future);
        await manager.initialized;
        // 可选的翻译包与运行库相互独立。移动端首次查询时再打开。
        if (PlatformCapabilities.current.isMobile) return;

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
        // 移动端只准备有同步首屏消费者的存储。收藏、统计和逐图记录由
        // 各自的读写入口按需打开，不能在首页显示后再集中补开。
        final mobile = PlatformCapabilities.current.isMobile;
        await services.runParallel({
          if (!mobile) ...{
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
            'fixedTagUsage': () => FixedTagUsageRecordStore().initialize(),
          },
          'replicationQueue': () => prepareReplicationQueue(
            hivePath: hivePath,
            blobStore: blobs,
            lazyIndexes: mobile ? ref.read(queueIndexBoxesProvider) : null,
            deferMaintenance: (action) => queueMaintenance = action,
          ),
          'shortcuts': () => ShortcutStorage().init(),
        });
      },
      initializeMainShellData: () async {
        // Only create first-view futures here. Local gallery and category
        // enumeration start at gallery entry; statistics load on visibility.
        final shell = ref.read(startupStagesProvider).shell;
        final mobile = PlatformCapabilities.current.isMobile;
        await shell.runParallel({
          'auth': () async {
            await ref.read(accountManagerNotifierProvider.notifier).whenLoaded;
            if (!ref.mounted) return;
            final auth = ref.read(authNotifierProvider.notifier);
            if (!mobile) await auth.whenInitialized;
          },
          // 手机的全屏助手由 AgentChatPanel 首次挂载时恢复。
          // 旧的右栏/浮窗偏好不能触发隐藏会话回放。
          if (!mobile)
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
          if (!mobile)
            'historyPage': () => ref
                .read(imageGenerationNotifierProvider.notifier)
                .restoreFirstHistoryPage(),
          'randomPresets': () =>
              ref.read(randomPresetNotifierProvider.notifier).whenLoaded,
          'viewState': () async {
            // 这些包含同步本地解码；提前创建可避免首次切页时集中占用 UI isolate。
            ref.read(fixedTagsNotifierProvider);
            if (!mobile) ref.read(tagLibraryPageNotifierProvider);
            ref.read(characterPromptNotifierProvider);
            if (!mobile) ref.read(onlineGalleryNotifierProvider);
          },
        });
      },
      runDeferredDataMaintenance: () async {
        final maintain = queueMaintenance;
        queueMaintenance = null;
        if (maintain != null) {
          try {
            await maintain();
          } catch (error) {
            AppLogger.w(
              'Queue maintenance failed: ${error.runtimeType}',
              'Warmup',
            );
          }
        }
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
