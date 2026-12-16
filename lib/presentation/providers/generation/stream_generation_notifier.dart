import 'dart:async';
import 'dart:typed_data';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/services/android_foreground_task_service.dart';
import '../../../core/utils/app_logger.dart';
import '../../../data/datasources/remote/nai_image_generation_api_service.dart';
import '../../../data/models/image/image_params.dart';
import '../../../data/models/image/image_stream_chunk.dart';
import 'generation_models.dart';
import 'generation_settings_notifiers.dart';
import 'image_generation_service.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../lfn_generation_billing.dart';
import 'stream_preview_decode.dart';
import 'stream_preview_publication.dart';
import '../dlss_provider.dart';

part 'stream_generation_notifier.g.dart';

enum StreamGenerationStatus {
  idle,
  connecting,
  streaming,
  completing,
  completed,
  error,
  cancelled,
}

class StreamGenerationState {
  const StreamGenerationState({
    this.status = StreamGenerationStatus.idle,
    this.result,
    this.errorMessage,
    this.progress = 0.0,
    this.previewImage,
    this.currentStep,
    this.totalSteps,
    this.startTime,
    this.endTime,
  });

  final StreamGenerationStatus status;
  final GeneratedImage? result;
  final String? errorMessage;
  final double progress;
  final Uint8List? previewImage;
  final int? currentStep;
  final int? totalSteps;
  final DateTime? startTime;
  final DateTime? endTime;

  StreamGenerationState copyWith({
    StreamGenerationStatus? status,
    GeneratedImage? result,
    bool clearResult = false,
    String? errorMessage,
    double? progress,
    Uint8List? previewImage,
    bool clearPreviewImage = false,
    int? currentStep,
    int? totalSteps,
    bool clearSteps = false,
    DateTime? startTime,
    DateTime? endTime,
    bool clearTiming = false,
  }) {
    return StreamGenerationState(
      status: status ?? this.status,
      result: clearResult ? null : (result ?? this.result),
      errorMessage: errorMessage,
      progress: progress ?? this.progress,
      previewImage: clearPreviewImage
          ? null
          : (previewImage ?? this.previewImage),
      currentStep: clearSteps ? null : (currentStep ?? this.currentStep),
      totalSteps: clearSteps ? null : (totalSteps ?? this.totalSteps),
      startTime: clearTiming ? null : (startTime ?? this.startTime),
      endTime: clearTiming ? null : (endTime ?? this.endTime),
    );
  }

  bool get isGenerating =>
      status == StreamGenerationStatus.connecting ||
      status == StreamGenerationStatus.streaming ||
      status == StreamGenerationStatus.completing;
  bool get isIdle => status == StreamGenerationStatus.idle;
  bool get isCompleted => status == StreamGenerationStatus.completed;
  bool get hasPreview => previewImage?.isNotEmpty == true;
  bool get hasResult => result != null;

  int? get durationMs {
    if (startTime == null) return null;
    return (endTime ?? DateTime.now()).difference(startTime!).inMilliseconds;
  }
}

/// Compatibility notifier that projects the shared coordinator result into the
/// legacy stream-specific state shape.
@Riverpod(keepAlive: true)
class StreamGenerationNotifier extends _$StreamGenerationNotifier {
  ImageGenerationService? _service;
  Completer<ImageGenerationResult>? _interrupted;
  late StreamPreviewPublication _previewPublication;

  @override
  StreamGenerationState build() {
    _previewPublication = StreamPreviewPublication(
      resolve: ref.read(streamPreviewImageResolverProvider),
      lifecycle: ref.read(streamPreviewLifecycleReaderProvider),
    );
    ref.listen(lfnSessionProvider, (_, _) => cancel());
    ref.onDispose(_cleanup);
    return const StreamGenerationState();
  }

  void _cleanup({bool keepPostprocessing = false}) {
    _previewPublication.clear();
    final service = _service;
    final interrupted = _interrupted;
    final keepImage = keepPostprocessing && service?.isPostprocessing == true;
    if (!keepImage) {
      _service = null;
      _interrupted = null;
    }
    // No request lease exists while waiting for foreground startup. Calling
    // cancel() then would cancel an unrelated request on the shared API.
    if (service == null || interrupted == null) return;
    try {
      if (!service.isCancelled) service.cancel();
    } catch (error, stackTrace) {
      AppLogger.e('Stream cancellation failed', error, stackTrace, 'StreamGeneration');
    } finally {
      if (!keepImage && !interrupted.isCompleted) {
        interrupted.complete(ImageGenerationResult.cancelled());
      }
    }
  }

