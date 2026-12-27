import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../utils/prompt_edit_document.dart';
import '../utils/prompt_literal_mask.dart';
import '../utils/prompt_literal_scanner.dart';
import '../utils/tag_normalizer.dart';
import 'fast_tag_service_provider.dart';
import 'zh_dictionary_service.dart';

/// Result of translating a prompt-like, comma-delimited tag document.
class TagTextTranslation {
  const TagTextTranslation({
    required this.text,
    required this.translatedTagCount,
  });

  final String text;
  final int translatedTagCount;

  bool get hasTranslations => translatedTagCount > 0;
}

/// A reusable local-first translation plan for prompt-like tag text.
class TagTextTranslationPlan {
  const TagTextTranslationPlan({
    required this.source,
    required this.localTranslations,
    required this.unresolvedTags,
    required this.tagCount,
  }) : _toEnglish = false;

  const TagTextTranslationPlan._reverse({
    required this.source,
    required this.localTranslations,
    required this.unresolvedTags,
    required this.tagCount,
  }) : _toEnglish = true;

  final bool _toEnglish;
  final String source;
  final Map<String, String> localTranslations;
  final List<String> unresolvedTags;
  final int tagCount;

  TagTextTranslation render([Map<String, String> additional = const {}]) {
    final translations = {...additional, ...localTranslations};
    return _toEnglish
        ? TagTranslationLookup.applyChineseToEnglishTranslations(
            source,
            translations,
          )
        : TagTranslationLookup.applyTagTextTranslations(source, translations);
  }
}

/// Shared optional Chinese lookup used outside the autocomplete overlay.
class TagTranslationLookup extends ChangeNotifier {
  TagTranslationLookup(
    ZhDictionaryService dictionary, {
    Future<Map<String, String>> Function(List<String> zhLabels)?
    chineseToEnglishResolver,
    this.supportsRemoteFallback = false,
    int maxCacheEntries = 4096,
  }) : assert(maxCacheEntries > 0),
       _dictionary = dictionary,
       _resolver = null,
       _fuzzyResolver = dictionary.resolveFuzzy,
       _chineseToEnglishResolver =
           chineseToEnglishResolver ?? dictionary.resolveChineseToEnglish,
       _maxCacheEntries = maxCacheEntries;

  TagTranslationLookup.fromResolver(
    Future<Map<String, String>> Function(List<String> tags) resolver, {
    Future<Map<String, String>> Function(List<String> tags)? fuzzyResolver,
    Future<Map<String, String>> Function(List<String> zhLabels)?
    chineseToEnglishResolver,
    this.supportsRemoteFallback = false,
    int maxCacheEntries = 4096,
  }) : assert(maxCacheEntries > 0),
       _dictionary = null,
       _resolver = resolver,
       _fuzzyResolver = fuzzyResolver,
       _chineseToEnglishResolver = chineseToEnglishResolver,
       _maxCacheEntries = maxCacheEntries;

  /// True when backed by the live app tag catalog/dictionary and eligible for
  /// automatic online/LLM phrase translation on unresolved editor captions.
  final bool supportsRemoteFallback;

  final ZhDictionaryService? _dictionary;
  final Future<Map<String, String>> Function(List<String> tags)? _resolver;
  final Future<Map<String, String>> Function(List<String> tags)? _fuzzyResolver;
  final Future<Map<String, String>> Function(List<String> zhLabels)?
  _chineseToEnglishResolver;
  final int _maxCacheEntries;
  final LinkedHashMap<String, String?> _cache = LinkedHashMap();
  final LinkedHashMap<String, String?> _zhToEnCache = LinkedHashMap();
  final Map<String, Future<Map<String, String?>>> _inFlight = {};
  final Map<String, Future<Map<String, String?>>> _zhToEnInFlight = {};
  bool _disposed = false;

  static final RegExp _chineseCharacter = RegExp(r'[\u3400-\u9fff]');
  static final RegExp _numericWeight = RegExp(
    r'^[+-]?(?:\d+(?:\.\d+)?|\.\d+)::([\s\S]*?)(?:::)?$',
  );
  static final RegExp _trailingWeightSeparator = RegExp(r'::$');
  static final RegExp _unescapedParenthesis = RegExp(r'(^|[^_])\(');
  static final RegExp _pluralCandidate = RegExp(r'^[a-z][a-z0-9_]*s$');
  static final RegExp _cjkCharacter = RegExp(r'[\u3400-\u9fff\u3040-\u30ff]');
  static final RegExp _redundantNoise = RegExp(r'[\s_]+');

