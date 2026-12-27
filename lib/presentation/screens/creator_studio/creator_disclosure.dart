import 'package:flutter/material.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';

import '../../themes/core/layered_surface_style.dart';
import '../../widgets/common/themed_checkbox.dart';
import '../settings/widgets/settings_card.dart';
import 'creator_controls.dart';

Iterable<(int, String, String)> promptChoices(
  AppLocalizations l,
  CreatorPrompts prompts,
) sync* {
  yield (0, l.prompt_positivePrompt, prompts.main.prompt);
  yield (1, l.prompt_negativePrompt, prompts.main.negative);
  for (final (index, slot) in prompts.characterSlots.indexed) {
    yield (
      2 + index * 2,
      l.drop_characterPositivePrompt(slot.sourceIndex + 1),
      slot.prompt,
    );
    yield (
      3 + index * 2,
      l.drop_characterNegativePrompt(slot.sourceIndex + 1),
      slot.negative,
    );
  }
}

/// Disclosed text summary entries for confirmation / preview views.
List<(String, String)> partialDisclosureEntries(
  AppLocalizations l,
  CreatorDisclosure disclosure,
  CreatorPrompts? prompts,
) {
  if (disclosure.mode != CreatorMode.partial) return const [];
  if (disclosure.hasCustomPartial) {
    final entries = <(String, String)>[];
    final prompt = disclosure.partialPrompt ?? '';
    final negative = disclosure.partialNegativePrompt ?? '';
    if (prompt.trim().isNotEmpty) {
      entries.add((l.prompt_positivePrompt, prompt));
    }
    if (negative.trim().isNotEmpty) {
      entries.add((l.prompt_negativePrompt, negative));
    }
    for (final role in disclosure.partialCharacters ?? const []) {
      if (role.prompt.trim().isNotEmpty) {
        entries.add((
          l.drop_characterPositivePrompt(role.sourceIndex + 1),
          role.prompt,
        ));
      }
      if (role.negativePrompt.trim().isNotEmpty) {
        entries.add((
          l.drop_characterNegativePrompt(role.sourceIndex + 1),
          role.negativePrompt,
        ));
      }
    }
    return entries;
  }
  if (prompts == null) return const [];
  return [
    for (final (index, label, text) in promptChoices(l, prompts))
      if (disclosure.selected.contains(index) && text.trim().isNotEmpty)
        (label, text),
  ];
}

class CreatorDisclosureEditor extends StatelessWidget {
  const CreatorDisclosureEditor({
    super.key,
    required this.value,
    required this.prompts,
    required this.changed,
    this.readable = false,
    this.stickyUpscale = false,
  });

  final CreatorDisclosure value;
  final CreatorPrompts? prompts;
  final ValueChanged<CreatorDisclosure> changed;
  final bool readable, stickyUpscale;

  bool get _hasReadableMetadata => prompts != null || readable;

  void _change({
    CreatorMode? mode,
    bool? lock,
    bool? upscaled,
    Set<int>? selected,
    String? partialPrompt,
    String? partialNegativePrompt,
    List<CreatorPartialCharacter>? partialCharacters,
  }) {
    final nextMode = mode ?? value.mode;
    final nextUpscaled = stickyUpscale || (upscaled ?? value.upscaled);
    final nextLock = nextMode.exposes && (lock ?? value.lock);

    if (nextMode == CreatorMode.partial &&
        mode == CreatorMode.partial &&
        !value.hasCustomPartial &&
        partialPrompt == null &&
        partialNegativePrompt == null &&
        partialCharacters == null) {
      final p = prompts;
      if (p != null) {
        changed(
          CreatorDisclosure.partialFromPrompts(
            p,
            lock: nextLock,
            upscaled: nextUpscaled,
          ),
        );
        return;
      }
      changed(
        CreatorDisclosure(
          mode: CreatorMode.partial,
          lock: nextLock,
          upscaled: nextUpscaled,
          partialPrompt: '',
          partialNegativePrompt: '',
          partialCharacters: const [],
        ),
      );
      return;
    }

    changed(
      CreatorDisclosure(
        mode: nextMode,
        lock: nextLock,
        upscaled: nextUpscaled,
        selected: selected ?? value.selected,
        partialPrompt: partialPrompt ?? value.partialPrompt,
        partialNegativePrompt:
            partialNegativePrompt ?? value.partialNegativePrompt,
        partialCharacters: partialCharacters ?? value.partialCharacters,
      ),
    );
  }

