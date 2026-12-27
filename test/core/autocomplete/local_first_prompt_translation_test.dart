import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/autocomplete/local_first_prompt_translation.dart';
import 'package:lfn_launcher/core/autocomplete/tag_translation_lookup.dart';

void main() {
  test('只把本地未命中的标签交给 AI 并按原语法合并结果', () async {
    final delegated = <List<String>>[];
    final pipeline = LocalFirstPromptTranslationPipeline(
      TagTranslationLookup.fromResolver(
        (tags) async => {
          if (tags.contains('masterpiece')) 'masterpiece': '杰作',
          if (tags.contains('worst_quality')) 'worst_quality': '最差质量',
        },
      ),
    );

    final result = await pipeline.translate(
      'masterpiece, 1.2::unknown_tag::, {worst_quality}',
      translateMissing: (tags) async {
        delegated.add(tags);
        return {'unknown_tag': '未知标签'};
      },
    );

    expect(delegated, [
      ['unknown_tag'],
    ]);
    expect(result?.text, '杰作, 1.2::未知标签::, {最差质量}');
    expect(result?.translatedTagCount, 3);
  });

  test('中文别名不改变英译中方向，模糊匹配与补译只填缺失键', () async {
    final lookup = TagTranslationLookup.fromResolver(
      (_) async => {'cat': '猫'},
      fuzzyResolver: (tags) async {
        expect(tags, ['star_mist']);
        return {'cat': '错误', 'star_mist': '  '};
      },
    );
    addTearDown(lookup.dispose);
    final pipeline = LocalFirstPromptTranslationPipeline(lookup);
    final result = await pipeline.translate(
      'cat, <random:猫,狗>, 1.2:: [star_mist] ::',
      enableZhToEn: true,
      translateMissing: (tags) async {
        expect(tags, ['star_mist']);
        return {'star_mist': '星雾', 'cat': '错误', 'other': '多余'};
      },
    );
    expect(result?.text, '猫, <random:猫,狗>, 1.2:: [星雾] ::');
    expect(lookup.cachedTranslation('cat'), '猫');
    expect(lookup.cachedTranslation('other'), isNull);
  });

  test('全部本地命中时不会调用 AI', () async {
    var called = false;
    final pipeline = LocalFirstPromptTranslationPipeline(
      TagTranslationLookup.fromResolver((tags) async => {'masterpiece': '杰作'}),
    );

    final result = await pipeline.translate(
      'masterpiece',
      translateMissing: (tags) async {
        called = true;
        return const {};
      },
    );

    expect(called, isFalse);
    expect(result?.text, '杰作');
  });

  test('完整委托未命中项由服务统一拆批调度', () async {
    final batches = <List<String>>[];
    final pipeline = LocalFirstPromptTranslationPipeline(
      TagTranslationLookup.fromResolver((tags) async => const {}),
    );
    final source = List.generate(10, (index) => 'unknown_$index').join(', ');

    final result = await pipeline.translate(
      source,
      translateMissing: (tags) async {
        batches.add(tags);
        return {for (final tag in tags) tag: '译$tag'};
      },
    );

    expect(batches.map((batch) => batch.length), [10]);
    expect(result?.translatedTagCount, 10);
  });

  group('中译英本地优先', () {
    late LocalFirstPromptTranslationPipeline pipeline;
    late List<List<String>> lookups;
    late List<List<String>> delegated;

    Future<Map<String, String>> unexpected(List<String> tags) async =>
        fail('不应调用此翻译方向：$tags');

    Future<Map<String, String>> fallback(List<String> labels) async {
      delegated.add(labels);
      return {
        for (final label in labels)
          if (label == '星雾') label: 'star_mist',
        '猫': 'wrong',
        'Blue_Eyes': 'wrong',
        '未请求': 'wrong',
      };
    }

    setUp(() {
      lookups = [];
      delegated = [];
      final lookup = TagTranslationLookup.fromResolver(
        (_) async => const {},
        chineseToEnglishResolver: (labels) async {
          lookups.add(labels);
          const entries = {'猫': 'cat', '貓': 'cat', '蓝眼睛': 'blue_eyes'};
          return {
            for (final label in labels)
              label: ?entries[label],
          };
        },
      );
      addTearDown(lookup.dispose);
      pipeline = LocalFirstPromptTranslationPipeline(lookup);
    });

    test('默认关闭，非英文目标和普通句子使用通用翻译', () async {
      expect(
        await pipeline.translate(
          '1.2::猫::',
          translateMissing: unexpected,
          translateMissingToEnglish: unexpected,
        ),
        isNull,
      );
      for (final target in ['zh-Hant', 'Japanese', 'French']) {
        expect(
          await pipeline.translate(
            '猫, 蓝眼睛',
            enableZhToEn: true,
            targetLanguage: target,
            translateMissing: unexpected,
            translateMissingToEnglish: unexpected,
          ),
          isNull,
        );
      }
      expect(lookups, isEmpty);
      for (final text in [
        '请画一只猫，它有蓝眼睛。',
        '猫, please draw it!',
        '1.2::猫::, 这是一句话.',
        '这是一只坐在窗边看着夜空的猫',
        'Please translate this sentence',
      ]) {
        expect(
          await pipeline.translate(
            text,
            enableZhToEn: true,
            translateMissing: unexpected,
            translateMissingToEnglish: unexpected,
          ),
          isNull,
          reason: text,
        );
      }
    });

    test('纯标签与带符号小数权重均只查中文正文', () async {
      for (final text in ['猫', '1.2::猫::', '  { -.5:: [ 猫 ] :: } ', '+1.20::猫::']) {
        final result = await pipeline.translate(
          text,
          enableZhToEn: true,
          targetLanguage: 'en-US',
          translateMissing: unexpected,
          translateMissingToEnglish: unexpected,
        );
        expect(result?.text, text.replaceAll('猫', 'cat'));
        expect(result?.translatedTagCount, 1);
      }
      expect(lookups, [
        ['猫'],
      ]);
    });

    test('混排只补缺一次，保护别名、原有英文、权重组、换行和本地缓存', () async {
      const source = '1.2:: 猫， [星雾] ::, Blue_Eyes, <random:貓,猫.>,\r\n'
          '  {貓, 蓝眼睛}, 星雾, <未请求>, \uE0000\uE001';
      const translated = '1.2:: cat， [star_mist] ::, Blue_Eyes, <random:貓,猫.>,\r\n'
          '  {cat, blue_eyes}, star_mist, <未请求>, \uE0000\uE001';
      for (var i = 0; i < 2; i++) {
        final result = await pipeline.translate(
          source,
          enableZhToEn: true,
          targetLanguage: '英語',
          translateMissing: unexpected,
          translateMissingToEnglish: fallback,
        );
        expect(result?.text, translated);
        expect(result?.translatedTagCount, 5);
      }
      expect(lookups, [
        ['猫', '星雾', '貓', '蓝眼睛'],
      ]);
      expect(delegated, [
        ['星雾'],
      ]);
    });

    test('单个缺失标签、全部未命中与部分补译都保留未解析原文', () async {
      final single = await pipeline.translate(
        '1.2::星雾::',
        enableZhToEn: true,
        translateMissing: unexpected,
        translateMissingToEnglish: fallback,
      );
      expect(single?.text, '1.2::star_mist::');
      final missing = await pipeline.translate(
        '未请求, {雲朵}，未请求',
        enableZhToEn: true,
        translateMissing: unexpected,
        translateMissingToEnglish: (labels) async {
          delegated.add(labels);
          return {'雲朵': 'cloud', '未请求': ' '};
        },
      );
      expect(missing?.text, '未请求, {cloud}，未请求');
      expect(missing?.translatedTagCount, 1);
      expect(delegated, [
        ['星雾'],
        ['未请求', '雲朵'],
      ]);
    });

    test('未配置补译时保留本地命中和未命中原文', () async {
      final result = await pipeline.translate(
        '猫, [ 雲霧 ], solo',
        enableZhToEn: true,
        translateMissing: unexpected,
      );
      expect(result?.text, 'cat, [ 雲霧 ], solo');
      expect(result?.translatedTagCount, 1);
    });
  });

  test('中文输入、非中文目标和普通句子保留原通用翻译流程', () async {
    final pipeline = LocalFirstPromptTranslationPipeline(
      TagTranslationLookup.fromResolver((tags) async => const {}),
    );
    Future<Map<String, String>> unused(List<String> tags) async => const {};

    expect(
      await pipeline.translate('杰作, 女孩', translateMissing: unused),
      isNull,
    );
    expect(
      await pipeline.translate(
        'masterpiece',
        targetLanguage: 'English',
        translateMissing: unused,
      ),
      isNull,
    );
    expect(
      await pipeline.translate(
        'Please translate this sentence!',
        translateMissing: unused,
      ),
      isNull,
    );
  });

  test('英译中本地优先流程跳过画师前缀标签，不交给 AI 翻译', () async {
    final delegated = <List<String>>[];
    final pipeline = LocalFirstPromptTranslationPipeline(
      TagTranslationLookup.fromResolver(
        (tags) async => {if (tags.contains('1girl')) '1girl': '单人女性'},
      ),
    );

    final result = await pipeline.translate(
      '1girl, 0.8::artist:chen_bin::, 1.4::artist:watakokyu::, '
      'atmospheric_emotional_storytelling',
      translateMissing: (tags) async {
        delegated.add(tags);
        return {'atmospheric_emotional_storytelling': '富有情感氛围的叙事'};
      },
    );

    expect(delegated, [
      ['atmospheric_emotional_storytelling'],
    ]);
    expect(
      result?.text,
      '单人女性, 0.8::artist:chen_bin::, 1.4::artist:watakokyu::, 富有情感氛围的叙事',
    );
    expect(result?.translatedTagCount, 2);
  });
}
