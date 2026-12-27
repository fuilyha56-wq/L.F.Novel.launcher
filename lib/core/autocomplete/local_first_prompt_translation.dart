import 'tag_translation_lookup.dart';

typedef MissingTagTranslator =
    Future<Map<String, String>> Function(List<String> canonicalTags);

/// Translates tag prompts locally first and delegates only unresolved tags.
///
/// Returning `null` leaves prose, disabled directions and unsupported language
/// pairs to the caller's general-purpose translator.
class LocalFirstPromptTranslationPipeline {
  const LocalFirstPromptTranslationPipeline(this._localTranslations);

  final TagTranslationLookup _localTranslations;

  static final RegExp _chineseCharacter = RegExp(r'[\u3400-\u9fff]');
  static final RegExp _chineseTargetLanguage = RegExp(
    r'^(?:zh(?:[-_][a-z0-9]+)*|(?:(?:simplified|traditional) )?chinese|(?:[简簡繁][体體])?中文)(?:\s*[（(][^)）]+[)）])?$',
  );
  static final RegExp _englishTargetLanguage = RegExp(
    r'^(?:en(?:[-_][a-z0-9]+)*|english|英文|英[语語])(?:\s*[（(][^)）]+[)）])?$',
  );
  static final RegExp _canonicalTag = RegExp(r'^[a-z0-9_():.!+\-]+$');
  static final RegExp _sentencePunctuation = RegExp(
    r'[。！？；：?;]|[.!](?:\s|$)',
  );
  static final RegExp _words = RegExp(r'\S+');
  static final RegExp _sentenceStart = RegExp(
    r'^(?:请帮|請幫|请把|請把|请将|請將|这是|這是|我想|我希望|please\s|this is\s)',
    caseSensitive: false,
  );

  static bool _looksLikeProse(String label) =>
      _sentenceStart.hasMatch(label) ||
      _chineseCharacter.allMatches(label).length > 12 ||
      _words.allMatches(label).length > 4;

  Future<TagTextTranslation?> translate(
    String input, {
    String? targetLanguage,
    bool enableZhToEn = false,
    required MissingTagTranslator translateMissing,
    MissingTagTranslator? translateMissingToEnglish,
  }) async {
    final payloads = TagTranslationLookup.extractTagPayloads(input);
    if (payloads.isEmpty) {
      // No editable label (e.g. an alias or a masked literal) to delegate.
      return input.trim().isEmpty
          ? null
          : TagTextTranslation(text: input, translatedTagCount: 0);
    }
    final toEnglish = payloads.any(_chineseCharacter.hasMatch);
    if (toEnglish && !enableZhToEn) return null;
    final requestedLanguage = targetLanguage?.trim().toLowerCase() ?? '';
    final target = toEnglish ? _englishTargetLanguage : _chineseTargetLanguage;
    if (requestedLanguage.isNotEmpty && !target.hasMatch(requestedLanguage)) {
      return null;
    }
    // Inspect only the label, not decimal weights or punctuation inside aliases.
    if (payloads.any(_sentencePunctuation.hasMatch)) return null;

    final plan = toEnglish
        ? await _localTranslations.prepareChineseToEnglishPlan(input)
        : await _localTranslations.prepareTagTextTranslation(input);
    // A long but exact dictionary label is still a tag. Only apply prose
    // heuristics to unknown labels, using the original spaces, not underscores.
    for (final label in payloads) {
      if (!_looksLikeProse(label)) continue;
      final key = toEnglish ? label : TagTranslationLookup.normalizeTag(label);
      if (!plan.localTranslations.containsKey(key)) return null;
    }
    final missing = toEnglish
        ? plan.unresolvedTags
        : plan.unresolvedTags
            .where((tag) => !TagTranslationLookup.isArtistTag(tag))
            .toList(growable: false);
    if (missing.isEmpty) return plan.render();
    if (!toEnglish && missing.any((tag) => !_canonicalTag.hasMatch(tag))) {
      return null;
    }

    final translate = toEnglish ? translateMissingToEnglish : translateMissing;
    if (translate == null) return plan.render();
    final response = await translate(missing);
    // Ignore unsolicited keys both in the rendered prompt and in future calls.
    final delegated = {
      for (final tag in missing)
        tag: ?response[tag],
    };
    if (toEnglish) {
      _localTranslations.addChineseToEnglishTranslations(delegated);
    } else {
      _localTranslations.addTranslations(delegated);
    }
    return plan.render(delegated);
  }
}
