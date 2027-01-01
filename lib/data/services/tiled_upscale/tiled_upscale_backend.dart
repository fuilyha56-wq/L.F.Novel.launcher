import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';

import '../../../core/constants/api_constants.dart';
import '../../../core/constants/model_capabilities.dart';
import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/image_file_signature.dart';
import '../../../core/utils/zip_utils.dart';
import '../../datasources/remote/nai_image_generation_api_service.dart';
import '../../models/image/image_params.dart';
import '../lfn/generation/lfn_generation_input.dart';
import '../lfn/generation/lfn_generation_response.dart';
import '../lfn/lfn_billing.dart';
import '../lfn/lfn_client.dart';
import '../lfn/lfn_new_api_pricing.dart';
import '../lfn/models/lfn_models.dart';
import 'tiled_upscale_exception.dart';
import 'tiled_upscale_plan.dart';
import 'tiled_upscale_request.dart';

/// Input payload for rendering a single tile via [TiledUpscaleTileBackend].
final class TiledUpscaleTileInput {
  const TiledUpscaleTileInput({
    required this.tile,
    required this.pngBytes,
    required this.request,
    required this.seed,
  });

  final TiledUpscaleTile tile;
  final Uint8List pngBytes;
  final TiledUpscaleRequest request;
  final int seed;
}

/// Abstract backend interface for per-tile `img2img` inference, quoting,
/// source protection guards, and optional post-stitch watermarking.
abstract interface class TiledUpscaleTileBackend {
  TiledUpscaleBackendKind get kind;

  /// Validates that [sourceBytes] may be submitted to this backend.
  void guardSource(Uint8List sourceBytes);

  /// Loads available img2img-capable models for tiled upscale.
  Future<List<TiledUpscaleModelOption>> loadAvailableModels({
    CancelToken? cancelToken,
  });

  /// Resolves effective tile concurrency for [request].
  Future<int> resolveConcurrency(
    TiledUpscaleRequest request, {
    CancelToken? cancelToken,
  });

  /// Computes a unified cost & concurrency quote for [plan] and [request].
  Future<TiledUpscaleQuote> quote({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    CancelToken? cancelToken,
  });

  /// Renders a single tile and returns raw PNG/image bytes.
  ///
  /// Must NOT auto-retry `5xx` or timeouts.
  Future<Uint8List> renderTile(
    TiledUpscaleTileInput input, {
    CancelToken? cancelToken,
  });

  /// Optionally signs a finished stitched PNG without creating server history.
  /// Returns `(bytes: null, signed: false)` when skipped or unavailable.
  Future<({Uint8List? bytes, bool signed})> watermarkStitchedPng(
    File stitchedPngFile, {
    CancelToken? cancelToken,
  });
}

/// Zero-cloud-storage LFN tiled upscale backend.
///
/// - Primary path: uses `session.apiClient` (`POST /ai/generate-image` with
///   `Accept: application/zip` and a unique UUID v4 `Idempotency-Key` per tile),
///   creating ZERO server cloud/disk storage and ZERO server history records.
/// - Local-auth fallback (`!session.supportsApiKeys`): uses cookie-authenticated
///   `POST /api/images/operate` with `'_lfnSkipServerHistory': true`.
/// - Post-stitch lossless Ed25519 watermarking: calls `POST /api/images/editor-export`
///   (`Content-Type: image/png`, `X-LFN-Export-Source: editor`) when the stitched
///   PNG is `<= 128 MiB`; otherwise keeps the local stitched PNG cleanly.
final class LfnTiledUpscaleBackend implements TiledUpscaleTileBackend {
  LfnTiledUpscaleBackend(
    this.session, {
    this.maxWatermarkBytes = defaultMaxWatermarkBytes,
  });

  static const int defaultMaxWatermarkBytes = 128 * 1024 * 1024;
  static const _uuid = Uuid();

  final LfnSession session;
  final int maxWatermarkBytes;

  @override
  TiledUpscaleBackendKind get kind => TiledUpscaleBackendKind.lfn;

  @override
  void guardSource(Uint8List sourceBytes) {
    // LFN backend explicitly allows LFN-watermarked source images.
    if (sourceBytes.isEmpty) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
  }

