import 'dart:convert';
import 'dart:typed_data';

import '../../../../core/constants/api_constants.dart';
import '../../../../core/enums/precise_ref_type.dart';
import '../../../../core/network/request_builders/nai_image_request_builder.dart';
import '../../../../core/network/request_builders/precise_reference_limit_exception.dart';
import '../../../../core/network/request_builders/reference_strength_normalization.dart';
import '../../../../core/utils/decoded_image_size.dart';
import '../../../../core/utils/exif_orientation.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/prompt_effective_params.dart';
import '../../../models/image/image_params.dart';
import '../lfn_client.dart';

/// Cookie transport for a standard NovelAI request. The website receives
/// flat controls and original masks; it owns composition and final signing.
final class LfnGenerationRequest {
  LfnGenerationRequest._(this._fields);

  String get path => '/api/images/operate';
  final LfnJson _fields;
  static const _maxBody = 25 * 1024 * 1024;
  static const _maxEmbedding = 16 * 1024 * 1024;
  static const _unsupported = LfnException('unsupported_parameters');

  // nai-image-limits.ts: the job API accepts 30, but those are *multiple*
  // upstream batches. This service submits only one price-approved batch.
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
    ImageGenerationAction.generate when params.hasPreciseReferences =>
      'precise-reference',
    ImageGenerationAction.generate when params.hasAnyVibeReferences =>
      'vibe-transfer',
    ImageGenerationAction.generate => 'generate',
  };

  static bool hasPaidExtras(ImageParams params) =>
      operationFor(params) != 'generate' || params.hasCharacters;

  static bool _unit(double value) => value.isFinite && value >= 0 && value <= 1;

  static void validateParameters(ImageParams p) {
    if (!ImageModels.supportedModels.contains(p.model)) {
      throw const LfnException('model_unavailable');
    }
    if (p.width < 64 ||
        p.width > 49152 ||
        p.width % 64 != 0 ||
        p.height < 64 ||
        p.height > 49152 ||
        p.height % 64 != 0 ||
        p.width * p.height > 3145728 ||
        p.nSamples < 1 ||
        p.nSamples > maxSamples(p) ||
        p.effectiveSteps < 1 ||
        p.effectiveSteps > 50 ||
        !p.scale.isFinite ||
        p.scale <= 0 ||
        (p.capabilities.supportsCfgRescale && !_unit(p.cfgRescale)) ||
        p.seed < -1 ||
        p.seed > 0xffffffff ||
        p.seed == 0) {
      // LFN treats 0 as random. Only the launcher's -1 means random.
      throw _unsupported;
    }
    // Validate only settings that survive the same model normalization as
    // NovelAI. /operate can use either upstream; never sell an option the
    // native path would silently discard.
    if (!Samplers.allSamplers.contains(p.effectiveSampler) ||
        !NoiseSchedules.all.contains(p.effectiveNoiseSchedule) ||
        p.effectiveSmea ||
        (p.isV3Model && (p.decrisp || p.varietyPlus)) ||
        p.effectiveTransparentBackground ||
        (p.capabilities.supportsTransparentBackground && !p.straightAlpha) ||
        p.effectiveE2eUpscale ||
        p.effectiveUpscaledEnhance ||
        (!p.addOriginalImage && p.action != ImageGenerationAction.infill) ||
        (p.action == ImageGenerationAction.infill &&
            (p.inpaintMaskClosingIterations != 0 ||
                p.inpaintMaskExpansionIterations != 0)) ||
        p.characters.length > p.capabilities.maxCharacters) {
      throw _unsupported;
    }
    _validateImages(p);
    _validateReferences(p);
  }

  static (int, int) _size(Uint8List bytes, {bool precise = false}) {
    final maxPixels = precise ? 64 * 1024 * 1024 : 4096 * 4096;
    final maxBytes = precise ? 18 * 1024 * 1024 : _maxBody * 3 ~/ 4;
    // The site's precise-reference pipeline applies EXIF rotation, but its
    // source/mask path uses stored coordinates, not oriented display pixels.
    if (bytes.length > maxBytes ||
        (!precise && ExifOrientation.transformsPixels(bytes))) {
      throw _unsupported;
    }
    final size = DecodedImageSize.readHeader(bytes);
    if (size == null ||
        size.$1 <= 0 ||
        size.$2 <= 0 ||
        size.$1 > maxPixels ~/ size.$2) {
      throw _unsupported;
    }
    return size;
  }

  static void _validateImages(ImageParams p) {
    final image = p.sourceImage;
    final mask = p.maskImage;
    final infill = p.action == ImageGenerationAction.infill;
    if (p.action == ImageGenerationAction.generate) {
      if (image != null || mask != null || p.isOutpaint) {
        throw _unsupported;
      }
      return;
    }
    if (image == null ||
        !_unit(p.noise) ||
        !_unit(p.strength) ||
        (mask != null) != infill ||
        (!infill && p.isOutpaint)) {
      throw _unsupported;
    }
    final size = _size(image);
    if (infill &&
        (!_unit(p.inpaintStrength) ||
            mask == null ||
            detectImageExtensionFromHeader(mask) != '.png' ||
            _size(mask) != size)) {
      throw _unsupported;
    }
  }

  static void _validateReferences(ImageParams p) {
    final vibes = p.enabledVibeReferencesV4;
    final precise = p.enabledPreciseReferences;
    final infill = p.action == ImageGenerationAction.infill;
    final caps = p.requestPreciseReferenceCapabilities;
    // The website accepts V5 references only at High effort.
    if (precise.isNotEmpty &&
        (p.usesFixedSettings ||
            vibes.isNotEmpty ||
            !caps.supported ||
            (infill && !caps.availableInInpainting) ||
            precise.length > PreciseReferenceLimitException.maxReferences)) {
      throw _unsupported;
    }
    var total = (p.sourceImage?.length ?? 0) + (p.maskImage?.length ?? 0);
    for (final ref in precise) {
      if (!ref.strength.isFinite ||
          !ref.fidelity.isFinite ||
          (caps.supportsOutfit && (ref.strength < 0 || ref.strength > 5)) ||
          (!caps.supportsFidelity && ref.fidelity != 1) ||
          (!caps.supportsOutfit && ref.type == PreciseRefType.costume) ||
          (ref.preferSameOutfit != null &&
              !(caps.supportsOutfit && ref.type.acceptsSameOutfitPreference))) {
        throw _unsupported;
      }
      _size(ref.image, precise: true);
      total += ref.image.length;
    }
    if (vibes.isNotEmpty &&
        (infill ||
            !p.capabilities.supportsVibeTransfer ||
            (!p.isV3Model && !p.normalizeVibeStrength))) {
      throw _unsupported;
    }
    for (final ref in vibes) {
      if (!_unit(ref.strength) || !_unit(ref.infoExtracted)) throw _unsupported;
      if (p.isV3Model) {
        final raw = ref.rawImageData;
        if (raw == null) throw _unsupported;
        _size(raw);
        total += raw.length;
      } else {
        if (ref.needsEncodingForModel(p.model) ||
            (ref.encodingModel != null && ref.encodingModel != p.model)) {
          throw _unsupported;
        }
        total += _embeddingLength(ref.vibeEncoding);
      }
    }
    if (total > _maxBody * 3 ~/ 4) throw _unsupported;
  }

  static int _embeddingLength(String value) {
    // Match compat-api.ts:isEncodedVibe. Raster bytes in this slot would
    // otherwise silently add an unapproved, server-side encoding charge.
    if (value.length < 1024 ||
        value.length > ((_maxEmbedding + 2) ~/ 3) * 4 ||
        value.length % 4 != 0 ||
        !RegExp(r'^[A-Za-z0-9+/]+={0,2}$').hasMatch(value)) {
      throw _unsupported;
    }
    final prefix = base64Decode(value.substring(0, 64));
    final length =
        value.length ~/ 4 * 3 -
        (value.endsWith('==')
            ? 2
            : value.endsWith('=')
            ? 1
            : 0);
    if (length > _maxEmbedding ||
        detectImageExtensionFromHeader(prefix) != null ||
        ByteData.sublistView(prefix).getUint32(0) == 0x52494646 ||
        ByteData.sublistView(prefix).getUint32(0) == 0x00000100) {
      throw _unsupported;
    }
    return length;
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

  static LfnJson _precise(PreciseReference ref, bool v5) => {
    'reference_image': _image(ref.image),
    'reference_type': switch (ref.type) {
      PreciseRefType.character => 'character',
      PreciseRefType.style => 'style',
      PreciseRefType.characterAndStyle => 'character&style',
      PreciseRefType.costume => 'outfit',
    },
    'strength': ref.strength,
    if (!v5) 'fidelity': ref.fidelity,
    if (v5 && ref.preferSameOutfit != null)
      'prefer_same_outfit': ref.preferSameOutfit,
  };

  static LfnJson _referenceFields(ImageParams p) {
    final vibes = p.enabledVibeReferencesV4;
    if (vibes.isEmpty) {
      return {
        if (p.hasPreciseReferences)
          'references': [
            for (final ref in p.enabledPreciseReferences)
              _precise(
                ref,
                p.requestPreciseReferenceCapabilities.supportsOutfit,
              ),
          ],
      };
    }
    return {
      'reference_images': [
        for (final ref in vibes)
          p.isV3Model ? _image(ref.rawImageData!) : ref.vibeEncoding,
      ],
      'reference_strength_multiple': normalizeReferenceStrengths([
        for (final ref in vibes) ref.strength,
      ], enabled: !p.isV3Model && p.normalizeVibeStrength),
      if (p.isV3Model)
        'reference_information_extracted_multiple': [
          for (final ref in vibes) ref.infoExtracted,
        ],
    };
  }

  /// Build the entire immutable-on-the-wire content before awaiting the model
  /// catalogue, so edits to a shared image buffer cannot change this attempt.
  factory LfnGenerationRequest.prepare(ImageParams params) {
    try {
      final p = effectivePromptParams(params);
      validateParameters(p);
      // Empty text is useful while previewing a quote, but is not a billable
      // prompt by itself (quality suffixes must not turn it into one).
      if (p.action == ImageGenerationAction.generate &&
          p.prompt.trim().isEmpty &&
          !p.characters.any((c) => c.prompt.trim().isNotEmpty)) {
        throw _unsupported;
      }
      return _prepare(p);
    } on ArgumentError {
      throw _unsupported;
    } on FormatException {
      throw _unsupported;
    }
  }

  static LfnGenerationRequest _prepare(ImageParams p) {
    final plan = NAIImageRequestPlan(params: p);
    final request = plan.prepare();
    final parameters = request.requestParameters;
    // Never send a nested parameters/extra_params object or controlnet_strength:
    // the site counts those as paid extras even for a plain text request.
    return LfnGenerationRequest._({
      'operation': operationFor(p),
      'response_format': 'b64_json',
      'prompt': request.effectivePrompt,
      'negative_prompt': request.effectiveNegativePrompt,
      // Presets have already been applied once by the common builder.
      'qualityToggle': false,
      'ucPreset':
          plan.params.capabilities.fixedSettings?.ucPreset ??
          UcPresets.noneApiValue,
      'n': parameters['n_samples'],
      for (final key in const [
        'width',
        'height',
        'scale',
        'sampler',
        'steps',
        'seed',
        'n_samples',
        'cfg_rescale',
        'noise_schedule',
        'skip_cfg_above_sigma',
        'tag_hint_qt',
        'tag_hint_uc_preset',
        'use_coords',
        'characterPrompts',
        'v4_prompt',
        'v4_negative_prompt',
        'prefer_brownian',
        'deliberate_euler_ancestral_bug',
        'strength',
        'noise',
        'extra_noise_seed',
      ])
        if (parameters.containsKey(key)) key: parameters[key],
      if (p.sourceImage != null) 'image': _image(p.sourceImage!),
      if (p.maskImage != null) ...{
        'mask': _image(p.maskImage!),
        'inpaintImg2ImgStrength': parameters['img2img']?['strength'] ?? 1.0,
      },
      ..._referenceFields(p),
    });
  }

  LfnJson forModel(String wireId) {
    if (wireId.trim().isEmpty || ImageModels.isExcludedModel(wireId)) {
      throw const LfnException('model_unavailable');
    }
    final body = {'model': wireId, ..._fields};
    if (utf8.encode(jsonEncode(body)).length > _maxBody) throw _unsupported;
    return body;
  }
}
