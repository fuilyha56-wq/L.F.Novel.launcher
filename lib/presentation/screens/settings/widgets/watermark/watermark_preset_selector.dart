import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/models/watermark/watermark_library.dart';
import '../../../../../data/models/watermark/watermark_preset.dart';
import '../../../../providers/watermark_settings_provider.dart';
import '../../../../themes/core/layered_surface_style.dart';

String watermarkPresetLabel(BuildContext context, WatermarkPreset preset) =>
    preset.id == 'v1' && preset.name == 'Default'
    ? context.l10n.common_default
    : preset.name;

class WatermarkPresetSelector extends StatelessWidget {
  const WatermarkPresetSelector({
    super.key,
    required this.library,
    required this.selected,
    required this.onChanged,
    this.dirty = false,
    this.active = false,
  });
  final WatermarkLibraryV2 library;
  final String selected;
  final bool dirty;
  final bool active;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          active ? l10n.lfnPresetsActive : l10n.lfnPresetsTitle,
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: 4),
        Material(
          color: controlSurfaceColor(theme.colorScheme),
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                isExpanded: true,
                itemHeight: null,
                value: selected,
                onChanged: onChanged == null
                    ? null
                    : (id) {
                        if (id != null && id != selected) onChanged!(id);
                      },
                items: [
                  for (final p in library.presets)
                    DropdownMenuItem(
                      value: p.id,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          children: [
                            if (p.id == library.activeId)
                              Icon(
                                Icons.check,
                                semanticLabel: l10n.lfnPresetsActive,
                              ),
                            if (p.id == library.defaultId)
                              Icon(
                                Icons.bookmark_border,
                                semanticLabel: l10n.common_default,
                              ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                '${watermarkPresetLabel(context, p)}${dirty && selected == p.id ? ' *' : ''}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class WatermarkPresetSettings extends ConsumerWidget {
  const WatermarkPresetSettings({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(watermarkSettingsProvider);
    final library =
        state.library ?? WatermarkLibraryV2.migrate(state.configuration);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          WatermarkPresetSelector(
            library: library,
            selected: library.activeId,
            active: true,
            onChanged: state.loadIssue == null
                ? (id) async {
                    try {
                      await ref
                          .read(watermarkSettingsProvider.notifier)
                          .saveLibrary(
                            library.save(library.byId(id), apply: true),
                          );
                    } on Object {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(context.l10n.lfnPresetsError)),
                        );
                      }
                    }
                  }
                : null,
          ),
          const SizedBox(height: 8),
          Text(
            context.l10n.lfnPresetsLocal,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
