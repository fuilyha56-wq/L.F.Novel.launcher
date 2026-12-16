import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:image/image.dart' as img;

import 'inpaint_mask_utils.dart';
import 'isolate_pool.dart';

/// 编辑器与离线光栅器共用的笔头形状。旧设置未保存形状时仍使用圆笔。
enum BrushShape {
  round,
  square;

  static BrushShape fromName(Object? value) {
    if (value is BrushShape) return value;
    return value == square.name ? square : round;
  }
}

class HardEdgeMaskExportInput {
  const HardEdgeMaskExportInput({
    required this.width,
    required this.height,
    required this.strokes,
    required this.baseMasks,
    required this.additionalRects,
    this.orderedOperations = const [],
  });

  final int width;
  final int height;
  final List<HardEdgeMaskStroke> strokes;
  final List<HardEdgeMaskBaseImage> baseMasks;
  final List<Rect> additionalRects;
  final List<HardEdgeMaskOperation> orderedOperations;
}

class HardEdgeMaskRaster {
  const HardEdgeMaskRaster({
    required this.mask,
    required this.width,
    required this.height,
  });

  final Uint8List mask;
  final int width;
  final int height;
}

class HardEdgeMaskStroke {
  const HardEdgeMaskStroke({
    required this.points,
    required this.size,
    required this.isEraser,
    this.shape = BrushShape.round,
  });

  final List<Offset> points;
  final double size;
  final bool isEraser;
  final BrushShape shape;

  /// 依次扫过平滑中心线，二次曲线按弦与曲线的最大偏差细分。
  /// 直线不按长度采样，长直线和快速移动不会产生离散印章之间的空隙。
  static void visitSegments(
    List<Offset> points,
    void Function(Offset start, Offset end) visit,
  ) {
    if (points.isEmpty) return;
    var start = points.first;
    for (var i = 1; i < points.length - 1; i++) {
      final control = points[i];
      final end = (control + points[i + 1]) / 2;
      // 二次曲线最大偏差在中点；每段按不超过 1/8 文档像素细分。
      final toControl = control - start;
      final toEnd = end - start;
      final bend = toEnd - toControl * 2;
      final steps = math.max(1, math.sqrt(2 * bend.distance).ceil());
      var previous = start;
      for (var step = 1; step < steps; step++) {
        final t = step / steps;
        // 只插值位移，水平/垂直笔画的常量坐标不会在半像素边界两侧抖动。
        final point = start + toControl * (2 * (1 - t) * t) + toEnd * (t * t);
        visit(previous, point);
        previous = point;
      }
      visit(previous, end);
      start = end;
    }
    visit(start, points.last);
  }

  /// CPU 与画布硬边路径共用半开整数区间 [left, right)，按像素中心取样。
  /// 每行只暂存最近一段；折返时已输出的区间仍按同一笔的并集绘制。
  void visitSpans(
    void Function(int y, int left, int right) emit, {
    Rect? clip,
  }) {
    if (points.isEmpty || size <= 0) return;
    final rows = <int, _StrokeSpan>{};
    final radius = size / 2;
    final radiusSquared = radius * radius;
    // 1px 笔头在整坐标处正好夹在四个像素中心之间，按单像素方笔取舍。
    final square = shape == BrushShape.square || size <= 1;
    final minY = clip?.top.floor();
    final maxY = clip?.bottom.ceil();
    final minX = clip?.left.floor();
    final maxX = clip?.right.ceil();

    int edge(double value) => (value + 0.5).floor();
    double reach(double dy) => math.sqrt(math.max(0.0, radiusSquared - dy * dy));

    visitSegments(points, (start, end) {
      final a = start.dy <= end.dy ? start : end;
      final b = start.dy <= end.dy ? end : start;
      final dx = b.dx - a.dx;
      final dy = b.dy - a.dy;
      final slope = dy == 0 ? 0.0 : dx / dy;
      // 方笔取扫过方块的两端；圆笔取胶囊两侧切点，超出线段时退回端点圆。
      final tangent = square || dy == 0 ? 0.0 : radius * dx / (b - a).distance;
      var top = edge(a.dy - radius);
      var bottom = edge(b.dy + radius);
      if (minY != null) top = math.max(top, minY);
      if (maxY != null) bottom = math.min(bottom, maxY);
      for (var y = top; y < bottom; y++) {
        final cy = y + 0.5;
        int left;
        int right;
        if (dy == 0) {
          final half = square ? radius : reach(cy - a.dy);
          left = edge(math.min(a.dx, b.dx) - half);
          right = edge(math.max(a.dx, b.dx) + half);
        } else if (square) {
          final x0 = a.dx + slope * math.max(0.0, cy - radius - a.dy);
          final x1 = a.dx + slope * math.min(dy, cy + radius - a.dy);
          left = edge(math.min(x0, x1) - radius);
          right = edge(math.max(x0, x1) + radius);
        } else {
          final yl = (cy - tangent).clamp(a.dy, b.dy);
          final yr = (cy + tangent).clamp(a.dy, b.dy);
          left = edge(a.dx + slope * (yl - a.dy) - reach(cy - yl));
          right = edge(a.dx + slope * (yr - a.dy) + reach(cy - yr));
        }
        if (minX != null) left = math.max(left, minX);
        if (maxX != null) right = math.min(right, maxX);
        if (left >= right) continue;
        final row = rows[y];
        if (row == null) {
          rows[y] = _StrokeSpan(left, right);
        } else if (right < row.left || left > row.right) {
          emit(y, row.left, row.right);
          row.left = left;
          row.right = right;
        } else {
          row.left = math.min(row.left, left);
          row.right = math.max(row.right, right);
        }
      }
    });
    rows.forEach((y, row) => emit(y, row.left, row.right));
  }
}

