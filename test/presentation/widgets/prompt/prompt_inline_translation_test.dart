import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/autocomplete/common_tag_translations.dart';
import 'package:lfn_launcher/core/autocomplete/tag_translation_lookup.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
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
              if (commonTagTranslations[tag] case final text?) tag: text,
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
}
