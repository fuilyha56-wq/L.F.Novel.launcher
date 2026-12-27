import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/autocomplete/autocomplete_cache_database.dart';
import 'package:lfn_launcher/core/autocomplete/prompt_phrase_translator.dart';

void main() {
  test('prepareForTranslation 保留专有名词大小写并剥离权重与下划线', () {
    expect(
      PromptPhraseTranslator.prepareForTranslation(
        r'1.4::quiet\_dim\_Rhodes\_Island\_bedroom\_interior::',
      ),
      'quiet dim Rhodes Island bedroom interior',
    );
    expect(
      PromptPhraseTranslator.prepareForTranslation(
        '{{dozens_of_fluttering_loose_parchment_pages}}',
      ),
      'dozens of fluttering loose parchment pages',
    );
    expect(
      PromptPhraseTranslator.isTranslatableCandidate('artist:watakokyu'),
      isFalse,
    );
    expect(PromptPhraseTranslator.isTranslatableCandidate('2026年画风'), isFalse);
    expect(PromptPhraseTranslator.isTranslatableCandidate('1'), isFalse);
    expect(
      PromptPhraseTranslator.isTranslatableCandidate(
        'atmospheric_emotional_storytelling',
      ),
      isTrue,
    );
  });

  test('跳过显式画师前缀与词库画师名，仅翻译自然语言与短语', () async {
    final requestedQueries = <String>[];
    final dio = Dio()
      ..httpClientAdapter = _RouterAdapter((options) async {
        final form = options.data as Map;
        final query = form['q'] as String;
        requestedQueries.add(query);
        return _jsonResponse([
          [
            ['鸣潮官方画风', query, null, null, 1],
          ],
          null,
          'en',
        ]);
      });

    final translator = PromptPhraseTranslator(
      dio: dio,
      resolveArtistTags: (tags) async => {
        for (final tag in tags)
          if (const {'ningen_mame', 'loundraw', 'chen_bin'}.contains(tag)) tag,
      },
    );

    final result = await translator.translatePhrases([
      '0.8::artist:chen_bin::',
      '1.4::artist:watakokyu::',
      'ningen_mame',
      'loundraw',
      'wuthering_waves_official_art_style',
    ]);

    expect(result, {'wuthering_waves_official_art_style': '鸣潮官方画风'});
    expect(requestedQueries, ['wuthering waves official art style']);
  });

  test('命中本地缓存时不发起远程请求，清空代次变化时不回写陈旧缓存', () async {
    var networkCalls = 0;
    final cache = _MemoryAiCache();
    cache.store(
      route: PromptPhraseTranslator.machineRouteFingerprint,
      version: PromptPhraseTranslator.machinePromptVersion,
      values: {'vertical_portrait_composition': '竖幅人像构图'},
    );

    final dio = Dio()
      ..httpClientAdapter = _RouterAdapter((options) async {
        networkCalls++;
        cache.clearGeneration++;
        return _jsonResponse([
          [
            ['富有情感氛围的叙事', 'atmospheric emotional storytelling', null, null, 1],
          ],
          null,
          'en',
        ]);
      });

    final translator = PromptPhraseTranslator(dio: dio, cache: cache);
    final first = await translator.translatePhrases([
      'vertical_portrait_composition',
    ]);
    expect(first, {'vertical_portrait_composition': '竖幅人像构图'});
    expect(networkCalls, 0);

    final second = await translator.translatePhrases([
      'atmospheric_emotional_storytelling',
    ]);
    expect(second, {'atmospheric_emotional_storytelling': '富有情感氛围的叙事'});
    expect(networkCalls, 1);
    expect(
      cache.entries[PromptPhraseTranslator
          .machineRouteFingerprint]?['atmospheric_emotional_storytelling'],
      isNull,
    );
  });

  test('已配置提示词助手时优先调用 LLM，异常时自动回退内置翻译并写入缓存', () async {
    var failLlm = false;
    final llmCalls = <List<String>>[];
    final cache = _MemoryAiCache();
    final dio = Dio()
      ..httpClientAdapter = _RouterAdapter((options) async {
        return _jsonResponse([
          [
            ['悬浮在半空中的发光日记本', 'glowing open hardcover diary', null, null, 1],
          ],
          null,
          'en',
        ]);
      });

    final translator = PromptPhraseTranslator(
      dio: dio,
      cache: cache,
      isLlmEnabled: () => true,
      llmRouteFingerprint: () => 'provider/model',
      llmPromptVersion: () => 2,
      translateWithLlm: (phrases) async {
        llmCalls.add(phrases);
        if (failLlm) throw StateError('llm offline');
        return {'quiet dim Rhodes Island bedroom': '安静昏暗的罗德岛卧室'};
      },
    );

    final fromLlm = await translator.translatePhrases([
      'quiet_dim_Rhodes_Island_bedroom',
    ]);
    expect(fromLlm, {'quiet_dim_rhodes_island_bedroom': '安静昏暗的罗德岛卧室'});
    expect(llmCalls, [
      ['quiet dim Rhodes Island bedroom'],
    ]);
    expect(
      cache.entries['provider/model']?['quiet_dim_rhodes_island_bedroom'],
      '安静昏暗的罗德岛卧室',
    );

    failLlm = true;
    final fromMachine = await translator.translatePhrases([
      'glowing_open_hardcover_diary',
    ]);
    expect(fromMachine, {'glowing_open_hardcover_diary': '悬浮在半空中的发光日记本'});
    expect(
      cache.entries[PromptPhraseTranslator
          .machineRouteFingerprint]?['glowing_open_hardcover_diary'],
      '悬浮在半空中的发光日记本',
    );
  });

  test('Google GTX 批量换行漂移时自动逐条重译，失败时回退 MyMemory 并过滤报错与原文回显', () async {
    final googleQueries = <String>[];
    final myMemoryQueries = <String>[];
    var failGoogle = false;

    final dio = Dio()
      ..httpClientAdapter = _RouterAdapter((options) async {
        if (options.uri.host == 'translate.googleapis.com') {
          if (failGoogle) {
            throw DioException.connectionTimeout(
              timeout: const Duration(seconds: 1),
              requestOptions: options,
            );
          }
          final query = (options.data as Map)['q'] as String;
          googleQueries.add(query);
          if (query.contains('\n')) {
            // Simulate mismatched line count on batch response.
            return _jsonResponse([
              [
                ['合并错位输出', query, null, null, 1],
              ],
              null,
              'en',
            ]);
          }
          final translated = query == 'vertical portrait composition'
              ? '竖幅人像构图'
              : '数十张飞舞的散落羊皮纸页';
          return _jsonResponse([
            [
              [translated, query, null, null, 1],
            ],
            null,
            'en',
          ]);
        }
        final query = options.queryParameters['q'] as String;
        myMemoryQueries.add(query);
        if (query == 'rate limited phrase') {
          return _jsonResponse({
            'responseStatus': 200,
            'responseData': {
              'translatedText':
                  'MYMEMORY WARNING: YOU USED ALL AVAILABLE FREE TRANSLATIONS',
            },
          });
        }
        if (query == 'echoed token') {
          return _jsonResponse({
            'responseStatus': 200,
            'responseData': {'translatedText': 'echoed token'},
          });
        }
        return _jsonResponse({
          'responseStatus': 200,
          'responseData': {'translatedText': '深蓝色雨夜天空'},
        });
      });

    final translator = PromptPhraseTranslator(dio: dio);

    final aligned = await translator.translatePhrases([
      'vertical_portrait_composition',
      'dozens_of_fluttering_loose_parchment_pages',
    ]);
    expect(aligned, {
      'vertical_portrait_composition': '竖幅人像构图',
      'dozens_of_fluttering_loose_parchment_pages': '数十张飞舞的散落羊皮纸页',
    });
    expect(googleQueries, hasLength(3));

    failGoogle = true;
    final fallback = await translator.translatePhrases([
      'deep_midnight_blue_rainy_sky',
      'rate_limited_phrase',
      'echoed_token',
    ]);
    expect(fallback, {'deep_midnight_blue_rainy_sky': '深蓝色雨夜天空'});
    expect(myMemoryQueries, hasLength(3));
  });
}

