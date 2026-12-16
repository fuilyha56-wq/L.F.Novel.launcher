import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/agent/memory/agent_memory.dart';
import 'package:lfn_launcher/core/agent/memory/agent_memory_store.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/presentation/adaptive/adaptive_presenter.dart';
import 'package:lfn_launcher/presentation/adaptive/content_sized_adaptive_form.dart';
import 'package:lfn_launcher/presentation/agent_settings/providers/agent_settings_provider.dart';
import 'package:lfn_launcher/presentation/widgets/common/app_toast.dart';
import 'package:lfn_launcher/presentation/widgets/common/safe_dropdown.dart';
import 'package:lfn_launcher/presentation/widgets/common/themed_input.dart';
import '../../widgets/settings_card.dart';

class MemoryManagementPanel extends ConsumerStatefulWidget {
  const MemoryManagementPanel({
    super.key,
    this.panelSelector,
    required this.memoryEnabled,
    required this.onMemoryEnabledChanged,
  });

  final Widget? panelSelector;
  final bool memoryEnabled;
  final ValueChanged<bool> onMemoryEnabledChanged;

  @override
  ConsumerState<MemoryManagementPanel> createState() =>
      _MemoryManagementPanelState();
}

class _MemoryManagementPanelState extends ConsumerState<MemoryManagementPanel> {
  final _searchController = TextEditingController();
  AgentMemoryStore? _store;
  List<AgentMemory> _memories = const [];
  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMemories());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<AgentMemoryStore> _ensureStore() async =>
      _store ??= await ref.read(agentSettingsProvider.notifier).resolveMemoryStore();

  Future<void> _loadMemories() async {
    try {
      final store = await _ensureStore();
      final items = await store.list();
      if (!mounted) return;
      setState(() {
        _memories = items;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _loading = false);
      AppToast.error(
        context,
        context.l10n.agentSettings_operationFailed(error.toString()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final filtered = query.isEmpty
        ? _memories
        : _memories
              .where(
                (entry) =>
                    entry.key.toLowerCase().contains(query) ||
                    entry.content.toLowerCase().contains(query) ||
                    entry.kind.name.toLowerCase().contains(query),
              )
              .toList(growable: false);

    return SettingsCard(
      navigation: widget.panelSelector,
      title: context.l10n.agentSettings_memoryTitle,
      icon: Icons.memory_outlined,
      trailing: Wrap(
        spacing: 4,
        children: [
          IconButton(
            tooltip: context.l10n.agentSettings_memoryAdd,
            onPressed: _busy ? null : () => _editMemory(),
            icon: const Icon(Icons.add),
          ),
          IconButton(
            tooltip: context.l10n.agentSettings_reloadSkills,
            onPressed: _busy ? null : _loadMemories,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            key: const ValueKey('agent-memory-enabled-switch'),
            contentPadding: EdgeInsets.zero,
            value: widget.memoryEnabled,
            title: Text(context.l10n.agentSettings_memoryEnabled),
            onChanged: widget.onMemoryEnabledChanged,
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _searchController,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: context.l10n.agentSettings_memorySearchHint,
            ),
          ),
          const SizedBox(height: 12),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (filtered.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: Center(
                child: Text(context.l10n.agentSettings_memoryEmpty),
              ),
            )
          else
            SizedBox(
              height: _boundedListHeight(filtered.length),
              child: ListView.builder(
                key: const ValueKey('agent-memories-list'),
                itemCount: filtered.length,
                itemBuilder: (context, index) =>
                    _buildMemoryTile(context, filtered[index]),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMemoryTile(BuildContext context, AgentMemory entry) {
    final theme = Theme.of(context);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Row(
        children: [
          Expanded(
            child: Text(
              entry.key,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _kindLabel(context, entry.kind),
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      subtitle: Text(
        entry.content,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: context.l10n.agentSettings_memoryPin,
            onPressed: _busy ? null : () => _togglePinned(entry),
            icon: Icon(
              entry.pinned ? Icons.push_pin : Icons.push_pin_outlined,
              color: entry.pinned ? theme.colorScheme.primary : null,
            ),
          ),
          IconButton(
            tooltip: context.l10n.common_delete,
            onPressed: _busy ? null : () => _deleteMemory(entry),
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      onTap: _busy ? null : () => _editMemory(existing: entry),
    );
  }

  Future<void> _togglePinned(AgentMemory entry) async {
    setState(() => _busy = true);
    try {
      final store = await _ensureStore();
      await store.setPinned(entry.id, !entry.pinned);
      await _loadMemories();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteMemory(AgentMemory entry) async {
    setState(() => _busy = true);
    try {
      final store = await _ensureStore();
      await store.delete(id: entry.id);
      await _loadMemories();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editMemory({AgentMemory? existing}) async {
    final keyController = TextEditingController(text: existing?.key ?? '');
    final contentController = TextEditingController(
      text: existing?.content ?? '',
    );
    var kind = existing?.kind ?? AgentMemoryKind.preference;
    var pinned = existing?.pinned ?? false;

    final saved = await AdaptivePresenter.showForm<bool>(
      context: context,
      title: existing == null
          ? context.l10n.agentSettings_memoryAdd
          : context.l10n.agentSettings_memoryEdit,
      dialogWidth: 520,
      builder: (formContext, scrollController) => StatefulBuilder(
        builder: (formContext, setFormState) => ContentSizedAdaptiveForm(
          scrollController: scrollController,
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
          content: [
            SafeDropdown<AgentMemoryKind>(
              value: kind,
              items: [
                for (final item in AgentMemoryKind.values)
                  DropdownMenuItem(
                    value: item,
                    child: Text(_kindLabel(formContext, item)),
                  ),
              ],
              onChanged: (value) {
                if (value != null) setFormState(() => kind = value);
              },
            ),
            const SizedBox(height: 12),
            ThemedInput(
              controller: keyController,
              maxLength: AgentMemory.maxKeyLength,
              decoration: InputDecoration(
                labelText: context.l10n.agentSettings_memoryKey,
              ),
              onChanged: (_) => setFormState(() {}),
            ),
            const SizedBox(height: 12),
            ThemedInput(
              controller: contentController,
              maxLines: 4,
              minLines: 3,
              decoration: InputDecoration(
                labelText: context.l10n.agentSettings_memoryContent,
              ),
              onChanged: (_) => setFormState(() {}),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: pinned,
              title: Text(context.l10n.agentSettings_memoryPin),
              onChanged: (value) => setFormState(() => pinned = value),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(formContext, false),
                  child: Text(context.l10n.common_cancel),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed:
                      keyController.text.trim().isEmpty ||
                          contentController.text.trim().isEmpty
                      ? null
                      : () => Navigator.pop(formContext, true),
                  child: Text(context.l10n.common_save),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    final nextKey = keyController.text.trim();
    final nextContent = contentController.text.trim();
    keyController.dispose();
    contentController.dispose();

    if (saved != true || !mounted || nextKey.isEmpty || nextContent.isEmpty) {
      return;
    }
    setState(() => _busy = true);
    try {
      final store = await _ensureStore();
      await store.upsert(
        id: existing?.id,
        kind: kind,
        key: nextKey,
        content: nextContent,
        pinned: pinned,
      );
      await _loadMemories();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _kindLabel(BuildContext context, AgentMemoryKind kind) =>
      switch (kind) {
        AgentMemoryKind.preference =>
          context.l10n.agentSettings_memoryKindPreference,
        AgentMemoryKind.character =>
          context.l10n.agentSettings_memoryKindCharacter,
        AgentMemoryKind.style => context.l10n.agentSettings_memoryKindStyle,
        AgentMemoryKind.workflow =>
          context.l10n.agentSettings_memoryKindWorkflow,
        AgentMemoryKind.fact => context.l10n.agentSettings_memoryKindFact,
      };

  static double _boundedListHeight(int count) {
    final estimated = count * 76.0;
    if (estimated < 160) return 160;
    if (estimated > 420) return 420;
    return estimated;
  }
}
