import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/platform/platform_capabilities.dart';
import 'package:lfn_launcher/presentation/adaptive/interaction_policy.dart';
import 'package:lfn_launcher/presentation/widgets/prompt/tag_editor_capsule.dart';
import 'package:lfn_launcher/presentation/widgets/prompt/tag_editor_view.dart';

import 'tag_mode_prompt_field_test.dart' show pumpEditor;

void main() {
  group('mobile tag input focus', () {
    setUp(() {
      PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
        TargetPlatform.android,
      );
    });
    tearDown(() => PlatformCapabilities.debugOverride = null);

    final mode = find.byKey(const ValueKey('tag-mode-button'));
    final add = find.byKey(const ValueKey('tag-add-button'));
    final addition = find.byKey(const ValueKey('tag-add-input'));
    final inline = find.byKey(const ValueKey('tag-input-0'));
    final catLabel = find
        .descendant(
          of: find.byType(TagEditorCapsule),
          matching: find.text('cat'),
        )
        .hitTestable();

    Future<TextEditingController> openTags(
      WidgetTester tester, {
      FocusNode? sourceFocus,
    }) async {
      final source = TextEditingController(text: 'cat');
      addTearDown(source.dispose);
      await pumpEditor(
        tester,
        source,
        locale: const Locale('en'),
        sourceFocusNode: sourceFocus,
      );
      await tester.tap(mode);
      await tester.pumpAndSettle();
      return source;
    }

    testWidgets('switching back to text waits for a tap', (tester) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      await openTags(tester, sourceFocus: focus);
      await tester.tap(mode);
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isFalse);
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.tap(find.byType(EditableText));
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('active comma continues into the next tag', (tester) async {
      final source = await openTags(tester);
      await tester.tap(catLabel);
      await tester.pumpAndSettle();
      await tester.tap(catLabel);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(inline).focusNode!.hasFocus, isTrue);
      await tester.enterText(inline, 'cat,');
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(addition).focusNode!.hasFocus, isTrue);
      await tester.enterText(addition, 'dog');
      await tester.pumpAndSettle();
      expect(source.text, 'cat,dog');
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('suggestion keeps the add field until an outside tap', (
      tester,
    ) async {
      final source = await openTags(tester);
      await tester.tap(add);
      await tester.pumpAndSettle();
      final field = tester.widget<TextField>(addition);
      field.controller!.value = const TextEditingValue(
        text: 'dog, ',
        selection: TextSelection.collapsed(offset: 5),
      );
      await tester.pumpAndSettle();
      expect(source.text, 'cat, dog, ');
      expect(field.focusNode!.hasFocus, isTrue);
      expect(
        tester.widget<TextField>(addition).controller,
        same(field.controller),
      );
      await tester.tapAt(const Offset(10, 20));
      await tester.pumpAndSettle();
      expect(addition, findsNothing);
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('blur cancels a pending comma continuation', (tester) async {
      final source = await openTags(tester);
      await tester.tap(catLabel);
      await tester.pumpAndSettle();
      await tester.tap(catLabel);
      await tester.pumpAndSettle();
      final field = tester.widget<TextField>(inline);
      field.controller!.value = const TextEditingValue(
        text: 'dog,',
        selection: TextSelection.collapsed(offset: 4),
      );
      field.focusNode!.unfocus();
      await tester.idle();
      await tester.pumpAndSettle();
      expect(source.text, 'dog,');
      expect(addition, findsNothing);
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('IME commit on blur never focuses a new capsule', (
      tester,
    ) async {
      final source = await openTags(tester);
      await tester.tap(add);
      await tester.pumpAndSettle();
      final field = tester.widget<TextField>(addition);
      expect(field.focusNode!.hasFocus, isTrue);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '猫',
          composing: TextRange(start: 0, end: 1),
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      await tester.pump();
      field.focusNode!.unfocus();
      await tester.idle();
      field.controller!.clearComposing();
      await tester.pumpAndSettle();
      expect(source.text, 'cat, 猫');
      expect(tester.testTextInput.isVisible, isFalse);
      expect(add, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('touch blank taps clear selection inside and outside editor', (
    tester,
  ) async {
    final source = TextEditingController(text: 'cat, dog');
    addTearDown(source.dispose);
    await pumpEditor(tester, source);
    await tester.tap(find.byKey(const ValueKey('tag-mode-button')));
    await tester.pumpAndSettle();
    for (final outside in [false, true]) {
      await tester.tap(find.byType(TagEditorCapsule).first);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tag-action-toolbar')), findsOneWidget);
      await tester.tapAt(
        outside
            ? const Offset(10, 20)
            : tester.getRect(find.byType(TagEditorView)).bottomLeft +
                  const Offset(20, -30),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tag-action-toolbar')), findsNothing);
      expect(
        tester
            .widgetList<TagEditorCapsule>(find.byType(TagEditorCapsule))
            .every((tag) => !tag.selected),
        isTrue,
      );
      expect(source.text, 'cat, dog');
    }
  });

  for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
    for (final scale in [1.0, 3.0]) {
      testWidgets('touch toolbar edits directly at $width/$scale', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(Size(width, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final source = TextEditingController(text: 'cat, dog');
        addTearDown(source.dispose);
        await pumpEditor(tester, source, width: width, scale: scale);
        await tester.tap(find.byKey(const ValueKey('tag-mode-button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(TagEditorCapsule).first);
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('tag-action-toolbar')),
            matching: find.byIcon(Icons.add),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('tag-action-toolbar')),
          findsOneWidget,
        );
        final edit = find.byKey(const ValueKey('tag-edit-button'));
        expect(edit.hitTestable(), findsOneWidget);
        expect(tester.getSize(edit).height, greaterThanOrEqualTo(48));
        await tester.tap(edit);
        await tester.pumpAndSettle();
        final input = find.byKey(const ValueKey('tag-input-0'));
        expect(input, findsOneWidget);
        await tester.enterText(input, 'kitten');
        await tester.pumpAndSettle();
        expect(source.text, contains('kitten'));
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('pointer toolbar keeps its existing actions', (tester) async {
    final source = TextEditingController(text: 'cat, dog');
    addTearDown(source.dispose);
    await pumpEditor(
      tester,
      source,
      policy: const InteractionPolicy(
        modality: InteractionModality.pointer,
        touchAvailable: false,
        precisePointerAvailable: true,
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey('tag-mode-button')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byType(TagEditorCapsule).first,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tag-action-toolbar')), findsOneWidget);
    expect(find.byKey(const ValueKey('tag-edit-button')), findsNothing);
  });
}
