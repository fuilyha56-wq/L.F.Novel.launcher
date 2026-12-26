import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'endfield_contour_painter.dart';

/// 启动页核心徽章容器（Border Beam 流光金边 + Orbiting Orbs 轨道微粒 + 金属光泽扫光 + 测绘准星）。
///
/// 保持 `ScaleTransition -> Image.asset('assets/icons/Icon.png')` 作为唯一直接缩放层级，
/// 确保 Reduce Motion 模式下图标缩放稳定为 `1.0` 且不调度额外动画帧。
class SplashLogoEmblem extends StatelessWidget {
  const SplashLogoEmblem({
    super.key,
    required this.breathAnimation,
    required this.fxPhase,
    required this.isDark,
    required this.inkColor,
    required this.accentColor,
    required this.reduceMotion,
    this.size = 156.0,
  });

  final Animation<double> breathAnimation;
  final double fxPhase;
  final bool isDark;
  final Color inkColor;
  final Color accentColor;
  final bool reduceMotion;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scaleFactor = size / 156.0;
    final plateDimension = 120.0 * scaleFactor;
    final plateRadius = 26.0 * scaleFactor;
    final iconDimension = 88.0 * scaleFactor;
    final goldBeam = isDark
        ? EndfieldContourPainter.endfieldYellow
        : accentColor;
    final secondaryOrb = isDark
        ? const Color(0xFF38BDF8)
        : accentColor.withValues(alpha: 0.72);
    final plateFill = isDark
        ? const Color(0xFF1A1A1D).withValues(alpha: 0.88)
        : Colors.white.withValues(alpha: 0.86);

