import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/models/watermark/watermark_library.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../providers/watermark_settings_provider.dart';
import '../../themes/core/layered_surface_style.dart';
import '../settings/widgets/settings_card.dart';
import '../settings/widgets/watermark/watermark_preset_selector.dart';
import 'watermark_draft.dart';

class WatermarkPresetPanel extends ConsumerStatefulWidget {
  const WatermarkPresetPanel({super.key, required this.draft});
  final WatermarkDraft draft;
  @override
  ConsumerState<WatermarkPresetPanel> createState() =>
      _WatermarkPresetPanelState();
}

class _WatermarkPresetPanelState extends ConsumerState<WatermarkPresetPanel>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  WatermarkDraft get draft => widget.draft;
  bool _busy = false;

  Future<bool> _commit(WatermarkLibraryV2 library, String id) async {
    if (_busy || !mounted) return false;
    final before = draft.preset;
    setState(() => _busy = true);
    try {
      await ref.read(watermarkSettingsProvider.notifier).saveLibrary(library);
      if (!mounted) return false;
      if (draft.preset == before ||
          !library.presets.any((p) => p.id == draft.preset.id)) {
        if (identical(library.byId(id), draft.preset)) {
          // Saving the same draft keeps its undo history and asset leases.
          draft.rebase(library);
        } else {
          draft.switchTo(library, id);
        }
        return true;
      }
      // A later keystroke must survive a slow disk write. Abort a requested
      // switch instead of discarding that subsequent edit.
      draft.rebase(library);
      return false;
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(context.l10n.lfnPresetsError)));
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _save({bool apply = false, bool setDefault = false}) => _commit(
    draft.library.save(draft.preset, apply: apply, setDefault: setDefault),
    draft.preset.id,
  );

  Future<bool> _canSwitch() async {
    if (!draft.dirty) return true;
    final choice = await _confirm(
      context,
      context.l10n.lfnPresetsDirty,
      discard: true,
    );
    if (!mounted || choice == null) return false;
    if (!choice) return true;
    return _save();
  }

  Future<void> _select(String id) async {
    if (await _canSwitch() && mounted) draft.switchTo(draft.library, id);
  }

  Future<void> _name({
    bool rename = false,
    bool fromDefault = false,
    bool copySaved = false,
  }) async {
    if ((fromDefault || copySaved) && !await _canSwitch()) return;
    if (!mounted) return;
    final l10n = context.l10n;
    final name = await AdaptivePresenter.showForm<String>(
      context: context,
      dialogWidth: 420,
      headerScrollsWithContent: true,
      title: rename
          ? l10n.common_rename
          : fromDefault
          ? l10n.lfnPresetsNew
          : copySaved
          ? l10n.lfnPresetsDuplicate
          : l10n.lfnPresetsSaveAs,
      builder: (panel, controller) =>
          _NameForm(controller: controller, draft: draft, rename: rename),
    );
    if (!mounted || name == null) return;
    final source = fromDefault
        ? draft.library.template
        : copySaved
        ? draft.library.byId(draft.preset.id)
        : draft.preset;
    final next = rename ? source.copyWith(name: name) : source.duplicate(name);
    await _commit(draft.library.save(next), next.id);
  }

  Future<void> _delete() async {
    final library = draft.library;
    final message = library.presets.length == 1
        ? context.l10n.lfnPresetsResetLast
        : context.l10n.common_deleteItemConfirm(
            watermarkPresetLabel(context, draft.preset),
          );
    if (await _confirm(context, message) != true || !mounted) return;
    final next = library.remove(draft.preset.id);
    await _commit(next, next.activeId);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = context.l10n;
    final library = draft.library;
    return SettingsCard(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            WatermarkPresetSelector(
              library: library,
              selected: draft.preset.id,
              dirty: draft.dirty,
              onChanged: _busy ? null : _select,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                FilledButton.tonal(
                  onPressed: _busy ? null : () => _save(apply: true),
                  child: Text(l10n.common_apply),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _save(),
                  child: Text(l10n.lfnPresetsSave),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _save(setDefault: true),
                  child: Text(l10n.watermark_setDefault),
                ),
              ],
            ),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => _name(fromDefault: true),
                  child: Text(l10n.lfnPresetsNew),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _name(),
                  child: Text(l10n.lfnPresetsSaveAs),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _name(rename: true),
                  child: Text(l10n.common_rename),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _name(copySaved: true),
                  child: Text(l10n.lfnPresetsDuplicate),
                ),
                TextButton(
                  onPressed: _busy ? null : _delete,
                  child: Text(
                    library.presets.length == 1
                        ? l10n.common_reset
                        : l10n.common_delete,
                  ),
                ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.settings_watermarkLayoutByOrientation),
              value: draft.preset.rememberLayoutsByOrientation,
              onChanged: _busy
                  ? null
                  : (value) => draft.change(
                      draft.preset.copyWith(
                        rememberLayoutsByOrientation: value,
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<bool?> _confirm(
  BuildContext context,
  String message, {
  bool discard = false,
}) => AdaptivePresenter.showForm<bool>(
  context: context,
  dialogWidth: 420,
  title: context.l10n.lfnPresetsTitle,
  headerScrollsWithContent: true,
  builder: (panel, controller) => ContentSizedAdaptiveForm(
    scrollController: controller,
    padding: const EdgeInsets.all(16),
    content: [
      Text(message),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          TextButton(
            onPressed: () => Navigator.of(panel).pop(),
            child: Text(panel.l10n.common_cancel),
          ),
          if (discard)
            TextButton(
              onPressed: () => Navigator.of(panel).pop(false),
              child: Text(panel.l10n.lfnPresetsDiscard),
            ),
          FilledButton(
            onPressed: () => Navigator.of(panel).pop(true),
            child: Text(
              discard ? panel.l10n.common_save : panel.l10n.common_confirm,
            ),
          ),
        ],
      ),
    ],
  ),
);

class _NameForm extends StatefulWidget {
  const _NameForm({
    required this.controller,
    required this.draft,
    required this.rename,
  });
  final ScrollController controller;
  final WatermarkDraft draft;
  final bool rename;
  @override
  State<_NameForm> createState() => _NameFormState();
}

class _NameFormState extends State<_NameForm> {
  late String _name = widget.rename ? widget.draft.preset.name : '';
  bool _invalid = false;
  void _submit() {
    final except = widget.rename ? widget.draft.preset.id : null;
    final library = widget.draft.library;
    if (!library.acceptsName(_name, exceptId: except) ||
        library.presets.any(
          (p) =>
              p.id != except &&
              watermarkPresetLabel(context, p).toLowerCase() ==
                  _name.trim().toLowerCase(),
        )) {
      setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop(_name.trim());
  }

  @override
  Widget build(BuildContext context) => ContentSizedAdaptiveForm(
    scrollController: widget.controller,
    padding: const EdgeInsets.all(16),
    content: [
      TextFormField(
        autofocus: true,
        initialValue: _name,
        onChanged: (value) => _name = value,
        onFieldSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          filled: true,
          fillColor: controlSurfaceColor(Theme.of(context).colorScheme),
          border: InputBorder.none,
          labelText: context.l10n.lfnPresetsName,
          errorText: _invalid ? context.l10n.lfnPresetsInvalidName : null,
          errorMaxLines: 4,
        ),
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        alignment: WrapAlignment.end,
        children: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(context.l10n.common_cancel),
          ),
          FilledButton(
            onPressed: _submit,
            child: Text(context.l10n.common_confirm),
          ),
        ],
      ),
    ],
  );
}
