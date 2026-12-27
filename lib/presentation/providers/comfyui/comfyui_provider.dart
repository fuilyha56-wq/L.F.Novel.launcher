import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/comfyui/comfyui.dart';
import '../../../core/comfyui/object_info_parser.dart';
import '../../../core/services/android_foreground_task_service.dart';
import '../../../core/storage/local_storage_service.dart';
import '../../../core/utils/app_logger.dart';
import '../../../l10n/app_localizations.dart';
import '../../../data/models/image/image_stream_chunk.dart';
import '../generation/stream_preview_decode.dart';
import '../generation/stream_preview_publication.dart';

part 'comfyui_provider.g.dart';

// ==================== 连接设置持久化 ====================

@Riverpod(keepAlive: true)
class ComfyUISettings extends _$ComfyUISettings {
  @override
  ComfyUISettingsState build() {
    final storage = ref.read(localStorageServiceProvider);
    final storedServerUrl = storage.getComfyUIServerUrl();
    final serverUrl = normalizeComfyUIBaseUrl(storedServerUrl);
    if (serverUrl != storedServerUrl) {
      unawaited(storage.setComfyUIServerUrl(serverUrl));
    }
    return ComfyUISettingsState(
      serverUrl: serverUrl,
      enabled: storage.getComfyUIEnabled(),
    );
  }

  void setServerUrl(String url) {
    final trimmed = url.trim();
    if (trimmed == state.serverUrl) return;
    state = state.copyWith(serverUrl: trimmed);
    _persist();
  }

  void setEnabled(bool enabled) {
    if (enabled == state.enabled) return;
    state = state.copyWith(enabled: enabled);
    _persist();
  }

  void _persist() {
    final storage = ref.read(localStorageServiceProvider);
    unawaited(storage.setComfyUIServerUrl(state.serverUrl));
    unawaited(storage.setComfyUIEnabled(state.enabled));
  }
}

class ComfyUISettingsState {
  final String serverUrl;
  final bool enabled;

  const ComfyUISettingsState({
    this.serverUrl = 'http://127.0.0.1:8188',
    this.enabled = false,
  });

  ComfyUISettingsState copyWith({String? serverUrl, bool? enabled}) {
    return ComfyUISettingsState(
      serverUrl: serverUrl ?? this.serverUrl,
      enabled: enabled ?? this.enabled,
    );
  }
}

// ==================== 连接管理 ====================

@Riverpod(keepAlive: true)
class ComfyUIConnection extends _$ComfyUIConnection {
  ComfyUIConnectionManager? _manager;
  Future<bool>? _connecting;

  @override
  ComfyUIConnectionStatus build() {
    ref.onDispose(() {
      _manager?.dispose();
      _manager = null;
    });
    return ComfyUIConnectionStatus.disconnected;
  }

  ComfyUIConnectionManager? get manager => _manager;

  /// 拉模型清单和执行任务可能同时来连：正在连同一个地址时等同一次结果，
  /// 不能把对方连到一半的连接换掉。
  Future<bool> connect() {
    final serverUrl = normalizeComfyUIBaseUrl(
      ref.read(comfyUISettingsProvider).serverUrl,
    );
    final current = _connecting;
    if (current != null && _manager?.serverUrl == serverUrl) return current;
    final run = _open(serverUrl);
    _connecting = run;
    return run.whenComplete(() {
      if (identical(_connecting, run)) _connecting = null;
    });
  }

  Future<bool> _open(String serverUrl) async {
    _manager?.dispose();
    final manager = _manager = ComfyUIConnectionManager(serverUrl: serverUrl);
    state = ComfyUIConnectionStatus.connecting;
    final ok = await manager.connect();
    // 等待期间断开或换了服务器，现在的状态属于别的连接
    if (!ref.mounted || !identical(manager, _manager)) return false;
    state = manager.status;
    manager.statusStream.listen((status) {
      if (ref.mounted && identical(manager, _manager)) state = status;
    });
    return ok;
  }

  void disconnect() {
    _manager?.dispose();
    _manager = null;
    _connecting = null;
    state = ComfyUIConnectionStatus.disconnected;
  }

