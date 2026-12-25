import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/agent/agent_types.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/focused_inpaint_utils.dart';
import '../../providers/generation/generation_error_classifier.dart';
import '../../providers/image_generation_provider.dart';
import 'defined_agent_tool.dart';
import 'generation_anlas_estimator.dart';
import 'generation_image_read_contract.dart';
import 'generation_preparation_runtime.dart';
import 'generation_preparation_service.dart';
import 'generation_save_path_exporter.dart';

class GenerationExecutionService {
  GenerationExecutionService(
    this._ref, {
    required GenerationImageReadContract imageReadContract,
    required GenerationSavePathExporter exporter,
  }) : _imageReadContract = imageReadContract,
       _exporter = exporter;
  final Ref _ref;
  final GenerationImageReadContract _imageReadContract;
  final GenerationSavePathExporter _exporter;

  // preparation 不含聚焦参数，沿用生成页状态会套上另一张图残留的选区。
  static const _unfocused = GenerationFocusedSnapshot(
    enabled: false,
    minimumContextMegaPixels: FocusedInpaintUtils.defaultContextPadding,
  );

  Future<AgentToolResult> generate(
    String toolCallId,
    Map<String, dynamic> args, [
    AbortSignal? signal,
    AgentToolUpdateCallback? onUpdate,
  ]) async {
    // 确认时报给调用方的请求就是要发出的请求，原始参数里没有 prompt_refs 等解析结果。
    final prepared = args['_prepared_generation'] as GenerationPreparation;
    final params = prepared.params;
    final count = prepared.count;

    // 用户停止时连正在进行的 NAI 生成一起取消，除非设置不允许取消。
    void cancelRunningGeneration() {
      try {
        _ref.read(imageGenerationNotifierProvider.notifier).cancelIfAllowed();
      } catch (e) {
        AppLogger.w('cancel generation failed: $e', 'AgentChat');
      }
    }

    // 生成页忙时按顺序排队等待（默认行为）；空闲则立即通过。
    onUpdate?.call(agentToolTextResult('Checking generation page...'));
    final pageReady = await _waitIfBusy(
      timeout: const Duration(seconds: 300),
      signal: signal,
      onAborted: cancelRunningGeneration,
    );
    if (!pageReady) {
      return agentToolError(
        'generation_page_busy',
        'Another generation is still running after 300s. Check '
            'get_generation_status.',
      );
    }

    // 生图间隔没过时 generate() 直接返回冷却中，必须先等它过去。
    await _waitForInterval(signal, onUpdate);

    // 排队或冷却可能跨过订阅刷新窗口，实际发起前再检查本次提交的上限。
    final cost = await prepared.currentCost(GenerationAnlasEstimator(_ref));
    throwIfAborted(signal);
    if (!prepared.belongsTo(_ref)) return _accountChanged();
    if (cost < 0 || cost > (args['_submission_cost'] as int)) {
      return agentToolError(
        'generation_cost_changed',
        'The cost changed while waiting. Prepare the request again.',
      );
    }

    // generate() 在收尾的异步操作前已释放忙碌标志；等 Future 返回再读页面
    // 可能拿到下一轮。只捕获首次生成完成事件，忽略历史恢复和后续批次。
    List<GeneratedImage>? completed;
    final subscription = _ref.listen(imageGenerationNotifierProvider, (
      previous,
      next,
    ) {
      if (previous?.status == GenerationStatus.generating &&
          next.status == GenerationStatus.completed) {
        completed ??= List<GeneratedImage>.unmodifiable(next.currentImages);
      }
    });
    try {
      onUpdate?.call(agentToolTextResult('Generating $count image(s)...'));
      var lastProgress = -1;
      final invocation = _ref
          .read(imageGenerationNotifierProvider.notifier)
          .generate(
            params,
            batchSizeOverride: prepared.batchSize,
            preserveCharacterSnapshot: true,
            focusedOverride: _unfocused,
            bypassRandomPrompt: true,
          );
      final outcome = await _waitForCompletion(
        invocation: invocation,
        expectedImages: count,
        signal: signal,
        onAborted: cancelRunningGeneration,
        onTick: () {
          // 实时转发生成页进度（第几张/共几张 + 百分比）到工具活动卡片。
          final state = _ref.read(imageGenerationNotifierProvider);
          if (state.status != GenerationStatus.generating) {
            return;
          }
          final cooldown = _ref.read(generationCooldownProvider);
          if (cooldown.isHoldingRequest) {
            _reportInterval(cooldown.remainingSeconds, onUpdate);
            lastProgress = -1;
            return;
          }
          final percent = (state.progress * 100).round();
          if (percent != lastProgress) {
            lastProgress = percent;
            onUpdate?.call(
              agentToolTextResult(
                'Generating image '
                '${state.currentImage}/${state.totalImages}... $percent%',
              ),
            );
          }
        },
      );
      if (outcome == null) {
        return agentToolError(
          'generation_interrupted',
          'Generation timed out or was interrupted. Check '
              'get_generation_status for the latest state.',
        );
      }
      if (_unsuccessfulResult(outcome) case final error?) return error;
      final captured = completed;
      if (captured == null || captured.isEmpty) {
        return agentToolError(
          'generation_interrupted',
          'This generation returned no images. Check get_recent_images.',
        );
      }
      if (!prepared.belongsTo(_ref)) return _accountChanged();
      onUpdate?.call(agentToolTextResult('Saving images...'));
      final images = await _withSavedPaths(captured, prepared, signal);
      if (!prepared.belongsTo(_ref)) return _accountChanged();
      final exports = await _exportToSavePath(
        prepared,
        images,
        signal,
        onUpdate,
      );
      if (!prepared.belongsTo(_ref)) return _accountChanged();
      final result = await _imageReadContract.buildResult(
        images,
        exports: exports,
      );
      return prepared.belongsTo(_ref) ? result : _accountChanged();
    } on Object catch (error) {
      AppLogger.w('Agent generation failed: $error', 'AgentChat');
      return agentToolError('generation_failed', 'Generation failed to start.');
    } finally {
      subscription.close();
    }
  }