  List<CreatorPartialCharacter> _effectiveCharacters() {
    if (value.partialCharacters != null) return value.partialCharacters!;
    final p = prompts;
    if (p == null) return const [];
    return [
      for (final slot in p.characterSlots)
        CreatorPartialCharacter(
          sourceIndex: slot.sourceIndex,
          prompt: '',
          negativePrompt: '',
        ),
    ];
  }

  void _updateCharacter(
    int sourceIndex, {
    String? prompt,
    String? negativePrompt,
  }) {
    final current = _effectiveCharacters().toList();
    final idx = current.indexWhere((c) => c.sourceIndex == sourceIndex);
    if (idx >= 0) {
      current[idx] = current[idx].copyWith(
        prompt: prompt,
        negativePrompt: negativePrompt,
      );
    } else {
      current.add(
        CreatorPartialCharacter(
          sourceIndex: sourceIndex,
          prompt: prompt ?? '',
          negativePrompt: negativePrompt ?? '',
        ),
      );
    }
    _change(
      partialPrompt: value.partialPrompt ?? '',
      partialNegativePrompt: value.partialNegativePrompt ?? '',
      partialCharacters: current,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final modes = _hasReadableMetadata
        ? const [
            CreatorMode.full,
            CreatorMode.partial,
            CreatorMode.hidden,
            CreatorMode.none,
          ]
        : const [CreatorMode.none, CreatorMode.hidden];
    final activeMode = modes.contains(value.mode) ? value.mode : modes.first;

    return SettingsCard(
      title: l.lfnCreatorMode,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _MetadataStatusBanner(readable: _hasReadableMetadata),
          const SizedBox(height: 12),
          CreatorTabs<CreatorMode>(
            labels: {for (final mode in modes) mode: modeText(l, mode)},
            value: activeMode,
            onChanged: (mode) => _change(mode: mode),
          ),
          const SizedBox(height: 8),
          if (activeMode == CreatorMode.full)
            Text(l.lfnCreatorFullWarn, style: theme.textTheme.bodySmall),
          if (activeMode == CreatorMode.partial) ...[
            if (prompts != null)
              _DetectedPartialEditor(
                prompts: prompts!,
                disclosure: value,
                onFillAll: () => changed(
                  CreatorDisclosure.partialFromPrompts(
                    prompts!,
                    lock: value.lock,
                    upscaled: stickyUpscale || value.upscaled,
                  ),
                ),
                onClearAll: () => _change(
                  partialPrompt: '',
                  partialNegativePrompt: '',
                  partialCharacters: const [],
                  selected: const {},
                ),
                onPromptChanged: (text) => _change(
                  partialPrompt: text,
                  partialNegativePrompt: value.partialNegativePrompt ?? '',
                  partialCharacters: _effectiveCharacters(),
                ),
                onNegativeChanged: (text) => _change(
                  partialPrompt: value.partialPrompt ?? '',
                  partialNegativePrompt: text,
                  partialCharacters: _effectiveCharacters(),
                ),
                onCharacterChanged: (sourceIndex, {prompt, negativePrompt}) =>
                    _updateCharacter(
                      sourceIndex,
                      prompt: prompt,
                      negativePrompt: negativePrompt,
                    ),
              )
            else if (readable)
              _ManualPartialEditor(
                disclosure: value,
                onPromptChanged: (text) => _change(
                  partialPrompt: text,
                  partialNegativePrompt: value.partialNegativePrompt ?? '',
                  partialCharacters: value.partialCharacters ?? const [],
                ),
                onNegativeChanged: (text) => _change(
                  partialPrompt: value.partialPrompt ?? '',
                  partialNegativePrompt: text,
                  partialCharacters: value.partialCharacters ?? const [],
                ),
                onCharactersChanged: (next) => _change(
                  partialPrompt: value.partialPrompt ?? '',
                  partialNegativePrompt: value.partialNegativePrompt ?? '',
                  partialCharacters: next,
                ),
              ),
          ],
          if (activeMode.exposes)
            ThemedCheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l.lfnCreatorLock),
              value: value.lock,
              onChanged: (yes) => _change(lock: yes),
            ),
          ThemedCheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l.lfnCreatorUpscaled),
            value: value.upscaled,
            enabled: !stickyUpscale,
            onChanged: (yes) => _change(upscaled: yes),
          ),
        ],
      ),
    );
  }
}