  Future<bool> testConnection() async {
    final settings = ref.read(comfyUISettingsProvider);
    final api = ComfyUIApiService(baseUrl: settings.serverUrl);
    try {
      return await api.testConnection();
    } finally {
      api.dispose();
    }
  }
}

// ==================== 工作流模板管理 ====================

@Riverpod(keepAlive: true)
class ComfyUIWorkflows extends _$ComfyUIWorkflows {
  final WorkflowTemplateManager _manager = WorkflowTemplateManager();

  @override
  List<WorkflowTemplate> build() {
    _initAsync();
    return _manager.templates;
  }

  Future<void> _initAsync() async {
    await _manager.loadAllTemplates();
    if (!ref.mounted) return;
    state = _manager.templates;
  }

  WorkflowTemplateManager get manager => _manager;

  WorkflowTemplate? getById(String id) => _manager.getById(id);

  List<WorkflowTemplate> getByCategory(WorkflowCategory category) =>
      _manager.getByCategory(category);

  Future<void> addCustomTemplate(WorkflowTemplate template) async {
    await _manager.addCustomTemplate(template);
    state = _manager.templates;
  }

  Future<void> removeCustomTemplate(String templateId) async {
    await _manager.removeCustomTemplate(templateId);
    state = _manager.templates;
  }

  List<WorkflowTemplate> get customTemplates => _manager.customTemplates;
}

// ==================== 任务执行 ====================

class _ComfyRunCancelled implements Exception {
  const _ComfyRunCancelled();
}

class _ComfyRun {
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  // An interrupt is best effort. A silent socket or a pending HTTP response
  // must not keep the foreground lease alive after local cancellation.
  ComfyUIApiService? api;

  Future<T> wait<T>(Future<T> operation) async {
    final result = await Future.any<T>([
      operation,
      _cancelled.future.then<T>((_) => throw const _ComfyRunCancelled()),
    ]);
    if (isCancelled) throw const _ComfyRunCancelled();
    return result;
  }
}

@riverpod
class ComfyUITask extends _$ComfyUITask {
  static const String _tag = 'ComfyUI-Task';
  late StreamPreviewPublication _previewPublication;

  final _runs = <_ComfyRun>{};
  _ComfyRun? _latest;

  bool _isCurrent(_ComfyRun run) =>
      identical(_latest, run) && !run.isCancelled && ref.mounted;

  static String _summarizeInputImages(Map<String, Uint8List> images) {
    return images.entries
        .map((entry) => '${entry.key}:${entry.value.length}')
        .join(', ');
  }

  static String _summarizeOutputImages(List<Uint8List> images) {
    return 'count=${images.length}, bytes=[${images.map((i) => i.length).join(', ')}]';
  }

  @override
  ComfyUITaskState build() {
    _previewPublication = StreamPreviewPublication(
      resolve: ref.read(streamPreviewImageResolverProvider),
      lifecycle: ref.read(streamPreviewLifecycleReaderProvider),
    );
    ref.onDispose(() {
      _latest = null;
      for (final run in _runs) {
        run.cancel();
      }
      _previewPublication.clear();
    });
    return const ComfyUITaskState();
  }

