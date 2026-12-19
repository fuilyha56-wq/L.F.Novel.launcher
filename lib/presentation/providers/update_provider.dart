import 'dart:async';

import 'package:dio/dio.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/services/update_check_service.dart';
import '../../core/services/update_installer_service.dart';
import '../../core/utils/app_logger.dart';
import '../../data/models/version/release_asset_info.dart';
import '../../data/models/version/version_info.dart';
import '../../data/services/tiled_upscale/tiled_upscale_service.dart';
import '../agent_chat/providers/agent_chat_notifier.dart';
import 'cloud_sync/cloud_sync_provider_wiring.dart';
import 'comfyui/comfyui_provider.dart';
import 'director_tools_notifier.dart';
import 'dlss_provider.dart';
import 'generation/novel_ai_upscale_task_provider.dart';
import 'image_generation_provider.dart';
import 'queue_execution_provider.dart';

part 'update_provider.g.dart';

enum UpdateStatus {
  idle,
  checking,
  available,
  downloading,
  downloaded,
  installing,
  upToDate,
  error,
}

class UpdateState {
  final UpdateStatus status;
  final VersionInfo? versionInfo;
  final UpdateCheckFailureType? checkFailureType;
  final UpdateInstallFailure? installFailure;

  /// 上次更新脚本留下的日志，随安装失败一起展示。
  final String? errorLogPath;
  final double downloadProgress;
  final int receivedBytes;
  final int totalBytes;
  final int downloadBytesPerSecond;
  final DownloadedUpdate? downloadedUpdate;

  /// 是否显示全局更新提示；状态本身保留，以便设置页仍能重新打开。
  final bool notificationVisible;

  /// 最近一次自动检测到的版本（用于区分自动检测与手动检查，不覆盖手工弹窗流程）。
  final String? autoDetectedVersion;

  /// 静默自动更新因在途任务延后重启时为 true，任务全部空闲后可继续完成安装。
  final bool pendingSilentInstall;

  const UpdateState({
    this.status = UpdateStatus.idle,
    this.versionInfo,
    this.checkFailureType,
    this.installFailure,
    this.errorLogPath,
    this.downloadProgress = 0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.downloadBytesPerSecond = 0,
    this.downloadedUpdate,
    this.notificationVisible = false,
    this.autoDetectedVersion,
    this.pendingSilentInstall = false,
  });

  UpdateState copyWith({
    UpdateStatus? status,
    VersionInfo? versionInfo,
    UpdateCheckFailureType? checkFailureType,
    UpdateInstallFailure? installFailure,
    String? errorLogPath,
    double? downloadProgress,
    int? receivedBytes,
    int? totalBytes,
    int? downloadBytesPerSecond,
    DownloadedUpdate? downloadedUpdate,
    bool? notificationVisible,
    String? autoDetectedVersion,
    bool clearAutoDetectedVersion = false,
    bool? pendingSilentInstall,
  }) {
    // 失败详情属于当前状态：只改提示可见性等字段时沿用，切换状态时清空
    final keepsFailure = status == null;
    return UpdateState(
      status: status ?? this.status,
      versionInfo: versionInfo ?? this.versionInfo,
      checkFailureType:
          checkFailureType ?? (keepsFailure ? this.checkFailureType : null),
      installFailure:
          installFailure ?? (keepsFailure ? this.installFailure : null),
      errorLogPath: errorLogPath ?? (keepsFailure ? this.errorLogPath : null),
      downloadProgress: downloadProgress ?? this.downloadProgress,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      downloadBytesPerSecond:
          downloadBytesPerSecond ?? this.downloadBytesPerSecond,
      downloadedUpdate: downloadedUpdate ?? this.downloadedUpdate,
      notificationVisible: notificationVisible ?? this.notificationVisible,
      autoDetectedVersion: clearAutoDetectedVersion
          ? null
          : (autoDetectedVersion ?? this.autoDetectedVersion),
      pendingSilentInstall: pendingSilentInstall ?? this.pendingSilentInstall,
    );
  }

  bool get hasNewVersion =>
      status == UpdateStatus.available ||
      status == UpdateStatus.downloading ||
      status == UpdateStatus.downloaded ||
      status == UpdateStatus.installing ||
      (status == UpdateStatus.error && versionInfo != null);

  bool get hasDownloadedUpdate => downloadedUpdate != null;