ResponseBody _jsonResponse(Object payload) => ResponseBody.fromString(
  jsonEncode(payload),
  200,
  headers: {
    Headers.contentTypeHeader: ['application/json; charset=utf-8'],
  },
);

class _RouterAdapter implements HttpClientAdapter {
  _RouterAdapter(this._handler);

  final Future<ResponseBody> Function(RequestOptions options) _handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => _handler(options);

  @override
  void close({bool force = false}) {}
}

class _MemoryAiCache extends Fake implements AutocompleteCacheDatabase {
  final Map<String, Map<String, String>> entries = {};
  int clearGeneration = 0;

  void store({
    required String route,
    required int version,
    required Map<String, String> values,
  }) {
    entries.putIfAbsent(route, () => <String, String>{}).addAll(values);
  }

  @override
  int get aiTranslationClearGeneration => clearGeneration;

  @override
  Future<Map<String, String>> getAiTranslations({
    required List<String> tags,
    required String locale,
    required String routeFingerprint,
    required int promptVersion,
  }) async {
    final bucket = entries[routeFingerprint];
    if (bucket == null) return const {};
    return {
      for (final tag in tags)
        if (bucket[tag] != null) tag: bucket[tag]!,
    };
  }

  @override
  Future<void> putAiTranslations({
    required Map<String, String> translations,
    required String locale,
    required String routeFingerprint,
    required int promptVersion,
  }) async {
    entries
        .putIfAbsent(routeFingerprint, () => <String, String>{})
        .addAll(translations);
  }
}
