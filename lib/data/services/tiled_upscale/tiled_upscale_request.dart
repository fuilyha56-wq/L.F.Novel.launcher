import 'dart:convert';
import 'dart:math' as math;

import '../../../core/constants/api_constants.dart';
import '../../../core/lfn/lfn_model_migration.dart';
import '../../../core/services/anlas_calculator.dart';
import '../../models/image/image_params.dart';
import '../lfn/lfn_client.dart';
import '../lfn/models/lfn_models.dart';
import '../lfn/tiled/lfn_tile_quote.dart';
import 'tiled_upscale_exception.dart';
import 'tiled_upscale_plan.dart';

/// Backend channel used to execute tiled upscale requests.
enum TiledUpscaleBackendKind { lfn, nai }

/// Bidirectional mapping between official NovelAI base img2img models and LFN
/// billing/catalog aliases. Excludes dedicated inpainting models.
const Map<String, String> _nativeToLfnModel = <String, String>{
  ImageModels.animeDiffusionV5Full: 'nai-v5-full',
  ImageModels.animeDiffusionV5Curated: 'nai-v5-curated',
  ImageModels.animeDiffusionV5FullMedium: 'nai-v5-full-medium',
  ImageModels.animeDiffusionV45Full: 'nai-v4.5-full',
  ImageModels.animeDiffusionV45Curated: 'nai-v4.5-curated',
  ImageModels.animeDiffusionV4Full: 'nai-v4-full',
  ImageModels.animeDiffusionV4Curated: 'nai-v4-curated',
  ImageModels.animeDiffusionV3: 'nai-v3',
  ImageModels.furryDiffusionV3: 'nai-v3-furry',
};

const Map<String, String> _lfnToNativeModel = <String, String>{
  'nai-v5-full': ImageModels.animeDiffusionV5Full,
  'nai-v5-curated': ImageModels.animeDiffusionV5Curated,
  'nai-v5-full-medium': ImageModels.animeDiffusionV5FullMedium,
  'nai-v4.5-full': ImageModels.animeDiffusionV45Full,
  'nai-v4.5-curated': ImageModels.animeDiffusionV45Curated,
  'nai-v4-full': ImageModels.animeDiffusionV4Full,
  'nai-v4-curated': ImageModels.animeDiffusionV4Curated,
  'nai-v3': ImageModels.animeDiffusionV3,
  'nai-v3-furry': ImageModels.furryDiffusionV3,
};

final RegExp _inpaintModelPattern = RegExp(
  r'-(?:inpaint|inpainting)(?:-|$)',
  caseSensitive: false,
);
final RegExp _v5ModelPattern = RegExp(
  r'nai-v5|diffusion-5',
  caseSensitive: false,
);
final RegExp _v4OrV45ModelPattern = RegExp(
  r'nai-v4(?:\.5)?-|diffusion-4-',
  caseSensitive: false,
);

/// Builds the LFN Web-aligned consistency prompt for tiled img2img redraws.
String buildTiledUpscalePrompt(String userPrompt) {
  final trimmed = userPrompt.trim();
  final base = trimmed.isEmpty
      ? TiledUpscaleRequest.defaultBasePrompt
      : trimmed;
  const suffix = TiledUpscaleRequest.consistencyPromptSuffix;
  if (base.toLowerCase().contains(suffix.toLowerCase())) {
    return base;
  }
  if (base.endsWith(',')) {
    return '$base $suffix';
  }
  return '$base, $suffix';
}

/// Returns true if [model] is a dedicated inpainting model.
bool isTiledUpscaleInpaintModel(String model) =>
    _inpaintModelPattern.hasMatch(model.trim());

/// Returns true if [model] refers to NovelAI V5 Full Medium Effort (fixed 14 steps).
bool isTiledUpscaleV5MediumModel(String model) {
  final lower = model.trim().toLowerCase();
  return lower == 'nai-v5-full-medium' ||
      lower == ImageModels.animeDiffusionV5FullMedium;
}

/// Resolves either an LFN alias (`nai-v5-full`) or an official NovelAI model ID
/// (`nai-diffusion-5-full`) to the canonical official img2img model ID, or
/// returns `null` if the model is retired, inpaint-only, or unsupported.
String? tryResolveTiledUpscaleNativeModel(String model) {
  final trimmed = model.trim();
  if (trimmed.isEmpty ||
      isRetiredLfnModel(trimmed) ||
      isTiledUpscaleInpaintModel(trimmed)) {
    return null;
  }
  final lower = trimmed.toLowerCase();
  final fromAlias = _lfnToNativeModel[lower];
  if (fromAlias != null) return fromAlias;

  final migrated = ImageModels.migrateLegacyModel(trimmed);
  if (ImageModels.supportedModels.contains(migrated) &&
      !isTiledUpscaleInpaintModel(migrated)) {
    return migrated;
  }
  return null;
}

