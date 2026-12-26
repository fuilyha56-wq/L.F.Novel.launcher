import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 极简圆形徽章容器：贴合 `Icon.png` 本身的纯圆几何，去掉方框、折角与彩球堆叠。
///
/// 视觉层次仅保留三层克制细节：
/// 1. 极淡同心水波微涟漪（仅单色细线，随动效缓慢扩散消散）；
/// 2. 一道紧贴圆周的极细发丝轨道环 + 单色主题流光细弧（Circular Border Beam）；
/// 3. 直连 `ScaleTransition` 的清晰图标本体（保证 Reduce Motion 下 scale 恒为 `1.0`）。
class SplashLogoEmblem extends StatelessWidget {
  const SplashLogoEmblem({
    super.key,
    required this.breathAnimation,
    required this.fxPhase,
    required this.isDark,
    required this.inkColor,
    required this.accentColor,
    required this.reduceMotion,
    this.size = 132.0,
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
    final scaleFactor = size / 132.0;
    final iconDimension = 84.0 * scaleFactor;
    final ringRadius = (iconDimension * 0.5) + 11.0 * scaleFactor;

    return SizedBox.square(
      dimension: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CustomPaint(
            size: Size.square(size),
            painter: _MinimalCircularBeamPainter(
              fxPhase: reduceMotion ? 0.0 : fxPhase,
              ringRadius: ringRadius,
              isDark: isDark,
              inkColor: inkColor,
              accentColor: accentColor,
              reduceMotion: reduceMotion,
            ),
          ),
          // 轻微悬浮投影，让黑圆白三角图标在深浅底面都干净立体
          DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.44 : 0.14),
                  blurRadius: 20 * scaleFactor,
                  offset: Offset(0, 8 * scaleFactor),
                ),
              ],
            ),
            child: ScaleTransition(
              scale: breathAnimation,
              child: Image.asset(
                'assets/icons/Icon.png',
                width: iconDimension,
                height: iconDimension,
                excludeFromSemantics: true,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MinimalCircularBeamPainter extends CustomPainter {
  const _MinimalCircularBeamPainter({
    required this.fxPhase,
    required this.ringRadius,
    required this.isDark,
    required this.inkColor,
    required this.accentColor,
    required this.reduceMotion,
  });

  final double fxPhase;
  final double ringRadius;
  final bool isDark;
  final Color inkColor;
  final Color accentColor;
  final bool reduceMotion;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width * 0.5, size.height * 0.5);
    final maxWaveRadius = size.width * 0.5;

    // 1. 单道静谧扩散涟漪（柔和呼吸，不刺眼、无色散杂边）
    if (!reduceMotion && maxWaveRadius > ringRadius + 4) {
      final w = fxPhase % 1.0;
      final eased = 1.0 - math.pow(1.0 - w, 2.0).toDouble();
      final r = ringRadius + (maxWaveRadius - ringRadius) * eased;
      final fade = math.sin(math.min(w / 0.18, 1.0) * math.pi * 0.5) *
          math.pow(1.0 - w, 1.9).toDouble();
      final alpha = fade * (isDark ? 0.16 : 0.14);
      if (alpha > 0.008) {
        canvas.drawCircle(
          center,
          r,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.9
            ..color = accentColor.withValues(alpha: alpha),
        );
      }
    }

    // 2. 极细圆周基底发丝环
    canvas.drawCircle(
      center,
      ringRadius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.85
        ..color = inkColor.withValues(alpha: isDark ? 0.13 : 0.12),
    );

    // 3. 克制单色圆周流光弧（Circular Border Beam，柔尾渐隐）
    final ringRect = Rect.fromCircle(center: center, radius: ringRadius);
    final angle = reduceMotion ? -math.pi * 0.75 : fxPhase * math.pi * 2;
    final beamShader = SweepGradient(
      colors: [
        Colors.transparent,
        accentColor.withValues(alpha: isDark ? 0.14 : 0.12),
        accentColor.withValues(alpha: isDark ? 0.62 : 0.55),
        inkColor.withValues(alpha: isDark ? 0.72 : 0.42),
        Colors.transparent,
      ],
      stops: const [0.0, 0.14, 0.25, 0.28, 0.32],
      transform: GradientRotation(angle),
    ).createShader(ringRect);

    canvas
      ..drawCircle(
        center,
        ringRadius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.2
          ..shader = beamShader
          ..colorFilter = ColorFilter.mode(
            Colors.white.withValues(alpha: isDark ? 0.18 : 0.12),
            BlendMode.modulate,
          ),
      )
      ..drawCircle(
        center,
        ringRadius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.25
          ..shader = beamShader,
      );
  }

  @override
  bool shouldRepaint(covariant _MinimalCircularBeamPainter oldDelegate) =>
      oldDelegate.fxPhase != fxPhase ||
      oldDelegate.ringRadius != ringRadius ||
      oldDelegate.isDark != isDark ||
      oldDelegate.inkColor != inkColor ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.reduceMotion != reduceMotion;
}
