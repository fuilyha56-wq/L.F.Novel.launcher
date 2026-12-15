import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/lfn/active_model_catalog.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../../data/services/lfn/tiled/lfn_tiled_service.dart';
import '../../providers/lfn_models.dart';
import '../../themes/design_tokens.dart';
import '../../widgets/common/horizontal_segmented_control.dart';
import '../../widgets/common/labeled_slider_rows.dart';
import '../../widgets/common/themed_dropdown.dart';
import '../../widgets/common/themed_input.dart';
import '../generation/widgets/generation_param_sections.dart';
import '../generation/widgets/generation_segmented_toggle.dart';
import '../generation/widgets/prompt_input_controller.dart';
import '../settings/widgets/settings_card.dart';

/// Owned by one screen/session. No pending paste, prompt or parameter state is
/// read from or written to the main generation workspace.
final class TiledDraft extends ChangeNotifier {
  final prompt = PromptInputController(prompt: '', negativePrompt: '');
  final seed = TextEditingController();
  int scale = 2, concurrency = 2, steps = 28;
  double strength = .1, cfg = 5;
  bool advanced = false;
  String? selected;
  String sampler = LfnTileParameters.samplers.first;
  LfnTileSource? source;
  LfnTilePlan? get plan => source?.plan(scale);
  int? get parsedSeed => int.tryParse(seed.text.trim(), radix: 10);
  bool get validSeed =>
      seed.text.trim().isEmpty ||
      (parsedSeed != null && LfnTileParameters.validSeed(parsedSeed));

  String? model(List<String> models) {
    final variant = selected ?? 'nai-v5-full';
    return models.contains(variant) && LfnTileParameters.supported(variant)
        ? variant
        : null;
  }

  void edit(VoidCallback update) {
    update();
    notifyListeners();
  }

  void choose(String model) => edit(() {
    if (model.endsWith('-medium')) {
      steps = 14;
      sampler = LfnTileParameters.samplers.first;
    } else if (model.endsWith('-limit')) {
      steps = steps.clamp(1, 28);
    }
    selected = model;
  });

  void reset(String? model) => edit(() {
    seed.clear();
    concurrency = 2;
    steps = model?.endsWith('-medium') == true ? 14 : 28;
    strength = .1;
    cfg = 5;
    sampler = LfnTileParameters.samplers.first;
  });

  Map<String, dynamic> freeze(String model) => {
    'model': model,
    'steps': steps,
    'scale': cfg,
    'strength': strength,
    'sampler': sampler,
    'prompt': prompt.promptController.text,
    'negative_prompt': prompt.negativeController.text,
    if (parsedSeed != null) 'seed': parsedSeed,
  };

  @override
  void dispose() {
    prompt.dispose();
    seed.dispose();
    super.dispose();
  }
}

class TiledEditor extends ConsumerWidget {
  const TiledEditor({super.key, required this.draft, required this.session});
  final TiledDraft draft;
  final LfnSession session;

  ActiveModelCatalog _catalog(List<String> ids) {
    final scope = (
      accountId: session.accountId,
      origin: session.origin,
      bindingId: session.ownerId,
      operation: 'tiled-upscale',
      epoch: session.epoch,
      revision: Object.hashAll(ids),
    );
    // The family selector for generation collapses some variants. Keep exact
    // IDs here because each variant dictates its own step/sampler restrictions.
    return ActiveModelCatalog(
      scope: scope,
      supportedIds: ids.where(LfnTileParameters.supported).toSet(),
      available: ids.map((id) => (scope: scope, id: id, group: id, wireId: id)),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(lfnModelsProvider);
    final ids = state.asData?.value ?? const <String>[];
    final model = draft.model(ids);
    final catalog = _catalog(ids);
    final t = context.l10n;
    void select(ModelScope scope, String id) {
      if (!context.mounted || !session.isCurrent) return;
      final live = ref.read(lfnModelsProvider).asData?.value;
      if (live != null && _catalog(live).resolve(scope, id) != null) {
        draft.choose(id);
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingSm,
      children: [
        SettingsCard(
          title: t.lfnTiledSettings,
          icon: Icons.tune_rounded,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: DesignTokens.spacingXs,
            children: [
              if (MediaQuery.textScalerOf(context).scale(14) <= 24)
                ModelSection.bound(
                  binding: (
                    catalog: catalog,
                    selectedId: model,
                    options: null,
                    select: select,
                  ),
                )
              else ...[
                ParamSectionTitle(t.generation_model),
                ThemedDropdown<String>(
                  key: ValueKey(catalog.scope),
                  value: model,
                  items: [
                    for (final id in catalog.groups)
                      DropdownMenuItem(
                        value: id,
                        child: Text(
                          id,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) select(catalog.scope, value);
                  },
                ),
              ],
              if (state.isLoading)
                const LinearProgressIndicator()
              else if (model == null)
                Text(t.lfnTiledModelError),
              if (catalog.groups.isEmpty && !state.isLoading)
                TextButton(
                  onPressed: () => ref.invalidate(lfnModelsProvider),
                  child: Text(t.common_retry),
                ),
              LabeledSliderRows(
                sliders: [
                  LabeledSlider.editable(
                    label: t.img2img_strength,
                    value: draft.strength,
                    divisions: 20,
                    inputMin: 0,
                    inputMax: 1,
                    decimals: 2,
                    onChanged: (v) => draft.edit(
                      () => draft.strength = (v * 20).round() / 20,
                    ),
                  ),
                ],
              ),
              _Prompts(draft: draft),
            ],
          ),
        ),
        _Advanced(draft: draft, model: model),
      ],
    );
  }
}

class _Prompts extends StatelessWidget {
  const _Prompts({required this.draft});
  final TiledDraft draft;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final controller = draft.prompt;
    final negative = controller.isNegativeMode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingXs,
      children: [
        HorizontalSegmentedControl(
          child: Align(
            alignment: Alignment.centerLeft,
            child: GenerationSegmentedToggle<bool>(
              semanticLabel: t.prompt_positive,
              segments: [
                GenerationSegment(value: false, label: t.prompt_positive),
                GenerationSegment(value: true, label: t.prompt_negative),
              ],
              selected: negative,
              onChanged: (v) => draft.edit(() => controller.setNegativeMode(v)),
            ),
          ),
        ),
        ThemedInput(
          key: ValueKey('lfn-tile-prompt-$negative'),
          semanticLabel: negative ? t.prompt_negative : t.prompt_positive,
          controller: negative
              ? controller.negativeController
              : controller.promptController,
          focusNode: negative
              ? controller.negativeFocusNode
              : controller.promptFocusNode,
          minLines: 3,
          maxLines: 7,
        ),
      ],
    );
  }
}

