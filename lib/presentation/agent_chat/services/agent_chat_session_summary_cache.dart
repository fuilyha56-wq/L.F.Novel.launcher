import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../../../core/agent/harness/session/session.dart';
import '../../../core/agent/harness/session/session_jsonl.dart';
import '../models/agent_chat_prompt_envelope.dart';
import '../providers/agent_chat_session_view.dart';
import 'agent_chat_session_naming.dart';

/// Session list names, reused while the backing JSONL file is unchanged.
///
/// The header carries no title. Keep the active conversation usable before
/// reading the other files, even on a cold start with no cached names.
class AgentChatSessionSummaryCache {
  AgentChatSessionSummaryCache({
    required JsonlSessionRepo repository,
    Future<Session> Function(SessionMetadata metadata)? openSession,
  }) : _repository = repository,
       _openSession = openSession;

  final JsonlSessionRepo _repository;
  final Future<Session> Function(SessionMetadata metadata)? _openSession;
  final Map<String, _CachedName> _names = {};

  Future<List<AgentChatSessionSummary>> preview(
    List<SessionFileInfo> listings,
    Session active,
  ) async {
    final id = (await active.getMetadata()).id;
    final name = await _sessionName(active);
    return [
      for (final file in listings)
        AgentChatSessionSummary(
          metadata: file.metadata,
          updatedAt: file.modifiedAt,
          name: file.metadata.id == id ? name : _cached(file) ?? '',
        ),
    ];
  }

  String? _cached(SessionFileInfo file) {
    final cached = _names[file.path];
    return cached != null && cached.matches(file) ? cached.name : null;
  }

  Future<List<AgentChatSessionSummary>> list({String? includeId}) async {
    final listings = await _repository.listWithFileInfo(includeId: includeId);
    final missing = [
      for (final file in listings)
        if (_cached(file) == null) file.path,
    ];
    final names = _openSession == null && missing.isNotEmpty
        ? await _readTitles(missing)
        : const <String, String>{};
    final resolved = <String, _CachedName>{};
    final summaries = <AgentChatSessionSummary>[];
    for (final listing in listings) {
      final name =
          names[listing.path] ??
          _cached(listing) ??
          await _readName(listing.metadata);
      resolved[listing.path] = _CachedName(
        name: name,
        modifiedAt: listing.modifiedAt,
        size: listing.size,
      );
      summaries.add(
        AgentChatSessionSummary(
          metadata: listing.metadata,
          name: name,
          updatedAt: listing.modifiedAt,
        ),
      );
    }
    _names
      ..clear()
      ..addAll(resolved);
    return summaries;
  }

  /// Persisted name first, then the earliest user turn.
  Future<String> _readName(SessionMetadata metadata) async {
    final Session session;
    try {
      session = await (_openSession ?? _repository.open)(metadata);
    } catch (_) {
      return '';
    }
    return _sessionName(session);
  }

  Future<String> _sessionName(Session session) async {
    var name = '';
    try {
      name = (await session.getName())?.trim() ?? '';
    } catch (_) {
      name = '';
    }
    if (name.isNotEmpty) return name;
    try {
      return await AgentChatSessionNaming.fromHistory(session);
    } catch (_) {
      return '';
    }
  }
}

// Send only file paths across the isolate boundary. No Session, tool output
// or image is retained by the title index. Keep the first visible turn at
// each branch tip so a rewind cannot expose the discarded prompt as a title.
Future<Map<String, String>> _readTitles(List<String> paths) =>
    Isolate.run(() => {for (final path in paths) path: _readTitle(File(path))});

String _readTitle(File file) {
  final firstById = <String, String>{};
  String? leaf;
  String? name;
  try {
    SessionJsonlLineStorage(file).visitLinesSync((line) {
      try {
        final row = jsonDecode(line) as Map<String, dynamic>;
        switch (row['op']) {
          case SessionJsonlProtocol.fact:
            if (row['fact'] == 'name') name = row['name'] as String?;
          case SessionJsonlProtocol.lane:
            if (row['lane'] == 'main') leaf = row['leafId'] as String?;
          case SessionJsonlProtocol.entry:
            final entry = row['entry'] as Map<String, dynamic>;
            final id = entry['id'] as String;
            final parent = entry['parentId'] as String?;
            if (parent != null && !firstById.containsKey(parent)) return;
            if (row['lane'] == 'main' && parent != leaf) return;
            var first = firstById[parent] ?? '';
            if (first.isEmpty && entry['type'] == 'message') {
              final message = SessionJsonlCodec.decode(entry['message']);
              if (message != null) {
                final visible = visibleUserMessage(message);
                if (visible != null) {
                  first = AgentChatSessionNaming.fromText(visible.text);
                }
              }
            }
            firstById[id] = first;
            if (row['lane'] == 'main') leaf = id;
        }
      } on FormatException {
        // Ignore a torn record, just as normal replay does.
      } on TypeError {
        // A malformed row must not remove neighboring conversations.
      }
    });
  } on FileSystemException {
    return '';
  }
  final title = name?.trim() ?? '';
  return title.isNotEmpty ? title : firstById[leaf] ?? '';
}

class _CachedName {
  const _CachedName({
    required this.name,
    required this.modifiedAt,
    required this.size,
  });

  final String name;
  final DateTime modifiedAt;
  final int size;

  bool matches(SessionFileInfo listing) =>
      modifiedAt == listing.modifiedAt && size == listing.size;
}
