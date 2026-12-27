import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/autocomplete/prompt_phrase_translator.dart';
import '../../../core/autocomplete/tag_translation_lookup.dart';
import '../../providers/autocomplete_services_provider.dart';
import '../../providers/prompt_inline_translation_settings.dart';
import 'prompt_translation_controller.dart';

/// The native EditableText always owns the text, selection and undo history.
/// The same child stays mounted when captions are switched on or off.
class PromptInlineTranslation extends ConsumerStatefulWidget {
  const PromptInlineTranslation({
    super.key,
    required this.controller,
    required this.eligible,
    required this.builder,
  });

  final TextEditingController controller;
  final bool eligible;
  final Widget Function(TextStyle? style, StrutStyle? strut) builder;

  @override
  ConsumerState<PromptInlineTranslation> createState() => _InlineState();
}

class _InlineState extends ConsumerState<PromptInlineTranslation> {
  final _anchor = GlobalKey();
  final _scroll = ValueNotifier<int>(0);
  _Captions? _captions;
  PromptPhraseTranslator? _translator;

  @override
  void dispose() {
    _captions?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled =
        widget.eligible && ref.watch(promptInlineTranslationSettingsProvider);
    final lookup = enabled ? ref.watch(tagTranslationLookupProvider) : null;
    final translator = enabled
        ? ref.watch(promptPhraseTranslatorProvider)
        : null;
    if (!identical(_captions?.lookup, lookup) ||
        !identical(_captions?.controller, widget.controller) ||
        !identical(_translator, translator)) {
      _captions?.dispose();
      _translator = translator;
      _captions = lookup == null
          ? null
          : _Captions(
              widget.controller,
              lookup,
              remoteTranslate: translator?.translatePhrases,
            );
    }
    final theme = Theme.of(context);
    final style = enabled
        ? (theme.textTheme.bodyLarge ?? const TextStyle(fontSize: 16)).copyWith(
            height: 2.55,
            leadingDistribution: TextLeadingDistribution.even,
          )
        : null;
    final captions = _captions;
    return NotificationListener<ScrollNotification>(
      onNotification: (event) {
        if (captions != null && event.depth == 0) _scroll.value++;
        return false;
      },
      child: CustomPaint(
        key: _anchor,
        foregroundPainter: captions == null
            ? null
            : PromptCaptionPainter._(
                _anchor,
                captions,
                _scroll,
                (theme.textTheme.bodySmall ?? const TextStyle()).copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontSize: 10,
                  height: 1.05,
                ),
                MediaQuery.textScalerOf(context),
              ),
        child: widget.builder(
          style,
          style == null
              ? null
              : StrutStyle.fromTextStyle(style, forceStrutHeight: true),
        ),
      ),
    );
  }
}

class _Captions extends PromptTranslationController {
  _Captions(
    this.controller,
    TagTranslationLookup service, {
    super.remoteTranslate,
  }) : super(service) {
    controller.addListener(_changed);
    _sync(immediate: true);
  }

  final TextEditingController controller;
  String? _text;
  List<({int start, int end, String label})> ranges = const [];

  void _changed() => _sync(immediate: false);

  void _sync({required bool immediate}) {
    final value = controller.value;
    // Neither partial IME syllables nor late results from a different draft
    // should be drawn over text that is currently being composed.
    final composing =
        value.isComposingRangeValid && !value.composing.isCollapsed;
    final text = composing ? '' : value.text;
    if (_text == text) return;
    _text = text;
    ranges = TagTranslationLookup.tagRanges(text)
        .where((range) => !TagTranslationLookup.isArtistTag(range.label))
        .toList(growable: false);
    update(
      ranges.map((range) => range.label),
      composing: composing,
      immediate: immediate,
    );
  }

  @override
  void dispose() {
    controller.removeListener(_changed);
    super.dispose();
  }
}

typedef _CaptionSegment = ({String text, Rect box, bool centered});

/// Positions captions using the editor's own glyph boxes, including its scroll
/// offset. Layout never inserts placeholder glyphs into the user's prompt.
///
/// Single-line tags render centered directly beneath their box, while wrapped
/// multi-line phrases/sentences flow their Chinese translation cleanly across
/// all visual line boxes without crushing or prematurely truncating the text.
class PromptCaptionPainter extends CustomPainter {
  PromptCaptionPainter._(
    this._anchor,
    this._captions,
    Listenable scroll,
    this._style,
    this._scale,
  ) : super(
        repaint: Listenable.merge([_captions, _captions.controller, scroll]),
      );

  final GlobalKey _anchor;
  final _Captions _captions;
  final TextStyle _style;
  final TextScaler _scale;
  RenderEditable? _editable;

  static const double _minSegmentWidth = 24;

  RenderEditable? _findEditor(RenderObject root) {
    if (root is RenderEditable) return root;
    RenderEditable? result;
    root.visitChildren((child) => result ??= _findEditor(child));
    return result;
  }

  /// Merges horizontally adjacent [TextBox]es that sit on the same visual line
  /// (e.g. from styled weight spans) into one rect per visual line.
  static List<Rect> _mergeLineBoxes(
    Iterable<TextBox> boxes,
    double lineHeight,
  ) {
    final rects = boxes
        .map((box) => box.toRect())
        .where((rect) => rect.width >= 1 && rect.height >= 1)
        .toList();
    if (rects.length <= 1) return rects;
    rects.sort((a, b) {
      final dy = a.top - b.top;
      if (dy.abs() > lineHeight * 0.4) return dy.compareTo(0);
      return a.left.compareTo(b.left);
    });
    final merged = <Rect>[rects.first];
    for (var i = 1; i < rects.length; i++) {
      final current = rects[i];
      final last = merged.last;
      if ((current.top - last.top).abs() <= lineHeight * 0.4) {
        merged[merged.length - 1] = last.expandToInclude(current);
      } else {
        merged.add(current);
      }
    }
    return merged;
  }

