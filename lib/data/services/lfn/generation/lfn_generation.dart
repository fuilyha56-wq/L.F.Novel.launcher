import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;

import '../../../../core/utils/inpaint_mask_utils.dart';
import '../../../models/image/image_params.dart';
import '../artifacts/lfn_artifacts.dart';
import '../lfn_client.dart';
import '../models/lfn_models.dart';
import 'lfn_generation_request.dart';
import 'lfn_generation_response.dart';

/// One authenticated LFN generation attempt. Approval is owned by the caller.
/// A timeout, partial result or failed signature never initiates a new attempt.
final class LfnGeneration {
  const LfnGeneration(this.session);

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
  }) async {
    void check() {
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      session.checkCurrent();
    }

    check();
    final request = LfnGenerationRequest.prepare(params);
    final mask = params.maskImage;
    if (mask != null) {
      // The site composites and signs the result; do not send a paid no-op
      // or replace the original mask with the official client's latent mask.
      final selected = await InpaintMaskUtils.hasMaskedPixelsAsync(
        Uint8List.fromList(mask),
      );
      check();
      if (!selected) throw const LfnException('unsupported_parameters');
    }
    final available = await loadLfnModels(session);
    check();
    final model = resolveLfnModel(params, available);
    if (expectedWireId != null && expectedWireId != model) {
      throw const LfnException('model_unavailable');
    }
    final body = request.forModel(model);
    check();
    final response = await _submit(request.path, body, cancelToken);
    check();
    final images = await LfnGenerationResponse.decode(
      response,
      params.nSamples,
    );
    check();
    final originals = <Uint8List>[];
    LfnException? rejected;
    for (final image in images) {
      try {
        originals.add(await LfnArtifacts.verifyOriginal(session, image));
      } on LfnException catch (error) {
        check();
        // Proofs are independent. A damaged slot must not discard the other
        // paid originals. A short batch stops the coordinator before charging
        // again. Identity changes invalidate the entire response instead.
        if (error.status == 401 ||
            error.code == 'artifact_scope_changed' ||
            error.code == 'session_changed' ||
            error.code == 'cancelled') {
          rethrow;
        }
        rejected ??= error;
        if (!error.code.startsWith('artifact_')) break;
      }
      check();
    }
    check();
    if (originals.isEmpty && rejected != null) throw rejected;
    return List.unmodifiable(originals);
  }

  Future<Uint8List> _submit(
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
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      if (e.code == 'network' ||
          e.code == 'timeout' ||
          e.code == 'invalid_response' ||
          e.code == 'response_too_large' ||
          e.status == 408 ||
          (e.status ?? 0) >= 500) {
        throw LfnException('generation_outcome_unknown', status: e.status);
      }
      // Retain actionable status and rate limits, not the raw server message.
      throw LfnException(e.code, status: e.status, retryAfter: e.retryAfter);
    }
  }
}
