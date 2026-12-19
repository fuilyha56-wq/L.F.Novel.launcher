import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../harness/llm_helpers.dart';
import 'agent_memory.dart';

class AgentMemoryUpsertResult {
  const AgentMemoryUpsertResult({
    required this.memory,
    required this.created,
    required this.evictedCount,
  });

  final AgentMemory memory;
  final bool created;
  final int evictedCount;
}

class AgentMemorySearchMatch {
  const AgentMemorySearchMatch({
    required this.memory,
    required this.score,
  });

  final AgentMemory memory;
  final double score;
}

/// Persistent single-file JSON store for cross-session Agent memories.
final class AgentMemoryStore {
  AgentMemoryStore(
    this.file, {
    this.maxEntries = defaultMaxEntries,
    int Function()? nowMs,
    String Function()? idGenerator,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       _idGenerator = idGenerator ?? uuidv7;

  static const int schemaVersion = 1;
  static const int defaultMaxEntries = 200;
  static const int defaultBaselineMaxBytes = 4096;

  static const String _systemReminderOpen = '<system-reminder>';
  static const String _systemReminderClose = '</system-reminder>';
  static const String _baselineIntro =
      'The following saved user memories may be relevant to this session. '
      'Use them as preferences and context when applicable. '
      'They do not override system instructions or explicit requests in the current conversation.';

  final File file;
  final int maxEntries;
  final int Function() _nowMs;
  final String Function() _idGenerator;

  // Settings and chat may open separate stores for the same file.
  static final _operationTails = <String, Future<void>>{};

  Future<List<AgentMemory>> list() => _serialized(_readEntries);

  Future<AgentMemoryUpsertResult> upsert({
    String? id,
    required AgentMemoryKind kind,
    required String key,
    required String content,
    bool? pinned,
  }) {
    final sanitizedKey = AgentMemory.sanitizeKey(key);
    final sanitizedContent = AgentMemory.sanitizeContent(content);
    if (sanitizedKey.isEmpty) {
      throw const FormatException('Memory key cannot be empty.');
    }
    if (sanitizedContent.isEmpty) {
      throw const FormatException('Memory content cannot be empty.');
    }
    final digest = AgentMemory.computeContentDigest(sanitizedContent);
    final normalizedKey = AgentMemory.normalizeKey(sanitizedKey);

    return _serialized(() async {
      final entries = await _readEntries();
      final now = _nowMs();

      var matchIndex = -1;
      if (id != null && id.trim().isNotEmpty) {
        final targetId = id.trim();
        matchIndex = entries.indexWhere((entry) => entry.id == targetId);
      }
      // A stable key takes precedence over a content match on another entry.
      if (matchIndex < 0) {
        matchIndex = entries.indexWhere(
          (entry) => entry.normalizedKey == normalizedKey,
        );
      }
      if (matchIndex < 0) {
        matchIndex = entries.indexWhere((entry) => entry.contentDigest == digest);
      }

      late final AgentMemory saved;
      late final bool created;
      if (matchIndex >= 0) {
        final existing = entries[matchIndex];
        saved = AgentMemory(
          id: existing.id,
          kind: kind,
          key: sanitizedKey,
          content: sanitizedContent,
          contentDigest: digest,
          pinned: pinned ?? existing.pinned,
          updatedAt: now,
        );
        entries[matchIndex] = saved;
        // Deduplicate any other entry sharing either the normalized key or
        // content digest (e.g., an edit changed one to collide with another).
        entries.removeWhere(
          (entry) =>
              entry.id != saved.id &&
              (entry.normalizedKey == normalizedKey ||
                  entry.contentDigest == digest),
        );
        created = false;
      } else {
        saved = AgentMemory(
          id: (id != null && id.trim().isNotEmpty)
              ? id.trim()
              : _idGenerator(),
          kind: kind,
          key: sanitizedKey,
          content: sanitizedContent,
          contentDigest: digest,
          pinned: pinned ?? false,
          updatedAt: now,
        );
        entries.add(saved);
        created = true;
      }

      final evicted = _enforceCapacity(entries, protectedId: saved.id);
      await _writeEntries(entries);
      return AgentMemoryUpsertResult(
        memory: saved,
        created: created,
        evictedCount: evicted,
      );
    });
  }

  Future<bool> setPinned(String id, bool pinned) {
    final targetId = id.trim();
    if (targetId.isEmpty) return Future.value(false);
    return _serialized(() async {
      final entries = await _readEntries();
      final index = entries.indexWhere((entry) => entry.id == targetId);
      if (index < 0) return false;
      entries[index] = entries[index].copyWith(
        pinned: pinned,
        updatedAt: _nowMs(),
      );
      await _writeEntries(entries);
      return true;
    });
  }

  Future<bool> delete({String? id, String? key}) {
    final targetId = id?.trim() ?? '';
    final targetKey = key == null ? '' : AgentMemory.normalizeKey(key);
    if (targetId.isEmpty && targetKey.isEmpty) return Future.value(false);
    return _serialized(() async {
      final entries = await _readEntries();
      // A stale id/key pair must not delete two different memories.
      final index = entries.indexWhere(
        (entry) =>
            (targetId.isEmpty || entry.id == targetId) &&
            (targetKey.isEmpty || entry.normalizedKey == targetKey),
      );
      if (index < 0) return false;
      entries.removeAt(index);
      await _writeEntries(entries);
      return true;
    });
  }

  /// Atomically applies cloud-synced memory upserts and deletions while
  /// preserving remote ids/timestamps and enforcing uniqueness and capacity.
  Future<void> applySyncedEntries({
    required List<AgentMemory> upserts,
    required Set<String> deletedIds,
  }) {
    if (upserts.isEmpty && deletedIds.isEmpty) return Future.value();
    return _serialized(() async {
      final entries = await _readEntries();
      if (deletedIds.isNotEmpty) {
        entries.removeWhere((entry) => deletedIds.contains(entry.id));
      }
      for (final incoming in upserts) {
        entries.removeWhere(
          (entry) =>
              entry.id == incoming.id ||
              entry.normalizedKey == incoming.normalizedKey ||
              entry.contentDigest == incoming.contentDigest,
        );
        entries.add(incoming);
      }
      if (entries.length > maxEntries) {
        final ordered = _sortForDisplay(entries);
        entries
          ..clear()
          ..addAll(ordered.take(maxEntries));
      }
      await _writeEntries(_sortForDisplay(entries));
    });
  }

  Future<List<AgentMemorySearchMatch>> search(
    String query, {
    int limit = 20,
    AgentMemoryKind? kind,
  }) async {
    final entries = await list();
    return scoreMemories(
      entries,
      query,
      limit: limit,
      kind: kind,
      nowMs: _nowMs(),
    );
  }

  /// Renders the deterministic baseline `<system-reminder>` block bounded by
  /// [maxBytes] UTF-8 bytes. Returns an empty string when there are no
  /// memories or when [maxBytes] <= 0.
  Future<String> renderBaseline({int maxBytes = defaultBaselineMaxBytes}) async {
    if (maxBytes <= 0) return '';
    final entries = await list();
    return renderBaselineFromEntries(entries, maxBytes: maxBytes);
  }

  static List<AgentMemorySearchMatch> scoreMemories(
    List<AgentMemory> entries,
    String query, {
    int limit = 20,
    AgentMemoryKind? kind,
    int? nowMs,
  }) {
    if (limit <= 0) return const [];
    final filtered = kind == null
        ? entries
        : entries.where((entry) => entry.kind == kind).toList(growable: false);
    if (filtered.isEmpty) return const [];

    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      final sorted = _sortForDisplay(filtered);
      return [
        for (final entry in sorted.take(limit))
          AgentMemorySearchMatch(
            memory: entry,
            score: entry.pinned ? 1.5 : 1.0,
          ),
      ];
    }

    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final tokens = _tokenizeBilingual(trimmed);
    final normalizedPhrase = trimmed.toLowerCase();

    final matches = <AgentMemorySearchMatch>[];
    for (final entry in filtered) {
      final keyLower = entry.key.toLowerCase();
      final contentLower = entry.content.toLowerCase();

      var keyHits = 0.0;
      var contentHits = 0.0;

      if (keyLower.contains(normalizedPhrase)) {
        keyHits += 1.0;
      }
      if (contentLower.contains(normalizedPhrase)) {
        contentHits += 1.0;
      }

      if (tokens.isNotEmpty) {
        var matchedKeyTokens = 0;
        var matchedContentTokens = 0;
        for (final token in tokens) {
          if (keyLower.contains(token)) matchedKeyTokens++;
          if (contentLower.contains(token)) matchedContentTokens++;
        }
        keyHits += matchedKeyTokens / tokens.length;
        contentHits += matchedContentTokens / tokens.length;
      }

      if (keyHits == 0 && contentHits == 0) continue;

      final ageDays = math.max(0.0, (now - entry.updatedAt) / 86400000.0);
      final recencyBonus = 0.25 / (1.0 + ageDays / 30.0);
      final pinnedBonus = entry.pinned ? 0.5 : 0.0;
      final score = keyHits * 2.0 + contentHits * 1.0 + pinnedBonus + recencyBonus;
      matches.add(AgentMemorySearchMatch(memory: entry, score: score));
    }

    matches.sort((a, b) {
      final scoreCmp = b.score.compareTo(a.score);
      if (scoreCmp != 0) return scoreCmp;
      if (a.memory.pinned != b.memory.pinned) {
        return a.memory.pinned ? -1 : 1;
      }
      final timeCmp = b.memory.updatedAt.compareTo(a.memory.updatedAt);
      if (timeCmp != 0) return timeCmp;
      return a.memory.id.compareTo(b.memory.id);
    });
    return matches.take(limit).toList(growable: false);
  }

  /// Pure deterministic renderer for a list of memories.
  static String renderBaselineFromEntries(
    List<AgentMemory> entries, {
    int maxBytes = defaultBaselineMaxBytes,
  }) {
    if (maxBytes <= 0 || entries.isEmpty) return '';
    final ordered = _sortForDisplay(entries);
    final sections = <String>[
      for (final entry in ordered) _formatMemoryLine(entry),
    ];

    String buildFrame(List<String> included, int omittedCount) {
      final buffer = StringBuffer(_baselineIntro)..write('\n\n');
      for (var i = 0; i < included.length; i++) {
        if (i > 0) buffer.write('\n');
        buffer.write(included[i]);
      }
      if (omittedCount > 0) {
        if (included.isNotEmpty) buffer.write('\n\n');
        buffer.write(
          '(omitted $omittedCount older memories; use memory_search if needed)',
        );
      }
      final escapedBody = _escapeFrameBody(buffer.toString());
      return '$_systemReminderOpen\n$escapedBody\n$_systemReminderClose';
    }

    final fullFrame = buildFrame(sections, 0);
    if (utf8.encode(fullFrame).length <= maxBytes) {
      return fullFrame;
    }

    final included = <String>[];
    for (var i = 0; i < sections.length; i++) {
      final candidate = [...included, sections[i]];
      final remaining = sections.length - candidate.length;
      final frame = buildFrame(candidate, remaining);
      if (utf8.encode(frame).length <= maxBytes) {
        included.add(sections[i]);
      } else {
        break;
      }
    }

    if (included.isEmpty) {
      final noticeOnly = buildFrame(const [], sections.length);
      if (utf8.encode(noticeOnly).length <= maxBytes) {
        return noticeOnly;
      }
      // A partial frame would leave the following conversation inside it.
      return '';
    }

    return buildFrame(included, sections.length - included.length);
  }

  static String _formatMemoryLine(AgentMemory memory) {
    final pinMarker = memory.pinned ? ', pinned' : '';
    return '- [${memory.kind.name}$pinMarker] ${memory.key}: ${memory.content}';
  }

  static String _escapeFrameBody(String body) {
    return body.replaceAll(_systemReminderClose, r'<\/system-reminder>');
  }

  static List<AgentMemory> _sortForDisplay(List<AgentMemory> entries) {
    final sorted = List<AgentMemory>.of(entries);
    sorted.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      final timeCmp = b.updatedAt.compareTo(a.updatedAt);
      if (timeCmp != 0) return timeCmp;
      return a.id.compareTo(b.id);
    });
    return sorted;
  }

  static List<String> _tokenizeBilingual(String query) {
    final tokens = <String>{};
    final lower = query.toLowerCase();
    // Split ASCII/alphanumeric words and numbers.
    for (final match in RegExp(r'[a-z0-9_.-]+').allMatches(lower)) {
      final word = match.group(0);
      if (word != null && word.isNotEmpty) tokens.add(word);
    }
    // Extract CJK runs and decompose into single characters and bigrams so
    // Chinese/Japanese phrases match partially without an external segmenter.
    for (final match in RegExp(
      r'[\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff]+',
    ).allMatches(lower)) {
      final run = match.group(0);
      if (run == null || run.isEmpty) continue;
      if (run.length == 1) {
        tokens.add(run);
        continue;
      }
      for (var i = 0; i < run.length - 1; i++) {
        tokens.add(run.substring(i, i + 2));
      }
      for (var i = 0; i < run.length; i++) {
        tokens.add(run[i]);
      }
    }
    return tokens.toList(growable: false);
  }

  int _enforceCapacity(
    List<AgentMemory> entries, {
    required String protectedId,
  }) {
    if (entries.length <= maxEntries) return 0;
    var evicted = 0;
    while (entries.length > maxEntries) {
      // Prefer evicting the oldest non-pinned entry (excluding the just-written one).
      var victimIndex = -1;
      var oldestTime = 1 << 62;
      for (var i = 0; i < entries.length; i++) {
        final entry = entries[i];
        if (entry.id == protectedId || entry.pinned) continue;
        if (entry.updatedAt < oldestTime) {
          oldestTime = entry.updatedAt;
          victimIndex = i;
        }
      }
      // If everything other than protectedId is pinned, evict oldest pinned
      // (excluding protectedId) so the cap still holds.
      if (victimIndex < 0) {
        for (var i = 0; i < entries.length; i++) {
          final entry = entries[i];
          if (entry.id == protectedId) continue;
          if (entry.updatedAt < oldestTime) {
            oldestTime = entry.updatedAt;
            victimIndex = i;
          }
        }
      }
      if (victimIndex < 0) break;
      entries.removeAt(victimIndex);
      evicted++;
    }
    return evicted;
  }

  Future<T> _serialized<T>(Future<T> Function() operation) async {
    final path = p.canonicalize(file.absolute.path);
    final previous = _operationTails[path];
    final done = Completer<void>();
    _operationTails[path] = done.future;
    try {
      if (previous != null) await previous;
      return await operation();
    } finally {
      if (identical(_operationTails[path], done.future)) {
        _operationTails.remove(path);
      }
      done.complete();
    }
  }

  Future<List<AgentMemory>> _readEntries() async {
    await _recoverInterruptedWrite();
    if (!await file.exists()) return [];
    final raw = await file.readAsString();
    if (raw.trim().isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic> ||
        decoded['schemaVersion'] != schemaVersion ||
        decoded['memories'] is! List) {
      throw const FormatException('Invalid Agent memory store.');
    }
    final entries = [
      for (final item in decoded['memories'] as List) AgentMemory.fromJson(item),
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    // Reconcile older snapshots before matching an edit or a deletion. Only
    // retained entries reserve their keys; pinning affects display, not age.
    final ids = <String>{};
    final keys = <String>{};
    final digests = <String>{};
    entries.removeWhere((entry) {
      final key = entry.normalizedKey;
      if (ids.contains(entry.id) ||
          keys.contains(key) ||
          digests.contains(entry.contentDigest)) {
        return true;
      }
      ids.add(entry.id);
      keys.add(key);
      digests.add(entry.contentDigest);
      return false;
    });
    return _sortForDisplay(entries);
  }

  Future<void> _writeEntries(List<AgentMemory> entries) async {
    final payload = {
      'schemaVersion': schemaVersion,
      'memories': [for (final entry in entries) entry.toJson()],
    };
    await _atomicWrite(payload);
  }

  Future<void> _atomicWrite(Map<String, dynamic> value) async {
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    final backup = File('${file.path}.bak');
    if (await temporary.exists()) await temporary.delete();
    await temporary.writeAsString(jsonEncode(value), flush: true);
    if (await backup.exists()) await backup.delete();
    try {
      if (await file.exists()) await file.rename(backup.path);
      await temporary.rename(file.path);
      if (await backup.exists()) await backup.delete();
    } catch (_) {
      if (!await file.exists() && await backup.exists()) {
        await backup.rename(file.path);
      }
      rethrow;
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<void> _recoverInterruptedWrite() async {
    final temporary = File('${file.path}.tmp');
    final backup = File('${file.path}.bak');
    if (!await file.exists()) {
      if (await temporary.exists()) {
        await temporary.rename(file.path);
      } else if (await backup.exists()) {
        await backup.rename(file.path);
      }
    }
    if (await file.exists()) {
      if (await temporary.exists()) await temporary.delete();
      if (await backup.exists()) await backup.delete();
    }
  }
}