    return SizedBox.square(
      dimension: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 1. 外圈轨道光球（Orbiting Orbs）+ 脉冲内环（Voice Ring）+ 四角测绘准星
          CustomPaint(
            size: Size.square(size),
            painter: _EmblemOrbitAndReticlePainter(
              fxPhase: reduceMotion ? 0.0 : fxPhase,
              isDark: isDark,
              inkColor: inkColor,
              goldColor: goldBeam,
              secondaryOrbColor: secondaryOrb,
              reduceMotion: reduceMotion,
            ),
          ),
          // 2. 精密磨砂金属底座 + 流光金边（Border Beam）+ 周期镜面高光（Metal Sheen）
          SizedBox.square(
            dimension: plateDimension,
            child: Stack(
              alignment: Alignment.center,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: plateFill,
                    borderRadius: BorderRadius.circular(plateRadius),
                    boxShadow: [
                      BoxShadow(
                        color: (isDark ? Colors.black : inkColor).withValues(
                          alpha: isDark ? 0.42 : 0.08,
                        ),
                        blurRadius: 22 * scaleFactor,
                        offset: Offset(0, 10 * scaleFactor),
                      ),
                      BoxShadow(
                        color: goldBeam.withValues(alpha: isDark ? 0.12 : 0.08),
                        blurRadius: 18 * scaleFactor,
                      ),
                    ],
                  ),
                  child: const SizedBox.expand(),
                ),
                CustomPaint(
                  size: Size.square(plateDimension),
                  painter: _BorderBeamAndSheenPainter(
                    fxPhase: reduceMotion ? 0.0 : fxPhase,
                    isDark: isDark,
                    inkColor: inkColor,
                    goldColor: goldBeam,
                    secondaryColor: secondaryOrb,
                    borderRadius: plateRadius - 1.0,
                    reduceMotion: reduceMotion,
                  ),
                ),
                // 3. 呼吸态应用图标（直连 ScaleTransition，供 Reduce Motion 测试精准读取 scale）
                ScaleTransition(
                  scale: breathAnimation,
                  child: Image.asset(
                    'assets/icons/Icon.png',
                    width: iconDimension,
                    height: iconDimension,
                    excludeFromSemantics: true,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _EmblemOrbitAndReticlePainter extends CustomPainter {
  const _EmblemOrbitAndReticlePainter({
    required this.fxPhase,
    required this.isDark,
    required this.inkColor,
    required this.goldColor,
    required this.secondaryOrbColor,
    required this.reduceMotion,
  });

  final double fxPhase;
  final bool isDark;
  final Color inkColor;
  final Color goldColor;
  final Color secondaryOrbColor;
  final bool reduceMotion;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width * 0.5, size.height * 0.5);
    final outerRadius = size.width * 0.475;
    final innerRadius = size.width * 0.43;

    // 精细虚线轨道环
    final dashPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9
      ..color = inkColor.withValues(alpha: isDark ? 0.13 : 0.14);
    const dashCount = 44;
    const step = (math.pi * 2) / dashCount;
    final orbitRect = Rect.fromCircle(center: center, radius: outerRadius);
    for (var i = 0; i < dashCount; i++) {
      if (i.isOdd) continue;
      canvas.drawArc(
        orbitRect,
        i * step + fxPhase * math.pi * 0.5,
        step * 0.55,
        false,
        dashPaint,
      );
    }

    // 呼吸脉冲内环（Voice Ring 动感微光）
    final pulse = reduceMotion ? 0.35 : (fxPhase * 2.0) % 1.0;
    final pulseRadius = innerRadius - 4.0 + pulse * 10.0;
    final pulseAlpha = reduceMotion
        ? 0.10
        : math.sin(pulse * math.pi) * (isDark ? 0.24 : 0.18);
    if (pulseAlpha > 0.01) {
      canvas.drawCircle(
        center,
        pulseRadius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1
          ..color = goldColor.withValues(alpha: pulseAlpha),
      );
    }

    // 3 颗轨道光球（Orbiting Orbs + 尾迹弧）
    final angle1 = reduceMotion ? -0.68 : fxPhase * math.pi * 2 - 0.68;
    final angle2 = reduceMotion ? 2.15 : -fxPhase * math.pi * 2 + 2.15;
    final angle3 = reduceMotion ? 0.85 : fxPhase * math.pi * 4 + 0.85;

    _drawOrb(
      canvas: canvas,
      center: center,
      radius: outerRadius,
      angle: angle1,
      tailSweep: -0.42,
      orbRadius: 2.8,
      color: goldColor,
      alpha: isDark ? 0.92 : 0.84,
    );
    _drawOrb(
      canvas: canvas,
      center: center,
      radius: outerRadius,
      angle: angle2,
      tailSweep: 0.34,
      orbRadius: 2.2,
      color: secondaryOrbColor,
      alpha: isDark ? 0.78 : 0.65,
    );
    _drawOrb(
      canvas: canvas,
      center: center,
      radius: innerRadius,
      angle: angle3,
      tailSweep: -0.28,
      orbRadius: 1.8,
      color: isDark ? const Color(0xFFFFB020) : goldColor,
      alpha: isDark ? 0.72 : 0.56,
    );

    // 外围四角精密测绘折角
    const reticleInset = 9.0;
    const arm = 12.0;
    final w = size.width;
    final h = size.height;
    final bracketPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.15
      ..color = inkColor.withValues(alpha: isDark ? 0.26 : 0.24);

    canvas
      ..drawLine(
        const Offset(reticleInset, reticleInset),
        const Offset(reticleInset + arm, reticleInset),
        bracketPaint,
      )
      ..drawLine(
        const Offset(reticleInset, reticleInset),
        const Offset(reticleInset, reticleInset + arm),
        bracketPaint,
      )
      ..drawLine(
        Offset(w - reticleInset - arm, reticleInset),
        Offset(w - reticleInset, reticleInset),
        bracketPaint,
      )
      ..drawLine(
        Offset(w - reticleInset, reticleInset),
        Offset(w - reticleInset, reticleInset + arm),
        bracketPaint,
      )
      ..drawLine(
        Offset(reticleInset, h - reticleInset - arm),
        Offset(reticleInset, h - reticleInset),
        bracketPaint,
      )
      ..drawLine(
        Offset(reticleInset, h - reticleInset),
        Offset(reticleInset + arm, h - reticleInset),
        bracketPaint,
      )
      ..drawLine(
        Offset(w - reticleInset - arm, h - reticleInset),
        Offset(w - reticleInset, h - reticleInset),
        bracketPaint,
      )
      ..drawLine(
        Offset(w - reticleInset, h - reticleInset - arm),
        Offset(w - reticleInset, h - reticleInset),
        bracketPaint,
      );

    // 左上与右下终末地标志金点缀
    final dotPaint = Paint()..color = goldColor.withValues(alpha: 0.85);
    canvas
      ..drawRect(
        const Rect.fromLTWH(reticleInset, reticleInset, 3.2, 3.2),
        dotPaint,
      )
      ..drawRect(
        Rect.fromLTWH(w - reticleInset - 3.2, h - reticleInset - 3.2, 3.2, 3.2),
        dotPaint,
      );
  }

  void _drawOrb({
    required Canvas canvas,
    required Offset center,
    required double radius,
    required double angle,
    required double tailSweep,
    required double orbRadius,
    required Color color,
    required double alpha,
  }) {
    // 渐隐弧形尾迹
    const tailSteps = 8;
    final arcRect = Rect.fromCircle(center: center, radius: radius);
    for (var s = 0; s < tailSteps; s++) {
      final frac = 1.0 - (s / tailSteps);
      final start = angle + tailSweep * (s / tailSteps);
      final segSweep = tailSweep / tailSteps;
      canvas.drawArc(
        arcRect,
        start,
        segSweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5 * frac
          ..strokeCap = StrokeCap.round
          ..color = color.withValues(alpha: alpha * 0.42 * frac * frac),
      );
    }

    final pos = Offset(
      center.dx + math.cos(angle) * radius,
      center.dy + math.sin(angle) * radius,
    );
    // 柔光外晕 + 锐利亮核
    canvas
      ..drawCircle(
        pos,
        orbRadius * 2.5,
        Paint()..color = color.withValues(alpha: alpha * 0.22),
      )
      ..drawCircle(
        pos,
        orbRadius,
        Paint()..color = color.withValues(alpha: alpha),
      )
      ..drawCircle(
        pos,
        orbRadius * 0.45,
        Paint()..color = Colors.white.withValues(alpha: alpha * 0.9),
      );
  }

  @override
  bool shouldRepaint(covariant _EmblemOrbitAndReticlePainter oldDelegate) =>
      oldDelegate.fxPhase != fxPhase ||
      oldDelegate.isDark != isDark ||
      oldDelegate.inkColor != inkColor ||
      oldDelegate.goldColor != goldColor ||
      oldDelegate.secondaryOrbColor != secondaryOrbColor ||
      oldDelegate.reduceMotion != reduceMotion;
}

class _BorderBeamAndSheenPainter extends CustomPainter {
  const _BorderBeamAndSheenPainter({
    required this.fxPhase,
    required this.isDark,
    required this.inkColor,
    required this.goldColor,
    required this.secondaryColor,
    required this.borderRadius,
    required this.reduceMotion,
  });

  final double fxPhase;
  final bool isDark;
  final Color inkColor;
  final Color goldColor;
  final Color secondaryColor;
  final double borderRadius;
  final bool reduceMotion;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(
      rect.deflate(1.0),
      Radius.circular(borderRadius),
    );

    // 1. 金属微倒角细边框（Metal 上亮下暗高光）
    final bevelPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          inkColor.withValues(alpha: isDark ? 0.28 : 0.20),
          inkColor.withValues(alpha: isDark ? 0.08 : 0.06),
          goldColor.withValues(alpha: isDark ? 0.22 : 0.16),
        ],
      ).createShader(rect);
    canvas.drawRRect(rrect, bevelPaint);