/// Resolves [model] to its LFN canonical billing alias (e.g. `nai-v5-full`),
/// or returns `null` if not an LFN-billed img2img NAI model.
String? tryResolveTiledUpscaleBillingModel(String model) {
  final native = tryResolveTiledUpscaleNativeModel(model);
  if (native == null) return null;
  return _nativeToLfnModel[native];
}

/// A selectable img2img-capable model for tiled upscale.
final class TiledUpscaleModelOption {
  const TiledUpscaleModelOption({
    required this.nativeModelId,
    required this.label,
    this.wireId,
  });

  /// Canonical official NovelAI model ID (e.g. `nai-diffusion-4-5-full`).
  final String nativeModelId;

  /// Human-readable display name.
  final String label;

  /// Advertised LFN `/api/models` wire ID (e.g. `nai-v4.5-full`) when backed
  /// by an LFN catalog; `null` for direct NovelAI accounts.
  final String? wireId;

  bool get isV5Medium => isTiledUpscaleV5MediumModel(nativeModelId);
  int? get fixedSteps => isV5Medium ? TiledUpscaleRequest.v5MediumSteps : null;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TiledUpscaleModelOption &&
          nativeModelId == other.nativeModelId &&
          label == other.label &&
          wireId == other.wireId;

  @override
  int get hashCode => Object.hash(nativeModelId, label, wireId);
}

/// Filters candidate model IDs for tiled upscale, matching LFN Web's
/// `filterTiledUpscaleModelOptions`:
/// - Excludes retired `*-limit` models
/// - Excludes dedicated `*-inpaint` / `*-inpainting` models
/// - Keeps only img2img-capable NovelAI models
/// - Deduplicates by canonical native model ID
List<TiledUpscaleModelOption> filterTiledUpscaleModels(
  Iterable<String> availableIds, {
  bool lfnCatalog = false,
  String? currentModel,
}) {
  final availableSet = <String>{
    for (final raw in availableIds)
      if (raw.trim().isNotEmpty) raw.trim(),
  };
  final options = <TiledUpscaleModelOption>[];
  final seenNative = <String>{};

  void tryAdd(String rawId) {
    final native = tryResolveTiledUpscaleNativeModel(rawId);
    if (native == null || seenNative.contains(native)) return;
    String? wireId;
    if (lfnCatalog) {
      final billing = _nativeToLfnModel[native];
      if (billing == null) return;
      if (availableSet.contains(billing)) {
        wireId = billing;
      } else if (availableSet.contains(native)) {
        wireId = native;
      } else {
        return;
      }
    }
    seenNative.add(native);
    options.add(
      TiledUpscaleModelOption(
        nativeModelId: native,
        label: ImageModels.modelDisplayNames[native] ?? native,
        wireId: wireId,
      ),
    );
  }

  if (lfnCatalog) {
    // Emit in canonical launcher priority order (V5 -> V4.5 -> V4 -> V3) so
    // the model picker order stays stable regardless of server JSON ordering.
    for (final native in ImageModels.supportedModels) {
      final billing = _nativeToLfnModel[native];
      if (billing == null) continue;
      if (availableSet.contains(billing)) {
        tryAdd(billing);
      } else if (availableSet.contains(native)) {
        tryAdd(native);
      }
    }
  } else {
    for (final id in availableIds) {
      tryAdd(id);
    }
    if (currentModel != null && currentModel.trim().isNotEmpty) {
      final native = tryResolveTiledUpscaleNativeModel(currentModel);
      if (native != null && !seenNative.contains(native)) {
        options.insert(
          0,
          TiledUpscaleModelOption(
            nativeModelId: native,
            label: ImageModels.modelDisplayNames[native] ?? native,
          ),
        );
      }
    }
  }

  return List<TiledUpscaleModelOption>.unmodifiable(options);
}

/// Returns all official NovelAI img2img-capable models supported for tiled upscale.
List<TiledUpscaleModelOption> officialNaiTiledUpscaleModels({
  String? currentModel,
}) => filterTiledUpscaleModels(
  ImageModels.supportedModels,
  lfnCatalog: false,
  currentModel: currentModel,
);

