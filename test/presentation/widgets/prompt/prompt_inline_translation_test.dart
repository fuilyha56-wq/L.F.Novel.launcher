import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/autocomplete/common_tag_translations.dart';
import 'package:lfn_launcher/core/autocomplete/prompt_phrase_translator.dart';
import 'package:lfn_launcher/core/autocomplete/tag_translation_lookup.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/presentation/providers/autocomplete_services_provider.dart';
import 'package:lfn_launcher/presentation/providers/prompt_inline_translation_settings.dart';
import 'package:lfn_launcher/presentation/widgets/common/themed_input.dart';
import 'package:lfn_launcher/presentation/widgets/prompt/prompt_inline_translation.dart';

import '../../../helpers/memory_local_storage.dart';

void main() {
  for (final width in [320.0, 700.0]) {
    testWidgets(
      'existing weighted tags, scrolling and live settings at $width',
      (tester) async {
        const original = '1girl, 1.25::blue eyes::, solo';
        final source = TextEditingController(text: original)
          ..selection = const TextSelection(baseOffset: 0, extentOffset: 5);
        addTearDown(source.dispose);
        final lookup = TagTranslationLookup.fromResolver(
          (tags) async => {
            for (final tag in tags)
              tag: ?commonTagTranslations[tag],
          },
        );
        addTearDown(lookup.dispose);
        final container = ProviderContainer(
          overrides: [
            localStorageServiceProvider.overrideWith(
              (ref) => MemoryLocalStorage(),
            ),
            tagTranslationLookupProvider.overrideWithValue(lookup),
          ],
        );
        addTearDown(container.dispose);
        final setting = container.read(
          promptInlineTranslationSettingsProvider.notifier,
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: width,
                  height: 180,
                  child: PromptInlineTranslation(
                    controller: source,
                    eligible: true,
                    builder: (style, strut) => ThemedInput(
                      controller: source,
                      style: style,
                      strutStyle: strut,
                      maxLines: null,
                      expands: true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final editor = tester.state<EditableTextState>(
          find.byType(EditableText),
        );
        final before = source.value;
        final captions = find.byWidgetPredicate(
          (w) =>
              w is CustomPaint && w.foregroundPainter is PromptCaptionPainter,
        );
        Iterable<String> labels() =>
            (tester.widget<CustomPaint>(captions).foregroundPainter!
                    as PromptCaptionPainter)
                .visibleLabels(editor.renderEditable)
                .map((item) => item.text);
        expect(captions, findsNothing);
        await setting.set(true);
        await tester.pumpAndSettle();
        expect(labels(), containsAll(['1个女孩', '蓝眼睛', '单人']));
        expect(source.value, before);
        expect(
          tester.state<EditableTextState>(find.byType(EditableText)),
          same(editor),
        );
        expect(tester.testTextInput.isVisible, isFalse);
        await setting.set(false);
        await tester.pumpAndSettle();
        expect(captions, findsNothing);
        expect(source.value, before);
        await setting.set(true);
        source.text = [
          '1girl',
          ...List.filled(16, 'solo'),
          'blue_eyes',
        ].join('\n');
        await tester.pumpAndSettle();
        final offset = editor.renderEditable.offset;
        offset.jumpTo(0);
        await tester.pumpAndSettle();
        expect(labels(), contains('1个女孩'));
        expect(labels(), isNot(contains('蓝眼睛')));
        await tester.drag(find.byType(EditableText), const Offset(0, -1100));
        await tester.pumpAndSettle();
        expect(labels(), contains('蓝眼睛'));
        expect(labels(), isNot(contains('1个女孩')));
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'skip composition; late dictionary results never label a new draft',
    (tester) async {
      final source = TextEditingController(text: 'cat');
      addTearDown(source.dispose);
      final late = Completer<Map<String, String>>();
      final requests = <String>[];
      final lookup = TagTranslationLookup.fromResolver((tags) async {
        requests.addAll(tags);
        if (tags.contains('cat')) return late.future;
        return {'dog': '狗'};
      });
      addTearDown(lookup.dispose);
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWith(
            (ref) => MemoryLocalStorage(),
          ),
          tagTranslationLookupProvider.overrideWithValue(lookup),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(promptInlineTranslationSettingsProvider.notifier)
          .set(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: PromptInlineTranslation(
                controller: source,
                eligible: true,
                builder: (style, strut) => TextField(
                  controller: source,
                  style: style,
                  strutStyle: strut,
                  maxLines: null,
                ),
              ),
            ),
          ),
        ),
      );
      source.value = const TextEditingValue(
        text: 'do',
        composing: TextRange(start: 0, end: 2),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(requests, ['cat']);
      source.text = 'dog';
      await tester.pump(const Duration(milliseconds: 250));
      late.complete({'cat': '猫'});
      await tester.pumpAndSettle();
      final editor = tester.state<EditableTextState>(find.byType(EditableText));
      final paint = tester.widget<CustomPaint>(
        find.byWidgetPredicate(
          (w) =>
              w is CustomPaint && w.foregroundPainter is PromptCaptionPainter,
        ),
      );
      expect(
        (paint.foregroundPainter! as PromptCaptionPainter)
            .visibleLabels(editor.renderEditable)
            .map((label) => label.text),
        ['狗'],
      );
      expect(source.text, 'dog');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'artist tags and redundant English echoes produce no inline captions',
    (tester) async {
      const original =
          '0.8::artist:chen_bin::, 1.4::artist:watakokyu::, '
          '0.9::artist:loundraw::, loundraw, 1girl';
      final source = TextEditingController(text: original);
      addTearDown(source.dispose);
      final lookup = TagTranslationLookup.fromResolver(
        (tags) async => {
          'chen_bin': '陈斌',
          'watakokyu': '我呼吸',
          'loundraw': 'loundraw',
          '1girl': '单人女性',
        },
      );
      addTearDown(lookup.dispose);
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWith(
            (ref) => MemoryLocalStorage(),
          ),
          tagTranslationLookupProvider.overrideWithValue(lookup),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(promptInlineTranslationSettingsProvider.notifier)
          .set(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 220,
                child: PromptInlineTranslation(
                  controller: source,
                  eligible: true,
                  builder: (style, strut) => TextField(
                    controller: source,
                    style: style,
                    strutStyle: strut,
                    maxLines: null,
                    expands: true,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final editor = tester.state<EditableTextState>(find.byType(EditableText));
      final paint = tester.widget<CustomPaint>(
        find.byWidgetPredicate(
          (w) =>
              w is CustomPaint && w.foregroundPainter is PromptCaptionPainter,
        ),
      );
      final labels = (paint.foregroundPainter! as PromptCaptionPainter)
          .visibleLabels(editor.renderEditable)
          .map((item) => item.text)
          .toList();
      expect(labels, ['单人女性']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'long wrapped natural-language phrases translate remotely and flow across multiple lines',
    (tester) async {
      const sentence =
          'quiet_dim_Rhodes_Island_bedroom_interior_beside_a_tall_'
          'rain-streaked_glass_window_overlooking_a_deep_midnight-blue_'
          'rainy_sky_with_softly_blurred_distant_city_lights';
      const expectedZh =
          '安静昏暗的罗德岛卧室内部，旁边是一扇高高的雨纹玻璃窗，俯瞰着深蓝色的雨夜天空，远处的城市灯光柔和模糊';
      final source = TextEditingController(text: sentence);
      addTearDown(source.dispose);
      final lookup = TagTranslationLookup.fromResolver((_) async => const {});
      addTearDown(lookup.dispose);
      final dio = Dio()
        ..httpClientAdapter = _StaticResponseAdapter(
          jsonEncode([
            [
              [expectedZh, sentence, null, null, 1],
            ],
            null,
            'en',
          ]),
        );
      final translator = PromptPhraseTranslator(dio: dio);
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWith(
            (ref) => MemoryLocalStorage(),
          ),
          tagTranslationLookupProvider.overrideWithValue(lookup),
          promptPhraseTranslatorProvider.overrideWithValue(translator),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(promptInlineTranslationSettingsProvider.notifier)
          .set(true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 240,
                height: 360,
                child: PromptInlineTranslation(
                  controller: source,
                  eligible: true,
                  builder: (style, strut) => TextField(
                    controller: source,
                    style: style,
                    strutStyle: strut,
                    maxLines: null,
                    expands: true,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final editor = tester.state<EditableTextState>(find.byType(EditableText));
      final paint = tester.widget<CustomPaint>(
        find.byWidgetPredicate(
          (w) =>
              w is CustomPaint && w.foregroundPainter is PromptCaptionPainter,
        ),
      );
      final segments = (paint.foregroundPainter! as PromptCaptionPainter)
          .visibleLabels(editor.renderEditable)
          .toList();
      expect(segments.length, greaterThanOrEqualTo(2));
      expect(segments.map((item) => item.text).join(), expectedZh);
      expect(
        segments.map((item) => item.box.top.round()).toSet().length,
        greaterThanOrEqualTo(2),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

class _StaticResponseAdapter implements HttpClientAdapter {
  _StaticResponseAdapter(this._body);

  final String _body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      _body,
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
