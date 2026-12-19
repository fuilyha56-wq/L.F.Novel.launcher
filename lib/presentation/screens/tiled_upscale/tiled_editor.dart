import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/constants/api_constants.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_exception.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_plan.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_request.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_service.dart';
import '../../themes/design_tokens.dart';
import '../../widgets/common/horizontal_segmented_control.dart';
import '../../widgets/common/labeled_slider_rows.dart';
import '../../widgets/common/model_family_icon.dart';
import '../../widgets/common/themed_dropdown.dart';
import '../../widgets/common/themed_input.dart';
import '../../widgets/common/themed_slider.dart';
import '../generation/widgets/generation_param_sections.dart';
import '../generation/widgets/generation_segmented_toggle.dart';
import '../generation/widgets/prompt_input_controller.dart';
import '../settings/widgets/settings_card.dart';

/// LFN Web-aligned sampler options supported for tiled img2img redraws.
const List<String> tiledUpscaleSamplers = <String>[
  Samplers.kEulerAncestral,
  Samplers.kEuler,
  Samplers.kDpmpp2sAncestral,
  Samplers.kDpmpp2m,
];

/// Page-local tiled upscale draft state aligned with LFN Web「分块超分」.
final class TiledDraft extends ChangeNotifier {
  TiledUpscaleSource? source;
  int scale = TiledUpscalePlan.minScale;
  String model = ImageModels.animeDiffusionV45Full;
  final PromptInputController prompt = PromptInputController(
    prompt: '',
    negativePrompt: '',
  );
  double strength = TiledUpscaleRequest.defaultStrength;
  int steps = TiledUpscaleRequest.defaultSteps;
  double cfg = TiledUpscaleRequest.defaultCfg;
  String sampler = TiledUpscaleRequest.defaultSampler;
  final TextEditingController seed = TextEditingController();
  int? concurrency;
  bool advancedExpanded = false;

  bool get isV5Medium => isTiledUpscaleV5MediumModel(model);

  int get effectiveSteps => isV5Medium
      ? TiledUpscaleRequest.v5MediumSteps
      : steps.clamp(TiledUpscaleRequest.minSteps, TiledUpscaleRequest.maxSteps);

  String get effectiveSampler => isV5Medium
      ? Samplers.kEulerAncestral
      : (tiledUpscaleSamplers.contains(sampler)
            ? sampler
            : TiledUpscaleRequest.defaultSampler);

  int? get parsedSeed => int.tryParse(seed.text.trim(), radix: 10);

  bool get validSeed =>
      seed.text.trim().isEmpty ||
      (parsedSeed != null && parsedSeed! >= 0 && parsedSeed! <= 0xFFFFFFFF);

  TiledUpscalePlan? get plan {
    final current = source;
    if (current == null) return null;
    try {
      return current.plan(scale);
    } on TiledUpscaleException {
      return null;
    }
  }

  TiledUpscaleException? get planError {
    final current = source;
    if (current == null) return null;
    try {
      current.plan(scale);
      return null;
    } on TiledUpscaleException catch (error) {
      return error;
    }
  }

  /// Key identifying inputs that affect cost quoting and session cache reuse.
  Object? get quoteSignature {
    final current = source;
    if (current == null || plan == null) return null;
    return (
      current.digest,
      current.width,
      current.height,
      scale,
      model,
      effectiveSteps,
      strength,
    );
  }

  TiledUpscaleRequest buildRequest({
    String Function(String)? resolveAliases,
    int? maxConcurrency,
  }) {
    final resolve = resolveAliases ?? (String text) => text;
    final int upperConcurrency = maxConcurrency == null
        ? TiledUpscaleRequest.maxLfnConcurrency
        : math.max(TiledUpscaleRequest.minConcurrency, maxConcurrency);
    final int? clampedConcurrency = concurrency
        ?.clamp(TiledUpscaleRequest.minConcurrency, upperConcurrency)
        .toInt();
    return TiledUpscaleRequest(
      scale: scale,
      model: model,
      prompt: resolve(prompt.promptController.text),
      negativePrompt: resolve(prompt.negativeController.text),
      strength: strength.clamp(0.0, 1.0),
      steps: effectiveSteps,
      cfg: cfg.clamp(TiledUpscaleRequest.minCfg, TiledUpscaleRequest.maxCfg),
      sampler: effectiveSampler,
      seed: validSeed ? parsedSeed : null,
      concurrency: clampedConcurrency,
    );
  }

  void randomizeSeed() {
    seed.text = (math.Random().nextInt(0x7FFFFFFE) + 1).toString();
    notifyListeners();
  }

  void resetAdvanced() {
    steps = TiledUpscaleRequest.defaultSteps;
    cfg = TiledUpscaleRequest.defaultCfg;
    sampler = TiledUpscaleRequest.defaultSampler;
    seed.clear();
    concurrency = null;
    notifyListeners();
  }

