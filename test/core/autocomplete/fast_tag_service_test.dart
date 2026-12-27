import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/autocomplete/completion_models.dart';
import 'package:lfn_launcher/core/autocomplete/fast_tag_service.dart';
import 'package:lfn_launcher/core/autocomplete/tag_catalog_repository.dart';
import 'package:lfn_launcher/core/autocomplete/tag_translation_lookup.dart';
import 'package:lfn_launcher/core/autocomplete/zh_dictionary_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database database;
  late TagCatalogRepository catalog;
  late FastTagService service;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    database = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await database.execute('''
      CREATE TABLE tags(id INTEGER PRIMARY KEY, name TEXT, category INTEGER, post_count INTEGER);
      CREATE TABLE aliases(id INTEGER PRIMARY KEY, tag_id INTEGER, alias TEXT);
      CREATE VIRTUAL TABLE tag_search USING fts5(term, search_key, tag_id UNINDEXED, kind UNINDEXED);
      CREATE TABLE zh_translations(tag TEXT PRIMARY KEY, zh_cn TEXT NOT NULL, mode INTEGER NOT NULL);
      INSERT INTO tags VALUES (1, 'masterpiece', 0, 1000);
      INSERT INTO tags VALUES (2, 'loundraw', 1, 500);
      INSERT INTO tag_search VALUES ('masterpiece', 'masterpiece', 1, 0);
      INSERT INTO zh_translations VALUES ('masterpiece', '杰作', 0);
      INSERT INTO zh_translations VALUES ('extra', '额外', 1);
      INSERT INTO zh_translations VALUES ('worst_quality', '最差质量', 0);
      INSERT INTO zh_translations VALUES ('new_tag', '新标签', 0);
    ''');
    catalog = TagCatalogRepository(database: database);
    service = FastTagService(
      catalog: catalog,
      dictionary: _FakeDictionary({
        'extra': '额外插画',
        'worst_quality': '极差质量',
        'ffdkj_only': '词库翻译',
      }),
    );
  });

  tearDown(() async {
    await catalog.dispose();
  });

  test('中英文前缀都能补全内置标签并直接显示翻译', () async {
    final english = await service.search(_query('mast'));
    final chinese = await service.search(_query('杰'));

    for (final result in [english, chinese]) {
      expect(result.single.canonicalTag, 'masterpiece');
      expect(result.single.translation, '杰作');
    }
    expect(english.single.matchKind, CompletionMatchKind.englishPrefix);
    expect(chinese.single.matchKind, CompletionMatchKind.chinesePrefix);
  });

  test('覆盖项优先，ffdkj 优于普通补充项，缺失项由内置库补齐', () async {
    final result = await service.resolve([
      'extra',
      'worst quality',
      'new_tag',
      'ffdkj_only',
    ], locale: 'zh-CN');

    expect(result, {
      'extra': '额外',
      'worst_quality': '极差质量',
      'new_tag': '新标签',
      'ffdkj_only': '词库翻译',
    });
  });

  test('反查按修正、词库、补缺排序，繁简合并查询后按原键返回', () async {
    final dictionary = _ReverseDictionary();
    final local = FastTagService(catalog: catalog, dictionary: dictionary);
    expect(await local.resolveChineseToEnglish(['額外', '额外']), {
      '額外': 'extra',
      '额外': 'extra',
    });
    expect(dictionary.requests, isEmpty);

    final result = await local.resolveChineseToEnglish([
      '額外',
      ' 最差質量 ',
      '最差质量',
      '新标签',
      '傑作',
      '未命中',
      ' ',
    ]);
    expect(result, {
      '額外': 'extra',
      '最差質量': 'dictionary_quality',
      '最差质量': 'dictionary_quality',
      '新标签': 'new_tag',
      '傑作': 'masterpiece',
    });
    expect(dictionary.requests, [
      ['最差质量', '新标签', '杰作', '未命中'],
    ]);
  });

  test('繁简转换及可选词库不可用时仍用原文查内置表', () async {
    final local = FastTagService(
      catalog: catalog,
      dictionary: _ThrowingDictionary(),
    );
    expect(await local.resolveChineseToEnglish(['杰作', '额外', '缺失']), {
      '杰作': 'masterpiece',
      '额外': 'extra',
    });
  });

  test('offline captions fill only missing canonical tags', () async {
    final offline = FastTagService(
      catalog: catalog,
      dictionary: _ThrowingDictionary(),
    );
    final lookup = TagTranslationLookup.fromResolver(
      (tags) => offline.resolve(tags, locale: 'zh-CN'),
    );
    addTearDown(lookup.dispose);
    expect(
      await lookup.translateBatch([
        '1girl',
        'solo',
        'blue eyes',
        'blue_eyes',
        'long hair',
        'xx_unrecognized',
      ]),
      {'1girl': '1个女孩', 'solo': '单人', 'blue_eyes': '蓝眼睛', 'long_hair': '长发'},
    );
    final installed = FastTagService(
      catalog: catalog,
      dictionary: _FakeDictionary({'blue_eyes': '蓝瞳'}),
    );
    expect(await installed.resolve(['blue eyes'], locale: 'zh-CN'), {
      'blue_eyes': '蓝瞳',
    });
    expect(await offline.resolve(['1girl'], locale: 'en-US'), isEmpty);
  });

  test('非中文界面不查询翻译层', () async {
    expect(await service.resolve(['extra'], locale: 'en-US'), isEmpty);
  });

  test('可选 ffdkj 数据库异常时仍保留内置补全与翻译', () async {
    final fallbackService = FastTagService(
      catalog: catalog,
      dictionary: _ThrowingDictionary(),
    );

    expect(
      (await fallbackService.search(_query('杰'))).single.canonicalTag,
      'masterpiece',
    );
    expect(
      await TagTranslationLookup.fromResolver(
        (tags) => fallbackService.resolve(tags, locale: 'zh-CN'),
        fuzzyResolver: fallbackService.resolveFuzzy,
      ).translateBatch(['new_tag', 'unknown_tag']),
      {'new_tag': '新标签'},
    );
  });

  test('年份画风自动补译且跳过画师标签，并识别内置与词库画师名', () async {
    final artistAwareService = FastTagService(
      catalog: catalog,
      dictionary: _FakeDictionary(
        const {'masterpiece': '杰作'},
        artistTags: const {'watakokyu', 'chen_bin'},
      ),
    );

    final resolved = await artistAwareService.resolve([
      'year_2025',
      'year_2026',
      'artist:watakokyu',
      'masterpiece',
    ], locale: 'zh-CN');
    expect(resolved, {
      'year_2025': '2025年画风',
      'year_2026': '2026年画风',
      'masterpiece': '杰作',
    });

    final artists = await artistAwareService.resolveArtistTags([
      'loundraw',
      'by_loundraw',
      'watakokyu',
      'chen_bin',
      'masterpiece',
      'vertical_portrait_composition',
    ]);
    expect(artists, {'loundraw', 'by_loundraw', 'watakokyu', 'chen_bin'});
  });
}

