import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/android_foreground_task_service.dart';
import '../../../core/utils/app_logger.dart';
import '../../../data/datasources/remote/nai_image_enhancement_api_service.dart';
import '../../../data/services/auth_provider.dart';
import '../lfn_generation_billing.dart';
import '../subscription_provider.dart';

enum NovelAiUpscaleTaskStatus { idle, running, completed, failed, cancelled }

class NovelAiUpscaleTaskState {
  const NovelAiUpscaleTaskState({
    this.status = NovelAiUpscaleTaskStatus.idle,
    this.errorMessage,
    this.pass = 1,
    this.passes = 1,
    this.registering = false,
    this.announces = true,
  });

  final NovelAiUpscaleTaskStatus status;
  final String? errorMessage;
  final int pass;
  final int passes;
  final bool registering;

  /// 生成页是否提示这次的结果；批量任务有自己的进度面板。
  final bool announces;

  bool get isRunning => status == NovelAiUpscaleTaskStatus.running;
  bool get canCancel => isRunning && !registering;
}

sealed class NovelAiUpscaleOutcome {
  const NovelAiUpscaleOutcome();
}

/// 结果已在运行态内交给 adopt 登记。
final class NovelAiUpscaleCompleted extends NovelAiUpscaleOutcome {
  const NovelAiUpscaleCompleted();
}

/// 在途取消不代表服务端未扣费。
final class NovelAiUpscaleCancelled extends NovelAiUpscaleOutcome {
  const NovelAiUpscaleCancelled();
}

enum NovelAiUpscaleSkipReason { busy, unauthenticated }

/// 没有发出请求，也就没有扣点。
final class NovelAiUpscaleSkipped extends NovelAiUpscaleOutcome {
  const NovelAiUpscaleSkipped(this.reason);

  final NovelAiUpscaleSkipReason reason;
}

final class NovelAiUpscaleFailed extends NovelAiUpscaleOutcome {
  const NovelAiUpscaleFailed(this.message);

  final String message;
}

final novelAiUpscaleTaskProvider =
    NotifierProvider<NovelAiUpscaleTaskNotifier, NovelAiUpscaleTaskState>(
      NovelAiUpscaleTaskNotifier.new,
    );

class NovelAiUpscaleTaskNotifier extends Notifier<NovelAiUpscaleTaskState> {
  static const String _tag = 'NovelAI-Upscale';
  CancelToken? _active;

  @override
  NovelAiUpscaleTaskState build() {
    ref.onDispose(() {
      _active?.cancel('Upscale disposed');
      _active = null;
    });
    return const NovelAiUpscaleTaskState();
  }

  void cancel() {
    if (state.canCancel) _active?.cancel('Upscale cancelled');
  }

