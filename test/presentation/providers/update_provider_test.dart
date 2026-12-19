import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/core/services/app_installation_service.dart';
import 'package:lfn_launcher/core/services/update_check_service.dart';
import 'package:lfn_launcher/core/services/update_installer_service.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/models/version/release_asset_info.dart';
import 'package:lfn_launcher/data/models/version/version_info.dart';
import 'package:lfn_launcher/data/services/dlss/dlss_release.dart';
import 'package:lfn_launcher/data/services/dlss/dlss_runtime_manager.dart';
import 'package:lfn_launcher/data/services/dlss/dlss_worker.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/providers/agent_chat_notifier.dart';
import 'package:lfn_launcher/presentation/providers/cloud_sync/cloud_sync_provider_wiring.dart';
import 'package:lfn_launcher/presentation/providers/cloud_sync/cloud_sync_ui_provider.dart';
import 'package:lfn_launcher/presentation/providers/comfyui/comfyui_provider.dart';
import 'package:lfn_launcher/presentation/providers/director_tools_notifier.dart';
import 'package:lfn_launcher/presentation/providers/dlss_provider.dart';
import 'package:lfn_launcher/presentation/providers/generation/novel_ai_upscale_task_provider.dart';
import 'package:lfn_launcher/presentation/providers/image_generation_provider.dart';
import 'package:lfn_launcher/presentation/providers/queue_execution_provider.dart';
import 'package:lfn_launcher/presentation/providers/update_provider.dart';

