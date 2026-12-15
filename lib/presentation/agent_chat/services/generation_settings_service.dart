import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/agent/agent_types.dart';
import '../../../core/constants/api_constants.dart';
import '../../../core/enums/generation_effort.dart';
import '../../../core/enums/image_model_mode.dart';
import '../../../data/models/image/image_params.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../providers/lfn_models.dart';
import '../../providers/image_generation_provider.dart';
import 'defined_agent_tool.dart';

class GenerationSettingsService {
  GenerationSettingsService(this._ref);
  final Ref _ref;

  /// 被模型固定参数接管、修改后也不会发送的字段。
  static const List<String> _fixedSettingFields = [
    'steps',
    'sampler',
    'uc_preset',
    'negative_prompt',
    'cfg_rescale',
    'noise_schedule',
    'variety_plus',
  ];

  // Null denotes the native catalog. An LFN account with no current list has
  // zero choices, never the native fallback. Only exact operation variants
  // advertised for the current account may be selected.
  Iterable<String>? _accountModels(ImageParams params) {
    final session = _ref.read(lfnSessionProvider);
    if (session == null) return null;
    if (!session.isCurrent) return const <String>{};
    final models = _ref.read(lfnModelsProvider);
    if (models.isLoading || models.hasError) return const <String>{};
    final catalog = bindLfnModels(
      session,
      models.asData?.value ?? const [],
      infill: params.action == ImageGenerationAction.infill,
    );
    return catalog.groups.expand(catalog.variants).toSet();
  }

  String _currentId(ImageParams params, Iterable<String>? available) =>
      available != null && params.lfnLimitTier
      ? '${params.model}-limit'
      : params.model;

  Map<String, dynamic> settingsJson() {
    final params = _ref.read(generationParamsNotifierProvider);
    final available = _accountModels(params);
    final current = _currentId(params, available);
    final valid = available == null || available.contains(current);
    return {
      'model': valid ? current : null,
      'effort': valid ? ImageModels.effortOf(current)?.name : null,
      'model_mode': params.modelMode.name,
      'model_mode_applies': valid && params.capabilities.hasFurryMode,
      if (valid && params.usesFixedSettings)
        'locked_by_effort': _fixedSettingFields,
      'available_models': [
        for (final id in available ?? ImageModels.allModels)
          {
            'id': id,
            'name': generationModelLabel(id),
            if (ImageModels.effortOf(id) != null)
              'efforts': [
                for (final effort in GenerationEffort.values)
                  if (available == null ||
                      available.contains(ImageModels.withEffort(id, effort)))
                    effort.name,
              ],
          },
      ],
      'sampler': params.effectiveSampler,
      'steps': params.effectiveSteps,
      'scale': params.scale,
      'cfg_rescale': params.cfgRescale,
      'noise_schedule': params.noiseSchedule,
      'uc_preset': params.ucPreset,
      'quality_toggle': params.qualityToggle,
      'variety_plus': params.varietyPlus,
      'decrisp': params.decrisp,
      'smea': params.smea,
      'smea_dyn': params.smeaDyn,
      'smea_auto': params.smeaAuto,
      'transparent_background': params.transparentBackground,
      'width': params.width,
      'height': params.height,
      'seed': params.seed,
      'n_samples': params.nSamples,
      'action': params.action.name,
      'strength': params.strength,
      'noise': params.noise,
      'inpaint_strength': params.inpaintStrength,
    };
  }