  /// [adopt] 在运行态内登记结果，登记完成前放大入口保持禁用。
  Future<NovelAiUpscaleOutcome> execute({
    required Uint8List sourceImage,
    required Future<void> Function(Uint8List result) adopt,
    int scale = 2,
    CancelToken? cancelToken,
    void Function(int current, int total)? onPass,
    bool announces = true,
  }) async {
    if (state.isRunning || _active != null) {
      return const NovelAiUpscaleSkipped(NovelAiUpscaleSkipReason.busy);
    }
    final session = ref.read(authNotifierProvider);
    final lfnSession = session.lfnSession;
    if (lfnSession == null &&
        !requireAuthenticatedAction(ref, AuthPromptReason.novelAiUpscale)) {
      return const NovelAiUpscaleSkipped(
        NovelAiUpscaleSkipReason.unauthenticated,
      );
    }
    final token = cancelToken ?? CancelToken();
    if (token.isCancelled) return const NovelAiUpscaleCancelled();
    _active = token;
    final auth = ref.listen(authNotifierProvider, (_, next) {
      if (!identical(session, next)) token.cancel('Upscale session changed');
    });
    bool current() => ref.mounted && identical(_active, token);
    bool sameSession() =>
        current() && identical(session, ref.read(authNotifierProvider));

    if (lfnSession != null) {
      final cachedSupported = lfnSession.apiKeyManager?.cachedSupportsApiKeys;
      if (cachedSupported == false) {
        auth.close();
        if (current()) _active = null;
        return const NovelAiUpscaleSkipped(
          NovelAiUpscaleSkipReason.unauthenticated,
        );
      }
      if (cachedSupported != true) {
        final bool supported;
        try {
          supported = await lfnSession.supportsApiKeys(cancelToken: token);
        } catch (error, stackTrace) {
          auth.close();
          if (!sameSession() || token.isCancelled) {
            if (current()) _active = null;
            return const NovelAiUpscaleCancelled();
          }
          if (current()) _active = null;
          state = NovelAiUpscaleTaskState(
            status: NovelAiUpscaleTaskStatus.failed,
            errorMessage: error.toString(),
            announces: announces,
          );
          AppLogger.e(
            'LFN upscale capability check failed',
            error,
            stackTrace,
            _tag,
          );
          return NovelAiUpscaleFailed(error.toString());
        }
        if (!sameSession() || token.isCancelled) {
          auth.close();
          if (current()) _active = null;
          return const NovelAiUpscaleCancelled();
        }
        if (!supported) {
          auth.close();
          if (current()) _active = null;
          return const NovelAiUpscaleSkipped(
            NovelAiUpscaleSkipReason.unauthenticated,
          );
        }
      }
    }

    final passes = scale == 4 ? 2 : 1;
    state = NovelAiUpscaleTaskState(
      status: NovelAiUpscaleTaskStatus.running,
      passes: passes,
      announces: announces,
    );
    AppLogger.i(
      'Upscale begin: scale=$scale, sourceBytes=${sourceImage.length}',
      _tag,
    );
    try {
      await ref.read(androidForegroundTaskServiceProvider).run(
        AndroidForegroundTask.imageProcessing,
        () async {
          if (!sameSession() || token.isCancelled) return;
          final apiService = ref.read(naiImageEnhancementApiServiceProvider);
          final result = await apiService.upscaleImage(
            sourceImage,
            scale: scale,
            cancelToken: token,
            onPass: (pass, total) {
              if (!sameSession() || token.isCancelled) return;
              state = NovelAiUpscaleTaskState(
                status: NovelAiUpscaleTaskStatus.running,
                pass: pass,
                passes: total,
                announces: announces,
              );
              onPass?.call(pass, total);
            },
          );
          if (!sameSession() || token.isCancelled) return;
          state = NovelAiUpscaleTaskState(
            status: NovelAiUpscaleTaskStatus.running,
            pass: passes,
            passes: passes,
            registering: true,
            announces: announces,
          );
          if (sameSession() && !token.isCancelled) await adopt(result);
        },
      );
      if (!sameSession() || token.isCancelled) return _cancelled(token);
      state = NovelAiUpscaleTaskState(
        status: NovelAiUpscaleTaskStatus.completed,
        announces: announces,
      );
      return const NovelAiUpscaleCompleted();
    } catch (error, stackTrace) {
      if (!sameSession() || token.isCancelled) return _cancelled(token);
      state = NovelAiUpscaleTaskState(
        status: NovelAiUpscaleTaskStatus.failed,
        errorMessage: error.toString(),
        announces: announces,
      );
      AppLogger.e('Upscale failed', error, stackTrace, _tag);
      return NovelAiUpscaleFailed(error.toString());
    } finally {
      auth.close();
      if (sameSession()) {
        if (lfnSession != null) {
          if (lfnSession.isCurrent) {
            ref.invalidate(lfnBillingProvider(lfnSession));
          }
        } else {
          ref
              .read(subscriptionNotifierProvider.notifier)
              .schedulePostBillingRefresh();
        }
      }
      if (current()) _active = null;
    }
  }

  NovelAiUpscaleCancelled _cancelled(CancelToken token) {
    if (ref.mounted && identical(_active, token)) {
      state = const NovelAiUpscaleTaskState(
        status: NovelAiUpscaleTaskStatus.cancelled,
      );
    }
    return const NovelAiUpscaleCancelled();
  }
}