void main() {
  test('automatic update provider performs the real startup check', () async {
    const versionInfo = VersionInfo(
      version: '2.0.0',
      currentVersion: '1.0.0',
      releaseNotes: 'test',
      isNewer: true,
    );
    final checkService = _MockUpdateCheckService();
    final installer = _MockUpdateInstallerService();
    when(installer.consumeExecutionResult).thenAnswer((_) async => null);
    when(installer.restorePendingUpdate).thenAnswer((_) async => null);
    when(checkService.shouldCheckOnStartup).thenAnswer((_) async => true);
    when(checkService.shouldSilentAutoUpdate).thenReturn(false);
    when(checkService.shouldPromptOnUpdateAvailable).thenReturn(false);
    when(
      () => checkService.checkForUpdates(ignoreSkipped: false),
    ).thenAnswer((_) async => versionInfo);
    final container = ProviderContainer(
      overrides: [
        updateCheckServiceReadyProvider.overrideWith(
          (ref) async => checkService,
        ),
        updateCheckServiceProvider.overrideWithValue(checkService),
        updateInstallerServiceProvider.overrideWithValue(installer),
      ],
    );
    addTearDown(container.dispose);

    await container.read(automaticUpdateCheckProvider(onStartup: true).future);

    final state = container.read(updateStateProvider);
    expect(state.status, UpdateStatus.available);
    expect(state.versionInfo, versionInfo);
    expect(state.notificationVisible, isTrue);
    verify(checkService.shouldCheckOnStartup).called(1);
    verify(() => checkService.checkForUpdates(ignoreSkipped: false)).called(1);
  });

  test(
    'manual check exposes a safe typed failure without raw exception text',
    () async {
      final checkService = _MockUpdateCheckService();
      when(checkService.clearReminder).thenAnswer((_) async {});
      when(() => checkService.checkForUpdates(ignoreSkipped: true)).thenThrow(
        const UpdateCheckException(
          '检查更新失败',
          type: UpdateCheckFailureType.rateLimited,
          originalError: 'raw Dio stack and proxy details',
        ),
      );
      final container = ProviderContainer(
        overrides: [updateCheckServiceProvider.overrideWithValue(checkService)],
      );
      addTearDown(container.dispose);

      await container
          .read(updateStateNotifierProvider.notifier)
          .checkForUpdates(manual: true);

      final state = container.read(updateStateNotifierProvider);
      expect(state.status, UpdateStatus.error);
      expect(state.checkFailureType, UpdateCheckFailureType.rateLimited);
      expect(state.installFailure, isNull);
    },
  );

  group('install failures are exposed as types for localization', () {
    setUpAll(() => registerFallbackValue(Duration.zero));

    const asset = ReleaseAssetInfo(
      type: ReleaseAssetType.windowsPortable,
      platform: 'windows',
      fileName: 'update.zip',
      downloadUrl: 'https://example.test/update.zip',
      sha256: 'hash',
      size: 7,
    );
    const versionInfo = VersionInfo(
      version: '2.0.0',
      currentVersion: '1.0.0',
      releaseNotes: 'test',
      primaryAsset: asset,
      assets: [asset],
      isNewer: true,
    );

    Future<ProviderContainer> downloadIn(_ScriptedInstaller installer) async {
      final checkService = _MockUpdateCheckService();
      when(
        () => checkService.checkForUpdates(ignoreSkipped: false),
      ).thenAnswer((_) async => versionInfo);
      when(checkService.shouldSilentAutoUpdate).thenReturn(false);
      when(checkService.clearReminder).thenAnswer((_) async {});
      when(
        () => checkService.remindLater(delay: any(named: 'delay')),
      ).thenAnswer((_) async {});
      final container = ProviderContainer(
        overrides: [
          updateCheckServiceProvider.overrideWithValue(checkService),
          updateInstallerServiceProvider.overrideWithValue(installer),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(updateStateNotifierProvider.notifier);
      await notifier.checkForUpdates();
      await notifier.downloadUpdate();
      if (container.read(updateStateNotifierProvider).hasDownloadedUpdate) {
        await notifier.installAndRestart();
      }
      return container;
    }

    Future<UpdateState> download(_ScriptedInstaller installer) async {
      final container = await downloadIn(installer);
      return container.read(updateStateNotifierProvider);
    }

    Future<UpdateState> initializeWith(UpdateExecutionResult result) async {
      final installer = _MockUpdateInstallerService();
      when(installer.consumeExecutionResult).thenAnswer((_) async => result);
      when(installer.restorePendingUpdate).thenAnswer((_) async => null);
      final container = ProviderContainer(
        overrides: [
          updateCheckServiceProvider.overrideWithValue(
            _MockUpdateCheckService(),
          ),
          updateInstallerServiceProvider.overrideWithValue(installer),
        ],
      );
      addTearDown(container.dispose);
      await container.read(updateStateNotifierProvider.notifier).initialize();
      return container.read(updateStateNotifierProvider);
    }

    test('download failure keeps the release and its failure type', () async {
      final state = await download(
        _ScriptedInstaller(
          downloadError: const UpdateInstallException(
            '磁盘空间不足，无法保存更新包',
            failure: UpdateInstallFailure.diskFull,
          ),
        ),
      );

      expect(state.status, UpdateStatus.error);
      expect(state.versionInfo, versionInfo);
      expect(state.installFailure, UpdateInstallFailure.diskFull);
      expect(state.checkFailureType, isNull);
    });

    test('remind later and re-show keep the failure type', () async {
      final container = await downloadIn(
        _ScriptedInstaller(
          downloadError: const UpdateInstallException(
            '磁盘空间不足，无法保存更新包',
            failure: UpdateInstallFailure.diskFull,
          ),
        ),
      );
      final notifier = container.read(updateStateNotifierProvider.notifier);

      await notifier.remindLater(delay: const Duration(days: 1));
      expect(
        container.read(updateStateNotifierProvider).notificationVisible,
        isFalse,
      );
      notifier.showNotification();

      final state = container.read(updateStateNotifierProvider);
      expect(state.notificationVisible, isTrue);
      expect(state.status, UpdateStatus.error);
      expect(state.installFailure, UpdateInstallFailure.diskFull);
    });

    test('unexpected errors fall back to the unknown install failure', () async {
      final state = await download(
        _ScriptedInstaller(downloadError: StateError('raw internal detail')),
      );

      expect(state.status, UpdateStatus.error);
      expect(state.installFailure, UpdateInstallFailure.unknown);
    });

    test('install failure keeps the verified package for a retry', () async {
      final downloaded = DownloadedUpdate(
        file: File('update.zip'),
        asset: asset,
        version: versionInfo.version,
      );
      final state = await download(
        _ScriptedInstaller(
          downloaded: downloaded,
          installError: const UpdateInstallException(
            '更新程序未能启动',
            failure: UpdateInstallFailure.updaterNotStarted,
          ),
        ),
      );

      expect(state.status, UpdateStatus.error);
      expect(state.downloadedUpdate, same(downloaded));
      expect(state.installFailure, UpdateInstallFailure.updaterNotStarted);
    });

    test('a failed updater run reports its log', () async {
      final state = await initializeWith(
        const UpdateExecutionResult(
          success: false,
          version: '2.0.0',
          logPath: r'C:\Temp\update_2.0.0.log',
        ),
      );

      expect(state.status, UpdateStatus.error);
      expect(state.installFailure, UpdateInstallFailure.installFailed);
      expect(state.errorLogPath, r'C:\Temp\update_2.0.0.log');
      expect(state.notificationVisible, isTrue);
    });

    test('an interrupted updater run is reported separately', () async {
      final state = await initializeWith(
        const UpdateExecutionResult(
          success: false,
          version: '2.0.0',
          interrupted: true,
        ),
      );

      expect(state.installFailure, UpdateInstallFailure.installInterrupted);
      expect(state.errorLogPath, isNull);
    });
  });

  test(
    'completed download wins a cancellation at the commit boundary',
    () async {
      const asset = ReleaseAssetInfo(
        type: ReleaseAssetType.windowsPortable,
        platform: 'windows',
        fileName: 'update.zip',
        downloadUrl: 'https://example.test/update.zip',
        sha256: 'hash',
        size: 7,
      );
      const versionInfo = VersionInfo(
        version: '2.0.0',
        currentVersion: '1.0.0',
        releaseNotes: 'test',
        primaryAsset: asset,
        assets: [asset],
        isNewer: true,
      );
      final downloaded = DownloadedUpdate(
        file: File('update.zip'),
        asset: asset,
        version: versionInfo.version,
      );
      final checkService = _MockUpdateCheckService();
      when(
        () => checkService.checkForUpdates(ignoreSkipped: false),
      ).thenAnswer((_) async => versionInfo);
      when(checkService.shouldSilentAutoUpdate).thenReturn(false);
      when(checkService.clearReminder).thenAnswer((_) async {});
      final container = ProviderContainer(
        overrides: [
          updateCheckServiceProvider.overrideWithValue(checkService),
          updateInstallerServiceProvider.overrideWithValue(
            _CommitBoundaryInstaller(downloaded),
          ),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(updateStateNotifierProvider.notifier);

      await notifier.checkForUpdates();
      await notifier.downloadUpdate();

      final state = container.read(updateStateNotifierProvider);
      expect(state.status, UpdateStatus.downloaded);
      expect(state.downloadedUpdate, same(downloaded));
      expect(state.downloadProgress, 1);
    },
  );

  group('silent auto-update and auto-prompt eligibility', () {
    const windowsAsset = ReleaseAssetInfo(
      type: ReleaseAssetType.windowsPortable,
      platform: 'windows',
      fileName: 'LFN_Windows_x64_2.0.0_Portable.zip',
      downloadUrl:
          'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/download/v2.0.0/LFN_Windows_x64_2.0.0_Portable.zip',
      sha256: 'hash',
      size: 7,
    );
    const stableWindowsInfo = VersionInfo(
      version: '2.0.0',
      currentVersion: '1.0.0',
      name: 'Love for NAI v2.0.0',
      htmlUrl:
          'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/tag/v2.0.0',
      downloadUrl:
          'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/download/v2.0.0/LFN_Windows_x64_2.0.0_Portable.zip',
      primaryAsset: windowsAsset,
      assets: [windowsAsset],
      isNewer: true,
    );

    test(
      'silent update downloads and installs automatically when stable and idle',
      () async {
        final downloaded = DownloadedUpdate(
          file: File('update.zip'),
          asset: windowsAsset,
          version: stableWindowsInfo.version,
        );
        final installer = _CountingInstaller(downloaded: downloaded);
        final checkService = _MockUpdateCheckService();
        when(checkService.shouldSilentAutoUpdate).thenReturn(true);
        when(checkService.shouldPromptOnUpdateAvailable).thenReturn(true);
        when(
          () => checkService.checkForUpdates(ignoreSkipped: false),
        ).thenAnswer((_) async => stableWindowsInfo);

        final container = ProviderContainer(
          overrides: [
            updateCheckServiceProvider.overrideWithValue(checkService),
            updateInstallerServiceProvider.overrideWithValue(installer),
            imageGenerationNotifierProvider.overrideWith(
              () => _BusyImageGenerationNotifier(false),
            ),
            queueExecutionNotifierProvider.overrideWith(
              () => _TestQueueExecutionNotifier(QueueExecutionStatus.idle),
            ),
          ],
        );
        addTearDown(container.dispose);

        final notifier = container.read(updateStateNotifierProvider.notifier);
        await notifier.checkForUpdates();

        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 1);
        final state = container.read(updateStateNotifierProvider);
        expect(state.status, UpdateStatus.installing);
        expect(notifier.consumeAutoPromptEligibility('2.0.0'), isFalse);
      },
    );

    test(
      'silent update defers restart while generation or queue tasks are active',
      () async {
        final downloaded = DownloadedUpdate(
          file: File('update.zip'),
          asset: windowsAsset,
          version: stableWindowsInfo.version,
        );
        final installer = _CountingInstaller(downloaded: downloaded);
        final checkService = _MockUpdateCheckService();
        when(checkService.shouldSilentAutoUpdate).thenReturn(true);
        when(
          () => checkService.checkForUpdates(ignoreSkipped: false),
        ).thenAnswer((_) async => stableWindowsInfo);

        final busyGen = _BusyImageGenerationNotifier(true);
        final busyQueue = _TestQueueExecutionNotifier(
          QueueExecutionStatus.running,
        );
        final container = ProviderContainer(
          overrides: [
            updateCheckServiceProvider.overrideWithValue(checkService),
            updateInstallerServiceProvider.overrideWithValue(installer),
            imageGenerationNotifierProvider.overrideWith(() => busyGen),
            queueExecutionNotifierProvider.overrideWith(() => busyQueue),
          ],
        );
        addTearDown(container.dispose);

        final genSub = container.listen(
          imageGenerationNotifierProvider,
          (_, _) {},
          fireImmediately: true,
        );
        final queueSub = container.listen(
          queueExecutionNotifierProvider,
          (_, _) {},
          fireImmediately: true,
        );
        addTearDown(genSub.close);
        addTearDown(queueSub.close);

        final notifier = container.read(updateStateNotifierProvider.notifier);
        await notifier.checkForUpdates();

        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 0);
        var state = container.read(updateStateNotifierProvider);
        expect(state.status, UpdateStatus.downloaded);
        expect(state.pendingSilentInstall, isTrue);
        expect(state.notificationVisible, isTrue);

        busyGen.setBusy(false);
        busyQueue.setStatus(QueueExecutionStatus.idle);
        await notifier.tryCompletePendingSilentInstall();

        expect(installer.installCalls, 1);
        state = container.read(updateStateNotifierProvider);
        expect(state.status, UpdateStatus.installing);
        expect(state.pendingSilentInstall, isFalse);
      },
    );

    test(
      'silent update rejects prerelease, preview builds, and macOS builds',
      () async {
        const previewAsset = ReleaseAssetInfo(
          type: ReleaseAssetType.windowsPortable,
          platform: 'windows',
          fileName: 'LFN_Windows_x64_2.0.0+1_Portable.zip',
          downloadUrl:
              'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/download/preview-2.0.0-build1/LFN_Windows_x64_2.0.0_Portable.zip',
          sha256: 'hash',
          size: 7,
        );
        const macAsset = ReleaseAssetInfo(
          type: ReleaseAssetType.macosPortable,
          platform: 'macos',
          fileName: 'LFN_macOS_2.0.0_Portable.zip',
          downloadUrl:
              'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/download/v2.0.0/LFN_macOS_2.0.0_Portable.zip',
          sha256: 'hash',
          size: 7,
        );
        final candidates = <VersionInfo>[
          stableWindowsInfo.copyWith(version: '2.0.0-beta.1'),
          const VersionInfo(
            version: '2.0.0+1',
            currentVersion: '1.0.0',
            name: 'Love for NAI preview-2.0.0-build1',
            htmlUrl:
                'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/tag/preview-2.0.0-build1',
            downloadUrl:
                'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/download/preview-2.0.0-build1/LFN_Windows_x64_2.0.0_Portable.zip',
            primaryAsset: previewAsset,
            assets: [previewAsset],
            isNewer: true,
          ),
          const VersionInfo(
            version: '2.0.0',
            currentVersion: '1.0.0',
            htmlUrl:
                'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/tag/v2.0.0',
            primaryAsset: macAsset,
            assets: [macAsset],
            isNewer: true,
          ),
        ];

        for (final candidate in candidates) {
          expect(candidate.supportsSilentAutoUpdate, isFalse);
          final installer = _CountingInstaller();
          final checkService = _MockUpdateCheckService();
          when(checkService.shouldSilentAutoUpdate).thenReturn(true);
          when(checkService.shouldPromptOnUpdateAvailable).thenReturn(true);
          when(
            () => checkService.checkForUpdates(ignoreSkipped: false),
          ).thenAnswer((_) async => candidate);

          final container = ProviderContainer(
            overrides: [
              updateCheckServiceProvider.overrideWithValue(checkService),
              updateInstallerServiceProvider.overrideWithValue(installer),
            ],
          );
          final notifier = container.read(updateStateNotifierProvider.notifier);
          await notifier.checkForUpdates();

          expect(installer.downloadCalls, 0);
          expect(installer.installCalls, 0);
          final state = container.read(updateStateNotifierProvider);
          expect(state.status, UpdateStatus.available);
          expect(state.notificationVisible, isTrue);
          expect(notifier.consumeAutoPromptEligibility(candidate.version), isTrue);
          container.dispose();
        }
      },
    );

    test(
      'android silent update downloads and launches system installer once',
      () async {
        const apkAsset = ReleaseAssetInfo(
          type: ReleaseAssetType.androidApk,
          platform: 'android',
          fileName: 'LFN_Android_2.0.0_arm64-v8a.apk',
          abi: 'arm64-v8a',
          downloadUrl:
              'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/download/v2.0.0/LFN_Android_2.0.0_arm64-v8a.apk',
          sha256: 'hash',
          size: 7,
        );
        const apkInfo = VersionInfo(
          version: '2.0.0',
          currentVersion: '1.0.0',
          htmlUrl:
              'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/tag/v2.0.0',
          downloadUrl:
              'https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/download/v2.0.0/LFN_Android_2.0.0_arm64-v8a.apk',
          primaryAsset: apkAsset,
          assets: [apkAsset],
          isNewer: true,
        );
        final downloaded = DownloadedUpdate(
          file: File('update.apk'),
          asset: apkAsset,
          version: apkInfo.version,
        );
        final installer = _CountingInstaller(downloaded: downloaded);
        final checkService = _MockUpdateCheckService();
        when(checkService.shouldSilentAutoUpdate).thenReturn(true);
        when(
          () => checkService.remindLater(delay: any(named: 'delay')),
        ).thenAnswer((_) async {});
        when(
          () => checkService.checkForUpdates(ignoreSkipped: false),
        ).thenAnswer((_) async => apkInfo);

        final container = ProviderContainer(
          overrides: [
            updateCheckServiceProvider.overrideWithValue(checkService),
            updateInstallerServiceProvider.overrideWithValue(installer),
          ],
        );
        addTearDown(container.dispose);

        final notifier = container.read(updateStateNotifierProvider.notifier);
        await notifier.checkForUpdates();

        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 1);
        verify(() => checkService.remindLater()).called(1);
        final state = container.read(updateStateNotifierProvider);
        expect(state.status, UpdateStatus.downloaded);
        expect(state.notificationVisible, isFalse);

        // 同一版本再次自动检查不会重复下载/调起安装
        await notifier.checkForUpdates();
        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 1);
      },
    );

    test(
      'enabling silent auto-update immediately triggers download when an update is already available',
      () async {
        final downloaded = DownloadedUpdate(
          file: File('update.zip'),
          asset: windowsAsset,
          version: stableWindowsInfo.version,
        );
        final installer = _CountingInstaller(downloaded: downloaded);
        final checkService = _MockUpdateCheckService();
        var silentEnabled = false;
        when(checkService.shouldSilentAutoUpdate).thenAnswer(
          (_) => silentEnabled,
        );
        when(() => checkService.setSilentAutoUpdate(any())).thenAnswer((
          invocation,
        ) async {
          silentEnabled = invocation.positionalArguments.first as bool;
        });
        when(
          () => checkService.checkForUpdates(ignoreSkipped: false),
        ).thenAnswer((_) async => stableWindowsInfo);

        final container = ProviderContainer(
          overrides: [
            updateCheckServiceProvider.overrideWithValue(checkService),
            updateInstallerServiceProvider.overrideWithValue(installer),
            imageGenerationNotifierProvider.overrideWith(
              () => _BusyImageGenerationNotifier(false),
            ),
            queueExecutionNotifierProvider.overrideWith(
              () => _TestQueueExecutionNotifier(QueueExecutionStatus.idle),
            ),
          ],
        );
        addTearDown(container.dispose);

        final notifier = container.read(updateStateNotifierProvider.notifier);
        await notifier.checkForUpdates();
        expect(installer.downloadCalls, 0);

        await notifier.setSilentAutoUpdate(true);
        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 1);
      },
    );

    test(
      'hasActiveBackgroundWork never eagerly initializes lazy subsystem providers',
      () {
        var initializedCount = 0;
        final container = ProviderContainer(
          overrides: [
            imageGenerationNotifierProvider.overrideWith(() {
              initializedCount++;
              return _BusyImageGenerationNotifier(false);
            }),
            queueExecutionNotifierProvider.overrideWith(() {
              initializedCount++;
              return _TestQueueExecutionNotifier(QueueExecutionStatus.idle);
            }),
            dlssProvider.overrideWith(() {
              initializedCount++;
              return DlssNotifier(_testDlssController());
            }),
            cloudSyncApplicationStateProvider.overrideWith(() {
              initializedCount++;
              return CloudSyncApplicationStateNotifier();
            }),
          ],
        );
        addTearDown(container.dispose);

        final notifier = container.read(updateStateNotifierProvider.notifier);
        expect(notifier.hasActiveBackgroundWork(), isFalse);
        expect(initializedCount, 0);
        expect(
          container.read(imageGenerationNotifierProvider.exists),
          isFalse,
        );
        expect(
          container.read(batchGenerationNotifierProvider.exists),
          isFalse,
        );
        expect(
          container.read(streamGenerationNotifierProvider.exists),
          isFalse,
        );
        expect(container.read(novelAiUpscaleTaskProvider.exists), isFalse);
        expect(container.read(tiledUpscaleActivityProvider.exists), isFalse);
        expect(container.read(directorToolsNotifierProvider.exists), isFalse);
        expect(container.read(queueExecutionNotifierProvider.exists), isFalse);
        expect(container.read(comfyUITaskProvider.exists), isFalse);
        expect(container.read(agentChatNotifierProvider.exists), isFalse);
        expect(container.read(dlssProvider.exists), isFalse);
        expect(
          container.read(cloudSyncApplicationStateProvider.exists),
          isFalse,
        );
      },
    );

    test(
      'silent update defers restart while DLSS work is active',
      () async {
        final downloaded = DownloadedUpdate(
          file: File('update.zip'),
          asset: windowsAsset,
          version: stableWindowsInfo.version,
        );
        final installer = _CountingInstaller(downloaded: downloaded);
        final checkService = _MockUpdateCheckService();
        when(checkService.shouldSilentAutoUpdate).thenReturn(true);
        when(
          () => checkService.checkForUpdates(ignoreSkipped: false),
        ).thenAnswer((_) async => stableWindowsInfo);

        final dlss = _testDlssController()..busy = true;
        final container = ProviderContainer(
          overrides: [
            updateCheckServiceProvider.overrideWithValue(checkService),
            updateInstallerServiceProvider.overrideWithValue(installer),
            dlssProvider.overrideWith(() => DlssNotifier(dlss)),
          ],
        );
        addTearDown(container.dispose);

        final dlssSub = container.listen(
          dlssProvider,
          (_, _) {},
          fireImmediately: true,
        );
        addTearDown(dlssSub.close);

        final notifier = container.read(updateStateNotifierProvider.notifier);
        await notifier.checkForUpdates();

        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 0);
        expect(
          container.read(updateStateNotifierProvider).pendingSilentInstall,
          isTrue,
        );

        dlss.busy = false;
        await notifier.tryCompletePendingSilentInstall();

        expect(installer.installCalls, 1);
        expect(
          container.read(updateStateNotifierProvider).status,
          UpdateStatus.installing,
        );
      },
    );

    test(
      'silent update defers restart while Cloud Sync is active',
      () async {
        final downloaded = DownloadedUpdate(
          file: File('update.zip'),
          asset: windowsAsset,
          version: stableWindowsInfo.version,
        );
        final installer = _CountingInstaller(downloaded: downloaded);
        final checkService = _MockUpdateCheckService();
        when(checkService.shouldSilentAutoUpdate).thenReturn(true);
        when(
          () => checkService.checkForUpdates(ignoreSkipped: false),
        ).thenAnswer((_) async => stableWindowsInfo);

        final container = ProviderContainer(
          overrides: [
            updateCheckServiceProvider.overrideWithValue(checkService),
            updateInstallerServiceProvider.overrideWithValue(installer),
          ],
        );
        addTearDown(container.dispose);

        final syncSub = container.listen(
          cloudSyncApplicationStateProvider,
          (_, _) {},
          fireImmediately: true,
        );
        addTearDown(syncSub.close);
        container
            .read(cloudSyncApplicationStateProvider.notifier)
            .setUiState(
              const CloudSyncUiState(
                activityStatus: CloudSyncActivityStatus.syncing,
              ),
            );

        final notifier = container.read(updateStateNotifierProvider.notifier);
        await notifier.checkForUpdates();

        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 0);
        expect(
          container.read(updateStateNotifierProvider).pendingSilentInstall,
          isTrue,
        );

        container
            .read(cloudSyncApplicationStateProvider.notifier)
            .setUiState(const CloudSyncUiState());
        await notifier.tryCompletePendingSilentInstall();

        expect(installer.installCalls, 1);
        expect(
          container.read(updateStateNotifierProvider).status,
          UpdateStatus.installing,
        );
      },
    );

    test(
      'silent update defers restart while Tiled Upscale is active',
      () async {
        final downloaded = DownloadedUpdate(
          file: File('update.zip'),
          asset: windowsAsset,
          version: stableWindowsInfo.version,
        );
        final installer = _CountingInstaller(downloaded: downloaded);
        final checkService = _MockUpdateCheckService();
        when(checkService.shouldSilentAutoUpdate).thenReturn(true);
        when(
          () => checkService.checkForUpdates(ignoreSkipped: false),
        ).thenAnswer((_) async => stableWindowsInfo);

        final container = ProviderContainer(
          overrides: [
            updateCheckServiceProvider.overrideWithValue(checkService),
            updateInstallerServiceProvider.overrideWithValue(installer),
          ],
        );
        addTearDown(container.dispose);

        final tiledSub = container.listen(
          tiledUpscaleActivityProvider,
          (_, _) {},
          fireImmediately: true,
        );
        addTearDown(tiledSub.close);
        container.read(tiledUpscaleActivityProvider.notifier).beginRun();

        final notifier = container.read(updateStateNotifierProvider.notifier);
        await notifier.checkForUpdates();

        expect(installer.downloadCalls, 1);
        expect(installer.installCalls, 0);
        expect(
          container.read(updateStateNotifierProvider).pendingSilentInstall,
          isTrue,
        );

        container.read(tiledUpscaleActivityProvider.notifier).endRun();
        await notifier.tryCompletePendingSilentInstall();

        expect(installer.installCalls, 1);
        expect(
          container.read(updateStateNotifierProvider).status,
          UpdateStatus.installing,
        );
      },
    );
  });
}

