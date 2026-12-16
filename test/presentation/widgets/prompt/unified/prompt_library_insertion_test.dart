import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/utils/prompt_edit_document.dart';
import 'package:lfn_launcher/presentation/widgets/prompt/prompt_text_projection.dart';
import 'package:lfn_launcher/presentation/widgets/prompt/unified/unified_prompt_clipboard.dart';

void main() {
  // | 表示光标；两个 | 之间为反向选择的范围。
  for (final (input, content, expected) in [
    ('|', '  sky  ', 'sky|'),
    ('|dog', 'sky', 'sky, |dog'),
    ('cat|', 'sky', 'cat, sky|'),
    ('cat|dog', 'sky', 'cat, sky, |dog'),
    ('cat|, dog', ', sky, ', 'cat, sky|, dog'),
    ('cat,| dog', 'sky', 'cat, sky,| dog'),
    ('cat, |dog', 'sky', 'cat, sky, |dog'),
    ('cat, |dog|, bird', 'sky', 'cat, sky|, bird'),
    ('cat，|dog|，bird', 'sky', 'cat， sky|，bird'),
    ('cat |dog', 'sky', 'cat, sky, |dog'),
    ('cat\n|\ndog', 'sky', 'cat\nsky|\ndog'),
    ('cat\r\n  |dog', 'sky', 'cat\r\n  sky, |dog'),
    ('cat|\r\ndog', 'sky', 'cat, sky|\r\ndog'),
    ('cat, |dog|\nbird', 'sky\n  rain', 'cat, sky\n  rain|\nbird'),
    ('cat|dog', '\nsky\n', 'cat\nsky\n|dog'),
    ('{||}', 'sky', '{sky|}'),
    ('1.2::|dog|::', 'sky', '1.2::sky|::'),
    ('cat, |dog|', '🐈', 'cat, 🐈|'),
  ]) {
    test('词库正文：$input → $expected', () {
      final start = input.indexOf('|');
      final end = input.lastIndexOf('|');
      final value = TextEditingValue(
        text: input.replaceAll('|', ''),
        selection: TextSelection(
          baseOffset: end == start ? start : end - 1,
          extentOffset: start,
        ),
      );
      final patch = promptLibraryInsertion(value, content)!;
      expect(
        value.text.replaceRange(patch.start, patch.end, patch.text),
        expected.replaceAll('|', ''),
      );
      expect(patch.start + patch.text.length, expected.indexOf('|'));
    });
  }

  test('无效、越界、输入法组词和空正文均不生成补丁', () {
    const value = TextEditingValue(
      text: 'cat',
      selection: TextSelection.collapsed(offset: 2),
    );
    expect(promptLibraryInsertion(TextEditingValue.empty, 'sky'), isNull);
    expect(
      promptLibraryInsertion(
        value.copyWith(selection: const TextSelection.collapsed(offset: 4)),
        'sky',
      ),
      isNull,
    );
    expect(
      promptLibraryInsertion(
        value.copyWith(composing: const TextRange(start: 0, end: 2)),
        'sky',
      ),
      isNull,
    );
    expect(promptLibraryInsertion(value, '  \t\n '), isNull);
    expect(promptLibraryInsertion(value, ' ,， '), isNull);
  });

  test('投影的首个可见光标在停用包装外，整段替换不留下标记', () {
    const text = '/*disabled:cat*/, dog';
    final projection = PromptTextProjection(text);
    for (final whole in [false, true]) {
      final value = TextEditingValue(
        text: text,
        selection: whole
            ? TextSelection(baseOffset: text.indexOf(','), extentOffset: 0)
            : TextSelection.collapsed(offset: projection.toSource(0)),
      );
      final patch = promptLibraryInsertion(value, 'sky', projected: true)!;
      final result = text.replaceRange(patch.start, patch.end, patch.text);
      expect(result, whole ? 'sky, dog' : 'sky, $text');
    }
  });

  test('仅选中投影隐藏的源码标记时没有等价可见选区', () {
    const value = TextEditingValue(
      text: '/*disabled:cat*/',
      selection: TextSelection(baseOffset: 0, extentOffset: 3),
    );
    expect(promptLibraryInsertion(value, 'sky', projected: true), isNull);
  });

  test('跨投影边界的反向选区只替换选中部分', () {
    const text = 'cat, /*disabled:dog*/';
    final projection = PromptTextProjection(text);
    final value = TextEditingValue(
      text: text,
      selection: TextSelection(
        baseOffset: projection.toSource(6, end: true),
        extentOffset: 0,
      ),
    );
    final patch = promptLibraryInsertion(value, 'sky', projected: true)!;
    final result = text.replaceRange(patch.start, patch.end, patch.text);
    expect(result, 'sky, /*disabled:og*/');
    expect(
      PromptTextProjection(result).toDisplay(patch.start + patch.text.length),
      'sky, '.length,
    );
  });

  test('部分投影选区保留停用包装和转义，光标映射回正文', () {
    final text = PromptEditDocument.disable('cat, dog, bird');
    final projection = PromptTextProjection(text);
    final value = TextEditingValue(
      text: text,
      selection: TextSelection(
        baseOffset: projection.toSource(5),
        extentOffset: projection.toSource(8, end: true),
      ),
    );
    final patch = promptLibraryInsertion(value, 'a*/b', projected: true)!;
    final result = text.replaceRange(patch.start, patch.end, patch.text);
    expect(result, PromptEditDocument.disable('cat, a*/b, bird'));
    expect(
      PromptTextProjection(result).toDisplay(patch.start + patch.text.length),
      'cat, a*/b'.length,
    );
  });
}