class _StrokeSpan {
  _StrokeSpan(this.left, this.right);

  int left;
  int right;
}

class HardEdgeMaskBaseImage {
  const HardEdgeMaskBaseImage({
    required this.bytes,
    required this.offsetX,
    required this.offsetY,
  });

  final Uint8List bytes;
  final int offsetX;
  final int offsetY;
}

abstract class HardEdgeMaskOperation {
  const HardEdgeMaskOperation();
}

class HardEdgeMaskBaseImageOperation extends HardEdgeMaskOperation {
  const HardEdgeMaskBaseImageOperation({required this.baseMask});

  final HardEdgeMaskBaseImage baseMask;
}

class HardEdgeMaskStrokeOperation extends HardEdgeMaskOperation {
  const HardEdgeMaskStrokeOperation({required this.stroke});

  final HardEdgeMaskStroke stroke;
}

class HardEdgeMaskRectOperation extends HardEdgeMaskOperation {
  const HardEdgeMaskRectOperation({required this.rect});

  final Rect rect;
}

/// 一个图层内的操作：先单独光栅化再并入总蒙版，橡皮擦只擦得到本层
class HardEdgeMaskLayerOperation extends HardEdgeMaskOperation {
  const HardEdgeMaskLayerOperation({required this.operations});

  final List<HardEdgeMaskOperation> operations;
}

class HardEdgeMaskExporter {
  const HardEdgeMaskExporter._();

  static const int _transparentAlphaThreshold = 8;

  static Future<Uint8List> exportAsync(HardEdgeMaskExportInput input) {
    return ComputeGate().runIsolate(() => export(input));
  }

  static Future<HardEdgeMaskRaster> exportRasterAsync(
    HardEdgeMaskExportInput input,
  ) {
    return ComputeGate().runIsolate(() => exportRaster(input));
  }

  static Uint8List export(HardEdgeMaskExportInput input) {
    final raster = exportRaster(input);
    return InpaintMaskUtils.encodeBinaryMask(
      raster.mask,
      raster.width,
      raster.height,
    );
  }

  static HardEdgeMaskRaster exportRaster(HardEdgeMaskExportInput input) {
    if (input.width <= 0 || input.height <= 0) {
      throw ArgumentError('Mask dimensions must be positive.');
    }

    final mask = img.Image(
      width: input.width,
      height: input.height,
      numChannels: 4,
    );
    img.fill(mask, color: img.ColorRgba8(0, 0, 0, 255));

    if (input.orderedOperations.isNotEmpty) {
      for (final operation in input.orderedOperations) {
        _applyOperation(mask, operation);
      }
    } else {
      for (final baseMask in input.baseMasks) {
        _pasteBaseMask(mask, baseMask);
      }
      for (final stroke in input.strokes) {
        _drawStroke(mask, stroke);
      }
    }

    for (final rect in input.additionalRects) {
      _fillRect(mask, rect);
    }

    final binaryMask = Uint8List(input.width * input.height);
    var index = 0;
    for (var y = 0; y < input.height; y++) {
      for (var x = 0; x < input.width; x++) {
        binaryMask[index++] = mask.getPixel(x, y).r.toInt() > 0 ? 1 : 0;
      }
    }
    return HardEdgeMaskRaster(
      mask: binaryMask,
      width: input.width,
      height: input.height,
    );
  }