  AgentToolResult _accountChanged() => agentToolError(
    'generation_account_changed',
    'The generation account changed. Check generation history before retrying.',
  );

  // 保存回填只补同 ID 的路径，不改变完成时的图像内容、数量或顺序。
  Future<List<GeneratedImage>> _withSavedPaths(
    List<GeneratedImage> captured,
    GenerationPreparation prepared,
    AbortSignal? signal,
  ) async {
    final deadline = DateTime.now().add(
      Duration(seconds: 30 + 10 * prepared.count),
    );
    final images = captured.toList(growable: false);
    while (images.any((image) => image.filePath == null) &&
        prepared.belongsTo(_ref) &&
        DateTime.now().isBefore(deadline)) {
      throwIfAborted(signal);
      final state = _ref.read(imageGenerationNotifierProvider);
      final paths = {
        for (final image in state.history.followedBy(state.currentImages))
          if (image.filePath case final path?) image.id: path,
      };
      for (var i = 0; i < images.length; i++) {
        final path = paths[images[i].id];
        if (images[i].filePath == null && path != null) {
          images[i] = images[i].copyWithFilePath(path);
        }
      }
      if (images.every((image) => image.filePath != null) ||
          !state.currentImages.any(images.contains)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return images;
  }

  /// 只按这次调用的结局判断，状态里可能还留着上一次生成的终态与结果。
  AgentToolResult? _unsuccessfulResult(GenerationOutcome outcome) {
    return switch (outcome) {
      GenerationRunCompleted() => null,
      GenerationBusy() => agentToolError(
        'generation_page_busy',
        'Another generation started first. Check get_generation_status.',
      ),
      GenerationAuthRequired() => agentToolError(
        'generation_not_started',
        'Generation was not started: authentication is required.',
      ),
      GenerationCooldownActive() => agentToolError(
        'generation_not_started',
        'Generation was not started: the generation interval has not '
            'elapsed.',
      ),
      GenerationRejected(:final errorCode) => agentToolError(
        'generation_failed',
        'Generation failed: $errorCode.',
      ),
      GenerationRunFailed(:final errorMessage)
          when isGenerationRateLimitError(errorMessage) =>
        agentToolError(
          'generation_rate_limited',
          'NovelAI answered HTTP 429 and the run was stopped. Do not retry '
              'or submit any other generation; tell the user to wait and '
              'start again themselves.',
        ),
      GenerationRunFailed(:final errorMessage) => agentToolError(
        'generation_failed',
        'Generation failed: $errorMessage.',
      ),
      GenerationCancelledBeforeStart() ||
      GenerationSuperseded() ||
      GenerationRunCancelled() => agentToolError(
        'generation_cancelled',
        'Generation was cancelled.',
      ),
      GenerationDisposed() => agentToolError(
        'generation_interrupted',
        'Generation was interrupted. Check get_generation_status.',
      ),
    };
  }

  /// 按 preparation 选定的落盘来源逐张处理；失败只记在该图的结果里。
  Future<Map<String, GeneratedImageExportOutcome>> _exportToSavePath(
    GenerationPreparation prepared,
    List<GeneratedImage> images,
    AbortSignal? signal,
    AgentToolUpdateCallback? onUpdate,
  ) async {
    final source = prepared.savePathSource;
    if (source == null) return const <String, GeneratedImageExportOutcome>{};
    throwIfAborted(signal);
    onUpdate?.call(
      agentToolTextResult(
        source == GenerationSavePathSource.galleryOriginal
            ? 'Resolving saved images...'
            : 'Exporting images...',
      ),
    );
    final outcomes = <String, GeneratedImageExportOutcome>{};
    for (var index = 0; index < images.length; index++) {
      throwIfAborted(signal);
      if (!prepared.belongsTo(_ref)) break;
      final image = images[index];
      outcomes[image.id] = await _exporter.export(
        source: source,
        id: image.id,
        template: prepared.savePath,
        originalPath: image.filePath,
        index: index + 1,
        total: images.length,
        seed: image.metadata?.seed,
        bytes: image.bytes,
        label: '${image.id}.png',
      );
    }
    return outcomes;
  }

  Future<void> _waitForInterval(
    AbortSignal? signal,
    AgentToolUpdateCallback? onUpdate,
  ) async {
    final cooldown = _ref.read(generationCooldownProvider.notifier);
    while (!cooldown.canStartGeneration()) {
      _reportInterval(
        _ref.read(generationCooldownProvider).remainingSeconds,
        onUpdate,
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
      throwIfAborted(signal);
    }
  }

  void _reportInterval(int seconds, AgentToolUpdateCallback? onUpdate) =>
      onUpdate?.call(
        agentToolTextResult(
          'Waiting for the minimum generation interval (${seconds}s)...',
        ),
      );

  /// 排队等待：生成页忙时等其结束；空闲立即通过（不空转）。
  Future<bool> _waitIfBusy({
    required Duration timeout,
    AbortSignal? signal,
    void Function()? onAborted,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (signal?.aborted == true) {
        onAborted?.call();
        throwIfAborted(signal);
      }
      final status = _ref.read(imageGenerationNotifierProvider).status;
      if (status != GenerationStatus.generating) {
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return false;
  }

  /// 等待刚触发的 generation invocation 真正结束。
  ///
  /// 基础超时随 [expectedImages] 放宽；生成推进中（进度签名变化）或在等
  /// 生图间隔时自动续期，因此大批量不会因固定时限被误判超时。
  Future<GenerationOutcome?> _waitForCompletion({
    required Future<GenerationOutcome> invocation,
    required int expectedImages,
    required AbortSignal? signal,
    required void Function()? onAborted,
    required void Function()? onTick,
  }) async {
    GenerationOutcome? outcome;
    var invocationCompleted = false;
    Object? invocationError;
    StackTrace? invocationStackTrace;
    unawaited(
      invocation.then<void>(
        (value) {
          outcome = value;
          invocationCompleted = true;
        },
        onError: (Object error, StackTrace stackTrace) {
          invocationError = error;
          invocationStackTrace = stackTrace;
          invocationCompleted = true;
        },
      ),
    );
    var deadline = DateTime.now().add(
      Duration(seconds: 240 + 120 * (expectedImages - 1)),
    );
    var lastSignature = '';
    while (DateTime.now().isBefore(deadline)) {
      if (signal?.aborted == true) {
        onAborted?.call();
        throwIfAborted(signal);
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (signal?.aborted == true) {
        onAborted?.call();
        throwIfAborted(signal);
      }
      onTick?.call();
      if (invocationCompleted) {
        if (invocationError != null) {
          Error.throwWithStackTrace(invocationError!, invocationStackTrace!);
        }
        return outcome;
      }
      final state = _ref.read(imageGenerationNotifierProvider);
      final status = state.status;
      if (status == GenerationStatus.generating) {
        // 有进度推进就续期，只有彻底停滞才等到超时。
        final signature =
            '${state.currentImage}/${state.totalImages}/'
            '${(state.progress * 100).round()}';
        if (signature != lastSignature ||
            _ref.read(generationCooldownProvider).isHoldingRequest) {
          lastSignature = signature;
          deadline = DateTime.now().add(const Duration(seconds: 180));
        }
        continue;
      }
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // queue_image_task
  // -------------------------------------------------------------------------
}