  // 兼容现有 UI 字段名。
  int get downloadedBytes => receivedBytes;
  int get downloadSpeedBytesPerSecond => downloadBytesPerSecond;
  bool get hasUpdate => hasNewVersion;
  bool get isChecking => status == UpdateStatus.checking;
}

@Riverpod(keepAlive: true)
class UpdateStateNotifier extends _$UpdateStateNotifier {
  CancelToken? _downloadCancelToken;
  Timer? _reminderTimer;
  Timer? _pendingSilentInstallTimer;
  bool _initialized = false;
  bool _silentFlowRunning = false;
  final Set<String> _silentAttemptedVersions = <String>{};
  final Set<String> _autoPromptedVersions = <String>{};

  @override
  UpdateState build() {
    ref.onDispose(() {
      _downloadCancelToken?.cancel();
      _reminderTimer?.cancel();
      _pendingSilentInstallTimer?.cancel();
    });
    return const UpdateState();
  }

  /// 恢复待安装包和上一次独立更新脚本的结果。
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    final installer = ref.read(updateInstallerServiceProvider);
    final result = await installer.consumeExecutionResult();
    final restored = await installer.restorePendingUpdate();
    final checkService = ref.read(updateCheckServiceProvider);

    if (restored != null &&
        VersionInfoComparator.isNewer(
          restored.versionInfo.version,
          checkService.currentVersion,
        )) {
      if (result != null && !result.success) {
        state = UpdateState(
          status: UpdateStatus.error,
          versionInfo: restored.versionInfo,
          downloadedUpdate: restored.update,
          installFailure: _executionFailureOf(result),
          errorLogPath: result.logPath,
          notificationVisible: true,
        );
      } else {
        final reminderDue = checkService.isReminderDue();
        state = UpdateState(
          status: UpdateStatus.downloaded,
          versionInfo: restored.versionInfo,
          downloadedUpdate: restored.update,
          downloadProgress: 1,
          receivedBytes: await restored.update.file.length(),
          totalBytes:
              restored.update.asset.size ?? await restored.update.file.length(),
          notificationVisible: reminderDue,
        );
        if (!reminderDue) {
          _scheduleReminder(
            checkService.reminderDelayRemaining ??
                UpdateCheckService.defaultReminderDelay,
          );
        }
      }
      return;
    }
    if (restored != null) {
      await installer.discardPendingUpdate(restored.update);
      if (result?.version == restored.versionInfo.version) return;
    }

