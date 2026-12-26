import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 克制的极简虚线等高线与静谧涟漪背景画笔。
///
/// 设计原则（遵循 Quiet Layered Utility）：
/// - 仅保留 6 层稀疏、平滑拼接的**建筑制图虚线等高线**，自然分布于画布外围与对角山脊，
///   在中央内容安全区自动柔和淡出至完全留白，绝不干扰图标、文字与登录表单；
/// - 去掉密集网格、斜线、点阵、罗盘、三色条与霓虹高饱和色，全盘跟随主题语义色与中性墨色；
/// - 中心散发两道极轻的同心单色微涟漪，桌面端移动鼠标时产生轻微视差纵深。
class EndfieldContourPainter extends CustomPainter {
  const EndfieldContourPainter({
    required this.isDark,
    required this.phase,
    required this.progress,
    required this.accentColor,
    this.fxPhase = 0.0,
    this.pointer,
    this.reduceMotion = false,
    this.clearRadiusX = 300.0,
    this.clearRadiusY = 215.0,
    this.showTelemetryDetails = true,
  });

  final bool isDark;
  final double phase;
  final double progress;
  final Color accentColor;
  final double fxPhase;
  final Offset? pointer;
  final bool reduceMotion;
  final double clearRadiusX;
  final double clearRadiusY;
  final bool showTelemetryDetails;

  /// 保留既有常量命名以兼容回归测试与主题切换。
  static const Color endfieldYellow = Color(0xFFF0EAD6);
  static const Color endfieldDarkSurface = Color(0xFF141414);
  static const Color endfieldLightSurface = Color(0xFFF6F7F8);

  /// 精简为 6 层舒朗等高阶，避免线条堆挤。
  static const List<double> _levels = <double>[
    -0.14,
    0.08,
    0.30,
    0.52,
    0.74,
    0.96,
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final parallax = _computeParallax(size);
    final grid = _sampleElevationField(size);

    canvas.save();
    if (parallax != Offset.zero) {
      canvas.translate(parallax.dx * 0.5, parallax.dy * 0.5);
    }
    _paintPeripheralDashedContours(canvas, size, grid);
    canvas.restore();

    if (showTelemetryDetails) {
      _paintQuietCenterRipples(canvas, size, parallax);
    }
  }

  Offset _computeParallax(Size size) {
    final p = pointer;
    if (reduceMotion || p == null || size.width <= 0 || size.height <= 0) {
      return Offset.zero;
    }
    final nx = ((p.dx / size.width) - 0.5).clamp(-0.5, 0.5);
    final ny = ((p.dy / size.height) - 0.5).clamp(-0.5, 0.5);
    return Offset(-nx * 9.0, -ny * 7.0);
  }

  /// 仅在右下与左上构成舒缓非对称地形，中央天然形成开阔平缓盆地。
  _ElevationGrid _sampleElevationField(Size size) {
    final cols = (size.width / 28).round().clamp(20, 48);
    final rows = (size.height / 28).round().clamp(16, 36);
    final values = List<double>.filled((rows + 1) * (cols + 1), 0.0);
    final drift = phase * math.pi * 2;
    final sinD = math.sin(drift);
    final cosD = math.cos(drift);

    for (var r = 0; r <= rows; r++) {
      final ny = r / rows;
      for (var c = 0; c <= cols; c++) {
        final nx = c / cols;
        values[r * (cols + 1) + c] = _elevation(nx, ny, sinD, cosD, drift);
      }
    }

    return _ElevationGrid(
      cols: cols,
      rows: rows,
      dx: size.width / cols,
      dy: size.height / rows,
      values: values,
    );
  }