  /// 执行工作流
  ///
  /// [templateId] 工作流模板 ID
  /// [inputImages] 输入图像 {slotId: imageBytes}
  /// [paramValues] 参数值 {slotId: value}
  Future<List<Uint8List>?> execute({
    required String templateId,
    Map<String, Uint8List> inputImages = const {},
    Map<String, dynamic> paramValues = const {},
  }) async {
    // 发起界面可在执行中关闭；任务期间自行保活，结束后再交回 autoDispose 回收
    final keepAliveLink = ref.keepAlive();
    final run = _ComfyRun();
    _runs.add(run);
    _latest = run;
    try {
      _previewPublication.clear();
      state = const ComfyUITaskState(status: ComfyUITaskStatus.uploading);
      final foreground = ref.read(androidForegroundTaskServiceProvider);
      return await foreground.run<List<Uint8List>?>(() async {
        if (run.isCancelled) return null;
        final result = await _runWorkflow(
          run: run,
          templateId: templateId,
          inputImages: inputImages,
          paramValues: paramValues,
        );
        return run.isCancelled ? null : result;
      }, context: 'ComfyUI');
    } on _ComfyRunCancelled {
      return null;
    } catch (error, stackTrace) {
      if (!_isCurrent(run)) return null;
      AppLogger.e(
        'Task execution failed: template=$templateId',
        error,
        stackTrace,
        _tag,
      );
      final localized = error is _ComfyUITaskLocalizedException ? error : null;
      state = state.copyWith(
        status: ComfyUITaskStatus.failed,
        errorCode: localized?.code ?? ComfyUITaskErrorCode.executionFailed,
        errorDetails: localized == null ? error.toString() : localized.details,
      );
      return null;
    } finally {
      _runs.remove(run);
      if (identical(_latest, run)) _latest = null;
      keepAliveLink.close();
    }
  }

  Future<List<Uint8List>?> _runWorkflow({
    required _ComfyRun run,
    required String templateId,
    required Map<String, Uint8List> inputImages,
    required Map<String, dynamic> paramValues,
  }) async {
    _previewPublication.clear();
    final connNotifier = ref.read(comfyUIConnectionProvider.notifier);
    final connStatus = ref.read(comfyUIConnectionProvider);
    final workflows = ref.read(comfyUIWorkflowsProvider.notifier);
    final manager = workflows.manager;

    AppLogger.i(
      'Execute requested: template=$templateId, connection=$connStatus, '
      'inputs=[${_summarizeInputImages(inputImages)}], '
      'paramKeys=[${paramValues.keys.join(', ')}]',
      _tag,
    );

    // 确保已连接
    if (connStatus != ComfyUIConnectionStatus.connected) {
      AppLogger.d(
        'Connection not ready ($connStatus); connecting before execute',
        _tag,
      );
      final ok = await run.wait(connNotifier.connect());
      if (!ok) {
        throw const _ComfyUITaskLocalizedException(
          ComfyUITaskErrorCode.connectionFailed,
        );
      }
    }

    final conn = connNotifier.manager;
    if (conn == null || conn.api == null || conn.ws == null) {
      throw const _ComfyUITaskLocalizedException(
        ComfyUITaskErrorCode.connectionUnavailable,
      );
    }

    final template = manager.getById(templateId);
    if (template == null) {
      throw _ComfyUITaskLocalizedException(
        ComfyUITaskErrorCode.workflowNotFound,
        details: templateId,
      );
    }

    run.api = conn.api;
    return _runConnectedWorkflow(
      conn: conn,
      manager: manager,
      template: template,
      inputImages: inputImages,
      paramValues: paramValues,
      run: run,
    );
  }

