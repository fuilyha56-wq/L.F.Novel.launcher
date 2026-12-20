import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:dio/dio.dart' show CancelToken;
import 'package:uuid/uuid.dart';

import '../../../../core/lfn/lfn_model_migration.dart';
import '../../../../core/network/request_builders/nai_image_request_builder.dart';
import '../../../../core/utils/focused_inpaint_utils.dart';
import '../../../datasources/remote/nai_generation_response_processor.dart';
import '../../../models/image/image_params.dart';
import '../lfn_api_client.dart';
import '../lfn_client.dart';
import '../models/lfn_models.dart';
import 'lfn_api_generation_request.dart';
import 'lfn_api_stream_decoder.dart';
import 'lfn_generation_request.dart';
import 'lfn_generation_response.dart';

export 'lfn_api_stream_decoder.dart' show LfnGenerationPreviewCallback;

/// One authenticated LFN generation attempt. Approval is owned by the caller.
/// A timeout, partial result or failed signature never initiates a new attempt.
final class LfnGeneration {
  const LfnGeneration(this.session);

  static const _uuid = Uuid();

  final LfnSession session;

  static void validateParameters(ImageParams params) =>
      LfnGenerationRequest.validateParameters(params);

  static int maxSamples(ImageParams params) =>
      LfnGenerationRequest.maxSamples(params);

  static String operationFor(ImageParams params) =>
      LfnGenerationRequest.operationFor(params);

  static bool hasPaidExtras(ImageParams params) =>
      LfnGenerationRequest.hasPaidExtras(params);

  Future<List<Uint8List>> generate(
    ImageParams params, {
    CancelToken? cancelToken,
    String? expectedWireId,
    bool encodeWithGeneration = false,
    EncodeVibeFn? encodeVibe,
    bool streamPreviewEnabled = true,
    bool focusedInpaintEnabled = false,
    double minimumContextMegaPixels = 88.0,
    Rect? focusedSelectionRect,
    Rect? focusedContextCrop,
    FocusedInpaintRequest? preparedFocusedRequest,
    LfnJson? wallet,
    LfnGenerationPreviewCallback? onPreview,
    void Function(int sampleIndex)? onFinalizing,
  }) async {
    void check() {
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      session.checkCurrent();
    }

    check();
    if (params.model.trim().isEmpty || isRetiredLfnModel(params.model)) {
      throw const LfnException('model_unavailable');
    }

    final responseProcessor = NaiGenerationResponseProcessor();
    final focusedRequest =
        preparedFocusedRequest ??
        await responseProcessor.prepareFocusedInpaint(
          params,
          enabled: focusedInpaintEnabled,
          minimumContextMegaPixels: minimumContextMegaPixels,
          focusedSelectionRect: focusedSelectionRect,
          focusedContextCrop: focusedContextCrop,
        );
    check();
    final effectiveParams = responseProcessor.applyFocusedRequest(
      params,
      focusedRequest,
    );
    LfnGenerationRequest.validateParameters(effectiveParams);
    if (effectiveParams.action == ImageGenerationAction.generate &&
        effectiveParams.prompt.trim().isEmpty &&
        !effectiveParams.characters.any((c) => c.prompt.trim().isNotEmpty)) {
      throw const LfnException('unsupported_parameters');
    }

    final apiClient = session.apiClient;
    final apiKeyManager = session.apiKeyManager;
    final useApi =
        apiClient != null &&
        apiKeyManager != null &&
        await apiKeyManager.checkSupportsApiKeys(
          wallet: wallet,
          cancelToken: cancelToken,
        );
    check();

    if (useApi) {
      return _generateViaApi(
        apiClient: apiClient,
        originalParams: params,
        effectiveParams: effectiveParams,
        focusedRequest: focusedRequest,
        responseProcessor: responseProcessor,
        cancelToken: cancelToken,
        expectedWireId: expectedWireId,
        encodeWithGeneration: encodeWithGeneration,
        encodeVibe: encodeVibe,
        streamPreviewEnabled: streamPreviewEnabled,
        onPreview: onPreview,
        onFinalizing: onFinalizing,
        check: check,
      );
    }

    return _generateViaCookieOperate(
      originalParams: params,
      effectiveParams: effectiveParams,
      focusedRequest: focusedRequest,
      responseProcessor: responseProcessor,
      cancelToken: cancelToken,
      expectedWireId: expectedWireId,
      encodeWithGeneration: encodeWithGeneration,
      encodeVibe: encodeVibe,
      check: check,
    );
  }

