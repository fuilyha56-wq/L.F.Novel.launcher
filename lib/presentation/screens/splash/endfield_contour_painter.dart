import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 终末地（Arknights: Endfield）高级等高线、扩散畸变波与战术测绘背景画笔。
///
/// 视觉层次由底至顶：
/// 1. 精密测绘坐标网 + 45° 稀疏斜格 + 十字基准刻度
/// 2. 高海拔地形点阵晕染（纯矢量微点，无 8 位大面积渐变色带）
/// 3. 三级平滑等高线（Marching Squares 线段拼接 + 二次贝塞尔曲线顺滑）：
///    - 细辅助等高线（0.75px）
///    - 标准等高线（1.1px）
///    - 主计曲线（1.8px）+ 高程数值标注（如 `420M` / `760M`）
/// 4. 随启动进度平滑推进的 `#FFFA00` 扫频高亮等高带 + 与畸变波联动的微辉光
/// 5. 中心向外扩散的 `Distortion Waves` 同心折射涟漪波（主金峰 + 冷青/暖琥珀微色散边）
/// 6. 极克制的径向遥测罗盘环（带轨道微粒）、四角战术框线与三色遥测微条
class EndfieldContourPainter extends CustomPainter {
  const EndfieldContourPainter({
    required this.isDark,
    required this.phase,
    required this.progress,
    required this.accentColor,
    this.fxPhase = 0.0,
    this.pointer,
    this.reduceMotion = false,
    this.showTelemetryDetails = true,
  });

  final bool isDark;
  final double phase;
  final double progress;
  final Color accentColor;
  final double fxPhase;
  final Offset? pointer;
  final bool reduceMotion;
  final bool showTelemetryDetails;

  /// Endfield 标志黄（#FFFA00）
  static const Color endfieldYellow = Color(0xFFFFFA00);
  static const Color endfieldDarkSurface = Color(0xFF141414);
  static const Color endfieldLightSurface = Color(0xFFF6F7F8);

  static const List<double> _levels = <double>[
    -0.58,
    -0.44,
    -0.30,
    -0.16,
    -0.02,
    0.12,
    0.26,
    0.40,
    0.54,
    0.68,
    0.82,
    0.96,
    1.10,
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final parallax = _computeParallax(size);

    _paintSurveyGrid(canvas, size);

    final grid = _sampleElevationField(size);
    canvas.save();
    if (parallax != Offset.zero) {
      canvas.translate(parallax.dx * 0.55, parallax.dy * 0.55);
    }
    _paintTerrainStipple(canvas, size, grid);
    _paintSmoothContours(canvas, size, grid);
    canvas.restore();

    _paintDistortionWaves(canvas, size, parallax);

    if (showTelemetryDetails) {
      _paintRadialTelemetryCompass(canvas, size, parallax);
      _paintTacticalFrameAndHud(canvas, size);
    }
  }

  Offset _computeParallax(Size size) {
    final p = pointer;
    if (reduceMotion || p == null || size.width <= 0 || size.height <= 0) {
      return Offset.zero;
    }
    final nx = ((p.dx / size.width) - 0.5).clamp(-0.5, 0.5);
    final ny = ((p.dy / size.height) - 0.5).clamp(-0.5, 0.5);
    return Offset(-nx * 11.0, -ny * 9.0);
  }