  Future<List<Uint8List>?> _runConnectedWorkflow({
    required ComfyUIConnectionManager conn,
    required WorkflowTemplateManager manager,
    required WorkflowTemplate template,
    required Map<String, Uint8List> inputImages,
    required Map<String, dynamic> paramValues,
    required _ComfyRun run,
  }) async {
    final templateId = template.id;
    final outputNodeIds = template.outputSlots
        .map((slot) => slot.nodeId)
        .toSet();

    // 1. 上传图像
    AppLogger.d('Uploading inputs for template=$templateId', _tag);
    final uploadedFiles = await run.wait(
      manager.uploadInputImages(
        api: conn.api!,
        template: template,
        imageData: inputImages,
      ),
    );
    if (run.isCancelled) return null;
    AppLogger.d(
      'Inputs uploaded for template=$templateId: $uploadedFiles',
      _tag,
    );

    // 2. 处理种子：-1 表示随机
    final effectiveParams = Map<String, dynamic>.from(paramValues);
    final seedSlot = template.slots.where((s) => s.id == 'seed').toList();
    if (seedSlot.isNotEmpty) {
      final seedValue = effectiveParams['seed'] ?? seedSlot.first.defaultValue;
      if (seedValue is int && seedValue == -1) {
        effectiveParams['seed'] = Random().nextInt(4294967295);
      }
    }

    // 3. 构建可执行工作流
    AppLogger.d('Building workflow for template=$templateId', _tag);
    final workflow = manager.buildExecutableWorkflow(
      template: template,
      paramValues: effectiveParams,
      uploadedFiles: uploadedFiles,
    );
    AppLogger.d(
      'Validating workflow node types for template=$templateId',
      _tag,
    );
    await run.wait(
      manager.validateWorkflowNodeTypes(api: conn.api!, workflow: workflow),
    );
    if (run.isCancelled) return null;
    AppLogger.d('Workflow node validation passed: template=$templateId', _tag);

    // 4. 提交工作流
    if (_isCurrent(run)) {
      state = state.copyWith(status: ComfyUITaskStatus.queued);
    }
    if (run.isCancelled) return null;
    AppLogger.i(
      'Queue prompt start: template=$templateId, clientId=${conn.clientId}',
      _tag,
    );
    final pendingQueue = conn.api!.queuePrompt(
      workflow: workflow,
      clientId: conn.clientId,
    );
    final ComfyUIPromptResult result;
    try {
      result = await run.wait(pendingQueue);
    } on _ComfyRunCancelled {
      // 取消时还没有任务号，提交返回后再撤回
      unawaited(
        pendingQueue.then(
          (lateResult) => conn.api!.cancelPrompt(lateResult.promptId),
          onError: (Object _, StackTrace _) {},
        ),
      );
      rethrow;
    }
    if (run.isCancelled) {
      // 取消时还没有任务号，提交返回后再撤回
      unawaited(conn.api!.cancelPrompt(result.promptId));
      return null;
    }
    conn.ws!.trackPrompt(result.promptId);
    AppLogger.i(
      'Queue prompt returned: template=$templateId, '
      'promptId=${result.promptId}, '
      'webSocketOutput=${template.usesWebSocketOutput}',
      _tag,
    );

    // 5. 等待完成
    if (_isCurrent(run)) {
      state = state.copyWith(
        status: ComfyUITaskStatus.running,
        promptId: result.promptId,
      );
    }
    if (run.isCancelled) return null;
    final images = await _waitForResult(
      conn,
      result.promptId,
      outputNodeIds,
      run: run,
      websocket: template.usesWebSocketOutput,
    );
    if (run.isCancelled) return null;
    if (_isCurrent(run)) {
      state = state.copyWith(status: ComfyUITaskStatus.completed, progress: 1);
    }
    AppLogger.i(
      'Workflow result collected: template=$templateId, '
      'promptId=${result.promptId}, ${_summarizeOutputImages(images)}',
      _tag,
    );
    return images;
  }