DlssController _testDlssController() {
  final dio = Dio();
  return DlssController(
    _DummyLocalStorage(),
    DlssRuntimeManager(dio: dio),
    DlssReleaseSource(dio),
    DlssWorker(),
  );
}

class _DummyLocalStorage extends LocalStorageService {
  final Map<String, Object?> _settings = {};

  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (_settings[key] as T?) ?? defaultValue;

  @override
  Future<void> setSetting<T>(String key, T value) async {
    _settings[key] = value;
  }

  @override
  Future<void> deleteSetting(String key) async {
    _settings.remove(key);
  }
}

class _MockUpdateCheckService extends Mock implements UpdateCheckService {}

class _MockUpdateInstallerService extends Mock
    implements UpdateInstallerService {}

class _SupportedInstallationService extends AppInstallationService {
  @override
  bool get supportsInAppInstall => true;
}

class _CommitBoundaryInstaller extends UpdateInstallerService {
  _CommitBoundaryInstaller(this.downloaded)
    : super(dio: Dio(), installationService: _SupportedInstallationService());

  final DownloadedUpdate downloaded;

  @override
  Future<DownloadedUpdate> downloadUpdate(
    VersionInfo versionInfo, {
    void Function(UpdateDownloadProgress progress)? onProgress,
    CancelToken? cancelToken,
  }) async {
    cancelToken?.cancel('completed at the cancellation boundary');
    return downloaded;
  }
}

