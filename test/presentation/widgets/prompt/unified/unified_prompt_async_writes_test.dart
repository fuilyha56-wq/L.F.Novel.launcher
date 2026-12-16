import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/models/tag_library/tag_library_entry.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/prompt_assistant/providers/prompt_assistant_history_provider.dart';
import 'package:lfn_launcher/presentation/prompt_assistant/providers/prompt_assistant_state_provider.dart';
import 'package:lfn_launcher/presentation/prompt_assistant/services/prompt_assistant_service.dart';
import 'package:lfn_launcher/presentation/providers/prompt_editor_preferences_provider.dart';
import 'package:lfn_launcher/presentation/providers/tag_library_page_provider.dart';
import 'package:lfn_launcher/presentation/widgets/prompt/unified/unified_prompt_config.dart';
import 'package:lfn_launcher/presentation/widgets/prompt/unified/unified_prompt_input.dart';
import 'package:lfn_launcher/presentation/widgets/tag_library/tag_library_picker_dialog.dart';

import '../../../../helpers/controlled_prompt_assistant_service.dart';
import '../../../../helpers/memory_local_storage.dart';

const _session = 'library-edit';
const _selection = TextSelection(baseOffset: 8, extentOffset: 5);

class _Editor {
  _Editor(this.tester);

  final WidgetTester tester;
  final focusNode = FocusNode();
  final service = ControlledPromptAssistantService();
  final changes = <String>[];
  late final ProviderContainer container;
  late TextEditingController source;
  late StateSetter rebuild;
  late AppLocalizations l10n;
  var session = _session;
  var readOnly = false;
  var enabled = true;
  var visible = true;

  PromptHistoryStack get history => container
      .read(promptAssistantHistoryProvider.notifier)
      .stackOf(_session);
  bool get processing =>
      container.read(promptAssistantStateProvider)[_session]?.processing ?? false;
  int get usage => container.read(tagLibraryPageNotifierProvider).entries.single.useCount;
  // 选区权重浮层也有 EditableText，按焦点节点定位原文或投影的主编辑框。
  EditableTextState get editable => tester.state<EditableTextState>(
    find.byWidgetPredicate(
      (widget) => widget is EditableText && identical(widget.focusNode, focusNode),
      description: 'UnifiedPromptInput 主编辑框',
    ),
  );