  /// Builds the exact NovelAI native `img2img` payload for `POST /ai/generate-image`,
  /// strictly stripping `controlnet_strength`, `cache_secret_key`, and `*_cached`.
  static Map<String, dynamic> buildNativeImg2ImgPayload(
    TiledUpscaleTileInput input,
  ) {
    final request = input.request;
    request.validate();

    final nativeModel = request.nativeModelId;
    final capabilities = ModelCapabilityRegistry.of(nativeModel);
    final isV4Plus = capabilities.promptStructure == PromptStructure.v4;
    final effectivePrompt = request.effectivePrompt;
    final effectiveNegative = request.negativePrompt.trim();
    final effectiveSteps = request.effectiveSteps;
    final effectiveSampler = request.effectiveSampler;
    // V5 / V5 Medium require params_version=4 (validateMediumRequest rejects 3);
    // V3 / V4 / V4.5 use params_version=3.
    final paramsVersion = capabilities.paramsVersion;

    final parameters = <String, dynamic>{
      'width': input.tile.modelWidth,
      'height': input.tile.modelHeight,
      'steps': effectiveSteps,
      'scale': request.cfg,
      'strength': request.strength,
      'noise': TiledUpscaleRequest.defaultNoise,
      'sampler': effectiveSampler,
      'noise_schedule': request.noiseSchedule,
      'seed': input.seed,
      'extra_noise_seed': input.seed > 0 ? input.seed - 1 : 0,
      'n_samples': 1,
      'qualityToggle': false,
      'ucPreset': UcPresets.noneApiValue,
      'legacy': false,
      'add_original_image': true,
      'cfg_rescale': 0.0,
      'params_version': paramsVersion,
      'image': base64Encode(input.pngBytes),
      'negative_prompt': effectiveNegative,
      if (!isV4Plus) 'uc': effectiveNegative,
      if (isV4Plus) ...<String, dynamic>{
        'use_coords': false,
        'legacy_v3_extend': false,
        'legacy_uc': false,
        'characterPrompts': const <Map<String, dynamic>>[],
        'v4_prompt': <String, dynamic>{
          'caption': <String, dynamic>{
            'base_caption': effectivePrompt,
            'char_captions': const <Map<String, dynamic>>[],
          },
          'use_coords': false,
          'use_order': true,
        },
        'v4_negative_prompt': <String, dynamic>{
          'caption': <String, dynamic>{
            'base_caption': effectiveNegative,
            'char_captions': const <Map<String, dynamic>>[],
          },
          'legacy_uc': false,
        },
      },
    };

    // Defensive strip of forbidden fields.
    parameters.remove('controlnet_strength');
    parameters.remove('cache_secret_key');
    parameters.removeWhere((key, _) => key.endsWith('_cached'));

    return <String, dynamic>{
      'action': 'img2img',
      'input': effectivePrompt,
      'model': nativeModel,
      'parameters': parameters,
    };
  }

  /// Builds the fallback flat payload for `POST /api/images/operate` when the
  /// server runs in local-auth mode (`!session.supportsApiKeys`).
  static Map<String, dynamic> buildLocalOperatePayload(
    TiledUpscaleTileInput input, {
    required String wireModel,
  }) {
    final request = input.request;
    request.validate();
    final nativeModel = request.nativeModelId;
    final capabilities = ModelCapabilityRegistry.of(nativeModel);
    final isV4Plus = capabilities.promptStructure == PromptStructure.v4;
    final effectivePrompt = request.effectivePrompt;
    final effectiveNegative = request.negativePrompt.trim();

    return <String, dynamic>{
      'operation': 'img2img',
      'response_format': 'b64_json',
      '_lfnSkipServerHistory': true,
      'model': wireModel,
      'prompt': effectivePrompt,
      'negative_prompt': effectiveNegative,
      'width': input.tile.modelWidth,
      'height': input.tile.modelHeight,
      'steps': request.effectiveSteps,
      'scale': request.cfg,
      'strength': request.strength,
      'noise': TiledUpscaleRequest.defaultNoise,
      'sampler': request.effectiveSampler,
      'noise_schedule': request.noiseSchedule,
      'seed': input.seed,
      'n': 1,
      'n_samples': 1,
      'qualityToggle': false,
      'ucPreset': UcPresets.noneApiValue,
      'legacy': false,
      'add_original_image': true,
      'params_version': capabilities.paramsVersion,
      'image': 'data:image/png;base64,${base64Encode(input.pngBytes)}',
      if (isV4Plus) ...<String, dynamic>{
        'v4_prompt': <String, dynamic>{
          'caption': <String, dynamic>{
            'base_caption': effectivePrompt,
            'char_captions': const <Map<String, dynamic>>[],
          },
          'use_coords': false,
          'use_order': true,
        },
        'v4_negative_prompt': <String, dynamic>{
          'caption': <String, dynamic>{
            'base_caption': effectiveNegative,
            'char_captions': const <Map<String, dynamic>>[],
          },
          'legacy_uc': false,
        },
      },
    };
  }