CompletionQuery _query(String token) => CompletionQuery(
  fullText: token,
  cursorPosition: token.length,
  token: token,
  replacementRange: TextReplacementRange(start: 0, end: token.length),
  existingTags: const {},
  limit: 20,
  locale: 'zh-CN',
);

class _FakeDictionary extends Fake implements ZhDictionaryService {
  _FakeDictionary(this.values, {this.artistTags = const {}});

  final Map<String, String> values;
  final Set<String> artistTags;

  @override
  Future<List<CompletionCandidate>> search(CompletionQuery query) async =>
      const [];

  @override
  Future<Map<String, String>> resolve(
    List<String> canonicalTags, {
    required String locale,
  }) async => {
    for (final tag in canonicalTags)
      tag: ?values[tag],
  };

  @override
  Future<Map<String, String>> resolveFuzzy(List<String> canonicalTags) async =>
      const {};

  @override
  Future<Set<String>> resolveArtistTags(List<String> canonicalTags) async => {
    for (final tag in canonicalTags)
      if (artistTags.contains(tag)) tag,
  };
}

class _ReverseDictionary extends Fake implements ZhDictionaryService {
  final requests = <List<String>>[];

  @override
  Future<String> toSimplifiedChinese(String input) async =>
      input.replaceAll('額', '额').replaceAll('質', '质').replaceAll('傑', '杰');

  @override
  Future<Map<String, String>> resolveChineseToEnglish(
    List<String> zhLabels,
  ) async {
    requests.add(zhLabels);
    return const {'额外': 'wrong', '最差质量': ' dictionary_quality ', '新标签': '  '};
  }
}

class _ThrowingDictionary extends Fake implements ZhDictionaryService {
  @override
  Future<String> toSimplifiedChinese(String input) =>
      Future.error(StateError('conversion table unavailable'));

  @override
  Future<Map<String, String>> resolveChineseToEnglish(List<String> zhLabels) =>
      Future.error(StateError('damaged ffdkj database'));

  @override
  Future<List<CompletionCandidate>> search(CompletionQuery query) =>
      Future.error(StateError('damaged ffdkj database'));

  @override
  Future<Map<String, String>> resolve(
    List<String> canonicalTags, {
    required String locale,
  }) => Future.error(StateError('damaged ffdkj database'));

  @override
  Future<Map<String, String>> resolveFuzzy(List<String> canonicalTags) =>
      Future.error(StateError('damaged ffdkj database'));
}
