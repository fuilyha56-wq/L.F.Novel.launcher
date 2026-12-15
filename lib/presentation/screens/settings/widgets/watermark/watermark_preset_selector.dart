import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/models/watermark/watermark_library.dart';
import '../../../../../data/models/watermark/watermark_preset.dart';
import '../../../../providers/watermark_settings_provider.dart';
import '../../../../widgets/common/lfn_select.dart';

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
    final l10n = context.l10n;
    final title = active ? l10n.lfnPresetsActive : l10n.lfnPresetsTitle;
    String label(WatermarkPreset preset) {
      final name = watermarkPresetLabel(context, preset);
      return dirty && preset.id == selected ? '* $name' : name;
    }

    final name = label(library.byId(selected));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        LfnSelect<String>(
          key: const ValueKey('watermark-preset-select'),
          selected: selected,
          selectedLabel: name,
          tooltip: '$title · $name',
          expandLabel: true,
          onChanged: onChanged,
          options: {
            for (final preset in library.presets)
              preset.id: [
                label(preset),
                if (preset.id == library.activeId) l10n.lfnPresetsActive,
                if (preset.id == library.defaultId &&
                    watermarkPresetLabel(context, preset) !=
                        l10n.common_default)
                  l10n.common_default,
              ].join(' · '),
          },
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
