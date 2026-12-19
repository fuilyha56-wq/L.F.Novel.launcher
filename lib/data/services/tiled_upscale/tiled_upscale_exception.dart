/// Structured error thrown by the tiled upscale engine.
///
/// Error codes remain safe, stable machine tokens suitable for localization
/// without exposing untrusted upstream prose.
class TiledUpscaleException implements Exception {
  const TiledUpscaleException(
    this.code, {
    this.detail,
    this.status,
    this.retryAfter,
    this.failedTileIndices = const <int>[],
  });

  static const String invalidSource = 'tiled_source';
  static const String invalidSize = 'tiled_size';
  static const String invalidParameters = 'tiled_parameters';
  static const String authRequired = 'tiled_auth_required';
  static const String modelUnavailable = 'tiled_model_unavailable';
  static const String protectedSource = 'tiled_protected_source';
  static const String cancelled = 'tiled_cancelled';
  static const String saveFailed = 'tiled_save_failed';
  static const String failed = 'tiled_failed';
  static const String apiUnavailable = 'tiled_api_unavailable';
  static const String insufficientCredits = 'tiled_insufficient_credits';
  static const String rateLimit = 'tiled_rate_limit';
  static const String partialFailure = 'tiled_partial_failure';
  static const String pricingUnavailable = 'tiled_pricing';
  static const String sessionChanged = 'tiled_session_changed';
  static const String busy = 'tiled_busy';

  final String code;
  final String? detail;
  final int? status;
  final int? retryAfter;
  final List<int> failedTileIndices;

  bool get isCancelled => code == cancelled;
  bool get isPartialFailure => code == partialFailure;
  bool get isAuthError => code == authRequired || code == sessionChanged;
  bool get isRateLimited => code == rateLimit;
  bool get isInsufficientCredits => code == insufficientCredits;

  @override
  String toString() {
    final buffer = StringBuffer('TiledUpscaleException($code');
    if (status != null) buffer.write(', status=$status');
    if (retryAfter != null) buffer.write(', retryAfter=${retryAfter}s');
    if (failedTileIndices.isNotEmpty) {
      buffer.write(', failedTiles=${failedTileIndices.length}');
    }
    if (detail != null && detail!.isNotEmpty) {
      buffer.write(', detail=$detail');
    }
    buffer.write(')');
    return buffer.toString();
  }
}