    if (result != null && !result.success) {
      state = UpdateState(
        status: UpdateStatus.error,
        installFailure: _executionFailureOf(result),
        errorLogPath: result.logPath,
        notificationVisible: true,
      );
    }
  }

  /// 检查更新。
  ///
  /// 自动检查保持安静，仅在发现新版本时显示全局提示；手动检查会展示
  /// “已是最新版”和错误状态，并允许重新查看曾经跳过的版本。
  Future<void> checkForUpdates({bool manual = false}) async {
    final service = ref.read(updateCheckServiceProvider);
    if (manual) {
      await service.clearReminder();
      state = const UpdateState(status: UpdateStatus.checking);
    }

    try {
      final versionInfo = await service.checkForUpdates(ignoreSkipped: manual);
      if (versionInfo != null) {
        state = UpdateState(
          status: UpdateStatus.available,
          versionInfo: versionInfo,
          notificationVisible: true,
          autoDetectedVersion: manual ? null : versionInfo.version,
        );
        if (!manual) {
          await _maybeRunSilentAutoUpdate(service, versionInfo);
        }
      } else if (manual) {
        state = const UpdateState(status: UpdateStatus.upToDate);
      } else if (!state.hasDownloadedUpdate) {
        state = const UpdateState();
      }
    } catch (error, stackTrace) {
      AppLogger.w('Update check failed: $error', 'UpdateNotifier');
      AppLogger.d('$stackTrace', 'UpdateNotifier');
      if (manual) {
        state = UpdateState(
          status: UpdateStatus.error,
          checkFailureType: error is UpdateCheckException
              ? error.type
              : UpdateCheckFailureType.unknown,
        );
      } else if (!state.hasDownloadedUpdate) {
        state = const UpdateState();
      }
    }
  }

  Future<bool> shouldCheck() {
    return ref.read(updateCheckServiceProvider).shouldCheck();
  }

  Future<void> skipVersion(String version) async {
    await ref.read(updateCheckServiceProvider).skipVersion(version);
    _reminderTimer?.cancel();
    state = const UpdateState();
  }

  Future<void> skipUpdate() async {
    final version = state.versionInfo?.version;
    if (version != null) await skipVersion(version);
  }

  /// 延后全局提示，但保留更新详情和已下载文件。
  Future<void> remindLater({Duration? delay}) async {
    final service = ref.read(updateCheckServiceProvider);
    final reminderDelay = delay ?? UpdateCheckService.defaultReminderDelay;
    await service.remindLater(delay: reminderDelay);
    state = state.copyWith(notificationVisible: false);
    _scheduleReminder(reminderDelay);
  }

  void _scheduleReminder(Duration delay) {
    _reminderTimer?.cancel();
    _reminderTimer = Timer(delay, () {
      if (state.hasNewVersion || state.hasDownloadedUpdate) {
        state = state.copyWith(notificationVisible: true);
      }
    });
  }

  /// 从设置页重新展示当前更新。
  void showNotification() {
    if (state.hasNewVersion || state.hasDownloadedUpdate) {
      state = state.copyWith(notificationVisible: true);
    }
  }

  Future<void> setIncludePrerelease(bool value) async {
    final service = ref.read(updateCheckServiceProvider);
    await service.setIncludePrerelease(value);
  }

  bool getIncludePrerelease() {
    return ref.read(updateCheckServiceProvider).shouldIncludePrerelease();
  }

  Future<void> setPromptOnUpdateAvailable(bool value) async {
    final service = ref.read(updateCheckServiceProvider);
    await service.setPromptOnUpdateAvailable(value);
    if (value &&
        ref.mounted &&
        state.status == UpdateStatus.available &&
        state.notificationVisible &&
        state.autoDetectedVersion != null) {
      state = state.copyWith();
    }
  }

  bool getPromptOnUpdateAvailable() {
    return ref.read(updateCheckServiceProvider).shouldPromptOnUpdateAvailable();
  }

  Future<void> setSilentAutoUpdate(bool value) async {
    final service = ref.read(updateCheckServiceProvider);
    await service.setSilentAutoUpdate(value);
    if (!ref.mounted) return;
    if (value &&
        state.status == UpdateStatus.available &&
        state.versionInfo != null) {
      await _maybeRunSilentAutoUpdate(service, state.versionInfo!);
    } else if (!value &&
        state.status == UpdateStatus.available &&
        state.notificationVisible &&
        state.autoDetectedVersion != null) {
      state = state.copyWith();
    }
  }

  bool getSilentAutoUpdate() {
    return ref.read(updateCheckServiceProvider).shouldSilentAutoUpdate();
  }

  /// 只读检查当前是否满足自动弹窗条件（不消费一次性标记）。
  bool canAutoPrompt(String version) {
    if (_autoPromptedVersions.contains(version)) return false;
    final checkService = ref.read(updateCheckServiceProvider);
    if (!checkService.shouldPromptOnUpdateAvailable()) return false;
    if (state.status != UpdateStatus.available ||
        !state.notificationVisible ||
        state.autoDetectedVersion != version) {
      return false;
    }
    if (checkService.shouldSilentAutoUpdate() &&
        (state.versionInfo?.supportsSilentAutoUpdate ?? false)) {
      return false;
    }
    return true;
  }

  /// 判断当前是否适合自动弹出更新确认对话框，并在消费后标记该版本已在本次会话弹窗。
  bool consumeAutoPromptEligibility(String version) {
    if (!canAutoPrompt(version)) return false;
    _autoPromptedVersions.add(version);
    return true;
  }

  Future<void> _maybeRunSilentAutoUpdate(
    UpdateCheckService service,
    VersionInfo versionInfo,
  ) async {
    if (!service.shouldSilentAutoUpdate()) return;
    if (!versionInfo.supportsSilentAutoUpdate) return;
    if (_silentFlowRunning) return;
    if (_silentAttemptedVersions.contains(versionInfo.version)) return;
    if (state.status == UpdateStatus.downloading ||
        state.status == UpdateStatus.downloaded ||
        state.status == UpdateStatus.installing) {
      return;
    }

    _silentFlowRunning = true;
    _silentAttemptedVersions.add(versionInfo.version);
    try {
      await downloadUpdate(silent: true);
      if (!ref.mounted) return;
      final current = state;
      if (current.status != UpdateStatus.downloaded ||
          current.downloadedUpdate == null) {
        return;
      }

      if (hasActiveBackgroundWork()) {
        state = state.copyWith(
          notificationVisible: true,
          pendingSilentInstall: true,
        );
        _schedulePendingSilentInstallCheck();
        return;
      }

      await installAndRestart();
    } finally {
      _silentFlowRunning = false;
    }
  }

  bool _checkActive(bool Function() predicate) {
    try {
      return predicate();
    } catch (_) {
      return false;
    }
  }

  /// 检查当前是否存在正在执行的生图、批量、流式、放大、DLSS、云同步、队列或 Agent 任务。
  /// 仅读取已初始化的 Provider，避免轮询提前拉起懒加载子系统。
  bool hasActiveBackgroundWork() {
    if (_checkActive(
      () =>
          ref.read(imageGenerationNotifierProvider.exists) &&
          ref.read(imageGenerationNotifierProvider).isBusy,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(batchGenerationNotifierProvider.exists) &&
          ref.read(batchGenerationNotifierProvider).isGenerating,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(streamGenerationNotifierProvider.exists) &&
          ref.read(streamGenerationNotifierProvider).isGenerating,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(novelAiUpscaleTaskProvider.exists) &&
          ref.read(novelAiUpscaleTaskProvider).isRunning,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(tiledUpscaleActivityProvider.exists) &&
          ref.read(tiledUpscaleActivityProvider) > 0,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(directorToolsNotifierProvider.exists) &&
          ref.read(directorToolsNotifierProvider).isRunning,
    )) {
      return true;
    }
    if (_checkActive(() {
      if (!ref.read(queueExecutionNotifierProvider.exists)) return false;
      final queue = ref.read(queueExecutionNotifierProvider);
      return queue.isRunning || queue.isReady;
    })) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(comfyUITaskProvider.exists) &&
          ref.read(comfyUITaskProvider).isRunning,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(agentChatNotifierProvider.exists) &&
          ref.read(agentChatNotifierProvider).status ==
              AgentChatRunStatus.running,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(dlssProvider.exists) &&
          ref.read(dlssProvider).hasActiveWork,
    )) {
      return true;
    }
    if (_checkActive(
      () =>
          ref.read(cloudSyncApplicationStateProvider.exists) &&
          ref.read(cloudSyncApplicationStateProvider).isBusy,
    )) {
      return true;
    }
    return false;
  }

  void _schedulePendingSilentInstallCheck() {
    _pendingSilentInstallTimer?.cancel();
    _pendingSilentInstallTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(tryCompletePendingSilentInstall()),
    );
  }

  /// 当之前因在途任务延后的静默更新包仍就绪且任务全部空闲时，完成自动安装。
  Future<void> tryCompletePendingSilentInstall() async {
    if (!ref.mounted) return;
    if (!state.pendingSilentInstall ||
        state.status != UpdateStatus.downloaded ||
        state.downloadedUpdate == null) {
      _pendingSilentInstallTimer?.cancel();
      _pendingSilentInstallTimer = null;
      return;
    }
    if (hasActiveBackgroundWork()) return;

    _pendingSilentInstallTimer?.cancel();
    _pendingSilentInstallTimer = null;
    state = state.copyWith(pendingSilentInstall: false);
    await installAndRestart();
  }

  Future<void> downloadUpdate({bool silent = false}) async {
    final versionInfo = state.versionInfo;
    if (versionInfo == null) return;
    if (state.status == UpdateStatus.downloading ||
        state.status == UpdateStatus.downloaded ||
        state.status == UpdateStatus.installing) {
      return;
    }

    final cancelToken = CancelToken();
    _downloadCancelToken?.cancel();
    _downloadCancelToken = cancelToken;
    if (!silent) {
      await ref.read(updateCheckServiceProvider).clearReminder();
    }

    state = state.copyWith(
      status: UpdateStatus.downloading,
      downloadProgress: 0,
      receivedBytes: 0,
      totalBytes: versionInfo.primaryAsset?.size ?? 0,
      downloadBytesPerSecond: 0,
      notificationVisible: !silent,
    );

    try {
      final downloaded = await ref
          .read(updateInstallerServiceProvider)
          .downloadUpdate(
            versionInfo,
            cancelToken: cancelToken,
            onProgress: (progress) {
              if (cancelToken.isCancelled) return;
              state = state.copyWith(
                status: UpdateStatus.downloading,
                downloadProgress: progress.progress,
                receivedBytes: progress.receivedBytes,
                totalBytes: progress.totalBytes,
                downloadBytesPerSecond: progress.bytesPerSecond,
                notificationVisible: !silent,
              );
            },
          );
      state = state.copyWith(
        status: UpdateStatus.downloaded,
        downloadedUpdate: downloaded,
        downloadProgress: 1,
        receivedBytes: downloaded.asset.size ?? await downloaded.file.length(),
        totalBytes: downloaded.asset.size ?? await downloaded.file.length(),
        downloadBytesPerSecond: 0,
        notificationVisible: !silent,
      );
    } on UpdateDownloadCancelledException {
      state = UpdateState(
        status: UpdateStatus.available,
        versionInfo: versionInfo,
        notificationVisible: true,
      );
    } catch (error, stackTrace) {
      AppLogger.w('Update download failed: $error', 'UpdateNotifier');
      AppLogger.d('$stackTrace', 'UpdateNotifier');
      state = UpdateState(
        status: UpdateStatus.error,
        versionInfo: versionInfo,
        installFailure: _installFailureOf(error),
        notificationVisible: true,
      );
    } finally {
      if (identical(_downloadCancelToken, cancelToken)) {
        _downloadCancelToken = null;
      }
    }
  }

  void cancelDownload() {
    _downloadCancelToken?.cancel('cancelled by user');
  }

  Future<void> installDownloadedUpdate() => installAndRestart();

  Future<void> installAndRestart() async {
    final downloaded = state.downloadedUpdate;
    if (downloaded == null) return;
    if (state.status == UpdateStatus.installing) return;

    _pendingSilentInstallTimer?.cancel();
    _pendingSilentInstallTimer = null;

    state = state.copyWith(
      status: UpdateStatus.installing,
      notificationVisible: true,
      pendingSilentInstall: false,
    );
    try {
      await ref
          .read(updateInstallerServiceProvider)
          .installAndRestart(downloaded);
      if (downloaded.asset.type == ReleaseAssetType.androidApk) {
        final service = ref.read(updateCheckServiceProvider);
        await service.remindLater();
        state = state.copyWith(
          status: UpdateStatus.downloaded,
          notificationVisible: false,
        );
        _scheduleReminder(UpdateCheckService.defaultReminderDelay);
      }
    } catch (error, stackTrace) {
      AppLogger.w('Update install failed: $error', 'UpdateNotifier');
      AppLogger.d('$stackTrace', 'UpdateNotifier');
      state = state.copyWith(
        status: UpdateStatus.error,
        installFailure: _installFailureOf(error),
        notificationVisible: true,
      );
    }
  }

  Future<void> openDownloadPage() async {
    final info = state.versionInfo;
    if (info == null) return;
    final rawUrl = info.htmlUrl ?? info.downloadUrl;
    if (rawUrl == null || rawUrl.isEmpty) return;
    final uri = Uri.tryParse(rawUrl);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  void reset() {
    _downloadCancelToken?.cancel();
    _downloadCancelToken = null;
    _reminderTimer?.cancel();
    _pendingSilentInstallTimer?.cancel();
    _pendingSilentInstallTimer = null;
    _silentFlowRunning = false;
    state = const UpdateState();
  }

  static UpdateInstallFailure _installFailureOf(Object error) =>
      error is UpdateInstallException
      ? error.failure
      : UpdateInstallFailure.unknown;

  static UpdateInstallFailure _executionFailureOf(
    UpdateExecutionResult result,
  ) => result.interrupted
      ? UpdateInstallFailure.installInterrupted
      : UpdateInstallFailure.installFailed;
}

/// 保持既有调用方使用的简洁 Provider 名称。
final updateStateProvider = updateStateNotifierProvider;

@riverpod
bool hasNewVersion(Ref ref) {
  return ref.watch(updateStateProvider).hasNewVersion;
}

@riverpod
VersionInfo? latestVersionInfo(Ref ref) {
  return ref.watch(updateStateProvider).versionInfo;
}

@riverpod
Future<void> automaticUpdateCheck(Ref ref, {bool onStartup = false}) async {
  final service = await ref.read(updateCheckServiceReadyProvider.future);
  // 发起方撤销订阅后本次检测随 provider 一起作废，不再继续请求
  if (!ref.mounted) return;
  final notifier = ref.read(updateStateProvider.notifier);
  await notifier.initialize();
  if (!ref.mounted) return;
  final updateState = ref.read(updateStateProvider);
  if (updateState.hasDownloadedUpdate || updateState.hasNewVersion) return;

  final shouldCheck = onStartup
      ? await service.shouldCheckOnStartup()
      : await notifier.shouldCheck();
  if (shouldCheck && ref.mounted) await notifier.checkForUpdates();
}
