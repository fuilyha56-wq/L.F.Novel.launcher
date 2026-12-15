import 'package:flutter/material.dart';
import 'package:nai_launcher/core/utils/localization_extension.dart';
import 'package:nai_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';

import '../../widgets/common/themed_checkbox.dart';
import '../settings/widgets/settings_card.dart';
import 'creator_controls.dart';

Iterable<(int, String, String)> promptChoices(
  AppLocalizations l,
  CreatorPrompts prompts,
) sync* {
  yield (0, l.prompt_positivePrompt, prompts.main.prompt);
  yield (1, l.prompt_negativePrompt, prompts.main.negative);
  for (final (index, role) in prompts.characters.indexed) {
    yield (
      2 + index * 2,
      l.drop_characterPositivePrompt(index + 1),
      role.prompt,
    );
    yield (
      3 + index * 2,
      l.drop_characterNegativePrompt(index + 1),
      role.negative,
    );
  }
}

class CreatorDisclosureEditor extends StatelessWidget {
  const CreatorDisclosureEditor({
    super.key,
    required this.value,
    required this.prompts,
    required this.changed,
    this.signed = false,
    this.readable = false,
    this.stickyUpscale = false,
  });
  final CreatorDisclosure value;
  final CreatorPrompts? prompts;
  final ValueChanged<CreatorDisclosure> changed;
  final bool signed, readable, stickyUpscale;

  void _change({
    CreatorMode? mode,
    bool? lock,
    bool? upscaled,
    Set<int>? selected,
  }) {
    final next = mode ?? value.mode;
    changed(
      CreatorDisclosure(
        mode: next,
        lock: !signed && next.exposes && (lock ?? value.lock),
        upscaled: stickyUpscale || (upscaled ?? value.upscaled),
        selected: selected ?? value.selected,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final modes = [
      if (!signed) ...[CreatorMode.hidden, CreatorMode.none],
      if (prompts != null && !signed) CreatorMode.partial,
      if (prompts != null || readable || signed) CreatorMode.full,
    ];
    return SettingsCard(
      title: l.lfnCreatorMode,
      description: signed ? l.lfnCreatorSigned : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CreatorTabs<CreatorMode>(
            labels: {for (final mode in modes) mode: modeText(l, mode)},
            value: value.mode,
            onChanged: (mode) => _change(mode: mode),
          ),
          if (value.mode == CreatorMode.full) Text(l.lfnCreatorFullWarn),
          if (value.mode == CreatorMode.partial && prompts != null)
            for (final (index, label, text) in promptChoices(l, prompts!))
              if (text.trim().isNotEmpty)
                ThemedCheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(label),
                  subtitle: Text(text),
                  value: value.selected.contains(index),
                  onChanged: (yes) {
                    final selected = value.selected.toSet();
                    if (yes == true) {
                      selected.add(index);
                    } else {
                      selected.remove(index);
                    }
                    _change(selected: selected);
                  },
                ),
          if (value.mode.exposes && !signed)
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
