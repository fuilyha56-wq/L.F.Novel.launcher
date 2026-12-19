import 'dart:convert';

import '../../../../core/constants/api_constants.dart';
import '../../../../core/lfn/lfn_model_migration.dart';
import '../../../../core/network/request_builders/nai_image_request_builder.dart';
import '../../../../core/services/anlas_calculator.dart';
import '../../../../core/utils/exif_orientation.dart';
import '../../../../core/utils/inpaint_mask_utils.dart';
import '../../../../core/utils/prompt_effective_params.dart';
import '../../../models/image/image_params.dart';
import '../lfn_client.dart';
import 'lfn_generation_request.dart';
import 'lfn_vibe_encoding.dart';

/// Builds a sanitized NovelAI native generation payload `{ input, model,
/// action, parameters }` for LFN API endpoints (`/ai/generate-image-stream`
/// and `/ai/generate-image`).
///
/// Key invariants:
/// - Never runs `LfnGenerationInput.snapshot()`, allowing LFN-watermarked
///   source/mask/reference inputs.
/// - Removes `parameters['controlnet_strength']` so LFN package free allowance
///   checks in `compat-api.ts` are not falsely disqualified.
/// - Forces `parameters['add_original_image'] = true` on inpainting so the
///   server composites before Ed25519 signing and the watermark stays intact.
/// - Sets `parameters['stream'] = 'msgpack'` for streaming or omits `stream`
///   for buffered ZIP mode.
/// - Strips `cache_secret_key` and `*_cached` fields so only inline base64
///   images are transmitted.
final class LfnApiGenerationRequest {
  LfnApiGenerationRequest._({
    required this.stream,
    required this.model,
    required LfnJson body,
    required LfnJson parameters,
  }) : _body = body,
       _parameters = parameters;

  static const _unsupported = LfnException('unsupported_parameters');

  final bool stream;

  /// Official NovelAI model ID carried in the native payload (e.g.
  /// `nai-diffusion-5-full`). LFN translates it via `modelAlias()` for billing
  /// and forwards it verbatim to the native upstream.
  final String model;
  final LfnJson _body;
  final LfnJson _parameters;

  String get path => stream ? '/ai/generate-image-stream' : '/ai/generate-image';

  String get acceptHeader =>
      stream ? 'application/x-msgpack' : 'application/zip';

  LfnJson get body => {
    ..._body,
    'model': model,
    'parameters': Map<String, dynamic>.from(_parameters),
  };

  /// Validates that the approved LFN wire model ID is valid and non-retired,
  /// then returns a fresh copy of the native request body.
  LfnJson forWireModel(String wireId) {
    if (wireId.trim().isEmpty || isRetiredLfnModel(wireId)) {
      throw const LfnException('model_unavailable');
    }
    return body;
  }

  static Future<LfnApiGenerationRequest> prepare(
    ImageParams input, {
    required bool stream,
    bool encodeWithGeneration = false,
    EncodeVibeFn? encodeVibe,
  }) async {
    final p = effectivePromptParams(input);
    LfnGenerationRequest.validateParameters(p);
    if (p.action == ImageGenerationAction.generate &&
        p.prompt.trim().isEmpty &&
        !p.characters.any((c) => c.prompt.trim().isNotEmpty)) {
      throw _unsupported;
    }

    Object? failed;
    final builder = NAIImageRequestBuilder(
      params: p,
      encodeVibe: (image, {required model, informationExtracted = 1}) async {
        if (failed != null) return '';
        try {
          if (encodeWithGeneration) {
            return base64Encode(await ExifOrientation.bakeToPngAsync(image));
          }
          if (encodeVibe == null) throw _unsupported;
          final value = await encodeVibe(
            image,
            model: model,
            informationExtracted: informationExtracted,
          );
          LfnVibeEncoding.checkEmbedding(value);
          return value;
        } catch (error) {
          failed = error;
          return '';
        }
      },
    );

    try {
      final result = await builder.build(
        sampler: Samplers.resolveForModel(p.sampler, p.model),
        isStream: stream,
      );
      if (failed case final error?) throw error;
      return _fromNative(
        builder.params,
        result,
        stream: stream,
        encodeWithGeneration: encodeWithGeneration,
      );
    } on EmptyInpaintMaskException {
      throw _unsupported;
    } on ArgumentError {
      throw _unsupported;
    } on FormatException {
      throw _unsupported;
    }
  }

  static LfnApiGenerationRequest _fromNative(
    ImageParams p,
    NAIImageRequestBuildResult built, {
    required bool stream,
    required bool encodeWithGeneration,
  }) {
    final vibes = built.requestParameters['reference_image_multiple'] as List?;
    if (AnlasCalculator.usesVibeReferences(p) &&
        vibes?.length != p.enabledVibeReferencesV4.length) {
      throw _unsupported;
    }
    if (vibes != null && p.capabilities.supportsEncodedVibeTransfer) {
      final enabled = p.enabledVibeReferencesV4;
      for (final (index, value) in vibes.indexed) {
        if (encodeWithGeneration &&
            enabled[index].needsEncodingForModel(p.model)) {
          if (value is! String || value.isEmpty) {
            throw _unsupported;
          }
        } else {
          LfnVibeEncoding.checkEmbedding(value as String);
        }
      }
    }

    final sanitizedParams = _stripCacheFields(
      Map<String, dynamic>.from(built.requestParameters),
    );
    // CRITICAL: prevents disqualifying LFN package free allowance in
    // compat-api.ts where any truthy `controlnet_*` sets `hasPaidExtras`.
    sanitizedParams.remove('controlnet_strength');

    // CRITICAL: server composites inpainting before Ed25519 signing so the
    // launcher never needs client-side compositing that would break the proof.
    if (p.isInpainting) {
      sanitizedParams['add_original_image'] = true;
    }

    if (stream) {
      sanitizedParams['stream'] = 'msgpack';
    } else {
      sanitizedParams.remove('stream');
    }

    if (encodeWithGeneration &&
        vibes != null &&
        p.capabilities.supportsEncodedVibeTransfer) {
      sanitizedParams['reference_information_extracted_multiple'] = [
        for (final ref in p.enabledVibeReferencesV4) ref.infoExtracted,
      ];
    }

    final sanitizedBody = _stripCacheFields(
      Map<String, dynamic>.from(built.requestData),
    );
    sanitizedBody.remove('stream');
    sanitizedBody['parameters'] = sanitizedParams;

    final requestModel = sanitizedBody['model'];
    if (requestModel is! String || requestModel.trim().isEmpty) {
      throw const LfnException('model_unavailable');
    }

    return LfnApiGenerationRequest._(
      stream: stream,
      model: requestModel,
      body: sanitizedBody,
      parameters: sanitizedParams,
    );
  }

  static LfnJson _stripCacheFields(Map<String, dynamic> source) {
    final cleaned = <String, dynamic>{};
    for (final entry in source.entries) {
      final key = entry.key;
      if (key == 'cache_secret_key' || key.endsWith('_cached')) {
        continue;
      }
      cleaned[key] = _stripCacheValue(entry.value);
    }
    return cleaned;
  }

  static Object? _stripCacheValue(Object? value) {
    if (value is Map<String, dynamic>) {
      return _stripCacheFields(value);
    }
    if (value is Map) {
      return _stripCacheFields(
        value.map((key, item) => MapEntry(key.toString(), item)),
      );
    }
    if (value is List) {
      return [for (final item in value) _stripCacheValue(item)];
    }
    return value;
  }
}