  double _elevation(
    double nx,
    double ny,
    double sinD,
    double cosD,
    double drift,
  ) {
    final wx =
        nx +
        0.042 * math.sin(ny * 4.2 + drift * 0.35) +
        0.018 * math.cos((nx + ny) * 6.0 - drift * 0.25);
    final wy =
        ny +
        0.042 * math.cos(nx * 3.8 - drift * 0.32) +
        0.018 * math.sin((nx - ny) * 5.8 + drift * 0.22);

    // 右下缓坡山脊
    final dx1 = wx - (0.86 + sinD * 0.02);
    final dy1 = wy - (0.76 + cosD * 0.02);
    final rot1 = dx1 * 0.84 + dy1 * 0.54;
    final perp1 = -dx1 * 0.54 + dy1 * 0.84;
    final ridgeSE = 1.26 * math.exp(-(rot1 * rot1 * 3.8 + perp1 * perp1 * 8.2));

    // 左上缓坡高地
    final dx2 = wx - (0.12 - cosD * 0.018);
    final dy2 = wy - (0.16 + sinD * 0.018);
    final rot2 = dx2 * 0.78 - dy2 * 0.62;
    final perp2 = dx2 * 0.62 + dy2 * 0.78;
    final ridgeNW = 0.98 * math.exp(-(rot2 * rot2 * 4.6 + perp2 * perp2 * 8.0));

    // 右上轻丘
    final dx3 = wx - (0.92 - sinD * 0.014);
    final dy3 = wy - (0.12 - cosD * 0.014);
    final peakNE = 0.52 * math.exp(-(dx3 * dx3 * 8.5 + dy3 * dy3 * 8.0));

    // 中央开阔留白盆地
    final dxc = nx - 0.50;
    final dyc = ny - 0.48;
    final centerBasin = -0.45 * math.exp(-(dxc * dxc * 5.5 + dyc * dyc * 6.0));

    final detail =
        0.10 * math.sin(wx * 5.2 + wy * 3.2 + drift * 0.16) +
        0.06 * math.cos(wx * 3.6 - wy * 6.2 - drift * 0.14);

    return ridgeSE + ridgeNW + peakNE + centerBasin + detail - 0.32;
  }

  /// 绘制平滑虚线等高线，并用中央径向清空遮罩确保主内容区干净无遮挡。
  void _paintPeripheralDashedContours(
    Canvas canvas,
    Size size,
    _ElevationGrid grid,
  ) {
    final ink = isDark ? Colors.white : const Color(0xFF141414);
    final clampedProgress = progress.clamp(0.0, 1.0);
    final scanIndex = clampedProgress * (_levels.length - 1);

    // 使用 saveLayer + BlendMode.dstIn 将等高线柔和限定在中央安全区之外
    final layerBounds = Offset.zero & size;
    canvas.saveLayer(layerBounds, Paint());

    for (var i = 0; i < _levels.length; i++) {
      final segments = _extractMarchingSegments(grid, _levels[i]);
      if (segments.isEmpty) continue;

      final polylines = _stitchSegments(segments);
      final smoothPath = _buildSmoothPath(polylines);
      final isMajor = i.isOdd;
      final dashedPath = _dashPath(
        smoothPath,
        dashLength: isMajor ? 7.5 : 4.5,
        gapLength: isMajor ? 6.5 : 7.5,
        phaseOffset: reduceMotion ? 0.0 : phase * 42.0 * (isMajor ? 1.0 : -0.6),
      );

      final progressDist = (i - scanIndex).abs();
      final glow = math.exp(-progressDist * progressDist * 1.45);
      final isMobile = size.width < 520;
      final densityScale = isMobile ? 0.72 : 1.0;

      final baseAlpha =
          (isMajor ? (isDark ? 0.13 : 0.12) : (isDark ? 0.075 : 0.07)) *
          densityScale;

      canvas.drawPath(
        dashedPath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = isMajor ? 1.05 : 0.8
          ..color = ink.withValues(alpha: baseAlpha),
      );

      // 随进度推进的主题色轻柔扫频微亮（克制不刺眼）
      if (glow > 0.25) {
        final accentAlpha =
            (glow * (isDark ? 0.22 : 0.18) * densityScale).clamp(0.0, 0.26);
        canvas.drawPath(
          dashedPath,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeCap = StrokeCap.round
            ..strokeWidth = isMajor ? 1.2 : 0.9
            ..color = accentColor.withValues(alpha: accentAlpha),
        );
      }
    }

    // 中央柔和留白遮罩：中心 0% 不透明度 -> 外缘平滑恢复至 100%
    final center = Offset(size.width * 0.5, size.height * 0.48);
    final maskRadius = math.max(
      math.min(size.width * 0.48, clearRadiusX),
      math.min(size.height * 0.48, clearRadiusY),
    );
    final safeMaskRadius = math.max(maskRadius, 120.0);
    final maskPaint = Paint()
      ..blendMode = BlendMode.dstIn
      ..shader = const RadialGradient(
        colors: [
          Colors.transparent,
          Colors.transparent,
          Color(0xB8FFFFFF),
          Colors.white,
        ],
        stops: [0.0, 0.58, 0.86, 1.0],
      ).createShader(
        Rect.fromCircle(center: center, radius: safeMaskRadius * 1.35),
      );

    canvas.drawRect(layerBounds, maskPaint);
    canvas.restore();
  }

