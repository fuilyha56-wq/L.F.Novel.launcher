import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../utils/app_logger.dart';
import '../utils/prompt_literal_mask.dart';
import '../utils/tag_normalizer.dart';
import 'autocomplete_cache_database.dart';
import 'tag_translation_lookup.dart';

typedef ArtistTagLookupFn = Future<Set<String>> Function(List<String> tags);
typedef LlmPhraseTranslateFn =
    Future<Map<String, String>> Function(List<String> phrases);

/// Translates unresolved tags, compound phrases, and long natural-language
/// descriptions into Simplified Chinese for prompt captions.
///
/// Pipeline order:
/// 1. Skip artist tags (`artist:...`, `by <artist>`, or catalog/ffdkj artist
///    handles) and non-translatable inputs (already Chinese, pure numbers).
/// 2. Read persistent SQLite cache (`AutocompleteCacheDatabase`).
/// 3. If the user configured a Prompt Assistant translate model, call it first.
/// 4. Otherwise (or on LLM error), fall back to built-in machine translation
///    (Google GTX POST -> MyMemory GET for direct mainland China access).
class PromptPhraseTranslator {
  PromptPhraseTranslator({
    required Dio dio,
    AutocompleteCacheDatabase? cache,
    ArtistTagLookupFn? resolveArtistTags,
    bool Function()? isLlmEnabled,
    String Function()? llmRouteFingerprint,
    int Function()? llmPromptVersion,
    LlmPhraseTranslateFn? translateWithLlm,
  }) : _dio = dio,
       _cache = cache,
       _resolveArtistTags = resolveArtistTags,
       _isLlmEnabled = isLlmEnabled,
       _llmRouteFingerprint = llmRouteFingerprint,
       _llmPromptVersion = llmPromptVersion,
       _translateWithLlm = translateWithLlm;

  static const String machineRouteFingerprint = 'builtin/machine-translate';
  static const int machinePromptVersion = 1;
  static const int _maxGoogleBatchItems = 10;
  static const int _maxGoogleBatchChars = 2200;
  static const int _maxMyMemoryChars = 480;
  static const int _maxConcurrentMyMemory = 3;
  static const Duration _requestTimeout = Duration(seconds: 8);

  static final RegExp _asciiLetter = RegExp(r'[a-zA-Z]');
  static final RegExp _cjkCharacter = RegExp(r'[\u3400-\u9fff]');
  static final RegExp _numericWeight = RegExp(
    r'^[+-]?(?:\d+(?:\.\d+)?|\.\d+)::([\s\S]*?)(?:::)?$',
  );
  static final RegExp _trailingWeightSeparator = RegExp(r'::$');
  static final RegExp _whitespace = RegExp(r'\s+');
  static final RegExp _myMemoryErrorBanner = RegExp(
    r'MYMEMORY WARNING|PLEASE SELECT TWO DISTINCT|QUERY LENGTH LIMIT',
    caseSensitive: false,
  );

  final Dio _dio;
  final AutocompleteCacheDatabase? _cache;
  final ArtistTagLookupFn? _resolveArtistTags;
  final bool Function()? _isLlmEnabled;
  final String Function()? _llmRouteFingerprint;
  final int Function()? _llmPromptVersion;
  final LlmPhraseTranslateFn? _translateWithLlm;