/// Extracts the raw Gateway slot count for [model] and [steps] from
/// `/api/image-capacity` JSON (or raw capacity map), or `null` if unavailable.
int? parseTileUpscaleGatewaySlots(
  String model,
  int steps,
  Map<String, dynamic>? capacityJson,
) {
  if (capacityJson == null) return null;
  if (capacityJson['available'] == false) return null;
  final Object? nested = capacityJson['capacity'];
  final Map<Object?, Object?> cap = nested is Map ? nested : capacityJson;

  final effectiveSteps = isTiledUpscaleV5MediumModel(model)
      ? TiledUpscaleRequest.v5MediumSteps
      : steps;
  final needsAnlas = effectiveSteps > 28;

  final Object? raw;
  if (_v5ModelPattern.hasMatch(model)) {
    raw = needsAnlas ? cap['v5_and_anlas'] : cap['v5'];
  } else if (_v4OrV45ModelPattern.hasMatch(model)) {
    raw = needsAnlas ? cap['v45_and_anlas'] : cap['v45'];
  } else {
    raw = cap['concurrency'];
  }

  if (raw is int && raw >= 0) return raw;
  if (raw is num && raw.isFinite && raw >= 0 && raw == raw.truncateToDouble()) {
    return raw.toInt();
  }
  return null;
}

/// Computes the effective tile concurrency limit matching LFN Web's
/// `tileUpscaleConcurrencyLimit` and `/api/image-capacity`:
/// - Official NAI (`isNai: true`) is strictly locked to `1`.
/// - LFN selects the model/Anlas pool from [capacityJson], falls back to `2`
///   when unavailable, and clamps to `1..30`.
int tileUpscaleConcurrencyLimit(
  String model,
  int steps,
  Map<String, dynamic>? capacityJson, {
  bool isNai = false,
}) {
  if (isNai) return TiledUpscaleRequest.naiFixedConcurrency;
  final slots = parseTileUpscaleGatewaySlots(model, steps, capacityJson);
  if (slots == null) {
    return TiledUpscaleRequest.defaultFallbackConcurrency;
  }
  return slots.clamp(
    TiledUpscaleRequest.minConcurrency,
    TiledUpscaleRequest.maxLfnConcurrency,
  );
}

/// Immutable user configuration for a tiled upscale job.
final class TiledUpscaleRequest {
  const TiledUpscaleRequest({
    required this.scale,
    required this.model,
    this.prompt = '',
    this.negativePrompt = '',
    this.strength = defaultStrength,
    this.steps = defaultSteps,
    this.cfg = defaultCfg,
    this.sampler = defaultSampler,
    this.noiseSchedule = defaultNoiseSchedule,
    this.seed,
    this.concurrency,
  });

  static const double defaultStrength = 0.10;
  static const int defaultSteps = 28;
  static const int v5MediumSteps = 14;
  static const double defaultCfg = 5.0;
  static const String defaultSampler = Samplers.kEulerAncestral;
  static const String defaultNoiseSchedule = NoiseSchedules.native;
  static const double defaultNoise = 0.0;
  static const String defaultBasePrompt = 'high quality, detailed image';
  static const String consistencyPromptSuffix =
      'preserve the source composition, subject identity, colors, and local '
      'geometry; continue details naturally across the crop edges';
  static const int defaultFallbackConcurrency = 2;
  static const int minConcurrency = 1;
  static const int maxLfnConcurrency = 30;
  static const int naiFixedConcurrency = 1;
  static const int minSteps = 1;
  static const int maxSteps = 50;
  static const double minCfg = 0.0;
  static const double maxCfg = 10.0;

  final int scale;
  final String model;
  final String prompt;
  final String negativePrompt;
  final double strength;
  final int steps;
  final double cfg;
  final String sampler;
  final String noiseSchedule;
  final int? seed;
  final int? concurrency;

  bool get isV5Medium => isTiledUpscaleV5MediumModel(model);

  int get effectiveSteps =>
      isV5Medium ? v5MediumSteps : steps.clamp(minSteps, maxSteps);

  String get effectivePrompt => buildTiledUpscalePrompt(prompt);

  String get nativeModelId =>
      tryResolveTiledUpscaleNativeModel(model) ?? model.trim();

  String? get billingModelId => tryResolveTiledUpscaleBillingModel(model);

  String get effectiveSampler => isV5Medium
      ? Samplers.kEulerAncestral
      : Samplers.resolveForModel(sampler, nativeModelId);