class _Advanced extends StatelessWidget {
  const _Advanced({required this.draft, required this.model});
  final TiledDraft draft;
  final String? model;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final medium = model?.endsWith('-medium') == true;
    return SettingsCard(
      title: t.generation_advancedOptions,
      icon: Icons.settings_outlined,
      trailing: IconButton(
        key: const Key('lfn-tile-expand'),
        tooltip: draft.advanced ? t.common_collapse : t.common_expand,
        icon: Icon(draft.advanced ? Icons.expand_less : Icons.expand_more),
        onPressed: () => draft.edit(() => draft.advanced = !draft.advanced),
      ),
      child: !draft.advanced
          ? Text('${draft.sampler} · ${draft.steps} · CFG ${draft.cfg}')
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: DesignTokens.spacingXs,
              children: [
                ParamSectionTitle(t.generation_sampler),
                ThemedDropdown<String>(
                  value: draft.sampler,
                  items: [
                    for (final value in LfnTileParameters.samplers)
                      DropdownMenuItem(
                        value: value,
                        child: Text(
                          value,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: medium
                      ? null
                      : (v) {
                          if (context.mounted && v != null) {
                            draft.edit(() => draft.sampler = v);
                          }
                        },
                ),
                _sliders(context, medium),
                ParamSectionTitle(t.generation_seed),
                ThemedInput(
                  key: const Key('lfn-tile-seed'),
                  controller: draft.seed,
                  semanticLabel: t.generation_seed,
                  hintText: t.generation_seedRandom,
                  keyboardType: const TextInputType.numberWithOptions(
                    signed: true,
                  ),
                  hasError: !draft.validSeed,
                  onChanged: (_) => draft.edit(() {}),
                ),
                if (!draft.validSeed)
                  Text(
                    t.lfnTiledSeedError,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                Text(
                  t.lfnTiledSchedule,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () => draft.reset(model),
                    child: Text(t.common_reset),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _sliders(BuildContext context, bool medium) {
    final t = context.l10n;
    final maxSteps = model?.endsWith('-limit') == true ? 28.0 : 50.0;
    return LabeledSliderRows(
      sliders: [
        LabeledSlider.editable(
          label: t.generation_stepsLabel,
          value: draft.steps.toDouble(),
          min: 1,
          max: maxSteps,
          inputMin: 1,
          inputMax: maxSteps,
          decimals: 0,
          divisions: maxSteps.toInt() - 1,
          onChanged: medium
              ? null
              : (v) => draft.edit(() => draft.steps = v.round()),
        ),
        LabeledSlider.editable(
          label: t.generation_cfgScaleLabel,
          value: draft.cfg,
          max: 10,
          inputMin: 0,
          inputMax: 10,
          divisions: 100,
          decimals: 1,
          onChanged: (v) => draft.edit(() => draft.cfg = (v * 10).round() / 10),
        ),
        LabeledSlider.editable(
          label: t.lfnTiledConcurrency,
          value: draft.concurrency.toDouble(),
          min: 1,
          max: 30,
          divisions: 29,
          inputMin: 1,
          inputMax: 30,
          decimals: 0,
          onChanged: (v) => draft.edit(() => draft.concurrency = v.round()),
        ),
      ],
    );
  }
}