class _MetadataStatusBanner extends StatelessWidget {
  const _MetadataStatusBanner({required this.readable});
  final bool readable;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: controlSurfaceColor(theme.colorScheme),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            readable ? Icons.check_circle_outline : Icons.info_outline,
            size: 18,
            color: readable ? colors.primary : colors.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              readable
                  ? l.lfnCreatorMetadataReadable
                  : l.lfnCreatorMetadataMissing,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DetectedPartialEditor extends StatelessWidget {
  const _DetectedPartialEditor({
    required this.prompts,
    required this.disclosure,
    required this.onFillAll,
    required this.onClearAll,
    required this.onPromptChanged,
    required this.onNegativeChanged,
    required this.onCharacterChanged,
  });

  final CreatorPrompts prompts;
  final CreatorDisclosure disclosure;
  final VoidCallback onFillAll;
  final VoidCallback onClearAll;
  final ValueChanged<String> onPromptChanged;
  final ValueChanged<String> onNegativeChanged;
  final void Function(int sourceIndex, {String? prompt, String? negativePrompt})
  onCharacterChanged;

  String _characterText(int sourceIndex, {required bool negative}) {
    final characters = disclosure.partialCharacters;
    if (characters != null) {
      final hit = characters
          .where((c) => c.sourceIndex == sourceIndex)
          .firstOrNull;
      if (hit != null) return negative ? hit.negativePrompt : hit.prompt;
      return '';
    }
    return '';
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final promptValue = disclosure.partialPrompt ?? '';
    final negativeValue = disclosure.partialNegativePrompt ?? '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l.lfnCreatorPartialHint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            TextButton.icon(
              onPressed: onFillAll,
              icon: const Icon(Icons.select_all, size: 18),
              label: Text(l.lfnCreatorPartialFillAll),
            ),
            TextButton.icon(
              onPressed: onClearAll,
              icon: const Icon(Icons.clear_all, size: 18),
              label: Text(l.lfnCreatorPartialClearAll),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (prompts.main.prompt.trim().isNotEmpty)
          _PartialPromptBlock(
            key: const ValueKey('creator-partial-main-positive'),
            label: l.prompt_positivePrompt,
            original: prompts.main.prompt,
            value: promptValue,
            onChanged: onPromptChanged,
          ),
        if (prompts.main.negative.trim().isNotEmpty)
          _PartialPromptBlock(
            key: const ValueKey('creator-partial-main-negative'),
            label: l.prompt_negativePrompt,
            original: prompts.main.negative,
            value: negativeValue,
            onChanged: onNegativeChanged,
          ),
        for (final slot in prompts.characterSlots) ...[
          if (slot.prompt.trim().isNotEmpty)
            _PartialPromptBlock(
              key: ValueKey('creator-partial-char-${slot.sourceIndex}-pos'),
              label: l.drop_characterPositivePrompt(slot.sourceIndex + 1),
              original: slot.prompt,
              value: _characterText(slot.sourceIndex, negative: false),
              onChanged: (text) =>
                  onCharacterChanged(slot.sourceIndex, prompt: text),
            ),
          if (slot.negative.trim().isNotEmpty)
            _PartialPromptBlock(
              key: ValueKey('creator-partial-char-${slot.sourceIndex}-neg'),
              label: l.drop_characterNegativePrompt(slot.sourceIndex + 1),
              original: slot.negative,
              value: _characterText(slot.sourceIndex, negative: true),
              onChanged: (text) =>
                  onCharacterChanged(slot.sourceIndex, negativePrompt: text),
            ),
        ],
      ],
    );
  }
}