  void validate() {
    if (scale < TiledUpscalePlan.minScale ||
        scale > TiledUpscalePlan.maxScale) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'invalid_scale',
      );
    }
    if (tryResolveTiledUpscaleNativeModel(model) == null) {
      throw const TiledUpscaleException(
        TiledUpscaleException.modelUnavailable,
        detail: 'unsupported_model',
      );
    }
    if (!strength.isFinite || strength < 0.0 || strength > 1.0) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'invalid_strength',
      );
    }
    if (steps < minSteps || steps > maxSteps) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'invalid_steps',
      );
    }
    if (!cfg.isFinite || cfg < minCfg || cfg > maxCfg) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'invalid_cfg',
      );
    }
    if (sampler.trim().isEmpty || noiseSchedule.trim().isEmpty) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'invalid_sampler_or_schedule',
      );
    }
    if (seed != null && (seed! < 0 || seed! > 0xFFFFFFFF)) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'invalid_seed',
      );
    }
    if (concurrency != null &&
        (concurrency! < minConcurrency || concurrency! > maxLfnConcurrency)) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'invalid_concurrency',
      );
    }
  }

  /// Deterministic signature for matching resumable tile caches.
  String cacheSignature({
    required String sourceDigest,
    required int sourceWidth,
    required int sourceHeight,
    required int resolvedSeed,
    required TiledUpscaleBackendKind backend,
  }) {
    return jsonEncode(<String, Object?>{
      'v': 1,
      'backend': backend.name,
      'digest': sourceDigest,
      'sw': sourceWidth,
      'sh': sourceHeight,
      'scale': scale,
      'model': nativeModelId,
      'prompt': effectivePrompt,
      'uc': negativePrompt.trim(),
      'strength': strength,
      'steps': effectiveSteps,
      'cfg': cfg,
      'sampler': effectiveSampler,
      'schedule': noiseSchedule,
      'seed': resolvedSeed,
    });
  }

  TiledUpscaleRequest copyWith({
    int? scale,
    String? model,
    String? prompt,
    String? negativePrompt,
    double? strength,
    int? steps,
    double? cfg,
    String? sampler,
    String? noiseSchedule,
    int? seed,
    bool clearSeed = false,
    int? concurrency,
    bool clearConcurrency = false,
  }) {
    return TiledUpscaleRequest(
      scale: scale ?? this.scale,
      model: model ?? this.model,
      prompt: prompt ?? this.prompt,
      negativePrompt: negativePrompt ?? this.negativePrompt,
      strength: strength ?? this.strength,
      steps: steps ?? this.steps,
      cfg: cfg ?? this.cfg,
      sampler: sampler ?? this.sampler,
      noiseSchedule: noiseSchedule ?? this.noiseSchedule,
      seed: clearSeed ? null : (seed ?? this.seed),
      concurrency: clearConcurrency ? null : (concurrency ?? this.concurrency),
    );
  }
}

/// Unified cost, geometry, and concurrency quote for both LFN and Official NAI.
final class TiledUpscaleQuote {
  const TiledUpscaleQuote({
    required this.backend,
    required this.tileCount,
    required this.outputWidth,
    required this.outputHeight,
    required this.rows,
    required this.columns,
    required this.effectiveSteps,
    required this.concurrencyLimit,
    this.anlasCost = 0,
    this.isOpusFree = false,
    this.lfnEstimate,
    this.lfnQuote,
    this.insufficientBalance = false,
    this.capacityAvailable = true,
  });

  final TiledUpscaleBackendKind backend;
  final int tileCount;
  final int outputWidth;
  final int outputHeight;
  final int rows;
  final int columns;
  final int effectiveSteps;
  final int concurrencyLimit;
  final int anlasCost;
  final bool isOpusFree;
  final LfnAffEstimate? lfnEstimate;
  final LfnTileQuote? lfnQuote;
  final bool insufficientBalance;
  final bool capacityAvailable;

  double? get totalAff => lfnQuote?.totalAff ?? lfnEstimate?.totalAff;
  double? get packageAff => lfnQuote?.packageAff ?? lfnEstimate?.packageAff;
  double? get personalAff => lfnQuote?.personalAff ?? lfnEstimate?.personalAff;
  double? get newApiUsd => lfnQuote?.newApiUsd ?? lfnEstimate?.charge.newApiUsd;
  LfnSettlement? get settlement =>
      lfnQuote?.settlement ?? lfnEstimate?.charge.settlement;

  bool get isFree => switch (backend) {
    TiledUpscaleBackendKind.nai => anlasCost == 0,
    TiledUpscaleBackendKind.lfn =>
      totalAff == 0 && newApiUsd == null && settlement == LfnSettlement.aff,
  };