    // 2. 流光金边（Border Beam）：主金色彗星束 + 对角冷青副光束沿圆角框平滑疾驰
    final beamAngle = reduceMotion ? -math.pi * 0.25 : fxPhase * math.pi * 4;
    final beamShader = SweepGradient(
      colors: [
        Colors.transparent,
        const Color(0xFFFFB020).withValues(alpha: isDark ? 0.24 : 0.18),
        goldColor.withValues(alpha: isDark ? 0.95 : 0.88),
        Colors.white.withValues(alpha: isDark ? 0.95 : 0.82),
        Colors.transparent,
        Colors.transparent,
        secondaryColor.withValues(alpha: isDark ? 0.45 : 0.34),
        Colors.transparent,
      ],
      stops: const [0.0, 0.10, 0.20, 0.23, 0.26, 0.62, 0.72, 0.78],
      transform: GradientRotation(beamAngle),
    ).createShader(rect);

    // 外层柔光辉光 + 锐利主光刃
    canvas
      ..drawRRect(
        rrect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4.6
          ..shader = beamShader
          ..colorFilter = ColorFilter.mode(
            Colors.white.withValues(alpha: isDark ? 0.28 : 0.20),
            BlendMode.modulate,
          ),
      )
      ..drawRRect(
        rrect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.75
          ..shader = beamShader,
      );

    // 3. 周期性 35° 镜面扫光（Glossy / Metal Sheen，仅动画态）
    if (!reduceMotion && fxPhase >= 0.06 && fxPhase <= 0.34) {
      final t = (fxPhase - 0.06) / 0.28;
      final eased = Curves.easeInOutCubic.transform(t);
      final sweepOffset = -size.width * 0.9 + eased * size.width * 2.8;

      canvas.save();
      canvas.clipRRect(rrect);
      canvas.translate(sweepOffset, 0);
      canvas.rotate(0.55);

      final sheenRect = Rect.fromLTWH(-24, -size.height, 48, size.height * 3);
      final sheenPaint = Paint()
        ..shader = LinearGradient(
          colors: [
            Colors.transparent,
            goldColor.withValues(alpha: isDark ? 0.08 : 0.07),
            Colors.white.withValues(alpha: isDark ? 0.22 : 0.32),
            goldColor.withValues(alpha: isDark ? 0.08 : 0.07),
            Colors.transparent,
          ],
          stops: const [0.0, 0.28, 0.5, 0.72, 1.0],
        ).createShader(sheenRect);
      canvas.drawRect(sheenRect, sheenPaint);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _BorderBeamAndSheenPainter oldDelegate) =>
      oldDelegate.fxPhase != fxPhase ||
      oldDelegate.isDark != isDark ||
      oldDelegate.inkColor != inkColor ||
      oldDelegate.goldColor != goldColor ||
      oldDelegate.secondaryColor != secondaryColor ||
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.reduceMotion != reduceMotion;
}