class _PartialPromptBlock extends StatefulWidget {
  const _PartialPromptBlock({
    super.key,
    required this.label,
    required this.original,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String original;
  final String value;
  final ValueChanged<String> onChanged;

  @override
  State<_PartialPromptBlock> createState() => _PartialPromptBlockState();
}

class _PartialPromptBlockState extends State<_PartialPromptBlock> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.value,
  );
  late List<String> _segments = extractSelectablePromptSegments(
    widget.original,
  );

  @override
  void didUpdateWidget(covariant _PartialPromptBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.original != widget.original) {
      _segments = extractSelectablePromptSegments(widget.original);
    }
    if (widget.value != _controller.text) {
      _controller.value = TextEditingValue(
        text: widget.value,
        selection: TextSelection.collapsed(offset: widget.value.length),
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  List<bool> _selectedFlags(String currentText) {
    final currentSegments = extractSelectablePromptSegments(currentText);
    final counts = <String, int>{};
    for (final seg in currentSegments) {
      counts[seg] = (counts[seg] ?? 0) + 1;
    }
    final flags = <bool>[];
    for (final seg in _segments) {
      final left = counts[seg] ?? 0;
      if (left > 0) {
        counts[seg] = left - 1;
        flags.add(true);
      } else {
        flags.add(false);
      }
    }
    return flags;
  }

  void _toggleSegment(int index, List<bool> currentFlags) {
    final nextFlags = List<bool>.of(currentFlags);
    nextFlags[index] = !nextFlags[index];
    final joined = [
      for (var i = 0; i < _segments.length; i++)
        if (nextFlags[i]) _segments[i],
    ].join(', ');
    widget.onChanged(joined);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final included = widget.value.trim().isNotEmpty;
    final subsetError = validatePromptSubset(widget.original, widget.value);
    final showChips = _segments.length >= 2 && _segments.length <= 60;
    final flags = showChips ? _selectedFlags(widget.value) : const <bool>[];

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: controlSurfaceColor(theme.colorScheme),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Checkbox(
                    value: included,
                    onChanged: (yes) =>
                        widget.onChanged(yes == true ? widget.original : ''),
                  ),
                  Flexible(
                    child: Text(
                      widget.label,
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                ],
              ),
              if (widget.value != widget.original)
                TextButton(
                  onPressed: () => widget.onChanged(widget.original),
                  child: Text(l.lfnCreatorPartialRestore),
                ),
            ],
          ),
          if (showChips) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var i = 0; i < _segments.length; i++)
                  FilterChip(
                    label: Text(
                      _segments[i],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    selected: flags[i],
                    onSelected: (_) => _toggleSegment(i, flags),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            controller: _controller,
            minLines: 2,
            maxLines: 6,
            maxLength: 20000,
            decoration: InputDecoration(
              isDense: true,
              counterText: '',
              errorMaxLines: 3,
              errorText: subsetError == null
                  ? null
                  : '${l.lfnCreatorPartialSubsetError}: $subsetError',
            ),
            onChanged: widget.onChanged,
          ),
        ],
      ),
    );
  }
}

class _ManualPartialEditor extends StatefulWidget {
  const _ManualPartialEditor({
    required this.disclosure,
    required this.onPromptChanged,
    required this.onNegativeChanged,
    required this.onCharactersChanged,
  });

  final CreatorDisclosure disclosure;
  final ValueChanged<String> onPromptChanged;
  final ValueChanged<String> onNegativeChanged;
  final ValueChanged<List<CreatorPartialCharacter>> onCharactersChanged;

  @override
  State<_ManualPartialEditor> createState() => _ManualPartialEditorState();
}

class _ManualPartialEditorState extends State<_ManualPartialEditor> {
  late final TextEditingController _prompt = TextEditingController(
    text: widget.disclosure.partialPrompt ?? '',
  );
  late final TextEditingController _negative = TextEditingController(
    text: widget.disclosure.partialNegativePrompt ?? '',
  );

  @override
  void didUpdateWidget(covariant _ManualPartialEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextPrompt = widget.disclosure.partialPrompt ?? '';
    if (nextPrompt != _prompt.text) {
      _prompt.value = TextEditingValue(
        text: nextPrompt,
        selection: TextSelection.collapsed(offset: nextPrompt.length),
      );
    }
    final nextNeg = widget.disclosure.partialNegativePrompt ?? '';
    if (nextNeg != _negative.text) {
      _negative.value = TextEditingValue(
        text: nextNeg,
        selection: TextSelection.collapsed(offset: nextNeg.length),
      );
    }
  }

