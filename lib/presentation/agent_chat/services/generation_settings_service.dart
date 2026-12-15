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
  Set<String>? _accountModels(ImageParams params) {
    final session = _ref.read(lfnSessionProvider);
    if (session == null) return null;
    if (!session.isCurrent) return const <String>{};
    final ids = currentLfnModelIds(_ref.read(lfnModelsProvider));
    if (ids == null) return const <String>{};
    final catalog = bindLfnModels(
      session,
      ids,
      infill: params.action == ImageGenerationAction.infill,
    );
    return catalog.groups.expand(catalog.variants).toSet();
  }

  bool _isAvailable(String id, Set<String>? available) =>
      id.isNotEmpty &&
      !ImageModels.isExcludedModel(id) &&
      (available == null || available.contains(id));

  Map<String, dynamic> settingsJson() {
    final params = _ref.read(generationParamsNotifierProvider);
    final available = _accountModels(params);
    final current = params.model;
    final valid = _isAvailable(current, available);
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

    // 模型切换可能恢复采样设置；先校验并提交模型，再用显式字段覆盖。
    final error = _applyModelSettings(args, notifier, applied);
    if (error != null) return error;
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
    // 生成设置同步写入，趁账号与操作作用域尚未切换就读取本次结果。
    return agentToolJsonResult({
      'ok': true,
      'applied': applied,
      'current': settingsJson(),
    });
  }

  AgentToolResult? _applyModelSettings(
    Map<String, dynamic> args,
    GenerationParamsNotifier notifier,
    Map<String, dynamic> applied,
  ) {
    final params = _ref.read(generationParamsNotifierProvider);
    final available = _accountModels(params);
    final hasModel = args.containsKey('model');
    var target = params.model;
    if (hasModel) {
      final id = _resolveModelId(args['model'], available);
      if (id == null) {
        return agentToolError(
          'unknown_model',
          'Unknown model. Available models: '
              '${(available ?? ImageModels.supportedModels).join(", ")}.',
        );
      }
      target = id;
    }
    final rawEffort = (args['effort'] as String?)?.trim();
    final effort = GenerationEffort.tryParse(rawEffort);
    if (rawEffort != null && effort == null) {
      return agentToolError(
        'unknown_effort',
        'Unknown effort "$rawEffort". Use "medium" or "high".',
      );
    }
    final variant = effort == null
        ? target
        : ImageModels.withEffort(target, effort);
    if ((effort != null || args.containsKey('model_mode')) &&
        (!_isAvailable(target, available) ||
            !_isAvailable(variant, available))) {
      return agentToolError(
        'model_unavailable',
        'Use only an available model and effort from get_generation_settings.',
      );
    }
    if (effort != null && ImageModels.effortOf(target) == null) {
      return agentToolError(
        'effort_unavailable',
        'Model $target has no effort levels. Only '
            '${ImageModels.animeDiffusionV5Full} supports medium/high.',
      );
    }
    final rawModelMode = (args['model_mode'] as String?)?.trim();
    final modelMode = ImageModelMode.values.asNameMap()[rawModelMode];
    if (rawModelMode != null && modelMode == null) {
      return agentToolError(
        'unknown_model_mode',
        'Unknown model_mode "$rawModelMode". Use "anime" or "furry".',
      );
    }

    // 同时指定模型和 Effort 时只提交最终变体，避免监听者看到中间模型。
    if (hasModel) {
      notifier.updateModel(variant);
      applied['model'] = variant;
    } else if (effort != null) {
      notifier.updateEffort(effort);
    }
    if (effort != null) applied['effort'] = effort.name;
    if (modelMode != null) {
      notifier.updateModelMode(modelMode);
      applied['model_mode'] = modelMode.name;
    }
    return null;
  }

  /// 账号目录逐字匹配 ID；只有原生目录支持别名与显示名子串。
  String? _resolveModelId(Object? input, Set<String>? available) {
    if (input is! String || !_isAvailable(input, available)) return null;
    if (available != null) return input;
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
