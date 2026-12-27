import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/autocomplete/autocomplete_providers.dart';
import '../../core/autocomplete/autocomplete_settings.dart';
import '../../core/autocomplete/llm_translation_resolver.dart';
import '../../core/autocomplete/prompt_phrase_translator.dart';
import '../../core/autocomplete/tag_library_completion_source.dart';
import '../../core/autocomplete/tag_translation_lookup.dart';
import 'alias_resolver_service.dart';
import '../prompt_assistant/providers/prompt_assistant_config_provider.dart';
import '../prompt_assistant/services/prompt_assistant_service.dart';
import '../prompt_assistant/services/prompt_assistant_tag_translation.dart';

final llmTranslationResolverProvider = Provider<LlmTranslationResolver>((ref) {
  return LlmTranslationResolver(
    service: PromptAssistantTagTranslation(
      ref.watch(promptAssistantServiceProvider),
    ),
    cache: ref.watch(autocompleteCacheDatabaseProvider),
    isEnabled: () =>
        ref.read(autocompleteSettingsProvider).llmTranslationEnabled,
  );
});

/// Remote fallback translator for unresolved tags and long natural-language
/// phrases in active prompt editors. Returns `null` when a standalone test
/// overrides [tagTranslationLookupProvider] with an isolated fake resolver.
final promptPhraseTranslatorProvider = Provider<PromptPhraseTranslator?>((ref) {
  if (!ref.watch(tagTranslationLookupProvider).supportsRemoteFallback) {
    return null;
  }
  final dio = ref.watch(promptAssistantDioProvider);
  final cache = ref.watch(autocompleteCacheDatabaseProvider);
  final fastTags = ref.watch(fastTagServiceProvider);
  final assistant = ref.watch(promptAssistantServiceProvider);
  return PromptPhraseTranslator(
    dio: dio,
    cache: cache,
    resolveArtistTags: fastTags.resolveArtistTags,
    isLlmEnabled: () => ref.read(promptAssistantConfigProvider).enabled,
    llmRouteFingerprint: assistant.translateRouteFingerprint,
    llmPromptVersion: () => PromptAssistantService.tagTranslationPromptVersion,
    translateWithLlm: (phrases) async {
      final sessionId =
          'inline-phrase-${DateTime.now().microsecondsSinceEpoch}';
      final result = await assistant.translateNaturalLanguageTags(
        phrases,
        sessionId: sessionId,
      );
      return result.translations;
    },
  );
});

final tagLibraryCompletionSourceProvider = Provider<TagLibraryCompletionSource>(
  (ref) => TagLibraryCompletionSource(
    searchEntries: (query, limit) => ref
        .read(aliasResolverServiceProvider.notifier)
        .searchEntries(query, limit: limit)
        .map(
          (entry) => LibraryCompletionEntry(
            name: entry.name,
            contentPreview: entry.contentPreview,
            useCount: entry.useCount,
          ),
        )
        .toList(growable: false),
  ),
);

final autocompleteServicesProvider = Provider<AutocompleteServices>((ref) {
  final fastTags = ref.watch(fastTagServiceProvider);
  return AutocompleteServices(
    localSources: ref.watch(autocompleteLocalSourcesProvider),
    tagLookupSources: [fastTags],
    dictionaryTranslations: fastTags,
    llmTranslations: ref.watch(llmTranslationResolverProvider),
    danbooru: ref.watch(danbooruCompletionSourceProvider),
    libraryAliases: ref.watch(tagLibraryCompletionSourceProvider),
  );
});
