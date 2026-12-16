import 'common_tag_translations.dart';
import 'completion_models.dart';
import 'completion_ranker.dart';
import 'tag_catalog_repository.dart';
import 'zh_dictionary_service.dart';

/// Reusable local tag search and translation boundary.
///
/// Consumers do not need to know which bundled or optional database owns a
/// result. Search and translation precedence live here so autocomplete,
/// prompt tools, and future modules share the same behavior.
class FastTagService implements CompletionSource, TranslationResolver {
  const FastTagService({
    required TagCatalogRepository catalog,
    required ZhDictionaryService dictionary,
  }) : _catalog = catalog,
       _dictionary = dictionary;

  final TagCatalogRepository _catalog;
  final ZhDictionaryService _dictionary;

  @override
  Future<List<CompletionCandidate>> search(CompletionQuery query) async {
    final bundledBatches = await Future.wait([
      _catalog.search(query),
      _catalog.searchTranslations(query),
    ]);
    final dictionaryResults = await _searchOptionalDictionary(query);
    return CompletionRanker.mergeAndSort([
      ...bundledBatches.expand((batch) => batch),
      ...dictionaryResults,
    ], query: query);
  }

  /// Resolves reviewed corrections before ffdkj and bundled gap-fillers after
  /// it. A later ffdkj update can therefore replace an ordinary fallback but
  /// cannot reintroduce a confirmed mistranslation.
  @override
  Future<Map<String, String>> resolve(
    List<String> canonicalTags, {
    required String locale,
  }) async {
    if (!locale.toLowerCase().startsWith('zh') || canonicalTags.isEmpty) {
      return const {};
    }
    final normalized = canonicalTags
        .map((tag) => tag.trim().toLowerCase().replaceAll(' ', '_'))
        .where((tag) => tag.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (normalized.isEmpty) return const {};
    final result = await _resolveLocal(
      normalized,
      _catalog.resolveTranslations,
      (tags) => _dictionary.resolve(tags, locale: locale),
    );
    for (final tag in normalized) {
      if (commonTagTranslations[tag] case final fallback?) {
        result.putIfAbsent(tag, () => fallback);
      }
    }
    return result;
  }

  /// Resolves Chinese tag labels to English tags with the same precedence
  /// as [resolve] (reviewed overrides -> ffdkj -> bundled fallbacks).
  Future<Map<String, String>> resolveChineseToEnglish(
    List<String> zhLabels,
  ) async {
    final cleaned = zhLabels
        .map((label) => label.trim())
        .where((label) => label.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (cleaned.isEmpty) return const {};

    final simplifiedBySource = <String, String>{};
    for (final source in cleaned) {
      try {
        simplifiedBySource[source] = await _dictionary.toSimplifiedChinese(
          source,
        );
      } catch (_) {
        simplifiedBySource[source] = source;
      }
    }
    final simplifiedTerms = simplifiedBySource.values.toSet().toList(
      growable: false,
    );

    final resolvedBySimplified = await _resolveLocal(
      simplifiedTerms,
      _catalog.resolveChineseToEnglish,
      _dictionary.resolveChineseToEnglish,
    );
    return {
      for (final entry in simplifiedBySource.entries)
        if (resolvedBySimplified[entry.value] case final en?) entry.key: en,
    };
  }

  // Both directions use the same priority. Empty or unrequested entries must
  // neither suppress a later match nor overwrite a reviewed correction.
  static Future<Map<String, String>> _resolveLocal(
    List<String> terms,
    Future<Map<String, String>> Function(
      Iterable<String> terms, {
      required BundledTranslationMode mode,
    })
    bundled,
    Future<Map<String, String>> Function(List<String> terms) optional,
  ) async {
    if (terms.isEmpty) return const {};
    final result = <String, String>{};
    var missing = terms;
    void accept(Map<String, String> matches) {
      final next = <String>[];
      for (final term in missing) {
        final value = matches[term]?.trim();
        if (value == null || value.isEmpty) {
          next.add(term);
        } else {
          result[term] = value;
        }
      }
      missing = next;
    }

    accept(await bundled(missing, mode: BundledTranslationMode.override));
    if (missing.isEmpty) return result;
    try {
      accept(await optional(missing));
    } catch (_) {
      // The bundled fallback is independently usable without ffdkj.
    }
    if (missing.isNotEmpty) {
      accept(await bundled(missing, mode: BundledTranslationMode.missing));
    }
    return result;
  }

  Future<Map<String, String>> resolveFuzzy(List<String> canonicalTags) async {
    try {
      return await _dictionary.resolveFuzzy(canonicalTags);
    } catch (_) {
      return const {};
    }
  }

  Future<List<CompletionCandidate>> _searchOptionalDictionary(
    CompletionQuery query,
  ) async {
    try {
      return await _dictionary.search(query);
    } catch (_) {
      // ffdkj is user-installed optional data; bundled completion must remain
      // available when that database is absent, outdated, or damaged.
      return const [];
    }
  }
}