  Future<void> generate(ImageParams params) async {
    if (isGenerating) {
      AppLogger.w('Generation already in progress', 'StreamGeneration');
      return;
    }
    final dlss = ref.read(dlssProvider);
    _previewPublication.clear();
    final session = ref.read(lfnSessionProvider);
    final service = ImageGenerationService(
      apiService: ref.read(naiImageGenerationApiServiceProvider),
      paidRequest: session == null ? null : bindLfnGeneration(ref, session),
      postprocess: dlss.automaticSnapshot(),
      onPostprocessError: dlss.reportEnhancementError,
      streamPreviewEnabled: ref.read(generationStreamPreviewSettingsProvider),
    );
    _service = service;
    _interrupted = null;
    state = StreamGenerationState(
      status: StreamGenerationStatus.connecting,
      startTime: DateTime.now(),
    );
    ({Uint8List bytes, double progress})? pendingProgress;
    final releaseForeground = await ref
        .read(androidForegroundTaskServiceProvider)
        .tryAcquire(context: 'StreamGeneration');
    final ImageGenerationResult result;
    try {
      if (!identical(_service, service)) return;
      final interrupted = Completer<ImageGenerationResult>();
      _interrupted = interrupted;
      final generation = service.generateSingle(
        params,
        onProgress: (_, _, progress, {previewImage}) {
          if (previewImage == null) {
            _publishProgress(service, progress, null, null, null);
          } else {
            pendingProgress = (bytes: previewImage, progress: progress);
          }
        },
        onStepProgress: (current, total) {
          final preview = pendingProgress!;
          pendingProgress = null;
          _publishProgress(
            service,
            preview.progress,
            preview.bytes,
            current,
            total,
          );
        },
        onCompleting: () {
          if (!identical(_service, service) || service.isCancelled) return;
          _previewPublication.closeSlot(0);
          state = state.copyWith(
            status: StreamGenerationStatus.completing,
            progress: 1,
          );
        },
      );
      result = await Future.any([generation, interrupted.future]);
    } catch (error) {
      if (identical(_service, service)) {
        _service = null;
        _interrupted = null;
        _previewPublication.clear();
        _complete(ImageGenerationResult.error(error.toString()));
      }
      return;
    } finally {
      if (identical(_service, service)) _interrupted = null;
      await releaseForeground();
    }
    if (!identical(_service, service)) return;
    _previewPublication.clear();
    _service = null;
    _complete(result);
  }

  void _complete(ImageGenerationResult result) {
    if (result.isCancelled) {
      state = state.copyWith(
        status: StreamGenerationStatus.cancelled,
        result: result.images.firstOrNull,
        endTime: DateTime.now(),
        clearPreviewImage: true,
      );
    } else if (result.isSuccess) {
      state = state.copyWith(
        status: StreamGenerationStatus.completed,
        result: result.images.first,
        progress: 1,
        endTime: DateTime.now(),
      );
    } else {
      state = state.copyWith(
        status: StreamGenerationStatus.error,
        errorMessage: result.error ?? 'No image returned from generation',
        endTime: DateTime.now(),
      );
    }
  }

  void _publishProgress(
    ImageGenerationService service,
    double progress,
    Uint8List? preview,
    int? currentStep,
    int? totalSteps,
  ) {
    _previewPublication.add(
      slot: 0,
      frame: preview == null ? null : StreamPreviewFrame(bytes: preview),
      isCurrent: () => identical(_service, service) && !service.isCancelled,
      publish: (_) => state = state.copyWith(
        status: StreamGenerationStatus.streaming,
        progress: progress,
        previewImage: preview,
        currentStep: currentStep,
        totalSteps: totalSteps,
      ),
    );
  }

  void cancel() {
    if (!isGenerating) return;
    _cleanup(keepPostprocessing: true);
    state = state.copyWith(
      status: StreamGenerationStatus.cancelled,
      endTime: DateTime.now(),
      clearPreviewImage: true,
    );
  }

  void reset() {
    _cleanup();
    state = const StreamGenerationState();
  }

  void clearError() {
    if (state.status == StreamGenerationStatus.error) {
      state = state.copyWith(
        status: StreamGenerationStatus.idle,
        errorMessage: null,
      );
    }
  }

  void clearResult() {
    _previewPublication.clear();
    state = state.copyWith(
      status: StreamGenerationStatus.idle,
      clearResult: true,
      errorMessage: null,
      progress: 0,
      clearPreviewImage: true,
      clearSteps: true,
      clearTiming: true,
    );
  }

  bool get isGenerating => state.isGenerating;
  GeneratedImage? get result => state.result;
  Uint8List? get previewImage => state.previewImage;
}