  Iterable<_CaptionSegment> _segments(
    RenderEditable editor,
    TextPainter lineMeasurer,
  ) sync* {
    if (_captions.ranges.isEmpty ||
        _captions.controller.text != _captions._text) {
      return;
    }
    final viewport = Offset.zero & editor.size;
    final line = editor.preferredLineHeight;
    final first = editor
        .getPositionForPoint(editor.localToGlobal(viewport.topLeft))
        .offset;
    final last = editor
        .getPositionForPoint(editor.localToGlobal(viewport.bottomRight))
        .offset;
    for (final tag in _captions.ranges) {
      if (tag.end < first) continue;
      if (tag.start > last) break;
      final text = _captions.values[tag.label]?.text?.trim();
      if (text == null ||
          text.isEmpty ||
          TagTranslationLookup.isRedundantTranslation(tag.label, text)) {
        continue;
      }
      final boxes = _mergeLineBoxes(
        editor.getBoxesForSelection(
          TextSelection(baseOffset: tag.start, extentOffset: tag.end),
        ),
        line,
      );
      if (boxes.isEmpty) continue;
      if (boxes.length == 1) {
        final rect = boxes.single;
        if (rect.width >= 4 && rect.overlaps(viewport)) {
          yield (text: text, box: rect, centered: true);
        }
        continue;
      }

      // Multi-line wrapped phrase or natural-language sentence: flow the
      // Chinese translation sequentially across all line boxes so every line
      // remains legible at full caption size.
      final usable = boxes
          .where((rect) => rect.width >= _minSegmentWidth)
          .toList(growable: false);
      if (usable.isEmpty) {
        final widest = boxes.reduce((a, b) => a.width >= b.width ? a : b);
        if (widest.width >= 4 && widest.overlaps(viewport)) {
          yield (text: text, box: widest, centered: true);
        }
        continue;
      }
      var remaining = text;
      for (var i = 0; i < usable.length && remaining.isNotEmpty; i++) {
        final rect = usable[i];
        final isLast = i == usable.length - 1;
        if (isLast) {
          if (rect.overlaps(viewport)) {
            yield (text: remaining, box: rect, centered: usable.length == 1);
          }
          break;
        }
        lineMeasurer.text = TextSpan(text: remaining, style: _style);
        lineMeasurer.layout(maxWidth: rect.width);
        final boundary = lineMeasurer.getLineBoundary(
          const TextPosition(offset: 0),
        );
        var takeEnd = boundary.end.clamp(1, remaining.length);
        if (takeEnd < remaining.length &&
            (remaining.codeUnitAt(takeEnd - 1) & 0xFC00) == 0xD800) {
          takeEnd++;
        }
        final chunk = remaining.substring(0, takeEnd).trimRight();
        remaining = remaining.substring(takeEnd).trimLeft();
        if (chunk.isNotEmpty && rect.overlaps(viewport)) {
          yield (text: chunk, box: rect, centered: false);
        }
      }
    }
  }

  @visibleForTesting
  Iterable<({String text, Rect box})> visibleLabels(RenderEditable editor) {
    final measurer = TextPainter(
      textDirection: TextDirection.ltr,
      textScaler: _scale,
    );
    try {
      return _segments(
        editor,
        measurer,
      ).map((item) => (text: item.text, box: item.box)).toList(growable: false);
    } finally {
      measurer.dispose();
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final root = _anchor.currentContext?.findRenderObject();
    if (root is! RenderBox || !root.hasSize || _captions.ranges.isEmpty) return;
    if (_editable?.attached != true) _editable = _findEditor(root);
    final editor = _editable;
    if (editor == null || !editor.hasSize || editor.size.isEmpty) return;
    final origin = editor.localToGlobal(Offset.zero, ancestor: root);
    if (!origin.isFinite) return;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(origin.dx, origin.dy);
    canvas.clipRect(Offset.zero & editor.size);
    final line = editor.preferredLineHeight;
    final lineMeasurer = TextPainter(
      textDirection: TextDirection.ltr,
      textScaler: _scale,
    );
    final painter = TextPainter(
      textDirection: TextDirection.ltr,
      textScaler: _scale,
      maxLines: 1,
      ellipsis: '…',
    );
    try {
      for (final item in _segments(editor, lineMeasurer)) {
        final rect = item.box;
        painter.text = TextSpan(text: item.text, style: _style);
        painter.layout(
          maxWidth: item.centered ? rect.width * 1.35 : rect.width,
        );
        if (painter.width <= 0 || painter.height <= 0) continue;
        final widthFactor = item.centered
            ? rect.width / painter.width
            : math.min(1.0, rect.width / painter.width);
        final heightFactor = line * 0.29 / painter.height;
        final factor = math.min(1.0, math.min(widthFactor, heightFactor));
        final bottom = rect.center.dy + line / 2;
        final dx = item.centered
            ? rect.center.dx - painter.width * factor / 2
            : rect.left;
        canvas.save();
        canvas.translate(dx, bottom - painter.height * factor);
        canvas.scale(factor);
        painter.paint(canvas, Offset.zero);
        canvas.restore();
      }
    } finally {
      lineMeasurer.dispose();
      painter.dispose();
      canvas.restore();
    }
  }

  @override
  bool hitTest(Offset position) => false;

  @override
  bool shouldRepaint(PromptCaptionPainter old) =>
      old._captions != _captions ||
      old._style != _style ||
      old._scale != _scale;
}