  /// Computes an official NovelAI Anlas quote across all tiles in [plan].
  factory TiledUpscaleQuote.forNai({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    required bool isOpus,
    bool opusQuotaExhausted = false,
  }) {
    request.validate();
    final nativeModel = request.nativeModelId;
    final steps = request.effectiveSteps;
    var totalAnlas = 0;
    for (final tile in plan.tiles) {
      final tileCost = AnlasCalculator.calculate(
        ImageParams(
          action: ImageGenerationAction.img2img,
          model: nativeModel,
          width: tile.modelWidth,
          height: tile.modelHeight,
          steps: steps,
          strength: request.strength,
          nSamples: 1,
        ),
        batchCount: 1,
        batchSize: 1,
        isOpus: isOpus,
        opusQuotaExhausted: opusQuotaExhausted,
      );
      if (tileCost == AnlasCalculator.invalidCost) {
        throw const TiledUpscaleException(
          TiledUpscaleException.pricingUnavailable,
          detail: 'anlas_cost_invalid',
        );
      }
      totalAnlas += tileCost;
    }

    return TiledUpscaleQuote(
      backend: TiledUpscaleBackendKind.nai,
      tileCount: plan.tileCount,
      outputWidth: plan.outputWidth,
      outputHeight: plan.outputHeight,
      rows: plan.rows,
      columns: plan.columns,
      effectiveSteps: steps,
      concurrencyLimit: TiledUpscaleRequest.naiFixedConcurrency,
      anlasCost: totalAnlas,
      isOpusFree: isOpus && totalAnlas == 0,
    );
  }

  /// Computes an LFN AFF / package / NewAPI quote across all tiles in [plan].
  factory TiledUpscaleQuote.forLfn({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    required Map<String, dynamic> pricing,
    required Map<String, dynamic> wallet,
    String? wireId,
    Map<String, dynamic>? newApiPricing,
    Map<String, dynamic>? capacityJson,
  }) {
    request.validate();
    final billingModel = request.billingModelId;
    if (billingModel == null || !isLfnBillingModel(billingModel)) {
      throw const TiledUpscaleException(
        TiledUpscaleException.modelUnavailable,
        detail: 'lfn_billing_model_unavailable',
      );
    }
    final steps = request.effectiveSteps;
    final isMedium = billingModel.endsWith('-medium');
    final pricingSteps = isMedium ? 14 / 1.06521739 : steps.toDouble();
    final modelMultiplier = billingModel.startsWith('nai-v5-') ? 1.5 : 1.0;

    final charges = <({bool small, int anlas})>[
      for (final tile in plan.tiles)
        () {
          final area = tile.modelWidth * tile.modelHeight;
          final pixels = billingModel.startsWith('nai-v4-')
              ? area
              : math.max(65536, area);
          final small = pixels <= 1048576 && steps <= 28;
          final base =
              (2.951823174884865e-6 * pixels +
                      5.753298233447344e-7 * pixels * pricingSteps)
                  .ceil();
          final anlas = small
              ? 0
              : math.max(2, (base * modelMultiplier * request.strength).ceil());
          return (small: small, anlas: anlas);
        }(),
    ];

    final fixed = pricing['fixedCosts'];
    final resolvedPricing =
        wireId != null &&
            wireId != billingModel &&
            fixed is Map &&
            fixed[wireId] != null
        ? <String, dynamic>{
            ...pricing,
            'fixedCosts': <Object?, Object?>{
              ...fixed,
              billingModel: fixed[wireId],
            },
          }
        : pricing;

    final LfnAffEstimate estimate;
    try {
      estimate = LfnTileQuote.estimateCharges(
        pricing: resolvedPricing,
        wallet: wallet,
        model: billingModel,
        charges: charges,
        separateRequests: true,
        newApiPricing: newApiPricing,
      );
    } on LfnException catch (error) {
      if (error.status == 402 || error.code == 'tiled_balance') {
        throw const TiledUpscaleException(
          TiledUpscaleException.insufficientCredits,
          status: 402,
        );
      }
      throw TiledUpscaleException(
        TiledUpscaleException.pricingUnavailable,
        detail: error.code,
        status: error.status,
      );
    }

    final rawSlots = parseTileUpscaleGatewaySlots(
      request.model,
      steps,
      capacityJson,
    );
    final limit = tileUpscaleConcurrencyLimit(
      request.model,
      steps,
      capacityJson,
    );

    return TiledUpscaleQuote(
      backend: TiledUpscaleBackendKind.lfn,
      tileCount: plan.tileCount,
      outputWidth: plan.outputWidth,
      outputHeight: plan.outputHeight,
      rows: plan.rows,
      columns: plan.columns,
      effectiveSteps: steps,
      concurrencyLimit: limit,
      anlasCost: estimate.charge.anlas,
      lfnEstimate: estimate,
      lfnQuote: estimate.charge,
      insufficientBalance: estimate.insufficient,
      capacityAvailable: rawSlots != 0,
    );
  }
}