  static void _applyOperation(img.Image mask, HardEdgeMaskOperation operation) {
    if (operation is HardEdgeMaskBaseImageOperation) {
      _pasteBaseMask(mask, operation.baseMask);
      return;
    }
    if (operation is HardEdgeMaskStrokeOperation) {
      _drawStroke(mask, operation.stroke);
      return;
    }
    if (operation is HardEdgeMaskRectOperation) {
      _fillRect(mask, operation.rect);
      return;
    }
    if (operation is HardEdgeMaskLayerOperation) {
      _applyLayerOperation(mask, operation);
      return;
    }

    throw ArgumentError('Unsupported hard-edge mask operation: $operation');
  }

  static void _applyLayerOperation(
    img.Image mask,
    HardEdgeMaskLayerOperation operation,
  ) {
    final layerMask = img.Image(
      width: mask.width,
      height: mask.height,
      numChannels: 4,
    );
    img.fill(layerMask, color: img.ColorRgba8(0, 0, 0, 255));
    for (final child in operation.operations) {
      _applyOperation(layerMask, child);
    }
    for (var y = 0; y < mask.height; y++) {
      for (var x = 0; x < mask.width; x++) {
        if (layerMask.getPixel(x, y).r.toInt() > 0) {
          _setMaskPixel(mask, x, y, masked: true);
        }
      }
    }
  }

  static void _pasteBaseMask(img.Image mask, HardEdgeMaskBaseImage baseMask) {
    final source = img.decodeImage(baseMask.bytes);
    if (source == null) {
      return;
    }

    final normalizedBytes = InpaintMaskUtils.normalizeMaskBytes(baseMask.bytes);
    final base = img.decodeImage(normalizedBytes);
    if (base == null) {
      return;
    }

    for (var y = 0; y < base.height; y++) {
      final targetY = y + baseMask.offsetY;
      if (targetY < 0 || targetY >= mask.height) {
        continue;
      }

      for (var x = 0; x < base.width; x++) {
        final targetX = x + baseMask.offsetX;
        if (targetX < 0 || targetX >= mask.width) {
          continue;
        }

        final sourcePixel = source.getPixel(x, y);
        if (sourcePixel.a.toInt() <= _transparentAlphaThreshold) {
          continue;
        }

        final pixel = base.getPixel(x, y);
        _setMaskPixel(mask, targetX, targetY, masked: pixel.r.toInt() > 0);
      }
    }
  }

  static void _fillRect(img.Image mask, Rect rect) {
    final left = rect.left.floor().clamp(0, mask.width).toInt();
    final top = rect.top.floor().clamp(0, mask.height).toInt();
    final right = rect.right.ceil().clamp(0, mask.width).toInt();
    final bottom = rect.bottom.ceil().clamp(0, mask.height).toInt();

    for (var y = top; y < bottom; y++) {
      for (var x = left; x < right; x++) {
        _setMaskPixel(mask, x, y, masked: true);
      }
    }
  }

  static void _drawStroke(img.Image mask, HardEdgeMaskStroke stroke) {
    final value = stroke.isEraser ? 0 : 255;
    stroke.visitSpans((y, left, right) {
      for (var x = left; x < right; x++) {
        mask.setPixelRgba(x, y, value, value, value, 255);
      }
    }, clip: Rect.fromLTWH(0, 0, mask.width.toDouble(), mask.height.toDouble()));
  }

  static void _setMaskPixel(
    img.Image mask,
    int x,
    int y, {
    required bool masked,
  }) {
    if (x < 0 || x >= mask.width || y < 0 || y >= mask.height) {
      return;
    }

    final value = masked ? 255 : 0;
    mask.setPixelRgba(x, y, value, value, value, 255);
  }
}
