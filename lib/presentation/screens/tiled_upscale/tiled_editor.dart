import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../../core/lfn/tile_layout_v2.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/services/tiled/local_redraw_options.dart';
import '../../../data/services/tiled/local_tile_service.dart';
import '../../themes/design_tokens.dart';
import '../../widgets/common/labeled_slider_rows.dart';
import '../../widgets/common/themed_input.dart';
import '../generation/widgets/prompt_input_controller.dart';
import '../settings/widgets/settings_card.dart';

/// Page-local values only. A model picked on this device is never synced.
final class TiledDraft extends ChangeNotifier {
  int scale = 2;
  double strength = .35;
  String? modelPath;
  String? redrawDirectory;
  bool redraw = false;
  final prompt = PromptInputController(prompt: '', negativePrompt: '');
  final seed = TextEditingController();
  int steps = 28;
  double cfg = 5;
  double denoise = .25;
  int? get parsedSeed => int.tryParse(seed.text.trim(), radix: 10);
  bool get validSeed =>
      seed.text.trim().isEmpty ||
      (parsedSeed != null && parsedSeed! >= 0 && parsedSeed! <= 0xffffffff);
  bool get ready =>
      source != null && (!redraw || (redrawDirectory != null && validSeed));
  LocalTileSource? source;
  TileLayoutV2? get plan => source?.plan(scale, redraw: redraw);

  LocalRedrawOptions freeze(
    String Function(String) resolve,
    int selectedSeed,
  ) => LocalRedrawOptions(
    directory: redrawDirectory!,
    prompt: resolve(prompt.promptController.text),
    negative: resolve(prompt.negativeController.text),
    steps: steps,
    cfg: cfg,
    seed: selectedSeed,
  );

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

class TiledEditor extends StatelessWidget {
  const TiledEditor({
    super.key,
    required this.draft,
    required this.pickModel,
    required this.pickRedraw,
  });
  final TiledDraft draft;
  final VoidCallback pickModel, pickRedraw;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final model = draft.modelPath;
    return SettingsCard(
      title: t.lfnTiledSettings,
      icon: Icons.tune_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingSm,
        children: [
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text(t.localTileRedraw),
            value: draft.redraw,
            onChanged: (v) => draft.edit(() => draft.redraw = v),
          ),
          if (draft.redraw)
            _RedrawSettings(draft: draft, pick: pickRedraw)
          else ...[
            if (model == null)
              Text(
                t.localTileBuiltIn,
                style: Theme.of(context).textTheme.titleSmall,
              )
            else
              ExpansionTile(
                key: ValueKey(model),
                tilePadding: EdgeInsets.zero,
                shape: const Border(),
                collapsedShape: const Border(),
                title: Tooltip(
                  message: model,
                  child: Text(
                    p.basename(model),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                children: [
                  Padding(
                    padding: const EdgeInsets.only(
                      bottom: DesignTokens.spacingXs,
                    ),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: SelectableText(
                        model,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ),
                ],
              ),
            FilledButton.tonalIcon(
              onPressed: pickModel,
              style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
              icon: const Icon(Icons.folder_open_rounded),
              label: Text(t.localTileChooseModel, textAlign: TextAlign.center),
            ),
            if (model != null)
              TextButton(
                onPressed: () => draft.edit(() => draft.modelPath = null),
                style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
                child: Text(t.localTileBuiltIn),
              ),
            Text(
              t.localTileModelHint,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            LabeledSliderRows(
              sliders: [
                LabeledSlider.editable(
                  label: t.localTileStrength,
                  value: draft.strength,
                  inputMin: 0,
                  inputMax: 1,
                  divisions: 100,
                  decimals: 2,
                  onChanged: (v) =>
                      draft.edit(() => draft.strength = v.clamp(0.0, 1.0)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _RedrawSettings extends StatelessWidget {
  const _RedrawSettings({required this.draft, required this.pick});
  final TiledDraft draft;
  final VoidCallback pick;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingSm,
      children: [
        if (draft.redrawDirectory case final directory?)
          SelectableText(
            directory,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        FilledButton.tonalIcon(
          onPressed: pick,
          style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
          icon: const Icon(Icons.folder_open_rounded),
          label: Text(t.localTileRedrawPick, textAlign: TextAlign.center),
        ),
        Text(
          t.localTileRedrawHint,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        LabeledSliderRows(
          sliders: [
            LabeledSlider.editable(
              label: t.img2img_inpaintStrength,
              value: draft.denoise,
              min: .01,
              inputMin: .01,
              inputMax: 1,
              divisions: 99,
              decimals: 2,
              onChanged: (v) =>
                  draft.edit(() => draft.denoise = v.clamp(.01, 1.0)),
            ),
            LabeledSlider.editable(
              label: t.generation_stepsLabel,
              value: draft.steps.toDouble(),
              min: 1,
              max: 50,
              inputMin: 1,
              inputMax: 50,
              divisions: 49,
              decimals: 0,
              onChanged: (v) =>
                  draft.edit(() => draft.steps = v.round().clamp(1, 50)),
            ),
            LabeledSlider.editable(
              label: t.generation_cfgScaleLabel,
              value: draft.cfg,
              max: 15,
              inputMin: 0,
              inputMax: 15,
              divisions: 150,
              decimals: 1,
              onChanged: (v) =>
                  draft.edit(() => draft.cfg = v.clamp(0.0, 15.0)),
            ),
          ],
        ),
        Text(t.generation_seed),
        ThemedInput(
          key: const Key('lfn-tile-seed'),
          controller: draft.seed,
          semanticLabel: t.generation_seed,
          hintText: t.generation_seedRandom,
          keyboardType: TextInputType.number,
          hasError: !draft.validSeed,
          onChanged: (_) => draft.edit(() {}),
        ),
        if (!draft.validSeed)
          Text(
            t.localTileSeedError,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: TextButton(
            onPressed: () => draft.edit(() {
              draft.seed.clear();
              draft.steps = 28;
              draft.cfg = 5;
              draft.denoise = .25;
            }),
            child: Text(t.common_reset),
          ),
        ),
      ],
    );
  }
}