  /// Queries `GET /api/image-capacity` with graceful fallback to `null` on
  /// non-auth/non-cancellation errors.
  Future<Map<String, dynamic>?> fetchImageCapacity({
    CancelToken? cancelToken,
  }) async {
    try {
      session.checkCurrent();
      final result = await session.client.get(
        '/api/image-capacity',
        cancelToken: cancelToken,
      );
      session.checkCurrent();
      return result;
    } on LfnException catch (error) {
      if (cancelToken?.isCancelled == true ||
          error.code == 'cancelled' ||
          error.code == 'session_changed' ||
          error.status == 401) {
        throw _mapLfnException(error);
      }
      return null;
    }
  }

  @override
  Future<List<TiledUpscaleModelOption>> loadAvailableModels({
    CancelToken? cancelToken,
  }) async {
    try {
      session.checkCurrent();
      final result = await session.client.get(
        '/api/models',
        cancelToken: cancelToken,
      );
      session.checkCurrent();
      final ids = parseLfnModels(result);
      return filterTiledUpscaleModels(ids, lfnCatalog: true);
    } on LfnException catch (error) {
      throw _mapLfnException(error);
    }
  }

  @override
  Future<int> resolveConcurrency(
    TiledUpscaleRequest request, {
    CancelToken? cancelToken,
  }) async {
    final capacity = await fetchImageCapacity(cancelToken: cancelToken);
    final gatewayLimit = tileUpscaleConcurrencyLimit(
      request.model,
      request.effectiveSteps,
      capacity,
    );
    final requested = request.concurrency;
    if (requested == null) return gatewayLimit;
    if (capacity != null && capacity['available'] != false) {
      return math
          .min(requested, gatewayLimit)
          .clamp(
            TiledUpscaleRequest.minConcurrency,
            TiledUpscaleRequest.maxLfnConcurrency,
          );
    }
    return requested.clamp(
      TiledUpscaleRequest.minConcurrency,
      TiledUpscaleRequest.maxLfnConcurrency,
    );
  }

  @override
  Future<TiledUpscaleQuote> quote({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    CancelToken? cancelToken,
  }) async {
    request.validate();
    final token = cancelToken ?? CancelToken();
    try {
      session.checkCurrent();
      final models = await loadAvailableModels(cancelToken: token);
      final match = models
          .where((m) => m.nativeModelId == request.nativeModelId)
          .firstOrNull;
      if (match == null) {
        throw const TiledUpscaleException(
          TiledUpscaleException.modelUnavailable,
          detail: 'model_not_in_lfn_catalog',
        );
      }
      final billing = await LfnBilling.load(session, cancelToken: token);
      final capacity = await fetchImageCapacity(cancelToken: token);
      final wireId = match.wireId ?? request.billingModelId!;

      var quoteResult = TiledUpscaleQuote.forLfn(
        plan: plan,
        request: request,
        pricing: billing.pricing,
        wallet: billing.wallet,
        wireId: wireId,
        capacityJson: capacity,
      );
      if (quoteResult.lfnEstimate?.usesNewApi == true) {
        final newApiPrice = await loadLfnNewApiPrice(
          session,
          wireId,
          cancelToken: token,
        );
        quoteResult = TiledUpscaleQuote.forLfn(
          plan: plan,
          request: request,
          pricing: billing.pricing,
          wallet: billing.wallet,
          wireId: wireId,
          newApiPricing: newApiPrice,
          capacityJson: capacity,
        );
      }
      return quoteResult;
    } on TiledUpscaleException {
      rethrow;
    } on LfnException catch (error) {
      throw _mapLfnException(error);
    }
  }