  /// Returns true when [raw] looks like an English tag, compound phrase, or
  /// natural-language sentence worth sending to remote translation.
  static bool isTranslatableCandidate(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length < 2) return false;
    if (trimmed.contains(PromptLiteralMask.tokenStart) ||
        trimmed.contains(PromptLiteralMask.tokenEnd)) {
      return false;
    }
    if (TagTranslationLookup.isArtistTag(trimmed)) return false;
    if (_cjkCharacter.hasMatch(trimmed)) return false;
    return _asciiLetter.hasMatch(trimmed);
  }

  /// Strips NAI weights/emphasis wrappers and converts underscores into spaces
  /// while preserving original capitalization (e.g. `Rhodes_Island` ->
  /// `Rhodes Island`) so proper nouns and long sentences translate accurately.
  static String prepareForTranslation(String raw) {
    var value = TagNormalizer.stripWeightPrefix(raw.trim()).trim();
    final weighted = _numericWeight.firstMatch(value);
    if (weighted != null) value = weighted.group(1)?.trim() ?? value;
    const pairs = {'{': '}', '[': ']', '(': ')'};
    while (value.length >= 2 && pairs[value[0]] == value[value.length - 1]) {
      value = value.substring(1, value.length - 1).trim();
    }
    value = value.replaceFirst(_trailingWeightSeparator, '').trim();
    return value
        .replaceAll(r'\_', ' ')
        .replaceAll('_', ' ')
        .replaceAll(_whitespace, ' ')
        .trim();
  }

  /// Translates [rawPhrases] and returns a map keyed by
  /// [TagTranslationLookup.normalizeTag].
  Future<Map<String, String>> translatePhrases(
    List<String> rawPhrases, {
    CancelToken? cancelToken,
  }) async {
    if (rawPhrases.isEmpty || cancelToken?.isCancelled == true) {
      return const {};
    }

    final preparedByKey = <String, String>{};
    for (final raw in rawPhrases) {
      if (!isTranslatableCandidate(raw)) continue;
      final key = TagTranslationLookup.normalizeTag(raw);
      if (key.isEmpty ||
          TagTranslationLookup.isArtistTag(key) ||
          preparedByKey.containsKey(key)) {
        continue;
      }
      final prepared = prepareForTranslation(raw);
      if (prepared.isEmpty || !_asciiLetter.hasMatch(prepared)) continue;
      preparedByKey[key] = prepared;
    }
    if (preparedByKey.isEmpty) return const {};

    // Exclude bare Danbooru artist handles (category = 1) from both catalog
    // and optional ffdkj dictionary before any cache read or remote request.
    final artistTags = await _safeResolveArtistTags(
      preparedByKey.keys.toList(growable: false),
    );
    if (cancelToken?.isCancelled == true) return const {};
    if (artistTags.isNotEmpty) {
      preparedByKey.removeWhere((key, _) => artistTags.contains(key));
    }
    if (preparedByKey.isEmpty) return const {};

    final llmRoute = _activeLlmRoute();
    final llmVersion = _llmPromptVersion?.call() ?? 1;
    final activeRoute = llmRoute ?? machineRouteFingerprint;
    final activeVersion = llmRoute != null ? llmVersion : machinePromptVersion;

    final result = <String, String>{};
    final cached = await _safeReadCache(
      tags: preparedByKey.keys.toList(growable: false),
      routeFingerprint: activeRoute,
      promptVersion: activeVersion,
    );
    if (cancelToken?.isCancelled == true) return const {};
    for (final entry in cached.entries) {
      final prepared = preparedByKey[entry.key];
      if (prepared != null && _isValidTranslation(prepared, entry.value)) {
        result[entry.key] = entry.value.trim();
      }
    }

    var missingKeys = preparedByKey.keys
        .where((key) => !result.containsKey(key))
        .toList(growable: false);
    if (missingKeys.isEmpty) return result;

    // Tier 1: Prompt Assistant LLM when configured and enabled.
    if (llmRoute != null && _translateWithLlm != null) {
      final clearGeneration = _cache?.aiTranslationClearGeneration ?? 0;
      final llmResolved = await _tryTranslateWithLlm(
        missingKeys: missingKeys,
        preparedByKey: preparedByKey,
      );
      if (cancelToken?.isCancelled == true) return const {};
      if (llmResolved.isNotEmpty) {
        result.addAll(llmResolved);
        await _safeWriteCache(
          translations: llmResolved,
          routeFingerprint: llmRoute,
          promptVersion: llmVersion,
          expectedClearGeneration: clearGeneration,
        );
        missingKeys = preparedByKey.keys
            .where((key) => !result.containsKey(key))
            .toList(growable: false);
      }
    }
    if (missingKeys.isEmpty || cancelToken?.isCancelled == true) return result;

    // If LLM was active and fell back, check machine cache before network IO.
    if (llmRoute != null) {
      final machineCached = await _safeReadCache(
        tags: missingKeys,
        routeFingerprint: machineRouteFingerprint,
        promptVersion: machinePromptVersion,
      );
      if (cancelToken?.isCancelled == true) return const {};
      for (final entry in machineCached.entries) {
        final prepared = preparedByKey[entry.key];
        if (prepared != null && _isValidTranslation(prepared, entry.value)) {
          result[entry.key] = entry.value.trim();
        }
      }
      missingKeys = preparedByKey.keys
          .where((key) => !result.containsKey(key))
          .toList(growable: false);
      if (missingKeys.isEmpty) return result;
    }

    // Tier 2: Built-in machine translation (Google GTX POST -> MyMemory GET).
    final clearGeneration = _cache?.aiTranslationClearGeneration ?? 0;
    final machineResolved = await _translateWithMachineFallback(
      missingKeys: missingKeys,
      preparedByKey: preparedByKey,
      cancelToken: cancelToken,
    );
    if (cancelToken?.isCancelled == true) return const {};
    if (machineResolved.isNotEmpty) {
      result.addAll(machineResolved);
      await _safeWriteCache(
        translations: machineResolved,
        routeFingerprint: machineRouteFingerprint,
        promptVersion: machinePromptVersion,
        expectedClearGeneration: clearGeneration,
      );
    }
    return result;
  }

  String? _activeLlmRoute() {
    try {
      if (_isLlmEnabled?.call() != true) return null;
      final route = _llmRouteFingerprint?.call().trim() ?? '';
      return route.isEmpty ? null : route;
    } catch (_) {
      return null;
    }
  }

  Future<Set<String>> _safeResolveArtistTags(List<String> keys) async {
    final resolver = _resolveArtistTags;
    if (resolver == null || keys.isEmpty) return const {};
    try {
      return await resolver(keys);
    } catch (_) {
      return const {};
    }
  }

  Future<Map<String, String>> _safeReadCache({
    required List<String> tags,
    required String routeFingerprint,
    required int promptVersion,
  }) async {
    final cache = _cache;
    if (cache == null || tags.isEmpty) return const {};
    try {
      return await cache.getAiTranslations(
        tags: tags,
        locale: 'zh-CN',
        routeFingerprint: routeFingerprint,
        promptVersion: promptVersion,
      );
    } catch (_) {
      return const {};
    }
  }

  Future<void> _safeWriteCache({
    required Map<String, String> translations,
    required String routeFingerprint,
    required int promptVersion,
    required int expectedClearGeneration,
  }) async {
    final cache = _cache;
    if (cache == null || translations.isEmpty) return;
    try {
      if (cache.aiTranslationClearGeneration != expectedClearGeneration) {
        return;
      }
      await cache.putAiTranslations(
        translations: translations,
        locale: 'zh-CN',
        routeFingerprint: routeFingerprint,
        promptVersion: promptVersion,
      );
    } catch (_) {
      // Cache persistence is best-effort and must never fail caption display.
    }
  }

  Future<Map<String, String>> _tryTranslateWithLlm({
    required List<String> missingKeys,
    required Map<String, String> preparedByKey,
  }) async {
    try {
      final phrases = [for (final key in missingKeys) preparedByKey[key]!];
      final translated = await _translateWithLlm!(phrases);
      final mapped = <String, String>{};
      for (final key in missingKeys) {
        final prepared = preparedByKey[key]!;
        final value = (translated[prepared] ?? translated[key])?.trim();
        if (value != null && _isValidTranslation(prepared, value)) {
          mapped[key] = value;
        }
      }
      return mapped;
    } catch (error) {
      AppLogger.d(
        'Inline LLM phrase translation unavailable, falling back: '
            '${error.runtimeType}',
        'PromptTranslate',
      );
      return const {};
    }
  }

  Future<Map<String, String>> _translateWithMachineFallback({
    required List<String> missingKeys,
    required Map<String, String> preparedByKey,
    CancelToken? cancelToken,
  }) async {
    final googleResult = await _translateWithGoogleGtx(
      missingKeys: missingKeys,
      preparedByKey: preparedByKey,
      cancelToken: cancelToken,
    );
    if (cancelToken?.isCancelled == true) return const {};
    final remaining = missingKeys
        .where((key) => !googleResult.containsKey(key))
        .toList(growable: false);
    if (remaining.isEmpty) return googleResult;

    final myMemoryResult = await _translateWithMyMemory(
      missingKeys: remaining,
      preparedByKey: preparedByKey,
      cancelToken: cancelToken,
    );
    return {...googleResult, ...myMemoryResult};
  }

  Future<Map<String, String>> _translateWithGoogleGtx({
    required List<String> missingKeys,
    required Map<String, String> preparedByKey,
    CancelToken? cancelToken,
  }) async {
    final result = <String, String>{};
    final chunks = _chunkKeys(
      missingKeys,
      preparedByKey,
      maxItems: _maxGoogleBatchItems,
      maxChars: _maxGoogleBatchChars,
    );
    for (final chunk in chunks) {
      if (cancelToken?.isCancelled == true) return result;
      try {
        final joined = chunk
            .map(
              (key) => preparedByKey[key]!.replaceAll(RegExp(r'[\r\n]+'), ' '),
            )
            .join('\n');
        final translated = await _postGoogleGtx(
          joined,
          cancelToken: cancelToken,
        );
        if (translated == null) return result;
        final lines = translated.split('\n');
        if (lines.length == chunk.length) {
          for (var i = 0; i < chunk.length; i++) {
            final key = chunk[i];
            final value = lines[i].trim();
            if (_isValidTranslation(preparedByKey[key]!, value)) {
              result[key] = value;
            }
          }
          continue;
        }
        // Line count drifted (e.g. sentence contained an internal newline).
        // Translate items in this chunk individually so nothing misaligns.
        for (final key in chunk) {
          if (cancelToken?.isCancelled == true) return result;
          final single = await _postGoogleGtx(
            preparedByKey[key]!,
            cancelToken: cancelToken,
          );
          if (single != null) {
            final cleaned = single.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
            if (_isValidTranslation(preparedByKey[key]!, cleaned)) {
              result[key] = cleaned;
            }
          }
        }
      } catch (error) {
        AppLogger.d(
          'Google GTX phrase translation skipped: ${error.runtimeType}',
          'PromptTranslate',
        );
        return result;
      }
    }
    return result;
  }

  Future<String?> _postGoogleGtx(
    String query, {
    CancelToken? cancelToken,
  }) async {
    final response = await _dio.post<dynamic>(
      'https://translate.googleapis.com/translate_a/single',
      data: {'client': 'gtx', 'sl': 'en', 'tl': 'zh-CN', 'dt': 't', 'q': query},
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
        responseType: ResponseType.plain,
        sendTimeout: _requestTimeout,
        receiveTimeout: _requestTimeout,
        headers: const {'User-Agent': 'Mozilla/5.0'},
      ),
      cancelToken: cancelToken,
    );
    final raw = response.data?.toString();
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.isEmpty || decoded.first is! List) {
      return null;
    }
    final buffer = StringBuffer();
    for (final segment in decoded.first as List) {
      if (segment is List && segment.isNotEmpty && segment.first is String) {
        buffer.write(segment.first as String);
      }
    }
    final text = buffer.toString();
    return text.isEmpty ? null : text;
  }

  Future<Map<String, String>> _translateWithMyMemory({
    required List<String> missingKeys,
    required Map<String, String> preparedByKey,
    CancelToken? cancelToken,
  }) async {
    final result = <String, String>{};
    for (
      var offset = 0;
      offset < missingKeys.length;
      offset += _maxConcurrentMyMemory
    ) {
      if (cancelToken?.isCancelled == true) return result;
      final batch = missingKeys
          .skip(offset)
          .take(_maxConcurrentMyMemory)
          .toList(growable: false);
      final entries = await Future.wait(
        batch.map((key) async {
          final prepared = preparedByKey[key]!;
          if (prepared.length > _maxMyMemoryChars) return null;
          try {
            final response = await _dio.get<dynamic>(
              'https://api.mymemory.translated.net/get',
              queryParameters: {'q': prepared, 'langpair': 'en|zh-CN'},
              options: Options(
                responseType: ResponseType.plain,
                sendTimeout: _requestTimeout,
                receiveTimeout: _requestTimeout,
                headers: const {'User-Agent': 'Mozilla/5.0'},
              ),
              cancelToken: cancelToken,
            );
            final raw = response.data?.toString();
            if (raw == null || raw.isEmpty) return null;
            final decoded = jsonDecode(raw);
            if (decoded is! Map) return null;
            final status = decoded['responseStatus'];
            if (status != 200 && status != '200') return null;
            final data = decoded['responseData'];
            if (data is! Map) return null;
            final text = (data['translatedText'] as String?)
                ?.replaceAll(RegExp(r'[\r\n]+'), ' ')
                .trim();
            if (text == null || !_isValidTranslation(prepared, text)) {
              return null;
            }
            return MapEntry(key, text);
          } catch (_) {
            return null;
          }
        }),
      );
      for (final entry in entries) {
        if (entry != null) result[entry.key] = entry.value;
      }
    }
    return result;
  }

  static List<List<String>> _chunkKeys(
    List<String> keys,
    Map<String, String> preparedByKey, {
    required int maxItems,
    required int maxChars,
  }) {
    final chunks = <List<String>>[];
    var current = <String>[];
    var chars = 0;
    for (final key in keys) {
      final length = preparedByKey[key]!.length;
      if (current.isNotEmpty &&
          (current.length >= maxItems || chars + length + 1 > maxChars)) {
        chunks.add(current);
        current = <String>[];
        chars = 0;
      }
      current.add(key);
      chars += length + 1;
    }
    if (current.isNotEmpty) chunks.add(current);
    return chunks;
  }

  static bool _isValidTranslation(String source, String translation) {
    final trimmed = translation.trim();
    if (trimmed.isEmpty) return false;
    if (_myMemoryErrorBanner.hasMatch(trimmed)) return false;
    if (TagTranslationLookup.isRedundantTranslation(source, trimmed)) {
      return false;
    }
    return true;
  }
}
