import 'dart:convert';

import 'package:crypto/crypto.dart';

enum AgentMemoryKind {
  preference,
  character,
  style,
  workflow,
  fact;

  static AgentMemoryKind? tryParse(String? raw) {
    if (raw == null) return null;
    final normalized = raw.trim().toLowerCase();
    for (final kind in values) {
      if (kind.name == normalized) return kind;
    }
    return null;
  }
}

class AgentMemory {
  const AgentMemory({
    required this.id,
    required this.kind,
    required this.key,
    required this.content,
    required this.contentDigest,
    required this.pinned,
    required this.updatedAt,
  });

  static const int maxKeyLength = 80;
  static const int maxContentBytes = 1024;

  final String id;
  final AgentMemoryKind kind;
  final String key;
  final String content;
  final String contentDigest;
  final bool pinned;
  final int updatedAt;

  String get normalizedKey => normalizeKey(key);

  static String normalizeKey(String key) => sanitizeKey(key).toLowerCase();

  static String computeContentDigest(String content) {
    final trimmed = content.trim();
    return sha1.convert(utf8.encode(trimmed)).toString();
  }

  /// Truncates [value] to fit within [maxBytes] UTF-8 bytes without splitting
  /// multi-byte characters or surrogate pairs.
  static String truncateUtf8(String value, int maxBytes) {
    if (maxBytes <= 0) return '';
    final bytes = utf8.encode(value);
    if (bytes.length <= maxBytes) return value;
    var end = maxBytes;
    // If the first excluded byte is a UTF-8 continuation byte (10xxxxxx),
    // back up to its lead byte and exclude it too.
    while (end > 0 && (bytes[end] & 0xC0) == 0x80) {
      end--;
    }
    return utf8.decode(bytes.sublist(0, end), allowMalformed: false);
  }

  static String sanitizeKey(String raw) {
    final trimmed = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (trimmed.length <= maxKeyLength) return trimmed;
    // Keep the UTF-16 limit without splitting a surrogate pair at the edge.
    final last = trimmed.codeUnitAt(maxKeyLength - 1);
    final end = (last & 0xfc00) == 0xd800 ? maxKeyLength - 1 : maxKeyLength;
    return trimmed.substring(0, end).trimRight();
  }

  static String sanitizeContent(String raw) {
    final trimmed = raw.trim();
    return truncateUtf8(trimmed, maxContentBytes).trimRight();
  }

  AgentMemory copyWith({
    String? id,
    AgentMemoryKind? kind,
    String? key,
    String? content,
    String? contentDigest,
    bool? pinned,
    int? updatedAt,
  }) {
    final nextContent = content ?? this.content;
    return AgentMemory(
      id: id ?? this.id,
      kind: kind ?? this.kind,
      key: key ?? this.key,
      content: nextContent,
      contentDigest:
          contentDigest ??
          (content != null
              ? computeContentDigest(nextContent)
              : this.contentDigest),
      pinned: pinned ?? this.pinned,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    'key': key,
    'content': content,
    'contentDigest': contentDigest,
    'pinned': pinned,
    'updatedAt': updatedAt,
  };

  factory AgentMemory.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Agent memory entry must be an object.');
    }
    final id = raw['id'];
    final kindRaw = raw['kind'];
    final key = raw['key'];
    final content = raw['content'];
    final pinned = raw['pinned'];
    final updatedAt = raw['updatedAt'];
    final kind = AgentMemoryKind.tryParse(kindRaw is String ? kindRaw : null);
    if (id is! String ||
        id.trim().isEmpty ||
        kind == null ||
        key is! String ||
        key.trim().isEmpty ||
        content is! String ||
        content.trim().isEmpty ||
        pinned is! bool ||
        updatedAt is! int) {
      throw const FormatException('Agent memory entry has invalid fields.');
    }
    final sanitizedKey = sanitizeKey(key);
    final sanitizedContent = sanitizeContent(content);
    return AgentMemory(
      id: id.trim(),
      kind: kind,
      key: sanitizedKey,
      content: sanitizedContent,
      // The on-disk digest may predate an edit or the content byte limit.
      contentDigest: computeContentDigest(sanitizedContent),
      pinned: pinned,
      updatedAt: updatedAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentMemory &&
      other.id == id &&
      other.kind == kind &&
      other.key == key &&
      other.content == content &&
      other.contentDigest == contentDigest &&
      other.pinned == pinned &&
      other.updatedAt == updatedAt;

  @override
  int get hashCode =>
      Object.hash(id, kind, key, content, contentDigest, pinned, updatedAt);
}