  @override
  Future<Uint8List> renderTile(
    TiledUpscaleTileInput input, {
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    try {
      session.checkCurrent();
      final apiClient = session.apiClient;
      final useApi =
          apiClient != null &&
          await session.supportsApiKeys(cancelToken: cancelToken);
      session.checkCurrent();

      if (useApi) {
        final payload = buildNativeImg2ImgPayload(input);
        final response = await apiClient.postBytes(
          '/ai/generate-image',
          data: payload,
          headers: <String, String>{
            'Accept': 'application/zip',
            'Idempotency-Key': _uuid.v4(),
          },
          cancelToken: cancelToken,
        );
        session.checkCurrent();
        return await _decodeNativeTileResponse(response.bytes);
      }

      final wireModel = input.request.billingModelId;
      if (wireModel == null) {
        throw const TiledUpscaleException(
          TiledUpscaleException.modelUnavailable,
        );
      }
      final operateBody = buildLocalOperatePayload(input, wireModel: wireModel);
      final raw = await session.client.postBytes(
        '/api/images/operate',
        data: operateBody,
        cancelToken: cancelToken,
      );
      session.checkCurrent();
      final images = await LfnGenerationResponse.decode(raw, 1);
      if (images.isEmpty) {
        throw const TiledUpscaleException(
          TiledUpscaleException.failed,
          detail: 'empty_operate_response',
        );
      }
      return images.first;
    } on TiledUpscaleException {
      rethrow;
    } on LfnException catch (error) {
      throw _mapLfnException(error);
    }
  }

  @override
  Future<({Uint8List? bytes, bool signed})> watermarkStitchedPng(
    File stitchedPngFile, {
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    final length = await stitchedPngFile.length();
    if (length <= 0) {
      throw const TiledUpscaleException(
        TiledUpscaleException.failed,
        detail: 'empty_stitched_png',
      );
    }
    if (length > maxWatermarkBytes) {
      return (bytes: null, signed: false);
    }

    try {
      session.checkCurrent();
      final pngBytes = await stitchedPngFile.readAsBytes();
      session.checkCurrent();
      final response = await session.client.postImageWithHeaders(
        '/api/images/editor-export',
        data: pngBytes,
        mimeType: 'image/png',
        headers: const <String, String>{'X-LFN-Export-Source': 'editor'},
        maxBytes: maxWatermarkBytes,
        cancelToken: cancelToken,
      );
      session.checkCurrent();
      if (response.bytes.isEmpty ||
          detectImageExtensionFromHeader(response.bytes) != '.png' ||
          !LfnImageContainer.hasStripResponseCarrier(response.bytes)) {
        AppLogger.w(
          'editor-export returned invalid or unsigned PNG response; keeping local stitched PNG',
          'TiledUpscale',
        );
        return (bytes: null, signed: false);
      }
      return (bytes: response.bytes, signed: true);
    } on LfnException catch (error) {
      if (cancelToken?.isCancelled == true || error.code == 'cancelled') {
        throw const TiledUpscaleException(TiledUpscaleException.cancelled);
      }
      if (error.code == 'session_changed' || error.status == 401) {
        throw _mapLfnException(error);
      }
      // Preserve paid local stitched PNG when server watermarking fails transiently.
      AppLogger.w(
        'editor-export watermarking skipped (${error.code}, status=${error.status})',
        'TiledUpscale',
      );
      return (bytes: null, signed: false);
    }
  }

  static Future<Uint8List> _decodeNativeTileResponse(Uint8List bytes) async {
    if (bytes.isEmpty) {
      throw const TiledUpscaleException(
        TiledUpscaleException.failed,
        detail: 'empty_tile_response',
      );
    }
    if (bytes.length > 4 && bytes[0] == 0x50 && bytes[1] == 0x4b) {
      final extracted = await ZipUtils.extractAllImagesAsync(bytes);
      if (extracted.isEmpty) {
        throw const TiledUpscaleException(
          TiledUpscaleException.failed,
          detail: 'invalid_tile_zip',
        );
      }
      return extracted.first;
    }
    if (detectImageExtensionFromHeader(bytes) != null) {
      return bytes;
    }
    throw const TiledUpscaleException(
      TiledUpscaleException.failed,
      detail: 'invalid_tile_payload',
    );
  }

  static TiledUpscaleException _mapLfnException(LfnException error) {
    if (error.code == 'cancelled') {
      return const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    if (error.code == 'session_changed') {
      return const TiledUpscaleException(TiledUpscaleException.sessionChanged);
    }
    if (error.status == 401 ||
        error.code == 'unauthenticated' ||
        error.code == 'invalid_api_key' ||
        error.code == 'expired' ||
        error.code == 'owner_mismatch') {
      return TiledUpscaleException(
        TiledUpscaleException.authRequired,
        status: error.status ?? 401,
        detail: error.code,
      );
    }
    if (error.status == 402 ||
        error.code == 'insufficient_balance' ||
        error.code == 'lfn_insufficient_credits' ||
        error.code == 'tiled_balance') {
      return TiledUpscaleException(
        TiledUpscaleException.insufficientCredits,
        status: 402,
        detail: error.code,
      );
    }
    if (error.status == 429 || error.code == 'rate_limit_exceeded') {
      return TiledUpscaleException(
        TiledUpscaleException.rateLimit,
        status: 429,
        retryAfter: error.retryAfter,
        detail: error.code,
      );
    }
    if (error.code == 'model_unavailable' ||
        error.code == 'model_disabled' ||
        error.code == 'lfn_key_model_forbidden') {
      return TiledUpscaleException(
        TiledUpscaleException.modelUnavailable,
        status: error.status,
        detail: error.code,
      );
    }
    if (error.code == 'unsupported_parameters' ||
        error.status == 400 ||
        error.status == 422) {
      return TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        status: error.status,
        detail: error.code,
      );
    }
    if (error.code == 'network' ||
        error.code == 'timeout' ||
        error.code == 'upstream_unavailable' ||
        error.status == 408 ||
        (error.status ?? 0) >= 500) {
      return TiledUpscaleException(
        TiledUpscaleException.apiUnavailable,
        status: error.status,
        detail: error.code,
      );
    }
    return TiledUpscaleException(
      TiledUpscaleException.failed,
      status: error.status,
      detail: error.code,
    );
  }
}

/// Official NovelAI account tiled upscale backend.
///
/// - Validates source images via [LfnGenerationInput.snapshot] (rejects suspect
///   containers; strips valid LFN carriers before upload and writes the opaque
///   carrier back onto the stitched PNG without forging a server signature).
/// - Executes per-tile `img2img` via [NAIImageGenerationApiService].
/// - Strictly locks concurrency to `1` to respect official NAI concurrency rules.
final class NaiTiledUpscaleBackend implements TiledUpscaleTileBackend {
  NaiTiledUpscaleBackend(
    this.apiService, {
    this.isOpus = false,
    this.opusQuotaExhausted = false,
  });

  final NAIImageGenerationApiService apiService;
  final bool isOpus;
  final bool opusQuotaExhausted;
  Uint8List? _sourceCarrierPayload;

  @override
  TiledUpscaleBackendKind get kind => TiledUpscaleBackendKind.nai;

  @override
  void guardSource(Uint8List sourceBytes) {
    _sourceCarrierPayload = null;
    if (sourceBytes.isEmpty) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
    try {
      final prepared = LfnGenerationInput.snapshot(sourceBytes);
      _sourceCarrierPayload = LfnGenerationInput.carrierPayloadOf(prepared);
    } on LfnProtectedImageException {
      throw const TiledUpscaleException(TiledUpscaleException.protectedSource);
    }
  }

  @override
  Future<List<TiledUpscaleModelOption>> loadAvailableModels({
    CancelToken? cancelToken,
  }) async => officialNaiTiledUpscaleModels();

  @override
  Future<int> resolveConcurrency(
    TiledUpscaleRequest request, {
    CancelToken? cancelToken,
  }) async => TiledUpscaleRequest.naiFixedConcurrency;

  @override
  Future<TiledUpscaleQuote> quote({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    CancelToken? cancelToken,
  }) async {
    return TiledUpscaleQuote.forNai(
      plan: plan,
      request: request,
      isOpus: isOpus,
      opusQuotaExhausted: opusQuotaExhausted,
    );
  }

  @override
  Future<Uint8List> renderTile(
    TiledUpscaleTileInput input, {
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    input.request.validate();

    final params = ImageParams(
      action: ImageGenerationAction.img2img,
      model: input.request.nativeModelId,
      prompt: input.request.effectivePrompt,
      negativePrompt: input.request.negativePrompt.trim(),
      width: input.tile.modelWidth,
      height: input.tile.modelHeight,
      steps: input.request.effectiveSteps,
      scale: input.request.cfg,
      strength: input.request.strength,
      noise: TiledUpscaleRequest.defaultNoise,
      sampler: input.request.effectiveSampler,
      noiseSchedule: input.request.noiseSchedule,
      seed: input.seed,
      nSamples: 1,
      qualityToggle: false,
      ucPreset: UcPresets.noneApiValue,
      addOriginalImage: true,
      sourceImage: input.pngBytes,
    );

    final lease = apiService.createCancellationLease();
    cancelToken?.whenCancel.then((_) {
      apiService.cancelGeneration(lease);
    });

    try {
      final images = await apiService.generateImageCancellable(
        params,
        cancellationLease: lease,
      );
      if (cancelToken?.isCancelled == true) {
        throw const TiledUpscaleException(TiledUpscaleException.cancelled);
      }
      if (images.isEmpty) {
        throw const TiledUpscaleException(
          TiledUpscaleException.failed,
          detail: 'empty_tile_response',
        );
      }
      return images.first;
    } on TiledUpscaleException {
      rethrow;
    } on LfnProtectedImageException {
      throw const TiledUpscaleException(TiledUpscaleException.protectedSource);
    } on DioException catch (error) {
      throw _mapDioException(error, cancelToken);
    } finally {
      apiService.releaseCancellationLease(lease);
    }
  }

  @override
  Future<({Uint8List? bytes, bool signed})> watermarkStitchedPng(
    File stitchedPngFile, {
    CancelToken? cancelToken,
  }) async {
    final carrierPayload = _sourceCarrierPayload;
    if (carrierPayload == null) return (bytes: null, signed: false);
    final stitchedBytes = await stitchedPngFile.readAsBytes();
    final preserved = LfnGenerationInput.preserveCarrier(
      carrierPayload,
      stitchedBytes,
    );
    return (bytes: preserved, signed: false);
  }

  static TiledUpscaleException _mapDioException(
    DioException error,
    CancelToken? cancelToken,
  ) {
    if (error.type == DioExceptionType.cancel ||
        cancelToken?.isCancelled == true) {
      return const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    final status = error.response?.statusCode;
    if (status == 401 || status == 403) {
      return TiledUpscaleException(
        TiledUpscaleException.authRequired,
        status: status,
      );
    }
    if (status == 402) {
      return const TiledUpscaleException(
        TiledUpscaleException.insufficientCredits,
        status: 402,
      );
    }
    if (status == 429) {
      final retryHeader = error.response?.headers.value('retry-after');
      return TiledUpscaleException(
        TiledUpscaleException.rateLimit,
        status: 429,
        retryAfter: int.tryParse(retryHeader ?? ''),
      );
    }
    if (status == 400 || status == 422) {
      return TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        status: status,
      );
    }
    if (error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.sendTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.connectionError ||
        (status ?? 0) >= 500) {
      return TiledUpscaleException(
        TiledUpscaleException.apiUnavailable,
        status: status,
      );
    }
    return TiledUpscaleException(TiledUpscaleException.failed, status: status);
  }
}
