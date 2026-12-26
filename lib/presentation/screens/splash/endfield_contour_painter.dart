import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 终末地风格等高线与战术网格背景画笔。
///
/// 采用纯矢量网格与 Marching Squares 有机等高线（不含全屏低对比渐变，
/// 避免 8 位屏幕出现同心色带），并支持在 Reduce Motion 下完全静止。
class EndfieldContourPainter extends CustomPainter {
  const EndfieldContourPainter({
    required this.isDark,
    required this.phase,
    required this.progress,
    required this.accentColor,
  });

  final bool isDark;
  final double phase;
  final double progress;
  final Color accentColor;

  /// Endfield 标志黄（#FFFA00）
  static const Color endfieldYellow = Color(0xFFFFFA00);
  static const Color endfieldDarkSurface = Color(0xFF141414);
  static const Color endfieldLightSurface = Color(0xFFF6F7F8);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    _paintCoordinateGrid(canvas, size);
    _paintContourIsolines(canvas, size);
    _paintHudCornerMotifs(canvas, size);
  }

  void _paintCoordinateGrid(Canvas canvas, Size size) {
    const cell = 52.0;
    final gridPaint = Paint()
      ..color = isDark
          ? Colors.white.withValues(alpha: 0.045)
          : Colors.black.withValues(alpha: 0.045)
      ..strokeWidth = 1.0;

    for (double x = cell; x < size.width; x += cell) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
    }
    for (double y = cell; y < size.height; y += cell) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    // 稀疏十字坐标刻度（每 3 格一个 + 标记）
    final tickPaint = Paint()
      ..color = isDark
          ? Colors.white.withValues(alpha: 0.14)
          : Colors.black.withValues(alpha: 0.14)
      ..strokeWidth = 1.0;
    const crossHalf = 3.5;
    for (double x = cell * 2; x < size.width; x += cell * 3) {
      for (double y = cell * 2; y < size.height; y += cell * 3) {
        canvas.drawLine(
          Offset(x - crossHalf, y),
          Offset(x + crossHalf, y),
          tickPaint,
        );
        canvas.drawLine(
          Offset(x, y - crossHalf),
          Offset(x, y + crossHalf),
          tickPaint,
        );
      }
    }

    // 45° 稀疏辅助对角网格线（还原终末地 block-bg 质感）
    final diagPaint = Paint()
      ..color = isDark
          ? Colors.white.withValues(alpha: 0.025)
          : Colors.black.withValues(alpha: 0.03)
      ..strokeWidth = 1.0;
    const diagStep = 208.0;
    for (double x = -size.height; x < size.width; x += diagStep) {
      canvas.drawLine(
        Offset(x, 0),
        Offset(x + size.height, size.height),
        diagPaint,
      );
    }
  }

  void _paintContourIsolines(Canvas canvas, Size size) {
    // 网格分辨率控制：桌面细腻且轻量，保证 60fps 与低 CPU 占用
    final cols = (size.width / 22).round().clamp(20, 56);
    final rows = (size.height / 22).round().clamp(16, 40);
    final dx = size.width / cols;
    final dy = size.height / rows;

    final drift = phase * math.pi * 2;
    final field = List<double>.filled((rows + 1) * (cols + 1), 0.0);

    for (var r = 0; r <= rows; r++) {
      final ny = r / rows;
      for (var c = 0; c <= cols; c++) {
        final nx = c / cols;
        field[r * (cols + 1) + c] = _elevation(nx, ny, drift);
      }
    }

    // 10 条等高线（每第 3 条为粗主等高线，其余为细次等高线）
    const levels = <double>[
      -0.62,
      -0.44,
      -0.26,
      -0.08,
      0.10,
      0.28,
      0.46,
      0.64,
      0.82,
      1.00,
    ];

    final minorPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.0
      ..color = isDark
          ? Colors.white.withValues(alpha: 0.085)
          : Colors.black.withValues(alpha: 0.075);

    final majorPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.85
      ..color = isDark
          ? Colors.white.withValues(alpha: 0.17)
          : Colors.black.withValues(alpha: 0.15);

    final activeLevelIndex = (progress.clamp(0.0, 1.0) * (levels.length - 1))
        .round();
    final highlightPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.0
      ..color = isDark
          ? endfieldYellow.withValues(alpha: 0.32)
          : accentColor.withValues(alpha: 0.34);

    for (var i = 0; i < levels.length; i++) {
      final level = levels[i];
      final path = Path();
      for (var r = 0; r < rows; r++) {
        final y0 = r * dy;
        final y1 = y0 + dy;
        final rowOffset = r * (cols + 1);
        final nextRowOffset = (r + 1) * (cols + 1);
        for (var c = 0; c < cols; c++) {
          final v0 = field[rowOffset + c]; // TL
          final v1 = field[rowOffset + c + 1]; // TR
          final v2 = field[nextRowOffset + c + 1]; // BR
          final v3 = field[nextRowOffset + c]; // BL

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

          void segment(Offset a, Offset b) {
            path
              ..moveTo(a.dx, a.dy)
              ..lineTo(b.dx, b.dy);
          }

          switch (mask) {
            case 1 || 14:
              segment(left(), bottom());
            case 2 || 13:
              segment(bottom(), right());
            case 3 || 12:
              segment(left(), right());
            case 4 || 11:
              segment(top(), right());
            case 5:
              segment(left(), top());
              segment(bottom(), right());
            case 6 || 9:
              segment(top(), bottom());
            case 7 || 8:
              segment(left(), top());
            case 10:
              segment(top(), right());
              segment(left(), bottom());
          }
        }
      }

      final paint = i == activeLevelIndex
          ? highlightPaint
          : (i % 3 == 1 ? majorPaint : minorPaint);
      canvas.drawPath(path, paint);
    }
  }

  /// 多峰有机高程场：主峰偏右下与左上，呼应终末地加载地形分布。
  double _elevation(double nx, double ny, double drift) {
    final s1 = math.sin(drift) * 0.035;
    final c1 = math.cos(drift) * 0.035;

    final dx1 = nx - (0.76 + s1);
    final dy1 = ny - (0.64 + c1);
    final peak1 = 1.25 * math.exp(-(dx1 * dx1 * 5.2 + dy1 * dy1 * 6.4));

    final dx2 = nx - (0.18 - c1);
    final dy2 = ny - (0.24 + s1);
    final peak2 = 0.85 * math.exp(-(dx2 * dx2 * 7.0 + dy2 * dy2 * 7.5));

    final dx3 = nx - (0.84 - s1 * 0.8);
    final dy3 = ny - (0.16 - c1 * 0.8);
    final peak3 = 0.65 * math.exp(-(dx3 * dx3 * 8.5 + dy3 * dy3 * 8.0));

    final ridge =
        0.24 * math.sin(nx * 5.6 + ny * 3.1 + drift * 0.5) +
        0.16 * math.cos(nx * 3.4 - ny * 6.2 - drift * 0.35) +
        0.10 * math.sin((nx * 9.0 + ny * 7.5) + drift * 0.25);

    return peak1 + peak2 + peak3 + ridge - 0.52;
  }

  double _interp(double a, double b, double level) {
    final denom = b - a;
    if (denom.abs() < 1e-6) return 0.5;
    return ((level - a) / denom).clamp(0.0, 1.0);
  }

  void _paintHudCornerMotifs(Canvas canvas, Size size) {
    if (size.width < 380 || size.height < 360) return;

    // 右上角 2x6 战术点阵 + 三色微条（洋红/黄/青绿）
    final dotColor = isDark
        ? Colors.white.withValues(alpha: 0.22)
        : Colors.black.withValues(alpha: 0.20);
    final dotPaint = Paint()..color = dotColor;
    final startX = size.width - 76;
    const startY = 24.0;
    for (var row = 0; row < 2; row++) {
      for (var col = 0; col < 6; col++) {
        canvas.drawRect(
          Rect.fromLTWH(startX + col * 8.0, startY + row * 8.0, 3.0, 3.0),
          dotPaint,
        );
      }
    }

    // 三色遥测微条
    const stripColors = [
      Color(0xFFFF00F0),
      Color(0xFFFFFA00),
      Color(0xFF00FFA2),
    ];
    for (var i = 0; i < stripColors.length; i++) {
      canvas.drawRect(
        Rect.fromLTWH(startX + i * 16.0, startY + 22.0, 13.0, 2.5),
        Paint()..color = stripColors[i].withValues(alpha: isDark ? 0.78 : 0.65),
      );
    }

    // 左下角三三角徽标（对应官网 triangles.svg）
    if (size.width >= 600) {
      final triPaint = Paint()
        ..color = isDark
            ? const Color(0xFFFCFC1F).withValues(alpha: 0.78)
            : const Color(0xFF141414).withValues(alpha: 0.45);
      const baseX = 34.0;
      final baseY = size.height - 36.0;
      for (var i = 0; i < 3; i++) {
        final ox = baseX + i * 10.0;
        final path = Path()
          ..moveTo(ox, baseY)
          ..lineTo(ox + 7.0, baseY + 4.5)
          ..lineTo(ox, baseY + 9.0)
          ..close();
        canvas.drawPath(path, triPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant EndfieldContourPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.phase != phase ||
      oldDelegate.progress != progress ||
      oldDelegate.accentColor != accentColor;
}
