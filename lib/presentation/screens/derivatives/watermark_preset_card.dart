import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/models/watermark/watermark_library.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../providers/watermark_settings_provider.dart';
import '../../themes/core/layered_surface_style.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/menu_action_label.dart';
import '../../widgets/common/themed_confirm_dialog.dart';
import '../settings/widgets/watermark/watermark_preset_selector.dart';
import 'derivative_editor_session.dart';
import 'derivative_panel_controls.dart';

/// 水印预设选择与管理（统一集成于水印与打码面板内）。
class WatermarkPresetCard extends ConsumerStatefulWidget {
  const WatermarkPresetCard({
    super.key,
    required this.session,
    this.onLibrarySaved,
  });

  final DerivativeEditorSession session;
  final ValueChanged<WatermarkLibraryV2>? onLibrarySaved;

  @override
  ConsumerState<WatermarkPresetCard> createState() =>
      _WatermarkPresetCardState();
}

class _WatermarkPresetCardState extends ConsumerState<WatermarkPresetCard> {
  bool _busy = false;

  DerivativeEditorSession get _session => widget.session;

  Future<bool> _commit(WatermarkLibraryV2 library, String targetId) async {
    if (_busy || !mounted) return false;
    final before = _session.watermarkPreset;
    final notifier = ref.read(watermarkSettingsProvider.notifier);
    final assets = ref.read(watermarkAssetsProvider);
    final lease = assets.retain(library.assetIds);
    setState(() => _busy = true);
    try {
      await notifier.saveLibrary(library);
      widget.onLibrarySaved?.call(library);
      if (!mounted) return true;
      if (_session.watermarkPreset == before ||
          !library.presets.any((p) => p.id == _session.watermarkPreset.id)) {
        if (identical(library.byId(targetId), _session.watermarkPreset)) {
          _session.rebaseLibrary(library);
        } else {
          _session.switchPreset(library, targetId);
        }
        return true;
      }
      // 写盘较慢时若用户继续编辑了文字，不丢弃后续编辑。
      _session.rebaseLibrary(library);
      return false;
    } on Object {
      if (mounted) {
        AppToast.error(context, context.l10n.lfnPresetsError);
      }
      return false;
    } finally {
      await lease.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _save({bool apply = false, bool setDefault = false}) => _commit(
    _session.library.save(
      _session.watermarkPreset,
      apply: apply,
      setDefault: setDefault,
    ),
    _session.watermarkPreset.id,
  );

  Future<bool> _canSwitch() async {
    if (!_session.isPresetDirty) return true;
    final choice = await _confirmSwitch(context);
    if (!mounted || choice == null) return false;
    if (!choice) return true;
    return _save();
  }

  Future<void> _select(String id) async {
    if (id == _session.watermarkPreset.id) return;
    if (await _canSwitch() && mounted) {
      _session.switchPreset(_session.library, id);
    }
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
      builder: (panel, controller) => _NameForm(
        controller: controller,
        library: _session.library,
        currentPresetId: _session.watermarkPreset.id,
        currentPresetName: _session.watermarkPreset.name,
        rename: rename,
      ),
    );
    if (!mounted || name == null) return;
    final source = fromDefault
        ? _session.library.template
        : copySaved
        ? _session.library.byId(_session.watermarkPreset.id)
        : _session.watermarkPreset;
    final next = rename ? source.copyWith(name: name) : source.duplicate(name);
    await _commit(_session.library.save(next), next.id);
  }

  Future<void> _delete() async {
    final library = _session.library;
    final preset = _session.watermarkPreset;
    final last = library.presets.length == 1;
    final l10n = context.l10n;
    final confirmed = await ThemedConfirmDialog.show(
      context: context,
      title: l10n.lfnPresetsTitle,
      content: last
          ? l10n.lfnPresetsResetLast
          : l10n.common_deleteItemConfirm(
              watermarkPresetLabel(context, preset),
            ),
      confirmText: last ? l10n.common_reset : l10n.common_delete,
      icon: last ? Icons.restart_alt : Icons.delete_outline,
      type: ThemedConfirmDialogType.danger,
    );
    if (!mounted ||
        !confirmed ||
        _session.watermarkPreset != preset ||
        _session.library != library) {
      return;
    }
    final next = library.remove(preset.id);
    await _commit(next, next.activeId);
  }

  void _manage(_PresetCommand command) {
    if (_busy) return;
    switch (command) {
      case _PresetCommand.saveAs:
        _name();
      case _PresetCommand.rename:
        _name(rename: true);
      case _PresetCommand.duplicate:
        _name(copySaved: true);
      case _PresetCommand.setDefault:
        _save(setDefault: true);
      case _PresetCommand.fromDefault:
        _name(fromDefault: true);
      case _PresetCommand.remove:
        _delete();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final library = _session.library;
    return DerivativePanelCard(
      children: [
        WatermarkPresetSelector(
          library: library,
          selected: _session.watermarkPreset.id,
          dirty: _session.isPresetDirty,
          onChanged: _busy ? null : _select,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton(
              key: const ValueKey('watermark-preset-apply'),
              onPressed: _busy ? null : () => _save(apply: true),
              child: Text(l10n.common_apply, textAlign: TextAlign.center),
            ),
            FilledButton.tonal(
              key: const ValueKey('watermark-preset-save'),
              onPressed: _busy ? null : () => _save(),
              child: Text(l10n.lfnPresetsSave, textAlign: TextAlign.center),
            ),
            _PresetMenu(
              last: library.presets.length == 1,
              onSelected: _busy ? null : _manage,
            ),
          ],
        ),
      ],
    );
  }
}

enum _PresetCommand {
  saveAs,
  rename,
  duplicate,
  setDefault,
  fromDefault,
  remove,
}

class _PresetMenu extends StatelessWidget {
  const _PresetMenu({required this.last, required this.onSelected});