  @override
  void dispose() {
    _prompt.dispose();
    _negative.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final characters =
        widget.disclosure.partialCharacters ??
        const <CreatorPartialCharacter>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l.lfnCreatorPartialManualHint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Text(l.prompt_positivePrompt, style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        TextField(
          controller: _prompt,
          minLines: 2,
          maxLines: 6,
          maxLength: 20000,
          decoration: const InputDecoration(isDense: true, counterText: ''),
          onChanged: widget.onPromptChanged,
        ),
        const SizedBox(height: 12),
        Text(l.prompt_negativePrompt, style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        TextField(
          controller: _negative,
          minLines: 2,
          maxLines: 5,
          maxLength: 20000,
          decoration: const InputDecoration(isDense: true, counterText: ''),
          onChanged: widget.onNegativeChanged,
        ),
        const SizedBox(height: 12),
        for (var i = 0; i < characters.length; i++)
          _ManualCharacterCard(
            key: ValueKey('creator-manual-char-$i-${characters[i].sourceIndex}'),
            character: characters[i],
            usedIndexes: {
              for (var j = 0; j < characters.length; j++)
                if (j != i) characters[j].sourceIndex,
            },
            onChanged: (updated) {
              final next = characters.toList()..[i] = updated;
              widget.onCharactersChanged(next);
            },
            onRemove: () {
              final next = characters.toList()..removeAt(i);
              widget.onCharactersChanged(next);
            },
          ),
        if (characters.length < 6)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () {
                final used = {for (final c in characters) c.sourceIndex};
                final nextIndex = List.generate(
                  6,
                  (n) => n,
                ).firstWhere((n) => !used.contains(n), orElse: () => 0);
                widget.onCharactersChanged([
                  ...characters,
                  CreatorPartialCharacter(sourceIndex: nextIndex),
                ]);
              },
              icon: const Icon(Icons.add, size: 18),
              label: Text(l.lfnCreatorPartialAddCharacter),
            ),
          ),
      ],
    );
  }
}

class _ManualCharacterCard extends StatelessWidget {
  const _ManualCharacterCard({
    super.key,
    required this.character,
    required this.usedIndexes,
    required this.onChanged,
    required this.onRemove,
  });

  final CreatorPartialCharacter character;
  final Set<int> usedIndexes;
  final ValueChanged<CreatorPartialCharacter> onChanged;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: controlSurfaceColor(theme.colorScheme),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              DropdownButton<int>(
                value: character.sourceIndex,
                onChanged: (next) {
                  if (next != null) {
                    onChanged(character.copyWith(sourceIndex: next));
                  }
                },
                items: [
                  for (var n = 0; n < 6; n++)
                    if (n == character.sourceIndex || !usedIndexes.contains(n))
                      DropdownMenuItem(
                        value: n,
                        child: Text(
                          '${l.lfnCreatorPartialSourceRole} ${n + 1}',
                        ),
                      ),
                ],
              ),
              TextButton(onPressed: onRemove, child: Text(l.common_delete)),
            ],
          ),
          const SizedBox(height: 6),
          TextFormField(
            initialValue: character.prompt,
            minLines: 2,
            maxLines: 4,
            maxLength: 20000,
            decoration: InputDecoration(
              isDense: true,
              counterText: '',
              labelText: l.drop_characterPositivePrompt(
                character.sourceIndex + 1,
              ),
            ),
            onChanged: (text) => onChanged(character.copyWith(prompt: text)),
          ),
          const SizedBox(height: 8),
          TextFormField(
            initialValue: character.negativePrompt,
            minLines: 2,
            maxLines: 4,
            maxLength: 20000,
            decoration: InputDecoration(
              isDense: true,
              counterText: '',
              labelText: l.drop_characterNegativePrompt(
                character.sourceIndex + 1,
              ),
            ),
            onChanged: (text) =>
                onChanged(character.copyWith(negativePrompt: text)),
          ),
        ],
      ),
    );
  }
}