  Future<List<Uint8List>> _waitForResult(
    ComfyUIConnectionManager conn,
    String promptId,
    Set<String> outputNodeIds, {
    required _ComfyRun run,
    required bool websocket,
  }) async {
    final images = <Uint8List>[];
    final done = Completer<void>();
    final socket = conn.ws!;
    StreamSubscription<ComfyUIImageFrame>? imageSub;
    StreamSubscription<ComfyUIProgress>? progressSub;
    Timer? settle;

    void fail(Object error) {
      if (!done.isCompleted && !run.isCancelled) done.completeError(error);
    }

    void onProgress(ComfyUIProgress progress) {
      if (run.isCancelled || done.isCompleted || progress.promptId != promptId) {
        return;
      }
      if (_isCurrent(run)) {
        state = state.copyWith(
          progress: progress.progressFraction,
          currentStep: progress.currentStep,
          totalSteps: progress.totalSteps,
        );
      }
      if (progress.status == ComfyUITaskStatus.completed) {
        _previewPublication.closeSlot(promptId);
        done.complete();
      } else if (progress.status == ComfyUITaskStatus.cancelled) {
        if (_isCurrent(run)) {
          state = state.copyWith(status: ComfyUITaskStatus.cancelled);
        }
        run.cancel();
      } else if (progress.status == ComfyUITaskStatus.failed) {
        fail(_ComfyUITaskLocalizedException(
          ComfyUITaskErrorCode.executionFailed,
          details: progress.errorMessage,
        ));
      }
    }

    try {
      imageSub = socket.imageStream.listen((frame) {
        if (run.isCancelled) return;
        if (frame.isPreview) {
          if (_isCurrent(run)) _publishPreview(frame.data, promptId);
        } else if (websocket) {
          images.add(frame.data);
        }
      }, onError: fail);
      progressSub = socket.progressStream.listen(
        onProgress,
        onError: fail,
        onDone: () => fail(
          const _ComfyUITaskLocalizedException(
            ComfyUITaskErrorCode.connectionLost,
          ),
        ),
      );
      await run
          .wait(
            Future.any([
              done.future,
              socket.closed.then(
                (_) => throw const _ComfyUITaskLocalizedException(
                  ComfyUITaskErrorCode.connectionLost,
                ),
              ),
            ]),
          )
          .timeout(
            const Duration(minutes: 10),
            onTimeout: () => throw const _ComfyUITaskLocalizedException(
              ComfyUITaskErrorCode.timeout,
            ),
          );
      if (websocket) {
        // Some nodes deliver the final image just after the completion event.
        final settled = Completer<void>();
        settle = Timer(
          const Duration(milliseconds: 500),
          () => settled.complete(),
        );
        await run.wait(settled.future);
        if (images.isNotEmpty) return images;
      }
      if (run.isCancelled) throw const _ComfyRunCancelled();
      try {
        return await run.wait(
          conn.api!.getOutputImages(promptId, allowedNodeIds: outputNodeIds),
        );
      } catch (error) {
        if (!websocket || run.isCancelled) rethrow;
        AppLogger.w('WS 无图像且 history 拉取失败: $error', _tag);
        return images;
      }
    } finally {
      settle?.cancel();
      _previewPublication.closeSlot(promptId);
      await Future.wait([
        if (imageSub != null) _cancelSubscription(imageSub),
        if (progressSub != null) _cancelSubscription(progressSub),
      ]);
    }
  }

  Future<void> _cancelSubscription(StreamSubscription<Object?> sub) async {
    try {
      await sub.cancel().timeout(const Duration(seconds: 2));
    } catch (error) {
      AppLogger.w('Failed to close task subscription: $error', _tag);
    }
  }

  void _publishPreview(Uint8List bytes, String promptId) {
    _previewPublication.add(
      slot: promptId,
      frame: StreamPreviewFrame(bytes: bytes),
      isCurrent: () =>
          ref.mounted &&
          state.promptId == promptId &&
          state.status == ComfyUITaskStatus.running,
      publish: (_) => state = state.copyWith(previewImage: bytes),
    );
  }

  void cancel() {
    final promptId = state.status == ComfyUITaskStatus.running
        ? state.promptId
        : null;
    final apis = <ComfyUIApiService>{};
    for (final run in _runs) {
      if (run.isCancelled) continue;
      run.cancel();
      if (run.api case final api?) apis.add(api);
    }
    _previewPublication.clear();
    if (promptId != null) {
      ref
          .read(comfyUIConnectionProvider.notifier)
          .manager
          ?.api
          ?.cancelPrompt(promptId);
    }
    state = state.copyWith(status: ComfyUITaskStatus.cancelled);
    for (final api in apis) {
      unawaited(_interrupt(api));
    }
  }

  Future<void> _interrupt(ComfyUIApiService api) async {
    try {
      await api.interrupt();
    } catch (error) {
      AppLogger.w('Failed to interrupt ComfyUI task: $error', _tag);
    }
  }
}