  Future<List<Uint8List>> _generateViaApi({
    required LfnApiClient apiClient,
    required ImageParams originalParams,
    required ImageParams effectiveParams,
    required FocusedInpaintRequest? focusedRequest,
    required NaiGenerationResponseProcessor responseProcessor,
    required CancelToken? cancelToken,
    required String? expectedWireId,
    required bool encodeWithGeneration,
    required EncodeVibeFn? encodeVibe,
    required bool streamPreviewEnabled,
    required LfnGenerationPreviewCallback? onPreview,
    required void Function(int sampleIndex)? onFinalizing,
    required void Function() check,
  }) async {
    final request = await LfnApiGenerationRequest.prepare(
      effectiveParams,
      stream: streamPreviewEnabled,
      encodeWithGeneration: encodeWithGeneration,
      encodeVibe: encodeVibe,
    );
    check();
    final available = await loadLfnModels(session);
    check();
    final wireModel = resolveLfnModel(effectiveParams, available);
    if (expectedWireId != null && expectedWireId != wireModel) {
      throw const LfnException('model_unavailable');
    }
    final body = request.forWireModel(wireModel);
    final headers = <String, String>{
      'Accept': request.acceptHeader,
      'Idempotency-Key': _uuid.v4(),
    };
    final responseContext = NaiGenerationResponseContext(
      originalParams: originalParams,
      focusedRequest: focusedRequest,
      requestBuildResult: request.buildResult,
    );
    check();

    try {
      if (streamPreviewEnabled) {
        final streamResponse = await apiClient.postStream(
          request.path,
          data: body,
          headers: headers,
          cancelToken: cancelToken,
        );
        check();
        return await LfnApiStreamDecoder.decodeStream(
          session: session,
          response: streamResponse,
          expectedSamples: effectiveParams.nSamples,
          totalSteps: effectiveParams.effectiveSteps,
          check: check,
          cancelToken: cancelToken,
          onPreview: onPreview,
          onFinalizing: onFinalizing,
          responseContext: responseContext,
          responseProcessor: responseProcessor,
        );
      }

      final bytesResponse = await apiClient.postBytes(
        request.path,
        data: body,
        headers: headers,
        cancelToken: cancelToken,
      );
      check();
      return await LfnApiStreamDecoder.decodeBuffered(
        session: session,
        bytes: bytesResponse.bytes,
        expectedSamples: effectiveParams.nSamples,
        check: check,
        cancelToken: cancelToken,
        responseContext: responseContext,
        responseProcessor: responseProcessor,
      );
    } on LfnException catch (e) {
      throw _normalizeGenerationError(e, cancelToken);
    }
  }

  Future<List<Uint8List>> _generateViaCookieOperate({
    required ImageParams originalParams,
    required ImageParams effectiveParams,
    required FocusedInpaintRequest? focusedRequest,
    required NaiGenerationResponseProcessor responseProcessor,
    required CancelToken? cancelToken,
    required String? expectedWireId,
    required bool encodeWithGeneration,
    required EncodeVibeFn? encodeVibe,
    required void Function() check,
  }) async {
    final request = await LfnGenerationRequest.prepare(
      effectiveParams,
      encodeWithGeneration: encodeWithGeneration,
      encodeVibe: encodeVibe,
      useNormalizedInpaintInputs: focusedRequest != null,
    );
    check();
    final available = await loadLfnModels(session);
    check();
    final model = resolveLfnModel(effectiveParams, available);
    if (expectedWireId != null && expectedWireId != model) {
      throw const LfnException('model_unavailable');
    }
    final body = request.forModel(model);
    final responseContext = NaiGenerationResponseContext(
      originalParams: originalParams,
      focusedRequest: focusedRequest,
      requestBuildResult: request.buildResult,
    );
    check();
    final response = await _submitCookieOperate(request.path, body, cancelToken);
    check();
    final images = await LfnGenerationResponse.decode(
      response,
      effectiveParams.nSamples,
    );
    check();
    return LfnApiStreamDecoder.finalizeImages(
      session: session,
      rawImages: images,
      check: check,
      cancelToken: cancelToken,
      responseContext: responseContext,
      responseProcessor: responseProcessor,
    );
  }

  Future<Uint8List> _submitCookieOperate(
    String path,
    LfnJson body,
    CancelToken? cancelToken,
  ) async {
    try {
      return await session.client.postBytes(
        path,
        data: body,
        cancelToken: cancelToken,
      );
    } on LfnException catch (e) {
      throw _normalizeGenerationError(e, cancelToken);
    }
  }

  static LfnException _normalizeGenerationError(
    LfnException e,
    CancelToken? cancelToken,
  ) {
    if (cancelToken?.isCancelled == true || e.code == 'cancelled') {
      return const LfnException('cancelled');
    }
    if (e.code == 'session_changed' ||
        e.code == 'artifact_scope_changed' ||
        e.code.startsWith('artifact_')) {
      return e;
    }
    if (e.status == 402 ||
        e.code == 'insufficient_balance' ||
        e.code == 'lfn_insufficient_credits') {
      return const LfnException('insufficient_balance', status: 402);
    }
    if (e.code == 'model_disabled' || e.code == 'lfn_key_model_forbidden') {
      return LfnException('model_unavailable', status: e.status);
    }
    if (e.code == 'network' ||
        e.code == 'timeout' ||
        e.code == 'invalid_response' ||
        e.code == 'response_too_large' ||
        e.status == 408 ||
        (e.status ?? 0) >= 500) {
      return LfnException('generation_outcome_unknown', status: e.status);
    }
    // Retain actionable status, structured code and rate limits, not raw prose.
    return LfnException(e.code, status: e.status, retryAfter: e.retryAfter);
  }
}