class _ScriptedInstaller extends UpdateInstallerService {
  _ScriptedInstaller({this.downloaded, this.downloadError, this.installError})
    : super(dio: Dio(), installationService: _SupportedInstallationService());

  final DownloadedUpdate? downloaded;
  final Object? downloadError;
  final Object? installError;

  @override
  Future<DownloadedUpdate> downloadUpdate(
    VersionInfo versionInfo, {
    void Function(UpdateDownloadProgress progress)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final error = downloadError;
    if (error != null) throw error;
    return downloaded!;
  }

  @override
  Future<void> installAndRestart(DownloadedUpdate update) async {
    final error = installError;
    if (error != null) throw error;
  }
}

class _CountingInstaller extends UpdateInstallerService {
  _CountingInstaller({this.downloaded})
    : super(dio: Dio(), installationService: _SupportedInstallationService());

  final DownloadedUpdate? downloaded;
  int downloadCalls = 0;
  int installCalls = 0;

  @override
  Future<DownloadedUpdate> downloadUpdate(
    VersionInfo versionInfo, {
    void Function(UpdateDownloadProgress progress)? onProgress,
    CancelToken? cancelToken,
  }) async {
    downloadCalls++;
    return downloaded!;
  }

  @override
  Future<void> installAndRestart(DownloadedUpdate update) async {
    installCalls++;
  }
}

class _BusyImageGenerationNotifier extends ImageGenerationNotifier {
  _BusyImageGenerationNotifier(this._initialBusy);
  final bool _initialBusy;

  @override
  ImageGenerationState build() =>
      ImageGenerationState(isSubmitting: _initialBusy);

  void setBusy(bool value) {
    state = state.copyWith(isSubmitting: value);
  }
}

class _TestQueueExecutionNotifier extends QueueExecutionNotifier {
  _TestQueueExecutionNotifier(this._initialStatus);
  final QueueExecutionStatus _initialStatus;

  @override
  QueueExecutionState build() => QueueExecutionState(status: _initialStatus);

  void setStatus(QueueExecutionStatus status) {
    state = state.copyWith(status: status);
  }
}