/// 从 ComfyUI object_info 获取超分模型和 SeedVR2 后端能力。
@riverpod
class ComfyUISeedvr2Models extends _$ComfyUISeedvr2Models {
  static const _tag = 'ComfyUIUpscaleModels';
  static const _nativeModelNodeClass = 'UNETLoader';
  static const _nativeVaeNodeClass = 'VAELoader';
  static const _legacyModelNodeClass = 'SeedVR2LoadDiTModel';
  static const _upscaleNodeClass = 'UpscaleModelLoader';
  static const _fallback = ['seedvr2_3b_int8_convrot.safetensors'];
  static const _nativeRequiredNodeClasses = {
    'LoadImage',
    'JoinImageWithAlpha',
    'ImageScaleBy',
    'SeedVR2Preprocess',
    'VAELoader',
    'VAEEncodeTiled',
    'UNETLoader',
    'SeedVR2Conditioning',
    'KSampler',
    'VAEDecodeTiled',
    'SeedVR2PostProcessing',
    'SaveImage',
  };
  static const _legacyRequiredNodeClasses = {
    'LoadImage',
    'SeedVR2LoadDiTModel',
    'SeedVR2LoadVAEModel',
    'SeedVR2VideoUpscaler',
    'SaveImage',
  };

  Future<void>? _inFlightFetch;
  bool _hasFetchedFromServer = false;
  ComfySeedvr2Capabilities _capabilities = const ComfySeedvr2Capabilities();

  bool get hasFetchedFromServer => _hasFetchedFromServer;
  ComfySeedvr2Capabilities get capabilities => _capabilities;

  @override
  List<String> build() {
    ref.listen<ComfyUISettingsState>(comfyUISettingsProvider, (prev, next) {
      if (!next.enabled) {
        _hasFetchedFromServer = false;
        _inFlightFetch = null;
        _capabilities = const ComfySeedvr2Capabilities();
        state = _fallback;
        return;
      }

      final serverChanged = prev?.serverUrl != next.serverUrl;
      final enabledChanged = prev?.enabled != next.enabled;
      if (serverChanged || enabledChanged) {
        _hasFetchedFromServer = false;
        _capabilities = const ComfySeedvr2Capabilities();
        state = _fallback;
        _scheduleAutoFetch(force: true);
      }
    });

    ref.listen<ComfyUIConnectionStatus>(comfyUIConnectionProvider, (
      previous,
      next,
    ) {
      if (next == ComfyUIConnectionStatus.connected) {
        _scheduleAutoFetch();
      }
    });

    if (ref.read(comfyUISettingsProvider).enabled) {
      _scheduleAutoFetch();
    }
    return _fallback;
  }

  void _scheduleAutoFetch({bool force = false}) {
    if (_inFlightFetch != null) return;
    if (_hasFetchedFromServer && !force) return;
    Future.microtask(() => fetch(force: force));
  }

  /// 拉取进行中再次调用会等同一次拉取结束，调用方随后读到的能力表才是新的。
  Future<void> fetch({bool force = false}) {
    final inFlight = _inFlightFetch;
    if (inFlight != null) return inFlight;
    if (_hasFetchedFromServer && !force) return Future.value();
    final run = _fetchFromServer();
    _inFlightFetch = run;
    return run.whenComplete(() {
      if (identical(_inFlightFetch, run)) _inFlightFetch = null;
    });
  }

