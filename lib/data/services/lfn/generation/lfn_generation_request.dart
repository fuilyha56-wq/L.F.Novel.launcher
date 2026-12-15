import 'dart:convert';
import 'dart:typed_data';

import '../../../../core/constants/api_constants.dart';
import '../../../../core/enums/image_model_mode.dart';
import '../../../../core/enums/precise_ref_type.dart';
import '../../../../core/network/request_builders/precise_reference_limit_exception.dart';
import '../../../../core/network/request_builders/reference_strength_normalization.dart';
import '../../../../core/utils/character_center_resolver.dart';
import '../../../../core/utils/decoded_image_size.dart';
import '../../../../core/utils/exif_orientation.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/novelai_auto_text.dart';
import '../../../../core/utils/prompt_effective_params.dart';
import '../../../../core/utils/prompt_semantics_utils.dart';
import '../../../models/image/image_params.dart';
import '../lfn_client.dart';

/// Maps the prepared launcher snapshot, not a NovelAI transport body. In
/// particular, this route never uploads files to the official NAI cache or
/// starts a separate paid Vibe encoding request.
final class LfnGenerationRequest {
  LfnGenerationRequest._(this.path, this._fields);

  final String path;
  final LfnJson _fields;
  static const _maxBody = 25 * 1024 * 1024;
  static const _maxEmbedding = 16 * 1024 * 1024;
  static const _unsupported = LfnException('unsupported_parameters');