  /// 1. 测绘底网：主细网格 + 稀疏对角辅助线 + 十字标定点 + 边缘标尺刻度
  void _paintSurveyGrid(Canvas canvas, Size size) {
    const cell = 56.0;
    final ink = isDark ? Colors.white : const Color(0xFF141414);

    final fineGridPaint = Paint()
      ..color = ink.withValues(alpha: isDark ? 0.036 : 0.038)
      ..strokeWidth = 1.0;

    for (double x = cell; x < size.width; x += cell) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), fineGridPaint);
    }
    for (double y = cell; y < size.height; y += cell) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), fineGridPaint);
    }

    // 45° 稀疏斜格（还原 Endfield 官网 block-bg 217px 几何网感）
    final diagPaint = Paint()
      ..color = ink.withValues(alpha: isDark ? 0.022 : 0.026)
      ..strokeWidth = 1.0;
    const diagStep = 224.0;
    for (double x = -size.height; x < size.width; x += diagStep) {
      canvas.drawLine(
        Offset(x, 0),
        Offset(x + size.height, size.height),
        diagPaint,
      );
    }

    // 稀疏十字基准点（每 3 格交点）
    final crossPaint = Paint()
      ..color = ink.withValues(alpha: isDark ? 0.14 : 0.15)
      ..strokeWidth = 1.0;
    const half = 3.5;
    for (double x = cell * 2; x < size.width; x += cell * 3) {
      for (double y = cell * 2; y < size.height; y += cell * 3) {
        canvas.drawLine(Offset(x - half, y), Offset(x + half, y), crossPaint);
        canvas.drawLine(Offset(x, y - half), Offset(x, y + half), crossPaint);
      }
    }

    // 顶部与底部测绘标尺微刻度（宽屏呈现）
    if (size.width >= 520) {
      final rulerPaint = Paint()
        ..color = ink.withValues(alpha: isDark ? 0.11 : 0.12)
        ..strokeWidth = 1.0;
      const tickStep = 14.0;
      var index = 0;
      for (double x = 28; x < size.width - 28; x += tickStep) {
        final len = index % 4 == 0 ? 7.0 : 3.5;
        canvas.drawLine(Offset(x, 0), Offset(x, len), rulerPaint);
        canvas.drawLine(
          Offset(x, size.height - len),
          Offset(x, size.height),
          rulerPaint,
        );
        index++;
      }
    }
  }

  /// 采样有机非对称高程场：主山脊偏右下与左上，中间形成开阔鞍部留给主视觉。
  _ElevationGrid _sampleElevationField(Size size) {
    final cols = (size.width / 24).round().clamp(24, 58);
    final rows = (size.height / 24).round().clamp(18, 42);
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
    // 域扭曲（domain warp）：让等高线呈现真实地质褶皱而非规整同心圆
    final wx =
        nx +
        0.048 * math.sin(ny * 4.7 + drift * 0.45) +
        0.022 * math.cos((nx + ny) * 7.2 - drift * 0.3);
    final wy =
        ny +
        0.048 * math.cos(nx * 4.3 - drift * 0.4) +
        0.022 * math.sin((nx - ny) * 6.8 + drift * 0.25);

    // 右下主山脊（陡峭密集等高线）
    final dx1 = wx - (0.80 + sinD * 0.024);
    final dy1 = wy - (0.68 + cosD * 0.024);
    final rot1 = dx1 * 0.84 + dy1 * 0.54;
    final perp1 = -dx1 * 0.54 + dy1 * 0.84;
    final ridgeSE =
        1.32 * math.exp(-(rot1 * rot1 * 4.2 + perp1 * perp1 * 10.5));

    // 左上高地
    final dx2 = wx - (0.16 - cosD * 0.022);
    final dy2 = wy - (0.20 + sinD * 0.022);
    final rot2 = dx2 * 0.78 - dy2 * 0.62;
    final perp2 = dx2 * 0.62 + dy2 * 0.78;
    final ridgeNW = 0.96 * math.exp(-(rot2 * rot2 * 5.6 + perp2 * perp2 * 9.8));

    // 右上次峰
    final dx3 = wx - (0.88 - sinD * 0.018);
    final dy3 = wy - (0.14 - cosD * 0.018);
    final peakNE = 0.68 * math.exp(-(dx3 * dx3 * 9.5 + dy3 * dy3 * 9.0));

    // 左下低丘
    final dx4 = wx - (0.20 + sinD * 0.016);
    final dy4 = wy - (0.84 - cosD * 0.016);
    final hillSW = 0.54 * math.exp(-(dx4 * dx4 * 8.0 + dy4 * dy4 * 10.5));

    // 中央微凹盆地（让 Logo 与标题区域更通透、不杂乱）
    final dxc = nx - 0.50;
    final dyc = ny - 0.48;
    final centerBasin = -0.34 * math.exp(-(dxc * dxc * 6.5 + dyc * dyc * 7.5));

    // 细微地形起伏波纹
    final detail =
        0.16 * math.sin(wx * 6.4 + wy * 3.8 + drift * 0.2) +
        0.10 * math.cos(wx * 4.1 - wy * 7.6 - drift * 0.18);

    return ridgeSE + ridgeNW + peakNE + hillSW + centerBasin + detail - 0.36;
  }

  /// 2. 地形点阵晕染：在特定高程台阶区间绘制微细点阵，还原终末地地形图层质感。
  void _paintTerrainStipple(
    Canvas canvas,
    Size size,
    _ElevationGrid grid,
  ) {
    final ink = isDark ? Colors.white : const Color(0xFF141414);
    final dotPaint = Paint()
      ..color = ink.withValues(alpha: isDark ? 0.085 : 0.09)
      ..style = PaintingStyle.fill;

    const spacing = 12.0;
    final cols = grid.cols;
    final rows = grid.rows;

    for (double y = spacing * 0.5; y < size.height; y += spacing) {
      final gy = (y / grid.dy).clamp(0.0, rows - 0.001);
      final r = gy.floor();
      final fy = gy - r;
      final row0 = r * (cols + 1);
      final row1 = (r + 1) * (cols + 1);

      for (double x = spacing * 0.5; x < size.width; x += spacing) {
        final gx = (x / grid.dx).clamp(0.0, cols - 0.001);
        final c = gx.floor();
        final fx = gx - c;

        final v00 = grid.values[row0 + c];
        final v10 = grid.values[row0 + c + 1];
        final v01 = grid.values[row1 + c];
        final v11 = grid.values[row1 + c + 1];
        final elev =
            (v00 * (1 - fx) + v10 * fx) * (1 - fy) +
            (v01 * (1 - fx) + v11 * fx) * fy;

        // 仅在两个精选等高带内撒点，形成分层立体感而不喧宾夺主
        final inBand =
            (elev >= 0.12 && elev <= 0.26) || (elev >= 0.54 && elev <= 0.72);
        if (inBand) {
          canvas.drawRect(Rect.fromLTWH(x, y, 1.35, 1.35), dotPaint);
        }
      }
    }
  }

  /// 3. 三级平滑等高线：先抽取线段、按端点量化拼接为连续折线，再用中点二次贝塞尔平滑绘制。
  void _paintSmoothContours(
    Canvas canvas,
    Size size,
    _ElevationGrid grid,
  ) {
    final ink = isDark ? Colors.white : const Color(0xFF141414);
    final clampedProgress = progress.clamp(0.0, 1.0);
    // 启动进度驱动的扫频前缘高程（从低等高线向高等高线推进）
    final scanIndex = clampedProgress * (_levels.length - 1);
    final waveScan = ((phase * 1.4) % 1.0) * (_levels.length - 1);
    // 与中心扩散的 Distortion Waves 同步耦合的次级地形辉光脉冲
    final distortionScan = reduceMotion
        ? -10.0
        : (fxPhase % 1.0) * (_levels.length - 1);

    final highlightColor = isDark ? endfieldYellow : accentColor;
    final labelPlacements = <_ElevationLabel>[];

    for (var i = 0; i < _levels.length; i++) {
      final level = _levels[i];
      final segments = _extractMarchingSegments(grid, level);
      if (segments.isEmpty) continue;

      final polylines = _stitchSegments(segments);
      final path = _buildSmoothPath(polylines);

      final isMajor = i % 3 == 1;
      final isSubtle = i % 3 == 0;

      // 进度前沿高亮 + 缓慢巡航脉冲高亮 + 畸变波联动微光
      final progressDist = (i - scanIndex).abs();
      final progressGlow = math.exp(-progressDist * progressDist * 1.35);
      final waveDist = (i - waveScan).abs();
      final waveGlow = math.exp(-waveDist * waveDist * 2.2) * 0.45;
      final distWaveDist = (i - distortionScan).abs();
      final distWaveGlow = reduceMotion
          ? 0.0
          : math.exp(-distWaveDist * distWaveDist * 1.9) * 0.34;
      final glow = math.max(progressGlow, math.max(waveGlow, distWaveGlow));

      final baseAlpha = isMajor
          ? (isDark ? 0.24 : 0.22)
          : (isSubtle ? (isDark ? 0.065 : 0.06) : (isDark ? 0.125 : 0.115));
      final baseWidth = isMajor ? 1.75 : (isSubtle ? 0.75 : 1.1);

      final basePaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = baseWidth
        ..color = ink.withValues(alpha: baseAlpha);
      canvas.drawPath(path, basePaint);

      // 叠加柔和的终末地标志黄扫频高光带
      if (glow > 0.16) {
        final accentAlpha = (glow * (isDark ? 0.46 : 0.38)).clamp(0.0, 0.52);
        final accentPaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = baseWidth + 0.55
          ..color = highlightColor.withValues(alpha: accentAlpha);
        canvas.drawPath(path, accentPaint);
      }

      // 在较长的主计曲线中段收集一个避开中央正文区的高程标注点
      if (showTelemetryDetails && isMajor && size.width >= 680) {
        final label = _pickElevationLabelPoint(polylines, size, i);
        if (label != null) labelPlacements.add(label);
      }
    }

    for (final item in labelPlacements.take(3)) {
      _paintElevationTag(canvas, item, ink);
    }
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

  /// 将相邻单元的零散等高线段按量化坐标拼接为连续折线，避免贝塞尔平滑出现断点。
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

      // 向尾端延伸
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

      // 向首端反向延伸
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

  /// 用中点二次贝塞尔曲线顺滑每条等高线，呈现精致的测绘矢量曲线质感。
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

  _ElevationLabel? _pickElevationLabelPoint(
    List<List<Offset>> polylines,
    Size size,
    int levelIndex,
  ) {
    // 避开中央 Logo/文字安全区与左右边缘
    final safeCenter = Rect.fromCenter(
      center: Offset(size.width * 0.5, size.height * 0.5),
      width: math.min(size.width * 0.52, 460),
      height: math.min(size.height * 0.56, 380),
    );
    for (final pts in polylines) {
      if (pts.length < 14) continue;
      final midIdx = pts.length ~/ 2;
      final pt = pts[midIdx];
      if (pt.dx < 110 ||
          pt.dx > size.width - 90 ||
          pt.dy < 56 ||
          pt.dy > size.height - 56) {
        continue;
      }
      if (safeCenter.contains(pt)) continue;
      final prev = pts[math.max(0, midIdx - 2)];
      final next = pts[math.min(pts.length - 1, midIdx + 2)];
      var angle = math.atan2(next.dy - prev.dy, next.dx - prev.dx);
      if (angle > math.pi / 2) angle -= math.pi;
      if (angle < -math.pi / 2) angle += math.pi;
      final meters = 240 + levelIndex * 65;
      return _ElevationLabel(
        position: pt,
        angle: angle,
        text: '${meters}M',
      );
    }
    return null;
  }

  void _paintElevationTag(Canvas canvas, _ElevationLabel label, Color ink) {
    final painter = TextPainter(
      text: TextSpan(
        text: label.text,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 1.0,
          color: ink.withValues(alpha: isDark ? 0.34 : 0.38),
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

    canvas.save();
    canvas.translate(label.position.dx, label.position.dy);
    canvas.rotate(label.angle);

    // 背后用底色小胶囊轻轻切开等高线，还原专业地形图“断线注记”效果
    final bgRect = Rect.fromCenter(
      center: Offset.zero,
      width: painter.width + 8,
      height: painter.height + 2,
    );
    canvas.drawRect(
      bgRect,
      Paint()
        ..color = isDark
            ? endfieldDarkSurface.withValues(alpha: 0.92)
            : endfieldLightSurface.withValues(alpha: 0.92),
    );
    painter.paint(
      canvas,
      Offset(-painter.width * 0.5, -painter.height * 0.5),
    );
    canvas.restore();
  }

  /// 4. 扩散畸变涟漪波（Distortion Waves）：从中心徽章向外扩散的多层光学微色散冲击环。
  void _paintDistortionWaves(Canvas canvas, Size size, Offset parallax) {
    final center = Offset(
      size.width * 0.5 + parallax.dx * 0.32,
      size.height * (size.height < 480 ? 0.36 : 0.385) + parallax.dy * 0.32,
    );
    final maxRadius =
        math.sqrt(size.width * size.width + size.height * size.height) * 0.52;
    const minRadius = 70.0;
    if (maxRadius <= minRadius + 16) return;

    final primaryWave = isDark ? endfieldYellow : accentColor;
    final cyanRefraction = isDark
        ? const Color(0xFF38BDF8)
        : accentColor.withValues(alpha: 0.72);
    final amberRefraction = isDark
        ? const Color(0xFFFFB020)
        : accentColor.withValues(alpha: 0.65);

    final waveCount = reduceMotion ? 1 : 3;
    for (var k = 0; k < waveCount; k++) {
      final w = reduceMotion ? 0.34 : (fxPhase + k / waveCount) % 1.0;
      final eased = 1.0 - math.pow(1.0 - w, 1.85).toDouble();
      final radius = minRadius + (maxRadius - minRadius) * eased;

      final rise = math.sin(math.min(w / 0.14, 1.0) * (math.pi * 0.5));
      final decay = math.pow(1.0 - w, 1.75).toDouble();
      final env = (rise * decay).clamp(0.0, 1.0);
      if (env <= 0.015) continue;

      final baseIntensity = reduceMotion ? 0.48 : 1.0;
      final alpha = env * baseIntensity;

      // 宽柔光折射带
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 6.5
          ..color = primaryWave.withValues(
            alpha: alpha * (isDark ? 0.065 : 0.055),
          ),
      );

      // 内偏冷青光学色散环
      if (radius > 74) {
        canvas.drawCircle(
          center,
          radius - 3.2,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.85
            ..color = cyanRefraction.withValues(
              alpha: alpha * (isDark ? 0.16 : 0.11),
            ),
        );
      }

      // 外偏暖金光学色散环
      canvas.drawCircle(
        center,
        radius + 3.2,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.85
          ..color = amberRefraction.withValues(
            alpha: alpha * (isDark ? 0.14 : 0.10),
          ),
      );

      // 锐利主波峰环
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.25
          ..color = primaryWave.withValues(
            alpha: alpha * (isDark ? 0.28 : 0.22),
          ),
      );

      // 沿波峰的 12 处极简遥测节点刻痕（强化工业测绘融合感）
      if (size.width >= 520) {
        final tickPaint = Paint()
          ..strokeWidth = 1.2
          ..color = primaryWave.withValues(
            alpha: alpha * (isDark ? 0.42 : 0.32),
          );
        final rot = reduceMotion ? 0.0 : fxPhase * math.pi * 0.5 + k * 0.4;
        for (var t = 0; t < 12; t++) {
          final a = rot + t * (math.pi / 6);
          final ca = math.cos(a);
          final sa = math.sin(a);
          canvas.drawLine(
            Offset(center.dx + ca * (radius - 4), center.dy + sa * (radius - 4)),
            Offset(center.dx + ca * (radius + 4), center.dy + sa * (radius + 4)),
            tickPaint,
          );
        }
      }
    }
  }

  /// 5. 径向遥测罗盘环（呼应终末地 `#lore` 细线同心圆 + 四象限外弧 + 48 格刻度 + 轨道遥测微粒）
  void _paintRadialTelemetryCompass(
    Canvas canvas,
    Size size,
    Offset parallax,
  ) {
    if (size.width < 640 || size.height < 420) return;

    final ink = isDark ? Colors.white : const Color(0xFF141414);
    final center = Offset(
      size.width * 0.78 + parallax.dx * 1.15,
      size.height * 0.66 + parallax.dy * 1.15,
    );
    final radius = math.min(size.width, size.height) * 0.24;

    final ringPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = ink.withValues(alpha: isDark ? 0.08 : 0.085);

    canvas.drawCircle(center, radius, ringPaint);
    canvas.drawCircle(center, radius * 0.68, ringPaint);

    // 极缓慢旋转的四象限外弧段
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.butt
      ..color = (isDark ? endfieldYellow : accentColor).withValues(
        alpha: isDark ? 0.24 : 0.22,
      );
    final arcRect = Rect.fromCircle(center: center, radius: radius + 7);
    final rotation = phase * math.pi * 2;
    for (var q = 0; q < 4; q++) {
      final start = rotation + q * (math.pi / 2) + 0.22;
      canvas.drawArc(arcRect, start, 0.34, false, arcPaint);
    }

    // 48 格径向度盘细刻度
    final tickPaint = Paint()
      ..strokeWidth = 1.0
      ..color = ink.withValues(alpha: isDark ? 0.12 : 0.12);
    const ticks = 48;
    for (var i = 0; i < ticks; i++) {
      final a = (i / ticks) * math.pi * 2 - rotation * 0.35;
      final inner = radius - (i % 6 == 0 ? 7.0 : 3.5);
      final outer = radius;
      canvas.drawLine(
        Offset(
          center.dx + math.cos(a) * inner,
          center.dy + math.sin(a) * inner,
        ),
        Offset(
          center.dx + math.cos(a) * outer,
          center.dy + math.sin(a) * outer,
        ),
        tickPaint,
      );
    }

    // 轨道遥测微粒（Orbiting Orbs 呼应，外环金点 + 内环冷青点）
    final outerNodeAngle = reduceMotion ? 0.9 : fxPhase * math.pi * 2 + 0.9;
    final innerNodeAngle = reduceMotion ? -1.4 : -fxPhase * math.pi * 2 - 1.4;
    final outerNodePos = Offset(
      center.dx + math.cos(outerNodeAngle) * radius,
      center.dy + math.sin(outerNodeAngle) * radius,
    );
    final innerNodePos = Offset(
      center.dx + math.cos(innerNodeAngle) * (radius * 0.68),
      center.dy + math.sin(innerNodeAngle) * (radius * 0.68),
    );
    final nodeGold = isDark ? endfieldYellow : accentColor;
    final nodeCyan = isDark
        ? const Color(0xFF38BDF8)
        : accentColor.withValues(alpha: 0.72);
    canvas
      ..drawCircle(
        outerNodePos,
        5.5,
        Paint()..color = nodeGold.withValues(alpha: isDark ? 0.20 : 0.16),
      )
      ..drawCircle(
        outerNodePos,
        2.2,
        Paint()..color = nodeGold.withValues(alpha: isDark ? 0.85 : 0.75),
      )
      ..drawCircle(
        innerNodePos,
        4.5,
        Paint()..color = nodeCyan.withValues(alpha: isDark ? 0.18 : 0.14),
      )
      ..drawCircle(
        innerNodePos,
        1.8,
        Paint()..color = nodeCyan.withValues(alpha: isDark ? 0.78 : 0.65),
      );
  }

  /// 5. 四角战术折角、右上点阵与三色遥测微条、左下三三角徽标
  void _paintTacticalFrameAndHud(Canvas canvas, Size size) {
    if (size.width < 360 || size.height < 320) return;

    final ink = isDark ? Colors.white : const Color(0xFF141414);
    final bracketPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.25
      ..color = ink.withValues(alpha: isDark ? 0.22 : 0.20);

    const inset = 18.0;
    const arm = 14.0;
    // 左上（留给左轨时右移）
    final leftX = size.width >= 720 ? 32.0 : inset;
    canvas
      ..drawLine(Offset(leftX, inset), Offset(leftX + arm, inset), bracketPaint)
      ..drawLine(Offset(leftX, inset), Offset(leftX, inset + arm), bracketPaint)
      // 右上
      ..drawLine(
        Offset(size.width - inset - arm, inset),
        Offset(size.width - inset, inset),
        bracketPaint,
      )
      ..drawLine(
        Offset(size.width - inset, inset),
        Offset(size.width - inset, inset + arm),
        bracketPaint,
      )
      // 左下
      ..drawLine(
        Offset(leftX, size.height - inset),
        Offset(leftX + arm, size.height - inset),
        bracketPaint,
      )
      ..drawLine(
        Offset(leftX, size.height - inset - arm),
        Offset(leftX, size.height - inset),
        bracketPaint,
      );

    // 右上 2x6 战术点阵 + 三色微条（洋红 / 标志黄 / 青绿）
    final dotPaint = Paint()..color = ink.withValues(alpha: 0.22);
    final startX = size.width - 82;
    const startY = 26.0;
    for (var row = 0; row < 2; row++) {
      for (var col = 0; col < 6; col++) {
        canvas.drawRect(
          Rect.fromLTWH(startX + col * 8.0, startY + row * 7.5, 2.8, 2.8),
          dotPaint,
        );
      }
    }

    const stripColors = [
      Color(0xFFFF00F0),
      Color(0xFFFFFA00),
      Color(0xFF00FFA2),
    ];
    for (var i = 0; i < stripColors.length; i++) {
      canvas.drawRect(
        Rect.fromLTWH(startX + i * 16.0, startY + 21.0, 12.5, 2.2),
        Paint()..color = stripColors[i].withValues(alpha: isDark ? 0.80 : 0.65),
      );
    }

    // 左下三三角徽标（对应官网 triangles.svg）
    if (size.width >= 600) {
      final triPaint = Paint()
        ..color = isDark
            ? const Color(0xFFFCFC1F).withValues(alpha: 0.82)
            : ink.withValues(alpha: 0.55);
      final baseX = size.width >= 720 ? 34.0 : 22.0;
      final baseY = size.height - 40.0;
      for (var i = 0; i < 3; i++) {
        final ox = baseX + i * 10.0;
        final path = Path()
          ..moveTo(ox, baseY)
          ..lineTo(ox + 6.5, baseY + 4.2)
          ..lineTo(ox, baseY + 8.4)
          ..close();
        canvas.drawPath(path, triPaint);
      }
    }
  }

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

class _ElevationLabel {
  const _ElevationLabel({
    required this.position,
    required this.angle,
    required this.text,
  });

  final Offset position;
  final double angle;
  final String text;
}