  /// 极克制的中心单色同心微涟漪（替代高饱和 RGB 畸变环）。
  void _paintQuietCenterRipples(Canvas canvas, Size size, Offset parallax) {
    final center = Offset(
      size.width * 0.5 + parallax.dx * 0.25,
      size.height * (size.height < 480 ? 0.36 : 0.39) + parallax.dy * 0.25,
    );
    final maxRadius =
        math.min(size.width, size.height) * 0.56;
    const minRadius = 64.0;
    if (maxRadius <= minRadius + 24) return;

    final waveCount = reduceMotion ? 1 : 2;
    for (var k = 0; k < waveCount; k++) {
      final w = reduceMotion ? 0.38 : (fxPhase + k / waveCount) % 1.0;
      final eased = 1.0 - math.pow(1.0 - w, 2.0).toDouble();
      final radius = minRadius + (maxRadius - minRadius) * eased;
      final rise = math.sin(math.min(w / 0.16, 1.0) * math.pi * 0.5);
      final decay = math.pow(1.0 - w, 2.0).toDouble();
      final alpha =
          (rise * decay * (reduceMotion ? 0.4 : 1.0) * (isDark ? 0.12 : 0.10))
              .clamp(0.0, 0.14);
      if (alpha <= 0.008) continue;

      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.85
          ..color = accentColor.withValues(alpha: alpha),
      );
    }
  }

  /// 沿连续曲线等距采样生成精致虚线路径。
  Path _dashPath(
    Path source, {
    required double dashLength,
    required double gapLength,
    required double phaseOffset,
  }) {
    final out = Path();
    final stride = dashLength + gapLength;
    for (final metric in source.computeMetrics()) {
      final len = metric.length;
      if (len < dashLength * 0.6) continue;
      var dist = -(phaseOffset % stride);
      if (dist > 0) dist -= stride;
      while (dist < len) {
        final start = dist.clamp(0.0, len);
        final end = (dist + dashLength).clamp(0.0, len);
        if (end - start > 0.8) {
          out.addPath(metric.extractPath(start, end), Offset.zero);
        }
        dist += stride;
      }
    }
    return out;
  }

  List<(Offset, Offset)> _extractMarchingSegments(
    _ElevationGrid grid,
    double level,
  ) {
    final segments = <(Offset, Offset)>[];
    final cols = grid.cols;
    final rows = grid.rows;
    final dx = grid.dx;
    final dy = grid.dy;
    final field = grid.values;

    for (var r = 0; r < rows; r++) {
      final y0 = r * dy;
      final y1 = y0 + dy;
      final row0 = r * (cols + 1);
      final row1 = (r + 1) * (cols + 1);

      for (var c = 0; c < cols; c++) {
        final v0 = field[row0 + c];
        final v1 = field[row0 + c + 1];
        final v2 = field[row1 + c + 1];
        final v3 = field[row1 + c];

        final mask =
            (v0 >= level ? 8 : 0) |
            (v1 >= level ? 4 : 0) |
            (v2 >= level ? 2 : 0) |
            (v3 >= level ? 1 : 0);
        if (mask == 0 || mask == 15) continue;

        final x0 = c * dx;
        final x1 = x0 + dx;

        Offset top() => Offset(x0 + _interp(v0, v1, level) * dx, y0);
        Offset right() => Offset(x1, y0 + _interp(v1, v2, level) * dy);
        Offset bottom() => Offset(x0 + _interp(v3, v2, level) * dx, y1);
        Offset left() => Offset(x0, y0 + _interp(v0, v3, level) * dy);

        switch (mask) {
          case 1 || 14:
            segments.add((left(), bottom()));
          case 2 || 13:
            segments.add((bottom(), right()));
          case 3 || 12:
            segments.add((left(), right()));
          case 4 || 11:
            segments.add((top(), right()));
          case 5:
            segments.add((left(), top()));
            segments.add((bottom(), right()));
          case 6 || 9:
            segments.add((top(), bottom()));
          case 7 || 8:
            segments.add((left(), top()));
          case 10:
            segments.add((top(), right()));
            segments.add((left(), bottom()));
        }
      }
    }
    return segments;
  }

  List<List<Offset>> _stitchSegments(List<(Offset, Offset)> segments) {
    int keyOf(Offset p) => ((p.dx * 10).round() << 20) ^ (p.dy * 10).round();

    final adjacency = <int, List<int>>{};
    for (var i = 0; i < segments.length; i++) {
      final (a, b) = segments[i];
      (adjacency[keyOf(a)] ??= <int>[]).add(i);
      (adjacency[keyOf(b)] ??= <int>[]).add(i);
    }

    final visited = List<bool>.filled(segments.length, false);
    final polylines = <List<Offset>>[];

    for (var i = 0; i < segments.length; i++) {
      if (visited[i]) continue;
      visited[i] = true;
      final (startA, startB) = segments[i];
      final chain = <Offset>[startA, startB];

      while (true) {
        final tailKey = keyOf(chain.last);
        final candidates = adjacency[tailKey];
        if (candidates == null) break;
        var extended = false;
        for (final idx in candidates) {
          if (visited[idx]) continue;
          visited[idx] = true;
          final (a, b) = segments[idx];
          chain.add(keyOf(a) == tailKey ? b : a);
          extended = true;
          break;
        }
        if (!extended) break;
      }

      final headReversed = <Offset>[];
      var head = chain.first;
      while (true) {
        final headKey = keyOf(head);
        final candidates = adjacency[headKey];
        if (candidates == null) break;
        var extended = false;
        for (final idx in candidates) {
          if (visited[idx]) continue;
          visited[idx] = true;
          final (a, b) = segments[idx];
          head = keyOf(a) == headKey ? b : a;
          headReversed.add(head);
          extended = true;
          break;
        }
        if (!extended) break;
      }

      if (headReversed.isNotEmpty) {
        polylines.add([...headReversed.reversed, ...chain]);
      } else {
        polylines.add(chain);
      }
    }

    return polylines;
  }

  Path _buildSmoothPath(List<List<Offset>> polylines) {
    final path = Path();
    for (final pts in polylines) {
      if (pts.length < 2) continue;
      final closed =
          pts.length >= 4 && (pts.first - pts.last).distanceSquared < 4.0;
      if (pts.length == 2) {
        path
          ..moveTo(pts[0].dx, pts[0].dy)
          ..lineTo(pts[1].dx, pts[1].dy);
        continue;
      }

      if (closed) {
        final count = pts.length - 1;
        final startMid = _midpoint(pts[count - 1], pts[0]);
        path.moveTo(startMid.dx, startMid.dy);
        for (var i = 0; i < count; i++) {
          final curr = pts[i];
          final next = pts[(i + 1) % count];
          final mid = _midpoint(curr, next);
          path.quadraticBezierTo(curr.dx, curr.dy, mid.dx, mid.dy);
        }
        path.close();
      } else {
        path.moveTo(pts.first.dx, pts.first.dy);
        for (var i = 1; i < pts.length - 1; i++) {
          final mid = _midpoint(pts[i], pts[i + 1]);
          path.quadraticBezierTo(pts[i].dx, pts[i].dy, mid.dx, mid.dy);
        }
        path.lineTo(pts.last.dx, pts.last.dy);
      }
    }
    return path;
  }

  Offset _midpoint(Offset a, Offset b) =>
      Offset((a.dx + b.dx) * 0.5, (a.dy + b.dy) * 0.5);

  double _interp(double a, double b, double level) {
    final denom = b - a;
    if (denom.abs() < 1e-6) return 0.5;
    return ((level - a) / denom).clamp(0.0, 1.0);
  }

  @override
  bool shouldRepaint(covariant EndfieldContourPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.phase != phase ||
      oldDelegate.fxPhase != fxPhase ||
      oldDelegate.progress != progress ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.pointer != pointer ||
      oldDelegate.reduceMotion != reduceMotion ||
      oldDelegate.clearRadiusX != clearRadiusX ||
      oldDelegate.clearRadiusY != clearRadiusY ||
      oldDelegate.showTelemetryDetails != showTelemetryDetails;
}

class _ElevationGrid {
  const _ElevationGrid({
    required this.cols,
    required this.rows,
    required this.dx,
    required this.dy,
    required this.values,
  });

  final int cols;
  final int rows;
  final double dx;
  final double dy;
  final List<double> values;
}
