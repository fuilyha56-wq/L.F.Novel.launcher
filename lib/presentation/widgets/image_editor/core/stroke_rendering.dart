import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import '../../../../core/utils/hard_edge_mask_exporter.dart';

/// 笔画的几何与软边规则；图层缓存、实时预览与蒙版导出共用，落笔前后像素才能一致
abstract final class StrokeRendering {
  /// 软笔刷用高斯模糊模拟硬度，硬笔刷返回 0
  static double blurSigma({required double size, required double hardness}) {
    return hardness < 1.0 ? size * (1.0 - hardness) * 0.5 : 0.0;
  }

  /// 笔画中心线向外着色的距离：半个笔宽加约 3 个 sigma 的模糊光晕
  static double extent({
    required double size,
    required double hardness,
    BrushShape shape = BrushShape.round,
  }) {
    return size / 2 + blurSigma(size: size, hardness: hardness) * 3;
  }

  /// 笔画在文档中的着色范围，没有点时为空矩形
  static Rect bounds(
    List<Offset> points, {
    required double size,
    required double hardness,
    BrushShape shape = BrushShape.round,
  }) {
    final length = points.length;
    if (length == 0) return Rect.zero;

    final first = points[0];
    var minX = first.dx;
    var minY = first.dy;
    var maxX = first.dx;
    var maxY = first.dy;
    for (var i = 1; i < length; i++) {
      final point = points[i];
      if (point.dx < minX) minX = point.dx;
      if (point.dy < minY) minY = point.dy;
      if (point.dx > maxX) maxX = point.dx;
      if (point.dy > maxY) maxY = point.dy;
    }

    final reach = extent(size: size, hardness: hardness, shape: shape);
    return Rect.fromLTRB(minX - reach, minY - reach, maxX + reach, maxY + reach);
  }

  /// 画一笔；[paint] 只需给出颜色与混合模式，线宽、端点与软边由这里统一设定
  static void draw(
    Canvas canvas,
    List<Offset> points,
    Paint paint, {
    required double size,
    required double hardness,
    BrushShape shape = BrushShape.round,
    bool hardMask = false,
    Rect? maskRegion,
  }) {
    if (points.isEmpty || size <= 0) return;
    if (hardMask) {
      _drawHardMask(canvas, points, paint, size, shape, maskRegion);
      return;
    }

    final sigma = blurSigma(size: size, hardness: hardness);
    paint.maskFilter = sigma > 0 ? MaskFilter.blur(BlurStyle.normal, sigma) : null;
    if (shape == BrushShape.square) {
      _drawSquareStroke(canvas, points, paint..style = PaintingStyle.fill, size);
      return;
    }

    paint
      ..strokeWidth = size
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    if (points.length == 1 || points.every((point) => point == points.first)) {
      canvas.drawCircle(
        points.first,
        size / 2,
        paint..style = PaintingStyle.fill,
      );
      return;
    }
    canvas.drawPath(smoothPath(points), paint..style = PaintingStyle.stroke);
  }

  static void _drawHardMask(
    Canvas canvas,
    List<Offset> points,
    Paint paint,
    double size,
    BrushShape shape,
    Rect? region,
  ) {
    // 整数偏移只需裁剪；放大预览每帧沿用原点列，避免复制整条笔画。
    final origin = region != null &&
            (region.left != region.left.floorToDouble() ||
                region.top != region.top.floorToDouble())
        ? region.topLeft
        : Offset.zero;
    final stroke = HardEdgeMaskStroke(
      points: origin == Offset.zero ? points : [for (final p in points) p - origin],
      size: size,
      shape: shape,
      isEraser: paint.blendMode == BlendMode.clear,
    );
    final path = Path();
    stroke.visitSpans((y, left, right) {
      path.addRect(Rect.fromLTRB(
        left + origin.dx,
        y + origin.dy,
        right + origin.dx,
        y + origin.dy + 1,
      ));
    }, clip: region?.shift(-origin));
    canvas.drawPath(
      path,
      paint
        ..style = PaintingStyle.fill
        ..maskFilter = null
        ..isAntiAlias = false,
    );
  }

