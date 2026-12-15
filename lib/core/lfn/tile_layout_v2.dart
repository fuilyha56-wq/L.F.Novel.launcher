import 'dart:math' as math;

/// Coordinates are half-open. Only sourceStart/sourceLength use source units.
typedef TileAxis = ({
  int sourceStart,
  int sourceLength,
  int sampleOffset,
  int inputStart,
  int inputLength,
  int coreStart,
  int coreLength,
  int cropStart,
});

typedef TileGeometry = ({int row, int column, TileAxis x, TileAxis y});

/// Lazy, pixel-aligned output grid shared by the preview and local renderer.
final class TileLayoutV2 {
  TileLayoutV2._(
    this.outputWidth,
    this.outputHeight,
    this.scale,
    this.columns,
    this.rows, {
    this.isRedraw = false,
  });

  static const edge = 1024;
  static const contextLimit = 32;
  static const layoutVersion = 2;
  static const _safeInteger = 9007199254740991;

  factory TileLayoutV2(int width, int height, int scale) {
    RangeError.checkValueInInterval(scale, 2, 6, 'scale');
    final limit = _safeInteger ~/ scale;
    RangeError.checkValueInInterval(width, 1, limit, 'width');
    RangeError.checkValueInInterval(height, 1, limit, 'height');
    final w = width * scale;
    final h = height * scale;
    final cols = math.max(math.min(scale, width), _ceilDiv(w, edge));
    final rows = math.max(math.min(scale, height), _ceilDiv(h, edge));
    if (cols > _safeInteger ~/ rows) throw RangeError('Too many tiles');
    return TileLayoutV2._(w, h, scale, cols, rows);
  }

  /// A local diffusion window has a 384 px core surrounded by 64 px of
  /// context on each side. Report actual inference windows in this mode.
  factory TileLayoutV2.redraw(int width, int height, int scale) {
    final base = TileLayoutV2(width, height, scale);
    return TileLayoutV2._(
      base.outputWidth,
      base.outputHeight,
      scale,
      _ceilDiv(base.outputWidth, redrawCore),
      _ceilDiv(base.outputHeight, redrawCore),
      isRedraw: true,
    );
  }

  final bool isRedraw;
  static const redrawCore = 384;
  static const redrawHalo = 64;
  static const redrawEdge = redrawCore + 2 * redrawHalo;
  final int outputWidth;
  final int outputHeight;
  final int scale;
  final int columns;
  final int rows;
  int get count => columns * rows;

  TileGeometry tileAt(int index) {
    RangeError.checkValueInInterval(index, 0, count - 1, 'index');
    final row = index ~/ columns;
    final column = index % columns;
    return (
      row: row,
      column: column,
      x: _axis(outputWidth, columns, column),
      y: _axis(outputHeight, rows, row),
    );
  }

  static int _ceilDiv(int value, int divisor) => (value - 1) ~/ divisor + 1;

  TileAxis _axis(int length, int parts, int i) {
    if (isRedraw) {
      final a = i * redrawCore;
      final b = math.min(a + redrawCore, length);
      final start = math.max(0, a - redrawHalo);
      final end = math.min(length, a + redrawCore + redrawHalo);
      return (
        sourceStart: start ~/ scale,
        sourceLength: _ceilDiv(end, scale) - start ~/ scale,
        sampleOffset: start % scale,
        inputStart: start - a + redrawHalo,
        inputLength: end - start,
        coreStart: a,
        coreLength: b - a,
        cropStart: redrawHalo,
      );
    }
    final base = length ~/ parts;
    final rest = length % parts;
    final a = i * base + math.min<int>(i, rest);
    final core = base + (i < rest ? 1 : 0);
    final b = a + core;
    final spare = edge - core;
    final left = math.min<int>(a, contextLimit);
    final right = math.min<int>(length - b, contextLimit);
    final after = math.min<int>(right, spare - math.min<int>(left, spare ~/ 2));
    final before = math.min<int>(left, spare - after);
    final start = a - before;
    final end = b + after;
    final source = start ~/ scale;
    final input = end - start;
    final pad = (edge - input) ~/ 2;
    return (
      sourceStart: source,
      sourceLength: _ceilDiv(end, scale) - source,
      sampleOffset: start - source * scale,
      inputStart: pad,
      inputLength: input,
      coreStart: a,
      coreLength: core,
      cropStart: pad + before,
    );
  }
}
