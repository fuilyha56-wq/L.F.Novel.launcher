import 'dart:convert';
import 'dart:typed_data';

import '../../../../core/constants/api_constants.dart';
import '../../../../core/enums/precise_ref_type.dart';
import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/lfn/lfn_model_migration.dart';
import '../../../../core/network/request_builders/nai_image_request_builder.dart';
import '../../../../core/network/request_builders/precise_reference_send_filter.dart';
import '../../../../core/services/anlas_calculator.dart';
import '../../../../core/utils/exif_orientation.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/inpaint_mask_utils.dart';
import '../../../../core/utils/prompt_effective_params.dart';
import '../../../models/image/image_params.dart';
import '../lfn_client.dart';
import 'lfn_vibe_encoding.dart';

/// Translate a completed LFN request to the signed website's flat API.
/// All model-dependent choices and image preparation belong to the builder.
final class LfnGenerationRequest {
  LfnGenerationRequest._(this._fields, {required this.buildResult});

  String get path => '/api/images/operate';
  final LfnJson _fields;
  final NAIImageRequestBuildResult buildResult;
  static const _unsupported = LfnException('unsupported_parameters');

  // One approval covers one upstream batch, not multiple website jobs.
  static int maxSamples(ImageParams params) {
    final pixels = params.width * params.height;
    if (pixels <= 360448) return 8;
    if (pixels <= 409600) return 6;
    return 4;
  }

  static String operationFor(ImageParams params) => switch (params.action) {
    ImageGenerationAction.img2img => 'img2img',
    ImageGenerationAction.infill =>
      params.isOutpaint ? 'outpainting' : 'inpainting',
    ImageGenerationAction.generate
        when resolveSendablePreciseReferences(params).isNotEmpty =>
      'precise-reference',
    ImageGenerationAction.generate
        when AnlasCalculator.usesVibeReferences(params) =>
      'vibe-transfer',
    ImageGenerationAction.generate => 'generate',
  };

  static bool hasPaidExtras(ImageParams params) =>
      operationFor(params) != 'generate' ||
      params.hasCharacters ||
      params.effectiveSmea ||
      params.effectiveE2eUpscale;

  /// Only check that a price can be quoted and the site has the required
  /// inputs. Never infer reference limits from original file lengths.
  static void validateParameters(ImageParams p) {
    if (p.model.trim().isEmpty || isRetiredLfnModel(p.model)) {
      throw const LfnException('model_unavailable');
    }
    if (p.width < 1 ||
        p.height < 1 ||
        p.nSamples < 1 ||
        p.nSamples > maxSamples(p) ||
        p.effectiveSteps < 1 ||
        (p.action != ImageGenerationAction.generate && p.sourceImage == null) ||
        (p.action == ImageGenerationAction.infill && p.maskImage == null)) {
      throw _unsupported;
    }
  }