  /// 每一直线段扫过的区域是两端正方形的凸包。子路径统一顺时针，
  /// 用非零环绕一次填充，折返既不会加深颜色，也不会把软擦除扩到外接矩形。
  static void _drawSquareStroke(
    Canvas canvas,
    List<Offset> points,
    Paint paint,
    double size,
  ) {
    if (points.length == 1) {
      canvas.drawRect(
        Rect.fromCenter(center: points.first, width: size, height: size),
        paint,
      );
      return;
    }

    final path = Path();
    final r = size / 2;
    HardEdgeMaskStroke.visitSegments(points, (start, end) {
      final a = start.dx <= end.dx ? start : end;
      final b = start.dx <= end.dx ? end : start;
      path.moveTo(a.dx - r, a.dy - r);
      if (a.dy <= b.dy) {
        path
          ..lineTo(a.dx + r, a.dy - r)
          ..lineTo(b.dx + r, b.dy - r)
          ..lineTo(b.dx + r, b.dy + r)
          ..lineTo(b.dx - r, b.dy + r);
      } else {
        path
          ..lineTo(b.dx - r, b.dy - r)
          ..lineTo(b.dx + r, b.dy - r)
          ..lineTo(b.dx + r, b.dy + r)
          ..lineTo(a.dx + r, a.dy + r);
      }
      path
        ..lineTo(a.dx - r, a.dy + r)
        ..close();
    });
    canvas.drawPath(path, paint);
  }

  /// 在 [visible] 内按文档分辨率渲染一笔再贴到 [canvas]，像素网格与图层缓存一致。
  /// 放大视图下软边笔画必须走这里：Impeller 按整条路径的屏幕范围给 MaskFilter 分配离屏纹理，裁剪对它无效。
  static void drawAtDocumentResolution(
    Canvas canvas,
    List<Offset> points,
    Paint paint, {
    required double size,
    required double hardness,
    required Rect visible,
    FilterQuality sampling = FilterQuality.medium,
    BrushShape shape = BrushShape.round,
    bool hardMask = false,
  }) {
    final shown = bounds(
      points,
      size: size,
      hardness: hardness,
      shape: shape,
    ).intersect(visible);
    if (shown.isEmpty) return;
    final region = Rect.fromLTRB(
      shown.left.floorToDouble(),
      shown.top.floorToDouble(),
      shown.right.ceilToDouble(),
      shown.bottom.ceilToDouble(),
    );

    // clear 在空白离屏上无物可擦：离屏只记录覆盖度，贴回时再按覆盖度从目标上扣除
    final erases = paint.blendMode == BlendMode.clear;
    final recorder = ui.PictureRecorder();
    final local = Canvas(recorder)..translate(-region.left, -region.top);
    draw(
      local,
      points,
      erases ? (Paint()..color = const Color(0xFFFFFFFF)) : paint,
      size: size,
      hardness: hardness,
      shape: shape,
      hardMask: hardMask,
      maskRegion: region,
    );
    final picture = recorder.endRecording();
    final ui.Image image;
    try {
      image = picture.toImageSync(region.width.toInt(), region.height.toInt());
    } finally {
      picture.dispose();
    }
    // 绘制指令自行持有纹理，句柄可以当场释放
    canvas.drawImage(
      image,
      region.topLeft,
      Paint()
        ..filterQuality = sampling
        ..blendMode = erases ? BlendMode.dstOut : BlendMode.srcOver,
    );
    image.dispose();
  }

  /// 相邻采样点取中点做二次贝塞尔，鼠标采样出的折线才不会有棱角
  static Path smoothPath(List<Offset> points) {
    final path = Path();
    final length = points.length;
    if (length == 0) return path;

    final first = points[0];
    path.moveTo(first.dx, first.dy);
    if (length == 2) {
      final last = points[1];
      path.lineTo(last.dx, last.dy);
      return path;
    }

    final limit = length - 1;
    for (var i = 1; i < limit; i++) {
      final p0 = points[i];
      final p1 = points[i + 1];
      path.quadraticBezierTo(
        p0.dx,
        p0.dy,
        (p0.dx + p1.dx) / 2,
        (p0.dy + p1.dy) / 2,
      );
    }
    final last = points[limit];
    path.lineTo(last.dx, last.dy);
    return path;
  }
}