  Future<void> mount({
    String text = 'cat, dog',
    String content = 'blue, sky',
    bool projected = true,
    bool autoFormat = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    addTearDown(focusNode.dispose);
    source = TextEditingController(text: text);
    addTearDown(source.dispose);
    addTearDown(service.dispose);
    final storage = MemoryLocalStorage();
    final entry = TagLibraryEntry.create(name: 'preset', content: content)
        .copyWith(id: 'sky');
    await storage.setTagLibraryEntriesJson(jsonEncode([entry.toJson()]));
    container = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        promptAssistantServiceProvider.overrideWithValue(service),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                l10n = AppLocalizations.of(context)!;
                if (!visible) return const SizedBox.shrink();
                return SizedBox(
                  height: 260,
                  child: UnifiedPromptInput(
                    sessionId: session,
                    controller: source,
                    focusNode: focusNode,
                    config: UnifiedPromptConfig(
                      enableAutocomplete: false,
                      enableTagMode: projected,
                      enableAutoFormat: autoFormat,
                      enableRegexReplace: false,
                      readOnly: readOnly,
                    ),
                    expands: true,
                    enableAssistant: enabled,
                    showAssistantEntry: false,
                    onChanged: changes.add,
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    editable.widget.focusNode.requestFocus();
    await tester.pumpAndSettle();
    editable.widget.controller.selection = _selection;
    await tester.pumpAndSettle();
  }

  Future<void> openPicker() async {
    expect(editable.showToolbar(), isTrue);
    await tester.pumpAndSettle();
    if (!source.selection.isCollapsed) {
      expect(find.text(l10n.tagLibrary_saveToLibrary), findsOneWidget);
    }
    await tester.tap(find.text(l10n.tagLibrary_insertFromLibrary));
    await tester.pumpAndSettle();
    expect(find.byType(TagLibraryPickerDialog), findsOneWidget);
  }

  Future<void> pick() async {
    await tester.tap(find.byKey(const ValueKey('tag-library-picker-entry-sky')));
    await tester.pumpAndSettle();
    expect(find.byType(TagLibraryPickerDialog), findsNothing);
  }

  Future<void> translate() async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  Future<void> invalidate(String change) async {
    final original = source.value;
    switch (change) {
      case '原文改回':
        source.text = 'different';
        source.value = original;
      case '选区改回':
        source.selection = const TextSelection.collapsed(offset: 1);
        source.value = original;
      case '控制器':
        final replacement = TextEditingController.fromValue(original);
        addTearDown(replacement.dispose);
        rebuild(() => source = replacement);
      case '会话':
        rebuild(() => session = 'other');
      case '只读':
        rebuild(() => readOnly = true);
      case '禁用助手':
        rebuild(() => enabled = false);
      case '组词':
        source.value = original.copyWith(composing: const TextRange(start: 5, end: 8));
      case '切换模式再返回':
        final mode = container.read(promptTagModeProvider(_session).notifier);
        await mode.setEnabled(true);
        await mode.setEnabled(false);
      case '卸载':
        rebuild(() => visible = false);
      default:
        fail(change);
    }
    await tester.pumpAndSettle();
  }
}

void main() {
  for (final projected in [false, true]) {
    testWidgets('词库正文替换只同步一次并可撤销 projected=$projected', (tester) async {
      final editor = _Editor(tester);
      final prefix = projected ? '/*disabled:cat*/' : 'cat';
      final before = '$prefix, dog';
      await editor.mount(text: before, projected: projected);
      await editor.openPicker();
      await editor.pick();
      final after = '$prefix, blue, sky';
      expect(editor.source.text, after);
      expect(editor.source.selection, TextSelection.collapsed(offset: after.length));
      expect(editor.editable.widget.controller.text, 'cat, blue, sky');
      expect(editor.changes, [after]);
      expect(editor.usage, 1);
      expect(editor.history.externalUndoStack, [before]);
      expect(editor.history.externalCurrentText, after);
      if (projected) {
        editor.editable.widget.focusNode.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(editor.source.text, before);
        expect(editor.changes, [after, before]);
        expect(editor.usage, 1);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('词库同文替换保留原分隔符 projected=$projected', (tester) async {
      final editor = _Editor(tester);
      final text = projected ? '/*disabled:cats,dog*/' : 'cats,dog';
      await editor.mount(text: text, content: 'dog', projected: projected);
      expect(editor.editable.widget.controller.selection, _selection);
      await editor.openPicker();
      await editor.pick();
      expect(editor.source.text, text);
      expect(editor.changes, isEmpty);
      expect(editor.usage, 0);
      expect(editor.history.canUndoExternal, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('无选区时在源码光标插入，不替换后一个标签', (tester) async {
    final editor = _Editor(tester);
    await editor.mount(text: '/*disabled:cat*/, dog');
    editor.editable.widget.controller.selection = const TextSelection.collapsed(offset: 5);
    await tester.pumpAndSettle();
    await editor.openPicker();
    await editor.pick();
    expect(editor.source.text, '/*disabled:cat*/, blue, sky, dog');
    expect(editor.source.selection.start, editor.source.text.indexOf('dog'));
    expect(editor.usage, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('弹窗失焦格式化后放弃旧选区，不记使用', (tester) async {
    final editor = _Editor(tester);
    await editor.mount(text: 'long hair', autoFormat: true);
    await editor.openPicker();
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(editor.source.text, 'long_hair');
    await editor.pick();
    expect(editor.changes, ['long_hair']);
    expect(editor.usage, 0);
    expect(editor.history.canUndoExternal, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final change in ['取消', '空正文', '同文替换']) {
    testWidgets('词库$change不记使用和撤销', (tester) async {
      final editor = _Editor(tester);
      await editor.mount(content: change == '空正文' ? '  ' : 'dog');
      await editor.openPicker();
      if (change == '取消') {
        await tester.tap(find.text(editor.l10n.common_cancel));
        await tester.pumpAndSettle();
      } else {
        await editor.pick();
      }
      expect(editor.source.text, 'cat, dog');
      expect(editor.changes, isEmpty);
      expect(editor.history.canUndoExternal, isFalse);
      expect(editor.usage, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('助手快捷键原子写回，移动光标不影响全文操作', (tester) async {
    final editor = _Editor(tester);
    await editor.mount();
    await editor.translate();
    expect(editor.service.requests, [_session]);
    expect(editor.processing, isTrue);
    editor.source.selection = const TextSelection.collapsed(offset: 1);
    editor.service.respond('translated');
    await tester.pumpAndSettle();
    expect(editor.processing, isFalse);
    expect(editor.source.text, 'translated');
    expect(editor.source.selection, const TextSelection.collapsed(offset: 10));
    expect(editor.changes, ['translated']);
    expect(editor.history.externalUndoStack, ['cat, dog']);
    expect(editor.service.cancellations, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('外部停止助手后，旧流不得写回或结束后续操作', (tester) async {
    final editor = _Editor(tester);
    await editor.mount();
    await editor.translate();
    expect(editor.processing, isTrue);
    final state = editor.container.read(promptAssistantStateProvider.notifier);
    state.finishProcessing(_session);
    state.startProcessing(_session, editor.l10n.promptAssistant_translateProcessing);
    editor.service.respond('late');
    await tester.pumpAndSettle();
    expect(editor.source.text, 'cat, dog');
    expect(editor.changes, isEmpty);
    expect(editor.history.canUndoExternal, isFalse);
    expect(editor.processing, isTrue);
    state.finishProcessing(_session);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final change in ['只读', '组词']) {
    testWidgets('$change时不启动快捷键助手或显示词库插入', (tester) async {
      final editor = _Editor(tester);
      await editor.mount();
      await editor.invalidate(change);
      await editor.translate();
      expect(editor.service.requests, isEmpty);
      expect(editor.editable.showToolbar(), isTrue);
      await tester.pumpAndSettle();
      expect(find.text(editor.l10n.tagLibrary_insertFromLibrary), findsNothing);
      expect(find.text(editor.l10n.tagLibrary_saveToLibrary), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final assistant in [false, true]) {
    for (final change in [
      '原文改回',
      '控制器',
      '会话',
      '只读',
      '组词',
      '切换模式再返回',
      '卸载',
      if (assistant) '禁用助手' else '选区改回',
    ]) {
      testWidgets('${assistant ? '助手' : '词库'}等待期间$change，丢弃旧结果', (tester) async {
        final editor = _Editor(tester);
        await editor.mount();
        final original = editor.source;
        if (assistant) {
          await editor.translate();
          expect(editor.service.requests, [_session]);
          expect(editor.processing, isTrue);
        } else {
          await editor.openPicker();
        }
        await editor.invalidate(change);
        if (assistant) {
          expect(editor.service.cancellations, [_session]);
          expect(editor.processing, isFalse);
          editor.service.respond('late');
          await tester.pumpAndSettle();
        } else {
          await editor.pick();
        }
        expect(original.text, 'cat, dog');
        expect(editor.source.text, 'cat, dog');
        expect(editor.changes, isEmpty);
        expect(editor.usage, 0);
        expect(editor.history.canUndoExternal, isFalse);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