  Future<void> _fetchFromServer() async {
    if (!ref.mounted) return;
    final connNotifier = ref.read(comfyUIConnectionProvider.notifier);
    var conn = connNotifier.manager;

    if (conn?.api == null) {
      final connStatus = ref.read(comfyUIConnectionProvider);
      if (connStatus != ComfyUIConnectionStatus.connected) {
        AppLogger.d(
          'Attempting to connect ComfyUI before fetching models...',
          _tag,
        );
        final ok = await connNotifier.connect();
        if (!ref.mounted) return;
        if (!ok) {
          AppLogger.w('Cannot fetch models: ComfyUI not connected', _tag);
          return;
        }
      }
      conn = connNotifier.manager;
      if (conn?.api == null) {
        AppLogger.w('ComfyUI manager or api is null after connect', _tag);
        return;
      }
    }

    try {
      final nodeClasses = <String>{
        ..._nativeRequiredNodeClasses,
        ..._legacyRequiredNodeClasses,
        'SeedVR2TilingUpscaler',
        _upscaleNodeClass,
      };
      final nodeInfoEntries = await Future.wait(
        nodeClasses.map((nodeClass) async {
          final info = await _fetchNodeInfo(conn!, nodeClass: nodeClass);
          return MapEntry(nodeClass, info);
        }),
      );
      final nodeInfo = Map<String, Map<String, dynamic>?>.fromEntries(
        nodeInfoEntries,
      );

      final nativeModels = _extractModelsFromNodeInfo(
        nodeInfo[_nativeModelNodeClass],
        nodeClass: _nativeModelNodeClass,
        candidateFields: const ['unet_name'],
      ).where(_isSeedvr2Model).toList(growable: false);
      final legacyModels = _extractModelsFromNodeInfo(
        nodeInfo[_legacyModelNodeClass],
        nodeClass: _legacyModelNodeClass,
        candidateFields: const ['model', 'dit_model', 'dit_model_name'],
      ).where(_isSeedvr2Model).toList(growable: false);
      final nativeVaeModels = _extractModelsFromNodeInfo(
        nodeInfo[_nativeVaeNodeClass],
        nodeClass: _nativeVaeNodeClass,
        candidateFields: const ['vae_name'],
      ).where(_isSeedvr2Vae).toList(growable: false);
      final normalUpscaleModels = _extractModelsFromNodeInfo(
        nodeInfo[_upscaleNodeClass],
        nodeClass: _upscaleNodeClass,
        candidateFields: const ['model_name', 'upscale_model', 'model'],
      );

      _capabilities = ComfySeedvr2Capabilities(
        nativeNodesAvailable: _nativeRequiredNodeClasses.every(
          (nodeClass) => _hasNode(nodeInfo[nodeClass], nodeClass),
        ),
        legacyNodesAvailable: _legacyRequiredNodeClasses.every(
          (nodeClass) => _hasNode(nodeInfo[nodeClass], nodeClass),
        ),
        legacyTilingAvailable: _hasNode(
          nodeInfo['SeedVR2TilingUpscaler'],
          'SeedVR2TilingUpscaler',
        ),
        nativeModels: _deduplicate(nativeModels),
        legacyModels: _deduplicate(legacyModels),
        nativeVaeModels: _deduplicate(nativeVaeModels),
      );

      final models = _deduplicate([
        ...nativeModels,
        ...legacyModels,
        ...normalUpscaleModels,
      ]);
      if (!ref.mounted) return;
      state = models;
      _hasFetchedFromServer = true;
      AppLogger.i(
        'Found nativeSeedVR2=${nativeModels.length}, '
        'legacySeedVR2=${legacyModels.length}, '
        'nativeVae=${nativeVaeModels.length}, '
        'regular=${normalUpscaleModels.length}; '
        'nativeUsable=${_capabilities.nativeUsable}, '
        'legacyUsable=${_capabilities.legacyUsable}, '
        'legacyTiling=${_capabilities.legacyTilingAvailable}',
        _tag,
      );
      if (models.isEmpty) {
        AppLogger.w('Could not extract any ComfyUI upscale model list', _tag);
      }
    } catch (e, st) {
      AppLogger.w('Failed to fetch ComfyUI upscale models: $e', _tag);
      AppLogger.d('Stack: $st', _tag);
    }
  }

  Future<Map<String, dynamic>?> _fetchNodeInfo(
    ComfyUIConnectionManager conn, {
    required String nodeClass,
  }) async {
    try {
      final info = await conn.api!.getObjectInfo(nodeClass);
      return info;
    } catch (e) {
      AppLogger.d('Node $nodeClass is unavailable: $e', _tag);
      return null;
    }
  }

  List<String> _extractModelsFromNodeInfo(
    Map<String, dynamic>? info, {
    required String nodeClass,
    required Iterable<String> candidateFields,
  }) {
    final node = info?[nodeClass] as Map<String, dynamic>?;
    final input = node?['input'] as Map<String, dynamic>?;
    final required = input?['required'] as Map<String, dynamic>?;
    if (required == null) return const [];

    final models = extractChoiceListFromCandidateFields(
      required,
      candidateFields,
    );
    if (models != null && models.isNotEmpty) return models;

    AppLogger.d(
      'Could not extract model list from $nodeClass; fields='
      '${required.keys.toList()}',
      _tag,
    );
    return const [];
  }

