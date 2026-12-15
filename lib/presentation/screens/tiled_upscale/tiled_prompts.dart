import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/autocomplete/autocomplete_settings.dart'
    show replaceUnderscoresPreferenceProvider;
import '../../../core/utils/localization_extension.dart';
import '../../../data/models/tag_library/tag_library_entry.dart';
import '../../providers/generation/generation_settings_notifiers.dart';
import '../../providers/tag_library_page_provider.dart';
import '../../themes/design_tokens.dart';
import '../../themes/prompt_semantic_colors.dart';
import '../../widgets/autocomplete/autocomplete_config.dart';
import '../../widgets/common/horizontal_segmented_control.dart';
import '../../widgets/prompt/prompt_editor_control_row.dart';
import '../../widgets/prompt/unified/unified_prompt_config.dart';
import '../../widgets/prompt/unified/unified_prompt_input.dart';
import '../../widgets/tag_library/tag_library_picker_dialog.dart';
import '../generation/widgets/prompt_editor_resize_region.dart';
import '../generation/widgets/prompt_input_controller.dart';
import '../generation/widgets/prompt_type_switch.dart';
import '../settings/widgets/settings_card.dart';
import 'tiled_editor.dart';

/// Use the same editing controls as generation, without its global parameters,
/// pending imports, character slots or preset side effects.
class TiledPrompts extends StatelessWidget {
  const TiledPrompts({super.key, required this.draft});
  final TiledDraft draft;

  @override
  Widget build(BuildContext context) {
    final prompt = draft.prompt;
    return SettingsCard(
      title: context.l10n.promptToken_prompt,
      icon: Icons.edit_note_rounded,
      child: ListenableBuilder(
        listenable: prompt,
        builder: (context, _) {
          final negative = prompt.isNegativeMode;
          final controller = negative
              ? prompt.negativeController
              : prompt.promptController;
          final sessionId = negative
              ? 'lfn_tiled_negative'
              : 'lfn_tiled_prompt';
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: DesignTokens.spacingXs,
            children: [
              _PromptModes(prompt: prompt),
              _Editor(
                controller: controller,
                focus: negative
                    ? prompt.negativeFocusNode
                    : prompt.promptFocusNode,
                negative: negative,
                sessionId: sessionId,
                numericEmphasis:
                    !(draft.selected?.startsWith('nai-v3') ?? false),
              ),
              _Library(controller: controller, sessionId: sessionId),
            ],
          );
        },
      ),
    );
  }
}

class _PromptModes extends StatelessWidget {
  const _PromptModes({required this.prompt});
  final PromptInputController prompt;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final colors = Theme.of(context).promptSemanticColors;
    return ListenableBuilder(
      listenable: Listenable.merge([
        prompt.promptController,
        prompt.negativeController,
      ]),
      builder: (context, _) => HorizontalSegmentedControl(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: DesignTokens.spacingXs,
          children: [
            for (final negative in [false, true])
              PromptTypeButton(
                key: ValueKey('lfn-tile-mode-$negative'),
                icon: negative ? Icons.block : Icons.auto_awesome,
                label: negative ? t.prompt_negative : t.prompt_positive,
                count: negative
                    ? prompt.negativePromptCount
                    : prompt.promptCount,
                isSelected: prompt.isNegativeMode == negative,
                color: negative ? colors.negativePrompt : colors.positivePrompt,
                compact: true,
                onTap: () => prompt.setNegativeMode(negative),
              ),
          ],
        ),
      ),
    );
  }
}

class _Editor extends ConsumerWidget {
  const _Editor({
    required this.controller,
    required this.focus,
    required this.negative,
    required this.sessionId,
    required this.numericEmphasis,
  });
  final TextEditingController controller;
  final FocusNode focus;
  final bool negative, numericEmphasis;
  final String sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.l10n;
    final autocomplete = ref.watch(autocompleteSettingsProvider);
    final config = UnifiedPromptConfig(
      enableTagMode: true,
      showClearButton: true,
      clearNeedsConfirm: true,
      enableSyntaxHighlight: ref.watch(highlightEmphasisSettingsProvider),
      numericEmphasisEnabled: numericEmphasis,
      enableAutocomplete: autocomplete,
      enableAutoFormat: ref.watch(autoFormatPromptSettingsProvider),
      enableSdSyntaxAutoConvert: ref.watch(sdSyntaxAutoConvertSettingsProvider),
      separateNumericWeightClosing: ref.watch(
        separateNumericWeightClosingSettingsProvider,
      ),
      replaceUnderscores: ref.watch(replaceUnderscoresPreferenceProvider),
      autocompleteConfig: AutocompleteConfig(
        showCategory: !negative,
        showCount: !negative,
      ),
      hintText: negative
          ? t.prompt_unwantedContent
          : autocomplete
          ? t.prompt_describeImageWithHint
          : t.prompt_describeImage,
    );
    return PromptEditorResizeRegion(
      enabled: true,
      builder: (manual) => UnifiedPromptInput(
        key: ValueKey('lfn-tile-prompt-$negative'),
        controller: controller,
        focusNode: focus,
        sessionId: sessionId,
        config: config,
        minLines: manual ? null : 4,
        maxLines: null,
        expands: manual,
        fitContent: !manual,
        enableAssistant: false,
        showTagModeSwitch: false,
        decoration: const InputDecoration(contentPadding: EdgeInsets.all(12)),
      ),
    );
  }
}

class _Library extends ConsumerWidget {
  const _Library({required this.controller, required this.sessionId});
  final TextEditingController controller;
  final String sessionId;

  Future<void> _insert(WidgetRef ref, TagLibraryEntry entry) async {
    final content = entry.content.trim();
    if (content.isEmpty) return;
    final previous = controller.text.trimRight();
    final separator = previous.isEmpty
        ? ''
        : previous.endsWith(',')
        ? ' '
        : ', ';
    final text = '$previous$separator$content';
    controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    await ref
        .read(tagLibraryPageNotifierProvider.notifier)
        .recordUsage(entry.id);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entries = ref.watch(
      tagLibraryPageNotifierProvider.select((state) => state.entries),
    );
    final favorites = entries.where((entry) => entry.isFavorite).take(4);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingXxs,
      children: [
        PromptEditorControlRow(
          sessionId: sessionId,
          minimumLeadingWidth: MediaQuery.textScalerOf(context).scale(100) + 36,
          leading: Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: const Key('lfn-tile-library'),
              onPressed: () async {
                final entry = await TagLibraryPickerDialog.show(context);
                if (!context.mounted || entry == null) return;
                await _insert(ref, entry);
              },
              icon: const Icon(Icons.library_books_outlined),
              label: Text(context.l10n.nav_dictionary),
            ),
          ),
        ),
        if (favorites.isNotEmpty)
          Wrap(
            spacing: DesignTokens.spacingXs,
            children: [
              for (final entry in favorites)
                ActionChip(
                  key: ValueKey('lfn-tile-favorite-${entry.id}'),
                  avatar: const Icon(Icons.star_rounded, size: 16),
                  side: BorderSide.none,
                  backgroundColor: Theme.of(
                    context,
                  ).colorScheme.surfaceContainerHigh,
                  label: Text(
                    entry.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onPressed: () => _insert(ref, entry),
                ),
            ],
          ),
      ],
    );
  }
}