  /// Returns true for explicit artist syntax (`artist:...`) that must keep its
  /// original handle verbatim and never be translated into Chinese.
  static bool isArtistTag(String tag) {
    final canonical = normalizeTag(tag);
    return canonical.startsWith('artist:') && canonical.length > 7;
  }

  /// Returns true when [translation] contains no CJK characters and merely
  /// echoes [source] (e.g. `loundraw` -> `loundraw` or `mimoza_(96mimo414)` ->
  /// `mimoza（96mimo414）`).
  static bool isRedundantTranslation(String source, String translation) {
    final trimmed = translation.trim();
    if (trimmed.isEmpty) return true;
    if (_cjkCharacter.hasMatch(trimmed)) return false;
    String canonicalize(String value) {
      var text = normalizeTag(value);
      if (text.startsWith('artist:')) text = text.substring(7);
      return text
          .replaceAll('（', '(')
          .replaceAll('）', ')')
          .replaceAll(_redundantNoise, '')
          .toLowerCase();
    }

    return canonicalize(source) == canonicalize(trimmed);
  }

  String? cachedTranslation(String tag) {
    final normalized = normalizeTag(tag);
    if (normalized.isEmpty || isArtistTag(normalized)) return null;
    return _cache[normalized];
  }

  /// Explicit assistant results refresh mounted captions and subsequent lookups.
  /// They remain an in-memory cache, never part of prompt text or cloud backups.
  void addTranslations(Map<String, String> translations) {
    if (_disposed) return;
    var changed = false;
    for (final entry in translations.entries) {
      final key = normalizeTag(entry.key);
      final value = entry.value.trim();
      if (key.isEmpty ||
          value.isEmpty ||
          isArtistTag(key) ||
          _cache[key] == value) {
        continue;
      }
      _writeCached(key, value);
      changed = true;
    }
    if (changed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  Future<String?> translate(String tag) async {
    final normalized = normalizeTag(tag);
    if (normalized.isEmpty) return null;
    final values = await translateBatch([normalized]);
    return values[normalized];
  }

  Future<Map<String, String>> translateBatch(List<String> tags) async {
    final normalized = tags
        .map(normalizeTag)
        .where((tag) => tag.isNotEmpty && !isArtistTag(tag))
        .toSet()
        .toList(growable: false);
    if (normalized.isEmpty) return const {};

    final result = <String, String>{};
    final uncached = <String>[];
    final pending = <String, Future<Map<String, String?>>>{};
    for (final tag in normalized) {
      if (_cache.containsKey(tag)) {
        final translation = _readCached(tag);
        if (translation != null) result[tag] = translation;
        continue;
      }
      final inFlight = _inFlight[tag];
      if (inFlight == null) {
        uncached.add(tag);
      } else {
        pending[tag] = inFlight;
      }
    }

    if (uncached.isNotEmpty) {
      final request = _resolveUncached(uncached);
      for (final tag in uncached) {
        _inFlight[tag] = request;
      }
      try {
        final resolved = await request;
        for (final tag in uncached) {
          // A slower dictionary request must not overwrite an assistant result.
          final translation = _cache[tag] ?? resolved[tag];
          _writeCached(tag, translation);
          if (translation != null) result[tag] = translation;
        }
      } finally {
        for (final tag in uncached) {
          if (identical(_inFlight[tag], request)) _inFlight.remove(tag);
        }
      }
    }

    for (final entry in pending.entries) {
      final resolved = await entry.value;
      final translation = _cache[entry.key] ?? resolved[entry.key];
      _writeCached(entry.key, translation);
      if (translation != null) result[entry.key] = translation;
    }
    return result;
  }

  Future<Map<String, String?>> _resolveUncached(List<String> normalized) async {
    final candidatesByTag = {
      for (final tag in normalized) tag: lookupCandidates(tag),
    };
    final candidates = candidatesByTag.values
        .expand((values) => values)
        .toSet()
        .toList(growable: false);
    final resolver = _resolver;
    final resolved = resolver != null
        ? await resolver(candidates)
        : await _dictionary!.resolve(candidates, locale: 'zh-CN');
    final result = <String, String?>{};
    for (final entry in candidatesByTag.entries) {
      for (final candidate in entry.value) {
        final translation = resolved[candidate]?.trim();
        if (translation != null && translation.isNotEmpty) {
          result[entry.key] = translation;
          break;
        }
      }
    }

    final fuzzyResolver = _fuzzyResolver;
    if (fuzzyResolver != null && result.length < normalized.length) {
      final missing = normalized
          .where((tag) => !result.containsKey(tag))
          .toList(growable: false);
      final fuzzy = await fuzzyResolver(missing);
      for (final tag in missing) {
        final value = fuzzy[tag]?.trim();
        if (value != null && value.isNotEmpty) result[tag] = value;
      }
    }
    return {for (final tag in normalized) tag: result[tag]};
  }

  String? _readCached(String tag) {
    final value = _cache.remove(tag);
    _cache[tag] = value;
    return value;
  }

  void _writeCached(String tag, String? translation) {
    _cache.remove(tag);
    if (_cache.length >= _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[tag] = translation;
  }

  /// Resolves exact Chinese tag labels to English tags using the local reverse
  /// dictionary and an in-memory LRU cache.
  Future<Map<String, String>> translateChineseToEnglishBatch(
    List<String> zhLabels,
  ) async {
    final normalized = zhLabels
        .map((label) => label.trim())
        .where((label) => label.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (normalized.isEmpty) return const {};

    final result = <String, String>{};
    final uncached = <String>[];
    final pending = <String, Future<Map<String, String?>>>{};
    for (final label in normalized) {
      if (_zhToEnCache.containsKey(label)) {
        final value = _zhToEnCache.remove(label);
        _zhToEnCache[label] = value;
        if (value != null) result[label] = value;
        continue;
      }
      final inFlight = _zhToEnInFlight[label];
      if (inFlight == null) {
        uncached.add(label);
      } else {
        pending[label] = inFlight;
      }
    }

    if (uncached.isNotEmpty && _chineseToEnglishResolver != null) {
      final request = _resolveChineseToEnglishUncached(uncached);
      for (final label in uncached) {
        _zhToEnInFlight[label] = request;
      }
      try {
        final resolved = await request;
        for (final label in uncached) {
          final translation = _zhToEnCache[label] ?? resolved[label];
          _writeZhToEnCached(label, translation);
          if (translation != null) result[label] = translation;
        }
      } finally {
        for (final label in uncached) {
          if (identical(_zhToEnInFlight[label], request)) {
            _zhToEnInFlight.remove(label);
          }
        }
      }
    }

    for (final entry in pending.entries) {
      final resolved = await entry.value;
      final translation = _zhToEnCache[entry.key] ?? resolved[entry.key];
      _writeZhToEnCached(entry.key, translation);
      if (translation != null) result[entry.key] = translation;
    }
    return result;
  }

  Future<Map<String, String?>> _resolveChineseToEnglishUncached(
    List<String> labels,
  ) async {
    final resolved = await _chineseToEnglishResolver!(labels);
    return {
      for (final label in labels)
        label: resolved[label]?.trim().isNotEmpty == true
            ? resolved[label]!.trim()
            : null,
    };
  }

  void _writeZhToEnCached(String label, String? translation) {
    _zhToEnCache.remove(label);
    if (_zhToEnCache.length >= _maxCacheEntries) {
      _zhToEnCache.remove(_zhToEnCache.keys.first);
    }
    _zhToEnCache[label] = translation;
  }

  void addChineseToEnglishTranslations(Map<String, String> translations) {
    if (_disposed) return;
    for (final entry in translations.entries) {
      final key = entry.key.trim();
      final value = entry.value.trim();
      if (key.isEmpty || value.isEmpty || _zhToEnCache[key] == value) continue;
      _writeZhToEnCached(key, value);
    }
  }

  /// Resolves Chinese tag labels in a prompt locally first and returns the
  /// remaining unresolved Chinese labels in [TagTextTranslationPlan.unresolvedTags].
  Future<TagTextTranslationPlan> prepareChineseToEnglishPlan(
    String source,
  ) async {
    final rawPayloads = extractTagPayloads(source);
    final chinesePayloads = rawPayloads
        .where(_chineseCharacter.hasMatch)
        .toSet()
        .toList(growable: false);
    final translations = await translateChineseToEnglishBatch(chinesePayloads);
    final unresolved = chinesePayloads
        .where((payload) => !translations.containsKey(payload))
        .toList(growable: false);
    return TagTextTranslationPlan._reverse(
      source: source,
      localTranslations: translations,
      unresolvedTags: unresolved,
      tagCount: rawPayloads.length,
    );
  }

  /// Applies Chinese-to-English translations by matching trimmed tag payloads
  /// while keeping grouping syntax, weights, and non-Chinese segments verbatim.
  static TagTextTranslation applyChineseToEnglishTranslations(
    String source,
    Map<String, String> translations,
  ) => _applyTranslations(source, translations, toEnglish: true);

  Future<bool> hasTranslation(String tag) async => await translate(tag) != null;

  /// Offsets refer to the exact input supplied, not the normalized dictionary key.
  static Iterable<({int start, int end, String label})> tagRanges(
    String text,
  ) => _TranslatableTagSlice.scan(text).map(
    (slice) => (start: slice.start, end: slice.end, label: slice.rawPayload),
  );

  /// Raw labels, without weights, grouping syntax or opaque library references.
  static List<String> extractTagPayloads(String source) =>
      _TranslatableTagSlice.scan(
        source,
      ).map((slice) => slice.rawPayload).toList(growable: false);

  /// Extracts normalized dictionary keys from prompt-like tag text.
  ///
  /// Unlike a plain comma split, this removes only actual NAI grouping syntax
  /// and keeps tag-internal parentheses such as `blender (medium)` intact.
  static List<String> extractTagKeys(String source) =>
      _TranslatableTagSlice.scan(source)
          .map((slice) => slice.lookupKey)
          .where((tag) => tag.isNotEmpty)
          .toList(growable: false);

  /// Translates each tag payload while preserving weights, grouping syntax,
  /// separators, whitespace, and unmatched source text byte-for-byte.
  ///
  /// Any prompt or tag-library surface can use this local readable
  /// transformation. The source string is never mutated.
  Future<TagTextTranslation> translateTagText(String source) async {
    return (await prepareTagTextTranslation(source)).render();
  }

  /// Resolves everything available locally and returns only the remaining
  /// canonical tags for an optional slower translation backend.
  Future<TagTextTranslationPlan> prepareTagTextTranslation(
    String source,
  ) async {
    if (source.isEmpty) {
      return const TagTextTranslationPlan(
        source: '',
        localTranslations: {},
        unresolvedTags: [],
        tagCount: 0,
      );
    }

    final tagKeys = extractTagKeys(source);
    final translations = await translateBatch(tagKeys);
    final unresolved = tagKeys
        .where((tag) => !translations.containsKey(tag))
        .toSet()
        .toList(growable: false);
    return TagTextTranslationPlan(
      source: source,
      localTranslations: translations,
      unresolvedTags: unresolved,
      tagCount: tagKeys.length,
    );
  }

  /// Applies translations without changing separators, weights, emphasis, or
  /// unmatched source text. Translation keys must use [normalizeTag].
  static TagTextTranslation applyTagTextTranslations(
    String source,
    Map<String, String> translations,
  ) => _applyTranslations(source, translations, toEnglish: false);

  static TagTextTranslation _applyTranslations(
    String source,
    Map<String, String> translations, {
    required bool toEnglish,
  }) {
    if (source.isEmpty || translations.isEmpty) {
      return TagTextTranslation(text: source, translatedTagCount: 0);
    }
    final buffer = StringBuffer();
    var cursor = 0;
    var translatedTagCount = 0;
    for (final slice in _TranslatableTagSlice.scan(source)) {
      final key = toEnglish ? slice.rawPayload : slice.lookupKey;
      if (toEnglish && !_chineseCharacter.hasMatch(key)) continue;
      final translation = translations[key]?.trim();
      if (translation == null || translation.isEmpty) continue;
      buffer
        ..write(source.substring(cursor, slice.start))
        ..write(translation);
      cursor = slice.end;
      translatedTagCount++;
    }
    buffer.write(source.substring(cursor));
    return TagTextTranslation(
      text: buffer.toString(),
      translatedTagCount: translatedTagCount,
    );
  }

  static String normalizeTag(String tag) {
    var value = TagNormalizer.stripWeightPrefix(tag.trim()).trim();
    final weighted = _numericWeight.firstMatch(value);
    if (weighted != null) value = weighted.group(1)?.trim() ?? value;
    const pairs = {'{': '}', '[': ']', '(': ')'};
    while (value.length >= 2 && pairs[value[0]] == value[value.length - 1]) {
      value = value.substring(1, value.length - 1).trim();
    }
    value = value.replaceFirst(_trailingWeightSeparator, '').trim();
    return TagNormalizer.normalize(value.replaceAll(r'\_', '_'));
  }

  /// Builds conservative aliases for common NAI tag notation without changing
  /// the tag's meaning. The first dictionary hit wins.
  static List<String> lookupCandidates(String tag) {
    final canonical = normalizeTag(tag);
    if (canonical.isEmpty || isArtistTag(canonical)) return const [];
    final candidates = <String>{canonical};

    void addFormattingVariants(String value) {
      if (value.isEmpty) return;
      candidates.add(value);
      final withoutWildcard = value.replaceAll('*', '');
      candidates.add(withoutWildcard);
      candidates.add(withoutWildcard.replaceAll('-', '_'));
      candidates.add(
        withoutWildcard.replaceAllMapped(
          _unescapedParenthesis,
          (match) => '${match.group(1)}_(',
        ),
      );
    }

    addFormattingVariants(canonical);
    for (final candidate in candidates.toList(growable: false)) {
      if (candidate.length > 4 &&
          candidate.endsWith('s') &&
          _pluralCandidate.hasMatch(candidate)) {
        candidates.add(candidate.substring(0, candidate.length - 1));
      }
    }
    return candidates.toList(growable: false);
  }
}

class _TranslatableTagSlice {
  const _TranslatableTagSlice(this.start, this.end, this.rawPayload);

  final int start;
  final int end;
  final String rawPayload;

  String get lookupKey =>
      TagNormalizer.normalize(rawPayload.replaceAll(r'\_', '_'));

  static final RegExp _weightPrefix = RegExp(r'[+-]?(?:\d+(?:\.\d*)?|\.\d+)::');
  static final RegExp _placeholder = RegExp(
    '${PromptLiteralMask.tokenStart}+[0-9]+${PromptLiteralMask.tokenEnd}',
  );

  /// Keep absolute offsets so skipped aliases, empty tags and separators are
  /// copied from the source, never reconstructed from normalized keys.
  static Iterable<_TranslatableTagSlice> scan(String source) sync* {
    var start = 0;
    for (var i = 0; i <= source.length; i++) {
      int? next;
      if (i == source.length || ',，\r\n|'.contains(source[i])) {
        next = i + 1;
      } else if (source[i] == r'\') {
        if (i + 1 < source.length) i++;
      } else if (source[i] == '<') {
        next = PromptLiteralScanner.endAt(source, i, source.length);
      } else if (source[i] == PromptLiteralMask.tokenStart) {
        next = _placeholder.matchAsPrefix(source, i)?.end;
      } else if (source.startsWith(PromptEditDocument.disabledPrefix, i)) {
        final end = PromptEditDocument.disabledEnd(source, i);
        next = end < 0 ? source.length : end;
      }
      if (next == null) continue;
      if (start < i) {
        final slice = _parse(source, start, i);
        if (slice != null) yield slice;
      }
      start = next;
      i = next - 1;
    }
  }

  static _TranslatableTagSlice? _parse(String source, int start, int end) {
    // Groups can span multiple tags. Strip each edge independently, including
    // spaces inside a wrapper, without swallowing tag-internal parentheses.
    while (start < end) {
      final char = source[start];
      if (char.trim().isEmpty || '[{*('.contains(char)) {
        start++;
      } else {
        final weight = _weightPrefix.matchAsPrefix(source, start);
        if (weight == null || weight.end > end) break;
        start = weight.end;
      }
    }
    int? closingParentheses;
    while (end > start) {
      final char = source[end - 1];
      if (char.trim().isEmpty || ']}*'.contains(char)) {
        end--;
      } else if (end - start >= 2 && source.startsWith('::', end - 2)) {
        end -= 2;
      } else if (char == ')') {
        // A group may have opened before a comma, e.g. `(cat, photo (medium))`.
        closingParentheses ??= _extraClosings(source, start, end);
        if (closingParentheses <= 0) break;
        closingParentheses--;
        end--;
      } else {
        break;
      }
    }
    if (start == end) return null;
    return _TranslatableTagSlice(start, end, source.substring(start, end));
  }

  static int _extraClosings(String source, int start, int end) {
    var balance = 0;
    for (var i = start; i < end; i++) {
      if (source[i] == r'\') {
        i++;
      } else if (source[i] == '(') {
        balance--;
      } else if (source[i] == ')') {
        balance++;
      }
    }
    return balance;
  }
}

final tagTranslationLookupProvider = Provider<TagTranslationLookup>((ref) {
  final service = ref.watch(fastTagServiceProvider);
  final lookup = TagTranslationLookup.fromResolver(
    (tags) => service.resolve(tags, locale: 'zh-CN'),
    fuzzyResolver: service.resolveFuzzy,
    chineseToEnglishResolver: service.resolveChineseToEnglish,
    supportsRemoteFallback: true,
  );
  ref.onDispose(lookup.dispose);
  return lookup;
});