  static bool _hasNode(Map<String, dynamic>? info, String nodeClass) =>
      info?[nodeClass] is Map<String, dynamic>;

  static bool _isSeedvr2Model(String model) =>
      model.trim().toLowerCase().contains('seedvr2');

  static bool _isSeedvr2Vae(String model) {
    final normalized = model.trim().toLowerCase().replaceAll('\\', '/');
    return normalized.contains('seedvr2') ||
        normalized.endsWith('/ema_vae_fp16.safetensors') ||
        normalized == 'ema_vae_fp16.safetensors';
  }

  static List<String> _deduplicate(Iterable<String> values) {
    final seen = <String>{};
    return [
      for (final value in values)
        if (value.trim().isNotEmpty && seen.add(value.trim())) value.trim(),
    ];
  }
}

enum ComfyUITaskErrorCode {
  connectionFailed,
  connectionUnavailable,
  connectionLost,
  workflowNotFound,
  executionFailed,
  timeout,
}

class _ComfyUITaskLocalizedException implements Exception {
  const _ComfyUITaskLocalizedException(this.code, {this.details});

  final ComfyUITaskErrorCode code;
  final String? details;

  /// 只写错误码；[details] 来自服务器，可能带有用户内容。
  @override
  String toString() => 'ComfyUITaskException: ${code.name}';
}

class ComfyUITaskState {
  final ComfyUITaskStatus status;
  final double progress;
  final int currentStep;
  final int totalSteps;
  final String? promptId;
  final String? errorMessage;
  final ComfyUITaskErrorCode? errorCode;
  final String? errorDetails;

  /// WebSocket 推送的中间步骤预览图
  final Uint8List? previewImage;

  const ComfyUITaskState({
    this.status = ComfyUITaskStatus.completed,
    this.progress = 0,
    this.currentStep = 0,
    this.totalSteps = 0,
    this.promptId,
    this.errorMessage,
    this.errorCode,
    this.errorDetails,
    this.previewImage,
  });

  bool get isRunning =>
      status == ComfyUITaskStatus.uploading ||
      status == ComfyUITaskStatus.queued ||
      status == ComfyUITaskStatus.running;

  bool get hasPreview => previewImage != null && previewImage!.isNotEmpty;

  String? localizedError(AppLocalizations l10n) {
    return switch (errorCode) {
      ComfyUITaskErrorCode.connectionFailed =>
        l10n.comfyTask_errorConnectionFailed,
      ComfyUITaskErrorCode.connectionUnavailable =>
        l10n.comfyTask_errorConnectionUnavailable,
      ComfyUITaskErrorCode.connectionLost => l10n.comfyTask_errorConnectionLost,
      ComfyUITaskErrorCode.workflowNotFound =>
        l10n.comfyTask_errorWorkflowNotFound(errorDetails ?? ''),
      ComfyUITaskErrorCode.executionFailed =>
        errorDetails == null || errorDetails!.isEmpty
            ? l10n.comfyTask_errorExecutionFailedGeneric
            : l10n.comfyTask_errorExecutionFailed(errorDetails!),
      ComfyUITaskErrorCode.timeout => l10n.comfyTask_errorTimeout,
      null => errorMessage,
    };
  }

  ComfyUITaskState copyWith({
    ComfyUITaskStatus? status,
    double? progress,
    int? currentStep,
    int? totalSteps,
    String? promptId,
    String? errorMessage,
    ComfyUITaskErrorCode? errorCode,
    String? errorDetails,
    Uint8List? previewImage,
    bool clearPreview = false,
  }) {
    return ComfyUITaskState(
      status: status ?? this.status,
      progress: progress ?? this.progress,
      currentStep: currentStep ?? this.currentStep,
      totalSteps: totalSteps ?? this.totalSteps,
      promptId: promptId ?? this.promptId,
      errorMessage: errorMessage,
      errorCode: errorCode,
      errorDetails: errorDetails,
      previewImage: clearPreview ? null : (previewImage ?? this.previewImage),
    );
  }
}