  Future<AgentToolResult> updateSettings(Map<String, dynamic> args) async {
    if (args.isEmpty) {
      return agentToolError(
        'missing_settings',
        'Provide at least one setting to change.',
      );
    }
    final notifier = _ref.read(generationParamsNotifierProvider.notifier);
    final applied = <String, dynamic>{};

    // model 先应用（切换模型可能联动 steps/scale 默认值），随后显式字段覆盖。
    // 支持友好别名（v5 / v4.5 curated / v3 等），解析失败时列出可选模型。
    final params = _ref.read(generationParamsNotifierProvider);
    final available = _accountModels(params);
    final model = (args['model'] as String?)?.trim();
    String? resolvedModel;
    if (model != null && model.isNotEmpty) {
      resolvedModel = available == null ? _resolveModelId(model) : model;
      if (resolvedModel == null ||
          (available != null && !available.contains(resolvedModel))) {
        return agentToolError(
          'unknown_model',
          'Unknown model "$model". Available models: '
              '${(available ?? ImageModels.supportedModels).join(", ")}.',
        );
      }
    }
    final rawEffort = (args['effort'] as String?)?.trim();
    final effort = GenerationEffort.tryParse(rawEffort);
    if (rawEffort != null && rawEffort.isNotEmpty && effort == null) {
      return agentToolError(
        'unknown_effort',
        'Unknown effort "$rawEffort". Use "medium" or "high".',
      );
    }
    final targetModel = resolvedModel ?? _currentId(params, available);
    if (available != null &&
        (effort != null || args.containsKey('model_mode'))) {
      if (!available.contains(targetModel) ||
          (effort != null &&
              (ImageModels.effortOf(targetModel) == null ||
                  !available.contains(
                    ImageModels.withEffort(targetModel, effort),
                  )))) {
        return agentToolError(
          'model_unavailable',
          'Use only an available model and effort from get_generation_settings.',
        );
      }
    }
    if (effort != null && ImageModels.effortOf(targetModel) == null) {
      return agentToolError(
        'effort_unavailable',
        'Model $targetModel has no effort levels. Only '
            '${ImageModels.animeDiffusionV5Full} supports medium/high.',
      );
    }
    final rawModelMode = (args['model_mode'] as String?)?.trim();
    final modelMode = rawModelMode == null || rawModelMode.isEmpty
        ? null
        : ImageModelMode.values.asNameMap()[rawModelMode];
    if (rawModelMode != null && rawModelMode.isNotEmpty && modelMode == null) {
      return agentToolError(
        'unknown_model_mode',
        'Unknown model_mode "$rawModelMode". Use "anime" or "furry".',
      );
    }

    if (available != null && (resolvedModel != null || effort != null)) {
      // Commit the validated variant once; a second effort write would reset
      // the billing tier or transiently expose a different model to listeners.
      final id = effort == null
          ? targetModel
          : ImageModels.withEffort(targetModel, effort);
      final limited = id.endsWith('-limit');
      notifier.updateModel(
        limited ? id.substring(0, id.length - 6) : id,
        lfnLimitTier: limited,
        followDefaults:
            ImageModels.selectorModel(params.model) !=
            ImageModels.selectorModel(id),
      );
      applied['model'] = id;
    } else if (resolvedModel != null) {
      notifier.updateModel(resolvedModel);
      applied['model'] = resolvedModel;
    }
    if (effort != null) {
      if (available == null) notifier.updateEffort(effort);
      applied['effort'] = effort.name;
    }
    if (modelMode != null) {
      notifier.updateModelMode(modelMode);
      applied['model_mode'] = modelMode.name;
    }
    final sampler = (args['sampler'] as String?)?.trim();
    if (sampler != null && sampler.isNotEmpty) {
      notifier.updateSampler(sampler);
      applied['sampler'] = sampler;
    }
    final steps = (args['steps'] as num?)?.toInt();
    if (steps != null) {
      final value = steps.clamp(1, 50);
      notifier.updateSteps(value);
      applied['steps'] = value;
    }
    final scale = (args['scale'] as num?)?.toDouble();
    if (scale != null) {
      final value = scale.clamp(0.0, 10.0);
      notifier.updateScale(value);
      applied['scale'] = value;
    }
    final cfgRescale = (args['cfg_rescale'] as num?)?.toDouble();
    if (cfgRescale != null) {
      final value = cfgRescale.clamp(0.0, 1.0);
      notifier.updateCfgRescale(value);
      applied['cfg_rescale'] = value;
    }
    final noiseSchedule = (args['noise_schedule'] as String?)?.trim();
    if (noiseSchedule != null && noiseSchedule.isNotEmpty) {
      notifier.updateNoiseSchedule(noiseSchedule);
      applied['noise_schedule'] = noiseSchedule;
    }
    final ucPreset = (args['uc_preset'] as num?)?.toInt();
    if (ucPreset != null) {
      notifier.updateUcPreset(ucPreset);
      applied['uc_preset'] = ucPreset;
    }
    final seed = (args['seed'] as num?)?.toInt();
    if (seed != null) {
      notifier.updateSeed(seed);
      applied['seed'] = seed;
    }
    void applyBool(String key, void Function(bool) setter) {
      final raw = args[key];
      if (raw is bool) {
        setter(raw);
        applied[key] = raw;
      }
    }

    applyBool('quality_toggle', notifier.updateQualityToggle);
    applyBool('variety_plus', notifier.updateVarietyPlus);
    applyBool('decrisp', notifier.updateDecrisp);
    applyBool('transparent_background', notifier.updateTransparentBackground);
    applyBool('smea', notifier.updateSmea);
    applyBool('smea_dyn', notifier.updateSmeaDyn);

    if (applied.isEmpty) {
      return agentToolError(
        'unrecognized_settings',
        'No recognized settings found in arguments. Call '
            'get_generation_settings for valid field names.',
      );
    }
    // updateXxx 经 Future.microtask 写入 state，冲刷后再回读生效值。
    await Future<void>.delayed(Duration.zero);
    return agentToolJsonResult({
      'ok': true,
      'applied': applied,
      'current': settingsJson(),
    });
  }

  /// 把用户/模型给出的模型称呼解析为确切模型 ID：
  /// 精确 ID → 常见别名 → 显示名/ID 子串匹配。
  String? _resolveModelId(String input) {
    final normalized = input.trim().toLowerCase();
    if (normalized.isEmpty) {
      return null;
    }
    for (final id in ImageModels.supportedModels) {
      if (id.toLowerCase() == normalized) {
        return id;
      }
    }
    const aliases = <String, String>{
      'v5': ImageModels.animeDiffusionV5Full,
      'v5 full': ImageModels.animeDiffusionV5Full,
      'v5 medium': ImageModels.animeDiffusionV5FullMedium,
      'v5 full medium': ImageModels.animeDiffusionV5FullMedium,
      'v5 curated': ImageModels.animeDiffusionV5Curated,
      'v4.5': ImageModels.animeDiffusionV45Full,
      'v45': ImageModels.animeDiffusionV45Full,
      'v4.5 full': ImageModels.animeDiffusionV45Full,
      'v4.5 curated': ImageModels.animeDiffusionV45Curated,
      'v4': ImageModels.animeDiffusionV4Full,
      'v4 full': ImageModels.animeDiffusionV4Full,
      'v4 curated': ImageModels.animeDiffusionV4Curated,
      'v3': ImageModels.animeDiffusionV3,
      'latest': ImageModels.animeDiffusionV5Full,
      'newest': ImageModels.animeDiffusionV5Full,
    };
    final alias = aliases[normalized];
    if (alias != null) {
      return alias;
    }
    for (final entry in ImageModels.modelDisplayNames.entries) {
      if (entry.value.toLowerCase().contains(normalized)) {
        return entry.key;
      }
    }
    for (final id in ImageModels.allModels) {
      if (id.toLowerCase().contains(normalized)) {
        return id;
      }
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // get_recent_images
  // -------------------------------------------------------------------------
}
