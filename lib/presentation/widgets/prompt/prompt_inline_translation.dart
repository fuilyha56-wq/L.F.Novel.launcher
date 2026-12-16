import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/autocomplete/tag_translation_lookup.dart';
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
    if (!identical(_captions?.lookup, lookup) ||
        !identical(_captions?.controller, widget.controller)) {
      _captions?.dispose();
      _captions = lookup == null ? null : _Captions(widget.controller, lookup);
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
  _Captions(this.controller, TagTranslationLookup service) : super(service) {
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
    ranges = TagTranslationLookup.tagRanges(text).toList(growable: false);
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

/// Positions captions using the editor's own glyph boxes, including its scroll
/// offset. Layout never inserts placeholder glyphs into the user's prompt.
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

  RenderEditable? _findEditor(RenderObject root) {
    if (root is RenderEditable) return root;
    RenderEditable? result;
    root.visitChildren((child) => result ??= _findEditor(child));
    return result;
  }

  Iterable<({String text, Rect box})> _labels(RenderEditable editor) sync* {
    if (_captions.ranges.isEmpty ||
        _captions.controller.text != _captions._text) {
      return;
    }
    final viewport = Offset.zero & editor.size;
    final first = editor
        .getPositionForPoint(editor.localToGlobal(viewport.topLeft))
        .offset;
    final last = editor
        .getPositionForPoint(editor.localToGlobal(viewport.bottomRight))
        .offset;
    for (final tag in _captions.ranges) {
      if (tag.end < first) continue;
      if (tag.start > last) break;
      final text = _captions.values[tag.label]?.text;
      if (text == null || text.isEmpty || text == tag.label) continue;
      Rect? best;
      final boxes = editor.getBoxesForSelection(
        TextSelection(baseOffset: tag.start, extentOffset: tag.end),
      );
      for (final box in boxes) {
        final rect = box.toRect();
        if (!rect.overlaps(viewport)) continue;
        if (best == null || rect.width > best.width) best = rect;
      }
      if (best != null && best.width >= 4) yield (text: text, box: best);
    }
  }

  @visibleForTesting
  Iterable<({String text, Rect box})> visibleLabels(RenderEditable editor) =>
      _labels(editor);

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
    final painter = TextPainter(
      textDirection: TextDirection.ltr,
      textScaler: _scale,
      maxLines: 1,
      ellipsis: '…',
    );
    try {
      for (final item in _labels(editor)) {
        final rect = item.box;
        painter.text = TextSpan(text: item.text, style: _style);
        painter.layout(maxWidth: rect.width * 1.35);
        if (painter.width <= 0 || painter.height <= 0) continue;
        final factor = math.min(
          1.0,
          math.min(rect.width / painter.width, line * 0.27 / painter.height),
        );
        final bottom = rect.center.dy + line / 2;
        canvas.save();
        canvas.translate(
          rect.center.dx - painter.width * factor / 2,
          bottom - painter.height * factor,
        );
        canvas.scale(factor);
        painter.paint(canvas, Offset.zero);
        canvas.restore();
      }
    } finally {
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
