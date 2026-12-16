import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/memory/agent_memory.dart';
import '../../../core/agent/memory/agent_memory_store.dart';
import '../../agent_settings/providers/agent_settings_provider.dart';
import 'defined_agent_tool.dart';

/// Persistent cross-session Agent memory tools (`memory_save`, `memory_search`,
/// `memory_delete`).
class MemoryToolbox {
  MemoryToolbox(this._ref, this._store);

  final Ref _ref;
  final AgentMemoryStore _store;

  bool get _enabled =>
      _ref.mounted && _ref.read(agentSettingsProvider).settings.chat.memoryEnabled;

  static const saveName = 'memory_save';
  static const searchName = 'memory_search';
  static const deleteName = 'memory_delete';
  static const names = {saveName, searchName, deleteName};

  // A registered tool may outlive the setting while it waits for approval.
  Future<AgentToolResult> _execute(
    Future<AgentToolResult> Function(Map<String, dynamic>) operation,
    Map<String, dynamic> args,
  ) async {
    if (!_enabled) {
      return agentToolError('memory_disabled', 'Memory is disabled.');
    }
    return operation(args);
  }

  List<AgentTool> tools() {
    if (!_enabled) return const [];
    return [
      DefinedAgentTool(
        name: saveName,
        label: 'Save Memory',
        description:
            'Persist a concise user preference, character trait, style rule, '
            'workflow convention, or durable fact across future sessions. '
            'Entries with the same key or identical content are updated '
            'in place.',
        parameters: const {
          'type': 'object',
          'properties': {
            'key': {
              'type': 'string',
              'description': 'Short stable topic key (<= 80 characters).',
            },
            'content': {
              'type': 'string',
              'description': 'Atomic durable memory (<= 1024 UTF-8 bytes).',
            },
            'kind': {
              'type': 'string',
              'enum': ['preference', 'character', 'style', 'workflow', 'fact'],
              'description': 'Memory category. Defaults to fact.',
            },
            'pinned': {
              'type': 'boolean',
              'description':
                  'Keep this memory prioritized in new session baselines.',
            },
          },
          'required': ['key', 'content'],
          'additionalProperties': false,
        },
        executeFn: (_, args) => _execute(_save, args),
      ),
      DefinedAgentTool(
        name: searchName,
        label: 'Search Memories',
        description:
            'Search saved cross-session memories by keyword or natural-language '
            'query, or pass an empty query to list recent memories.',
        parameters: const {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description': 'Keywords to search, or empty string to list.',
            },
            'kind': {
              'type': 'string',
              'enum': ['preference', 'character', 'style', 'workflow', 'fact'],
              'description': 'Optional category filter.',
            },
            'limit': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 20,
              'description': 'Maximum entries to return (1..20, default 8).',
            },
          },
          'required': [],
          'additionalProperties': false,
        },
        executeFn: (_, args) => _execute(_search, args),
      ),
      DefinedAgentTool(
        name: deleteName,
        label: 'Delete Memory',
        description: 'Delete one saved memory by either id or exact key, not both.',
        parameters: const {
          'type': 'object',
          'properties': {
            'id': {
              'type': 'string',
              'description': 'Memory id to remove.',
            },
            'key': {
              'type': 'string',
              'description': 'Exact memory key to remove.',
            },
          },
          'required': [],
          'additionalProperties': false,
        },
        executeFn: (_, args) => _execute(_delete, args),
      ),
    ];
  }

  Future<AgentToolResult> _save(Map<String, dynamic> args) async {
    final key = (args['key'] as String?)?.trim() ?? '';
    final content = (args['content'] as String?)?.trim() ?? '';
    if (key.isEmpty || content.isEmpty) {
      return agentToolError('invalid_arguments', 'key and content are required.');
    }
    final kindRaw = args['kind'] as String?;
    final kind = kindRaw == null
        ? AgentMemoryKind.fact
        : AgentMemoryKind.tryParse(kindRaw);
    if (kind == null) {
      return agentToolError('invalid_arguments', 'Invalid memory kind: $kindRaw');
    }
    final pinned = args['pinned'] is bool ? args['pinned'] as bool : null;

    final result = await _store.upsert(
      kind: kind,
      key: key,
      content: content,
      pinned: pinned,
    );
    return agentToolJsonResult({
      'ok': true,
      'action': result.created ? 'created' : 'updated',
      'memory': result.memory.toJson(),
      if (result.evictedCount > 0) 'evicted_count': result.evictedCount,
    });
  }

  Future<AgentToolResult> _search(Map<String, dynamic> args) async {
    final query = (args['query'] as String?) ?? '';
    final kindRaw = args['kind'] as String?;
    final kind = kindRaw == null ? null : AgentMemoryKind.tryParse(kindRaw);
    if (kindRaw != null && kind == null) {
      return agentToolError('invalid_arguments', 'Invalid memory kind: $kindRaw');
    }
    final rawLimit = args['limit'];
    final limit = rawLimit is num ? rawLimit.toInt().clamp(1, 20) : 8;
    final matches = await _store.search(query, limit: limit, kind: kind);
    return agentToolJsonResult({
      'count': matches.length,
      'memories': [
        for (final match in matches)
          {...match.memory.toJson(), 'score': double.parse(match.score.toStringAsFixed(3))},
      ],
    });
  }

  Future<AgentToolResult> _delete(Map<String, dynamic> args) async {
    final id = (args['id'] as String?)?.trim();
    final key = (args['key'] as String?)?.trim();
    if ((id?.isNotEmpty == true) == (key?.isNotEmpty == true)) {
      return agentToolError(
        'invalid_arguments',
        'Provide exactly one of id or key to delete.',
      );
    }
    final deleted = await _store.delete(id: id, key: key);
    return agentToolJsonResult({
      'ok': deleted,
      if (!deleted) 'reason': 'not_found',
    });
  }
}