  static Future<LfnGenerationRequest> prepare(
    ImageParams input, {
    bool encodeWithGeneration = false,
    EncodeVibeFn? encodeVibe,
    bool useNormalizedInpaintInputs = false,
  }) async {
    final p = effectivePromptParams(input);
    validateParameters(p);
    if (p.action == ImageGenerationAction.generate &&
        p.prompt.trim().isEmpty &&
        !p.characters.any((c) => c.prompt.trim().isNotEmpty)) {
      throw _unsupported;
    }
    // A failed native encoding is normally best-effort. A paid order must
    // not continue buying encodings or submit with a missing reference.
    Object? failed;
    final builder = NAIImageRequestBuilder(
      params: p,
      encodeVibe: (image, {required model, informationExtracted = 1}) async {
        if (failed != null) return '';
        try {
          // The buffered /operate route accepts source images and embeddings
          // together. Keep raw inputs out of the standalone encoding cache.
          if (encodeWithGeneration) {
            return _image(await ExifOrientation.bakeToPngAsync(image));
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
      final request = await builder.build(
        sampler: Samplers.resolveForModel(p.sampler, p.model),
      );
      if (failed case final error?) throw error;
      return _fromNative(
        builder.params,
        request,
        encodeWithGeneration,
        useNormalizedInpaintInputs: useNormalizedInpaintInputs,
      );
    } on EmptyInpaintMaskException {
      rethrow;
    } on ArgumentError {
      throw _unsupported;
    } on FormatException {
      throw _unsupported;
    }
  }

  static LfnGenerationRequest _fromNative(
    ImageParams p,
    NAIImageRequestBuildResult request,
    bool encodeWithGeneration, {
    required bool useNormalizedInpaintInputs,
  }) {
    final parameters = request.requestParameters;
    final director = parameters['director_reference_images'] as List?;
    final vibes = parameters['reference_image_multiple'] as List?;
    if (AnlasCalculator.usesVibeReferences(p) &&
        vibes?.length != p.enabledVibeReferencesV4.length) {
      throw _unsupported;
    }
    if (vibes != null && p.capabilities.supportsEncodedVibeTransfer) {
      final enabled = p.enabledVibeReferencesV4;
      for (final (index, value) in vibes.indexed) {
        if (encodeWithGeneration &&
            enabled[index].needsEncodingForModel(p.model)) {
          if (value is! String || !value.startsWith('data:image/')) {
            throw _unsupported;
          }
        } else {
          LfnVibeEncoding.checkEmbedding(value as String);
        }
      }
    }
    // Nested parameters and controlnet_strength trigger unrelated paid extras
    // on /operate. The other native controls are forwarded as-is.
    return LfnGenerationRequest._({
      'operation': operationFor(p),
      'response_format': 'b64_json',
      '_lfnSkipServerHistory': true,
      'prompt': request.requestData['input'],
      'negative_prompt': request.effectiveNegativePrompt,
      'qualityToggle': false,
      'ucPreset':
          p.capabilities.fixedSettings?.ucPreset ?? UcPresets.noneApiValue,
      'n': parameters['n_samples'],
      for (final entry in parameters.entries)
        if (!entry.key.startsWith('director_reference_') &&
            !const {
              'controlnet_strength',
              'reference_image_multiple',
              'image',
              'mask',
              'negative_prompt',
              'uc',
              'img2img',
            }.contains(entry.key))
          entry.key: entry.value,
      if (request.normalizedSourceImageBytes case final normalized?)
        ..._sourceFields(
          p,
          normalized,
          request.inpaintMaskArtifacts,
          useNormalizedInpaintInputs: useNormalizedInpaintInputs,
        ),
      if (director != null)
        'references': [
          for (var i = 0; i < director.length; i++)
            _reference(
              parameters,
              i,
              p.requestPreciseReferenceCapabilities.supportsFidelity,
            ),
        ],
      if (vibes != null) 'reference_images': vibes,
      if (encodeWithGeneration && vibes != null)
        'reference_information_extracted_multiple': [
          for (final ref in p.enabledVibeReferencesV4) ref.infoExtracted,
        ],
    }, buildResult: request);
  }

  static LfnJson _sourceFields(
    ImageParams p,
    Uint8List normalized,
    NovelAiInpaintMaskArtifacts? artifacts, {
    required bool useNormalizedInpaintInputs,
  }) {
    final source = p.sourceImage!;
    if (useNormalizedInpaintInputs && artifacts != null) {
      return {
        'image': _image(normalized),
        'mask': _image(artifacts.requestMaskBytes),
      };
    }
    // Preserve a signed source byte-for-byte, never upload a latent mask on
    // non-focused /operate requests unless morphological pre-passes ran.
    final original =
        LfnImageContainer.inspect(source).hasMarker ||
        (artifacts != null &&
            p.inpaintMaskClosingIterations == 0 &&
            p.inpaintMaskExpansionIterations == 0);
    return {
      'image': _image(original ? source : normalized),
      if (artifacts != null)
        'mask': _image(original ? p.maskImage! : artifacts.requestMaskBytes),
    };
  }

  static String _image(Uint8List bytes) {
    final mime = switch (detectImageExtensionFromHeader(bytes)) {
      '.png' => 'image/png',
      '.jpg' => 'image/jpeg',
      '.webp' => 'image/webp',
      _ => throw _unsupported,
    };
    return 'data:$mime;base64,${base64Encode(bytes)}';
  }

  static LfnJson _reference(LfnJson fields, int index, bool fidelity) {
    final caption =
        fields['director_reference_descriptions'][index]['caption']['base_caption']
            as String;
    final settings = parsePreciseReferenceDescription(caption);
    return {
      'reference_image': fields['director_reference_images'][index],
      'reference_type': switch (settings.type) {
        PreciseRefType.character => 'character',
        PreciseRefType.style => 'style',
        PreciseRefType.characterAndStyle => 'character&style',
        PreciseRefType.costume => 'outfit',
      },
      'strength': fields['director_reference_strength_values'][index],
      if (fidelity)
        'fidelity':
            1.0 -
            (fields['director_reference_secondary_strength_values'][index]
                as num),
      if (settings.preferSameOutfit != null)
        'prefer_same_outfit': settings.preferSameOutfit,
    };
  }

  LfnJson forModel(String wireId) {
    if (wireId.trim().isEmpty || isRetiredLfnModel(wireId)) {
      throw const LfnException('model_unavailable');
    }
    return {'model': wireId, ..._fields};
  }
}