  @override
  void dispose() {
    prompt.dispose();
    seed.dispose();
    super.dispose();
  }

  void edit(VoidCallback update) {
    update();
    notifyListeners();
  }
}

/// Basic settings Section card: Scale (2x-6x), Model selector, Denoise strength.
class TiledEditor extends StatelessWidget {
  const TiledEditor({
    super.key,
    required this.draft,
    required this.availableModels,
    required this.modelsLoading,
    required this.signedIn,
    this.onSignIn,
    this.onRetryModels,
  });

  final TiledDraft draft;
  final List<TiledUpscaleModelOption> availableModels;
  final bool modelsLoading;
  final bool signedIn;
  final VoidCallback? onSignIn;
  final VoidCallback? onRetryModels;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final theme = Theme.of(context);
    final selectedModel = availableModels.any((m) => m.nativeModelId == draft.model)
        ? draft.model
        : availableModels.firstOrNull?.nativeModelId;

    return SettingsCard(
      title: t.lfnTiledSettings,
      icon: Icons.tune_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingSm,
        children: [
          ParamSectionTitle(t.lfnTiledScale),
          HorizontalSegmentedControl(
            child: Align(
              alignment: Alignment.centerLeft,
              child: GenerationSegmentedToggle<int>(
                key: const Key('tiled-scale-toggle'),
                semanticLabel: t.lfnTiledScale,
                segments: [
                  for (
                    var i = TiledUpscalePlan.minScale;
                    i <= TiledUpscalePlan.maxScale;
                    i++
                  )
                    GenerationSegment(value: i, label: '$i×'),
                ],
                selected: draft.scale,
                onChanged: (n) => draft.edit(() => draft.scale = n),
              ),
            ),
          ),
          ParamSectionTitle(t.generation_model),
          if (!signedIn) ...[
            Text(
              t.lfnTiledLoginRequired,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (onSignIn != null)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: FilledButton.tonalIcon(
                  key: const Key('tiled-login-button'),
                  onPressed: onSignIn,
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                  icon: const Icon(Icons.login_rounded),
                  label: Text(t.auth_login),
                ),
              ),
          ] else if (modelsLoading && availableModels.isEmpty) ...[
            Row(
              spacing: DesignTokens.spacingXs,
              children: [
                SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    semanticsLabel: t.common_loading,
                  ),
                ),
                Expanded(
                  child: Text(
                    t.common_loading,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ] else if (availableModels.isEmpty) ...[
            Text(
              t.lfnTiledModelError,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            if (onRetryModels != null)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: onRetryModels,
                  style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
                  icon: const Icon(Icons.refresh_rounded),
                  label: Text(t.common_retry),
                ),
              ),
          ] else ...[
            ThemedDropdown<String>(
              key: ValueKey(
                'tiled-model-${selectedModel ?? 'none'}-${availableModels.length}',
              ),
              value: selectedModel,
              items: [
                for (final option in availableModels)
                  DropdownMenuItem<String>(
                    value: option.nativeModelId,
                    child: ModelNameLabel(
                      modelId: option.nativeModelId,
                      displayName: option.label,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
              ],
              onChanged: (value) {
                if (value == null || value == draft.model) return;
                draft.edit(() => draft.model = value);
              },
            ),
          ],
          LabeledSliderRows(
            sliders: [
              LabeledSlider.editable(
                label: t.lfnTiledDenoiseStrength,
                value: draft.strength,
                min: 0.0,
                max: 1.0,
                inputMin: 0.0,
                inputMax: 1.0,
                divisions: 20,
                decimals: 2,
                onChanged: (v) => draft.edit(
                  () => draft.strength = ((v * 20).round() / 20).clamp(0.0, 1.0),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Collapsible Advanced Section card (remains enclosed inside one Section card
/// when expanded per DESIGN.md).
class TiledAdvancedSection extends StatelessWidget {
  const TiledAdvancedSection({
    super.key,
    required this.draft,
    required this.isNaiBackend,
    required this.concurrencyLimit,
  });

  final TiledDraft draft;
  final bool isNaiBackend;
  final int concurrencyLimit;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final theme = Theme.of(context);
    final expanded = draft.advancedExpanded;
    final effectiveLimit = isNaiBackend
        ? TiledUpscaleRequest.naiFixedConcurrency
        : concurrencyLimit.clamp(
            TiledUpscaleRequest.minConcurrency,
            TiledUpscaleRequest.maxLfnConcurrency,
          );
    final effectiveConcurrency =
        (draft.concurrency ?? effectiveLimit).clamp(1, effectiveLimit);

    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: expanded ? DesignTokens.spacingSm : 0,
        children: [
          InkWell(
            key: const Key('tiled-advanced-toggle'),
            borderRadius: BorderRadius.circular(DesignTokens.radiusSm),
            onTap: () =>
                draft.edit(() => draft.advancedExpanded = !draft.advancedExpanded),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: DesignTokens.spacingXxs,
                  vertical: DesignTokens.spacingXs,
                ),
                child: Row(
                  spacing: DesignTokens.spacingXs,
                  children: [
                    Icon(
                      Icons.display_settings_rounded,
                      size: DesignTokens.iconSm,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    Expanded(
                      child: Text(
                        t.lfnTiledAdvanced,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Icon(
                      expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded) ...[
            LabeledSliderRows(
              sliders: [
                LabeledSlider.editable(
                  label: t.generation_stepsLabel,
                  value: draft.effectiveSteps.toDouble(),
                  min: TiledUpscaleRequest.minSteps.toDouble(),
                  max: TiledUpscaleRequest.maxSteps.toDouble(),
                  inputMin: TiledUpscaleRequest.minSteps.toDouble(),
                  inputMax: TiledUpscaleRequest.maxSteps.toDouble(),
                  divisions:
                      TiledUpscaleRequest.maxSteps - TiledUpscaleRequest.minSteps,
                  decimals: 0,
                  onChanged: draft.isV5Medium
                      ? null
                      : (v) => draft.edit(
                          () => draft.steps = v.round().clamp(
                            TiledUpscaleRequest.minSteps,
                            TiledUpscaleRequest.maxSteps,
                          ),
                        ),
                ),
                LabeledSlider.editable(
                  label: t.generation_cfgScaleLabel,
                  value: draft.cfg,
                  min: TiledUpscaleRequest.minCfg,
                  max: TiledUpscaleRequest.maxCfg,
                  inputMin: TiledUpscaleRequest.minCfg,
                  inputMax: TiledUpscaleRequest.maxCfg,
                  divisions: 100,
                  decimals: 1,
                  onChanged: (v) => draft.edit(
                    () => draft.cfg = v.clamp(
                      TiledUpscaleRequest.minCfg,
                      TiledUpscaleRequest.maxCfg,
                    ),
                  ),
                ),
              ],
            ),
            if (draft.isV5Medium)
              Text(
                t.lfnTiledStepsFixed(TiledUpscaleRequest.v5MediumSteps),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ParamSectionTitle(t.generation_sampler),
            ThemedDropdown<String>(
              key: ValueKey(
                'tiled-sampler-${draft.effectiveSampler}-${draft.isV5Medium}',
              ),
              value: draft.effectiveSampler,
              items: [
                for (final sampler in tiledUpscaleSamplers)
                  DropdownMenuItem<String>(
                    value: sampler,
                    child: Text(
                      Samplers.samplerDisplayNames[sampler] ?? sampler,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
              ],
              onChanged: draft.isV5Medium
                  ? null
                  : (value) {
                      if (value != null) {
                        draft.edit(() => draft.sampler = value);
                      }
                    },
            ),
            ParamSectionTitle(t.generation_seed),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: DesignTokens.spacingXs,
              children: [
                Expanded(
                  child: ThemedInput(
                    key: const Key('lfn-tile-seed'),
                    controller: draft.seed,
                    semanticLabel: t.generation_seed,
                    hintText: t.generation_seedRandom,
                    keyboardType: TextInputType.number,
                    hasError: !draft.validSeed,
                    onChanged: (_) => draft.edit(() {}),
                  ),
                ),
                IconButton(
                  key: const Key('lfn-tile-seed-random'),
                  tooltip: t.generation_seedRandom,
                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                  icon: const Icon(Icons.casino_outlined),
                  onPressed: draft.randomizeSeed,
                ),
              ],
            ),
            if (!draft.validSeed)
              Text(
                t.lfnTiledSeedError,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: DesignTokens.spacingXs,
              runSpacing: DesignTokens.spacingXxs,
              children: [
                ParamSectionTitle(t.lfnTiledConcurrency),
                Text(
                  draft.concurrency == null
                      ? t.lfnTiledConcurrencyAuto(effectiveLimit)
                      : '$effectiveConcurrency / $effectiveLimit',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            if (!isNaiBackend && effectiveLimit > 1) ...[
              NamedSlider(
                label: t.lfnTiledConcurrency,
                valueText: (v) => '${v.round()}',
                value: effectiveConcurrency.toDouble(),
                min: 1,
                max: effectiveLimit.toDouble(),
                divisions: effectiveLimit - 1,
                onChanged: (v) => draft.edit(
                  () => draft.concurrency = v.round().clamp(1, effectiveLimit),
                ),
              ),
            ],
            Wrap(
              alignment: WrapAlignment.end,
              spacing: DesignTokens.spacingXs,
              children: [
                if (draft.concurrency != null)
                  TextButton(
                    onPressed: () => draft.edit(() => draft.concurrency = null),
                    style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
                    child: Text(t.lfnTiledConcurrencyAuto(effectiveLimit)),
                  ),
                TextButton(
                  key: const Key('tiled-advanced-reset'),
                  onPressed: draft.resetAdvanced,
                  style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
                  child: Text(t.common_reset),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