  // nai-image-limits.ts: the job API accepts 30, but those are *multiple*
  // upstream batches. This service submits only one price-approved batch.
  static int maxSamples(ImageParams params) {
    if (params.lfnLimitTier) return 1;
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
    final maxPixels = p.lfnLimitTier ? 1048576 : 3145728;
    if (p.width < 64 ||
        p.width > 49152 ||
        p.width % 64 != 0 ||
        p.height < 64 ||
        p.height > 49152 ||
        p.height % 64 != 0 ||
        p.width * p.height > maxPixels ||
        p.nSamples < 1 ||
        p.nSamples > maxSamples(p) ||
        p.effectiveSteps < 1 ||
        p.effectiveSteps > (p.lfnLimitTier ? 28 : 50) ||
        !p.scale.isFinite ||
        p.scale <= 0 ||
        !_unit(p.cfgRescale) ||
        p.seed < -1 ||
        p.seed > 0xffffffff ||
        p.seed == 0) {
      // LFN treats 0 as random. Only the launcher's -1 means random.
      throw _unsupported;
    }
    if ((p.paramsVersion != 3 &&
            p.paramsVersion != p.capabilities.paramsVersion) ||
        !Samplers.allSamplers.contains(p.sampler) ||
        !NoiseSchedules.all.contains(p.noiseSchedule) ||
        (p.isV4Model && p.sampler.contains('ddim')) ||
        p.noiseSchedule != p.effectiveNoiseSchedule ||
        UcPresets.toTagHint(p.ucPreset) == null ||
        (p.qualityToggle &&
            !QualityTags.tiersForModel(p.model).contains(p.qualityTier)) ||
        (p.modelMode == ImageModelMode.furry && !p.capabilities.hasFurryMode)) {
      throw _unsupported;
    }
    // Either server transport can be selected by /operate. Do not depend on
    // a field that the native-stream path would silently drop.
    if (p.smea ||
        p.smeaDyn ||
        p.effectiveSmea ||
        p.decrisp ||
        p.varietyPlus ||
        p.transparentBackground ||
        !p.straightAlpha ||
        p.e2eUpscale ||
        p.upscaledEnhance ||
        !p.addOriginalImage ||
        p.inpaintMaskClosingIterations != 0 ||
        p.inpaintMaskExpansionIterations != 0 ||
        p.characters.length > p.capabilities.maxCharacters ||
        (p.useCoords && !p.capabilities.supportsCharacterPositioning) ||
        (p.isEnhanceRequest && p.action != ImageGenerationAction.img2img)) {
      throw _unsupported;
    }
    if (p.usesFixedSettings &&
        (p.cfgRescale != 0 ||
            p.hasPreciseReferences ||
            p.hasAnyVibeReferences ||
            p.negativePrompt.isNotEmpty ||
            p.ucPreset != UcPresets.heavyApiValue ||
            p.omitUcPresetTagHint ||
            p.characters.any((c) => c.negativePrompt.isNotEmpty))) {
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
    if (precise.isNotEmpty &&
        (vibes.isNotEmpty ||
            p.lfnLimitTier ||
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
              _precise(ref, ImageModels.isV5Model(p.model)),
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
    final operation = operationFor(p);
    // A gateway suffix appended after a mix separator or a Text: marker
    // becomes part of the wrong prompt. Compose those requests locally.
    final plain =
        operation == 'generate' &&
        !p.hasCharacters &&
        !p.useCoords &&
        p.qualityToggle &&
        p.qualityTier == QualityTags.standardTier &&
        p.ucPreset == UcPresets.heavyApiValue &&
        !p.omitQualityTagHint &&
        !p.omitUcPresetTagHint &&
        !p.usesFixedSettings &&
        !p.prompt.contains(QualityTags.promptMixSeparator) &&
        !QualityTags.textRenderMarker.hasMatch(p.prompt) &&
        !(p.capabilities.supportsAutoText &&
            NovelAiAutoText.quotedRanges(p.prompt).isNotEmpty) &&
        !UcPresets.containsNsfwTag(p.prompt);
    return LfnGenerationRequest._(
      plain ? '/api/images/generate' : '/api/images/operate',
      {
        ..._promptFields(p, plain),
        'width': p.width,
        'height': p.height,
        'steps': p.effectiveSteps,
        'scale': p.scale,
        'sampler': p.effectiveSampler,
        'noise_schedule': p.effectiveNoiseSchedule,
        if (!p.usesFixedSettings) 'cfg_rescale': p.cfgRescale,
        if (p.seed != -1) 'seed': p.seed,
        'n': p.nSamples,
        'n_samples': p.nSamples,
        if (!plain) ...{
          'operation': operation,
          'response_format': 'b64_json',
          if (p.sourceImage != null) ...{
            'image': _image(p.sourceImage!),
            'strength': p.strength,
            'noise': p.noise,
          },
          if (p.maskImage != null) ...{
            'mask': _image(p.maskImage!),
            'inpaintImg2ImgStrength': p.inpaintStrength,
          },
          ..._referenceFields(p),
        },
      },
    );
  }

  static LfnJson _promptFields(ImageParams p, bool plain) {
    final characters = <LfnJson>[];
    final autoText = <NovelAiAutoTextCharacter>[];
    for (final (index, character) in p.characters.indexed) {
      final center = CharacterCenterResolver.resolve(
        character,
        index: index,
        total: p.characters.length,
        useCoords: p.useCoords,
      );
      characters.add({
        'prompt': character.prompt,
        'negativePrompt': character.negativePrompt,
        'center': {'x': center.x, 'y': center.y},
      });
      autoText.add(
        NovelAiAutoTextCharacter(
          prompt: character.prompt,
          centerX: center.x,
          centerY: center.y,
        ),
      );
    }
    final text = buildPromptSemanticsSnapshot(
      prompt: p.prompt,
      negativePrompt: p.negativePrompt,
      model: p.model,
      qualityToggle: !plain && p.qualityToggle,
      ucPreset: p.ucPreset,
      qualityTier: p.qualityTier,
      isEnhanceRequest: p.shouldApplyEnhancePromptAddition,
      characters: autoText,
      useCoords: p.useCoords,
      modelMode: p.modelMode,
    );
    return {
      'prompt': text.effectivePrompt,
      // Plain gateway requests use the site's Heavy preset. Only precompose
      // UC when /operate can explicitly opt out of server-side injection.
      'negative_prompt': plain
          ? p.negativePrompt
          : p.usesFixedSettings
          ? ''
          : text.effectiveNegativePrompt,
      if (!plain) ...{
        'qualityToggle': false,
        'ucPreset': p.usesFixedSettings
            ? UcPresets.heavyApiValue
            : UcPresets.noneApiValue,
        if (p.usesFixedSettings) 'tag_hint_uc_preset': 2,
        if (p.isV4Model) 'use_coords': p.useCoords,
        if (characters.isNotEmpty) 'characterPrompts': characters,
      },
    };
  }

  LfnJson forModel(String wireId) {
    final body = {'model': wireId, ..._fields};
    if (utf8.encode(jsonEncode(body)).length > _maxBody) throw _unsupported;
    return body;
  }
}
