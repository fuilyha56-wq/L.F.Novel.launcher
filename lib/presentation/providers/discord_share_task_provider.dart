import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/utils/image_share_sanitizer.dart';
import '../../data/services/discord_share_service.dart';
import '../services/social_image_share.dart';

class DiscordShareSubmission {
  DiscordShareSubmission({
    required this.session,
    required Uint8List bytes,
    required this.fileName,
    required this.stripMetadata,
    required Set<String> targetIds,
    required this.prompt,
    required this.caption,
    required this.width,
    required this.height,
    required this.longPromptAsFile,
  }) : bytes = Uint8List.fromList(bytes),
       targetIds = Set.unmodifiable(targetIds);

  final DiscordShareSession session;
  final Uint8List bytes;
  final String fileName;
  final bool stripMetadata;
  final Set<String> targetIds;
  final String prompt;
  final String caption;
  final int? width;
  final int? height;
  final bool longPromptAsFile;
}

class DiscordShareTaskState {
  const DiscordShareTaskState({
    this.running = false,
    this.result,
    this.error,
    this.retrySeconds = 0,
    this.canRetry = false,
  });

  final bool running;
  final DiscordShareResult? result;
  final Object? error;
  final int retrySeconds;
  final bool canRetry;
}

class DiscordShareTaskNotifier extends Notifier<DiscordShareTaskState?> {
  DiscordShareTaskNotifier({
    DiscordShareService? service,
    ShareImagePrepareFunction? prepare,
  }) : _injectedService = service,
       _prepare = prepare;

  final DiscordShareService? _injectedService;
  late DiscordShareService _service;
  final ShareImagePrepareFunction? _prepare;
  ImageShareOperation? _operation;
  DiscordShareSubmission? _submission;
  SanitizedShareImage? _image;
  Set<String> _remaining = {};
  Timer? _timer;

  @override
  DiscordShareTaskState? build() {
    // A rebuild would drop the share in progress and its retry targets.
    _service = _injectedService ?? ref.read(discordShareServiceProvider);
    _timer?.cancel();
    _releaseImage();
    ref.onDispose(() => _timer?.cancel());
    return null;
  }

  void submit(DiscordShareSubmission submission) {
    if (state?.running == true) {
      throw const DiscordShareException(
        code: 'share_in_progress',
        message: 'A Discord share is in progress.',
      );
    }
    _timer?.cancel();
    _operation = ImageShareOperation.capture(
      ref.container,
      isCurrent: () => ref.mounted,
    );
    _submission = submission;
    _image = null;
    _remaining = Set.of(submission.targetIds);
    unawaited(_run());
  }

  void retry() {
    if (state?.canRetry != true || (state?.retrySeconds ?? 0) > 0) return;
    unawaited(_run());
  }

  bool _active(ImageShareOperation operation) {
    if (!ref.mounted || !identical(operation, _operation)) return false;
    if (operation.isCurrent()) return true;
    _timer?.cancel();
    _releaseImage();
    state = null;
    return false;
  }

  Future<SanitizedShareImage> _prepareImage(
    DiscordShareSubmission submission,
    ImageShareOperation operation,
  ) {
    final prepare = _prepare;
    if (prepare != null) {
      return prepare(
        submission.bytes,
        fileName: submission.fileName,
        stripMetadata: submission.stripMetadata,
      );
    }
    return ImageShareSanitizer.prepareForCopyOrDragInBackground(
      submission.bytes,
      fileName: submission.fileName,
      stripMetadata: submission.stripMetadata,
      stripImage: submission.stripMetadata ? operation.stripImage : null,
    );
  }

  Future<void> _run() async {
    final operation = _operation!;
    if (!_active(operation)) return;
    final submission = _submission!;
    state = const DiscordShareTaskState(running: true);
    try {
      final image = _image ?? await _prepareImage(submission, operation);
      if (!_active(operation)) return;
      _image = image;
      final result = await _service.share(
        session: submission.session,
        image: image,
        targetIds: _remaining,
        prompt: submission.prompt,
        caption: submission.caption,
        width: submission.width,
        height: submission.height,
        longPromptAsFile: submission.longPromptAsFile,
      );
      if (!_active(operation)) return;
      // Retry uses stable IDs from the relay, never presentation labels.
      _remaining = result.failedTargetIds.toSet();
      state = DiscordShareTaskState(
        result: result,
        canRetry: _remaining.isNotEmpty,
      );
      if (!result.isPartial) _releaseImage();
    } catch (error) {
      if (!_active(operation)) return;
      final delay = error is DiscordShareException ? error.retryAfter : null;
      state = DiscordShareTaskState(
        error: error,
        canRetry: true,
        retrySeconds: delay == null ? 0 : (delay.inMilliseconds / 1000).ceil(),
      );
      if (delay != null) _startCooldown(error, delay);
    }
  }

  void _startCooldown(Object error, Duration delay) {
    final operation = _operation!;
    final elapsed = Stopwatch()..start();
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!_active(operation)) {
        timer.cancel();
        return;
      }
      final seconds = ((delay - elapsed.elapsed).inMilliseconds / 1000).ceil();
      state = DiscordShareTaskState(
        error: error,
        canRetry: true,
        retrySeconds: seconds > 0 ? seconds : 0,
      );
      if (seconds <= 0) timer.cancel();
    });
  }

  void dismiss() {
    if (state?.running == true) return;
    _timer?.cancel();
    _releaseImage();
    state = null;
  }

  void _releaseImage() {
    _operation = null;
    _submission = null;
    _image = null;
    _remaining = {};
  }
}

final discordShareTaskProvider =
    NotifierProvider<DiscordShareTaskNotifier, DiscordShareTaskState?>(
      DiscordShareTaskNotifier.new,
    );
