import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/platform/platform_capabilities.dart';
import 'package:lfn_launcher/core/storage/replication_queue_startup_gate.dart';
import 'package:lfn_launcher/core/utils/hive_storage_helper.dart';
import 'package:lfn_launcher/data/services/auth_provider.dart';
import 'package:lfn_launcher/data/services/fixed_tag/fixed_tag_usage_record_store.dart';
import 'package:lfn_launcher/data/services/metadata/cache_manager.dart';
import 'package:lfn_launcher/data/services/statistics_cache_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/providers/agent_chat_notifier.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_local_favorites_provider.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_provider.dart';
import 'package:lfn_launcher/presentation/providers/startup_initialization_provider.dart';
import 'package:lfn_launcher/presentation/providers/tag_library_page_provider.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String> getApplicationSupportPath() async => p.join(root, 'app');
  @override
  Future<String> getApplicationDocumentsPath() async => p.join(root, 'docs');
  @override
  Future<String> getTemporaryPath() async => p.join(root, 'temp');
  @override
  Future<String> getApplicationCachePath() async => p.join(root, 'cache');
}

class _RestoringAuth extends AuthNotifier {
  @override
  AuthState build() => const AuthState(status: AuthStatus.loading);

  @override
  Future<void> get whenInitialized =>
      throw StateError('Local home must not wait for sign-in');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('手机启动不读历史库，不按桌面浮窗设置恢复助手，也不改写损坏的可选库', () async {
    final root = await Directory.systemTemp.createTemp('lfn_mobile_boot_');
    final platform = PlatformCapabilities.debugOverride;
    final paths = PathProviderPlatform.instance;
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [authNotifierProvider.overrideWith(_RestoringAuth.new)],
    );
    addTearDown(() async {
      container.dispose();
      await Hive.close();
      ReplicationQueueStartupGate.reset();
      StatisticsCacheService.resetPendingInvalidationForTesting();
      PathProviderPlatform.instance = paths;
      PlatformCapabilities.debugOverride = platform;
      await root.delete(recursive: true);
    });
    PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
      TargetPlatform.android,
    );
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({'auto_login': false});
    await HiveStorageHelper.instance.init();
    final path = await HiveStorageHelper.instance.getPath();
    final settings = await Hive.openBox<dynamic>(StorageKeys.settingsBox);
    expect(p.equals(p.dirname(settings.path!), path), isTrue);
    await settings.putAll({
      StorageKeys.agentChatFloatingEnabled: true,
      StorageKeys.agentChatFloatingVisible: true,
      StorageKeys.rightPanelTab: 0,
    });

    const unopened = [
      StorageKeys.historyBox,
      StorageKeys.localMetadataCacheBox,
      StorageKeys.localFavoritesBox,
      StorageKeys.collectionsBox,
      StorageKeys.statisticsCacheBox,
      StorageKeys.fixedTagUsageRecordsBox,
      StorageKeys.fixedTagUsageSnapshotsBox,
    ];
    const invalid = [7, 0, 0, 0, 0, 0, 0, 0];
    for (final name in unopened) {
      await File(p.join(path, '$name.hive')).writeAsBytes(invalid);
    }
    ReplicationQueueStartupGate.close();
    final tasks = container.read(startupInitializationTasksProvider);
    await tasks.initializeCriticalServices();
    await tasks.initializeMainShellData();

    expect(container.read(authNotifierProvider).status, AuthStatus.loading);
    expect(container.read(authNotifierProvider).isAuthenticated, isFalse);
    expect(ReplicationQueueStartupGate.isOpen, isTrue);
    expect(Hive.isBoxOpen(StorageKeys.replicationQueueBox), isTrue);
    expect(Hive.isBoxOpen(StorageKeys.queueExecutionStateBox), isTrue);
    expect(container.read(agentChatNotifierProvider.exists), isFalse);
    expect(container.read(onlineGalleryNotifierProvider.exists), isFalse);
    expect(container.read(onlineGalleryLocalFavoritesProvider.exists), isFalse);
    expect(container.read(tagLibraryPageNotifierProvider.exists), isFalse);
    expect(FixedTagUsageRecordStore().isReady, isFalse);
    await StatisticsCacheService().incrementImageCount(1);
    for (final name in unopened) {
      expect(Hive.isBoxOpen(name), isFalse, reason: name);
      expect(await File(p.join(path, '$name.hive')).readAsBytes(), invalid);
    }
  });

  test('缓存维护等待首次使用，已打开的缓存立即通知且不重复调用', () async {
    final root = await Directory.systemTemp.createTemp('lfn_cache_first_use_');
    Hive.init(root.path);
    addTearDown(() async {
      await Hive.close();
      await root.delete(recursive: true);
    });
    final cache = MetadataCacheManager();
    var calls = 0;
    cache.whenReady(() => calls++);
    expect(Hive.isBoxOpen(StorageKeys.localMetadataCacheBox), isFalse);
    expect(calls, 0);
    await Future.wait([cache.initialize(), cache.initialize()]);
    expect(calls, 1);
    cache.whenReady(() => calls++);
    expect(calls, 2);
  });
}