  final bool last;
  final ValueChanged<_PresetCommand>? onSelected;

  PopupMenuItem<_PresetCommand> _item(
    _PresetCommand command,
    IconData icon,
    String label,
  ) => PopupMenuItem<_PresetCommand>(
    key: ValueKey('watermark-preset-${command.name}'),
    value: command,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: MenuActionLabel(
        leading: Icon(icon),
        label: label,
        destructive: command == _PresetCommand.remove,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    return PopupMenuButton<_PresetCommand>(
      key: const ValueKey('watermark-preset-manage'),
      tooltip: l.lfnPresetsManageMenu,
      enabled: onSelected != null,
      onSelected: onSelected,
      position: PopupMenuPosition.under,
      color: overlaySurfaceColor(theme.colorScheme),
      itemBuilder: (_) => [
        _item(
          _PresetCommand.saveAs,
          Icons.save_as_outlined,
          l.lfnPresetsSaveAs,
        ),
        _item(_PresetCommand.rename, Icons.edit_outlined, l.common_rename),
        _item(_PresetCommand.duplicate, Icons.copy, l.lfnPresetsDuplicate),
        const PopupMenuDivider(),
        _item(
          _PresetCommand.setDefault,
          Icons.bookmark_border,
          l.watermark_setDefault,
        ),
        _item(_PresetCommand.fromDefault, Icons.add, l.lfnPresetsNew),
        const PopupMenuDivider(),
        _item(
          _PresetCommand.remove,
          last ? Icons.restart_alt : Icons.delete_outline,
          last ? l.common_reset : l.common_delete,
        ),
      ],
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
        child: MenuActionLabel(
          label: l.lfnPresetsManageMenu,
          leading: const Icon(Icons.more_horiz),
          trailing: const Icon(Icons.arrow_drop_down, size: 16),
          color: onSelected == null
              ? theme.disabledColor
              : theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

Future<bool?> _confirmSwitch(BuildContext context) =>
    AdaptivePresenter.showForm<bool>(
      context: context,
      dialogWidth: 420,
      title: context.l10n.lfnPresetsTitle,
      headerScrollsWithContent: true,
      builder: (panel, controller) => ContentSizedAdaptiveForm(
        scrollController: controller,
        padding: const EdgeInsets.all(16),
        content: [
          Text(panel.l10n.lfnPresetsDirty),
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
              TextButton(
                onPressed: () => Navigator.of(panel).pop(false),
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(panel).colorScheme.error,
                ),
                child: Text(panel.l10n.lfnPresetsDiscard),
              ),
              FilledButton(
                onPressed: () => Navigator.of(panel).pop(true),
                child: Text(panel.l10n.common_save),
              ),
            ],
          ),
        ],
      ),
    );

class _NameForm extends StatefulWidget {
  const _NameForm({
    required this.controller,
    required this.library,
    required this.currentPresetId,
    required this.currentPresetName,
    required this.rename,
  });

  final ScrollController controller;
  final WatermarkLibraryV2 library;
  final String currentPresetId;
  final String currentPresetName;
  final bool rename;

  @override
  State<_NameForm> createState() => _NameFormState();
}

class _NameFormState extends State<_NameForm> {
  late String _name = widget.rename ? widget.currentPresetName : '';
  bool _invalid = false;

  void _submit() {
    final except = widget.rename ? widget.currentPresetId : null;
    final library = widget.library;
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
