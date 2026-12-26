import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../splash/endfield_contour_painter.dart';
import '../splash/splash_denoise_field.dart';
import '../splash/splash_logo_emblem.dart';

/// 登录页与启动页统一的终末地等高线 + 扩散畸变波 + 去噪字符场背景容器。
///
/// 通过 `MouseRegion` 驱动无重建的鼠标地形视差与局部去噪透镜；
/// 严格遵循 `MediaQuery.disableAnimationsOf(context)` 零调度帧静止策略。
class LoginEndfieldBackdrop extends StatefulWidget {
  const LoginEndfieldBackdrop({
    super.key,
    required this.denoiseProgress,
    required this.builder,
  });

  final double denoiseProgress;
  final Widget Function(
    BuildContext context,
    Animation<double> breathAnimation,
    Animation<double> fxAnimation,
  )
  builder;

  @override
  State<LoginEndfieldBackdrop> createState() => _LoginEndfieldBackdropState();
}

class _LoginEndfieldBackdropState extends State<LoginEndfieldBackdrop>
    with TickerProviderStateMixin {
  late final AnimationController _breathController;
  late final Animation<double> _breathAnimation;
  late final AnimationController _contourController;
  late final AnimationController _fxController;
  final ValueNotifier<Offset?> _pointer = ValueNotifier<Offset?>(null);
  late final Listenable _backgroundRepaint;
  bool? _motionEnabled;

  @override
  void initState() {
    super.initState();

    _breathController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2400),
    );
    _breathAnimation = Tween<double>(begin: 0.97, end: 1.03).animate(
      CurvedAnimation(parent: _breathController, curve: Curves.easeInOut),
    );

    _contourController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 32),
    );

    _fxController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 8),
    );

    _backgroundRepaint = Listenable.merge([
      _contourController,
      _fxController,
      _pointer,
    ]);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final motionEnabled = !MediaQuery.disableAnimationsOf(context);
    if (_motionEnabled == motionEnabled) return;
    _motionEnabled = motionEnabled;
    if (motionEnabled) {
      _breathController.repeat(reverse: true);
      _contourController.repeat();
      _fxController.repeat();
    } else {
      _breathController
        ..stop()
        ..value = 0.5;
      _contourController
        ..stop()
        ..value = 0.0;
      _fxController
        ..stop()
        ..value = 0.0;
      _pointer.value = null;
    }
  }

  @override
  void dispose() {
    _breathController.dispose();
    _contourController.dispose();
    _fxController.dispose();
    _pointer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final accentColor = isDark
        ? EndfieldContourPainter.endfieldYellow
        : theme.colorScheme.primary;
    final surfaceColor = isDark
        ? EndfieldContourPainter.endfieldDarkSurface
        : theme.colorScheme.surface;
    final inkColor = isDark ? Colors.white : const Color(0xFF141414);
    final mutedColor = inkColor.withValues(alpha: 0.56);
    final viewPadding = MediaQuery.paddingOf(context);
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final clampedProgress = widget.denoiseProgress.clamp(0.0, 1.0);

    return Scaffold(
      backgroundColor: surfaceColor,
      body: MouseRegion(
        opaque: false,
        onHover: reduceMotion
            ? null
            : (event) => _pointer.value = event.localPosition,
        onExit: reduceMotion ? null : (_) => _pointer.value = null,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 1. 终末地三级平滑等高线 + 扩散畸变波 + 视差遥测罗盘
            Positioned.fill(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _backgroundRepaint,
                  builder: (context, _) => CustomPaint(
                    key: const ValueKey('login_contour_canvas'),
                    painter: EndfieldContourPainter(
                      isDark: isDark,
                      phase: reduceMotion ? 0.0 : _contourController.value,
                      fxPhase: reduceMotion ? 0.0 : _fxController.value,
                      progress: clampedProgress,
                      accentColor: accentColor,
                      pointer: reduceMotion ? null : _pointer.value,
                      reduceMotion: reduceMotion,
                    ),
                  ),
                ),
              ),
            ),
            // 2. GPU 批处理扩散去噪提示词场（扩大中央避让区以保持登录卡片通透）
            Positioned.fill(
              child: IgnorePointer(
                child: SplashDenoiseField(
                  key: const ValueKey('login_denoise_field'),
                  progress: clampedProgress,
                  isDark: isDark,
                  accentColor: accentColor,
                  animate: !reduceMotion,
                  pointer: reduceMotion ? null : _pointer,
                  clearRadiusX: 340.0,
                  clearRadiusY: 290.0,
                  avoidLeftRail: false,
                ),
              ),
            ),
            // 3. 登录主体内容
            widget.builder(context, _breathAnimation, _fxController),
            // 4. 宽屏底部极简遥测角标（键盘弹起或窄屏自动隐藏，零遮挡）
            LayoutBuilder(
              builder: (context, constraints) {
                final showFooter =
                    constraints.maxWidth >= 680 &&
                    constraints.maxHeight >= 460 &&
                    keyboardInset == 0;
                if (!showFooter) return const SizedBox.shrink();
                return IgnorePointer(
                  child: Stack(
                    children: [
                      Positioned(
                        left: 68 + viewPadding.left,
                        bottom: 18 + viewPadding.bottom,
                        child: Text(
                          'LFN ACCESS GATEWAY  ·  TOPOGRAPHIC AUTH',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: mutedColor.withValues(alpha: 0.58),
                            letterSpacing: 1.2,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      Positioned(
                        right: 22 + viewPadding.right,
                        bottom: 18 + viewPadding.bottom,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 4,
                              height: 10,
                              color: accentColor.withValues(alpha: 0.72),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'AUTH.READY',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: mutedColor.withValues(alpha: 0.72),
                                letterSpacing: 1.1,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 登录页头部：流光金边徽章 + 标题 + 战术遥测副标与双色细线分隔。
class LoginEndfieldHeader extends StatelessWidget {
  const LoginEndfieldHeader({
    super.key,
    required this.theme,
    required this.breathAnimation,
    required this.fxAnimation,
  });

  final ThemeData theme;
  final Animation<double> breathAnimation;
  final Animation<double> fxAnimation;

  @override
  Widget build(BuildContext context) {
    final isDark = theme.brightness == Brightness.dark;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final accentColor = isDark
        ? EndfieldContourPainter.endfieldYellow
        : theme.colorScheme.primary;
    final inkColor = isDark ? Colors.white : const Color(0xFF141414);

    return Column(
      children: [
        AnimatedBuilder(
          animation: fxAnimation,
          builder: (context, _) => SplashLogoEmblem(
            size: 118,
            breathAnimation: breathAnimation,
            fxPhase: reduceMotion ? 0.0 : fxAnimation.value,
            isDark: isDark,
            inkColor: inkColor,
            accentColor: accentColor,
            reduceMotion: reduceMotion,
          ),
        ),
        const SizedBox(height: 16),
        Text(
          context.l10n.app_title,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.w700,
            color: inkColor,
            letterSpacing: 0.5,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 6, height: 6, color: accentColor),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                'ACCESS GATEWAY // AUTH.VERIFY',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: inkColor.withValues(alpha: 0.50),
                  letterSpacing: 1.8,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Row(
            children: [
              Container(
                width: 18,
                height: 2,
                color: accentColor.withValues(alpha: isDark ? 0.88 : 0.74),
              ),
              const SizedBox(width: 4),
              Container(
                width: 4,
                height: 2,
                color: (isDark ? const Color(0xFF38BDF8) : accentColor)
                    .withValues(alpha: 0.75),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Container(
                  height: 1,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        inkColor.withValues(alpha: 0.24),
                        inkColor.withValues(alpha: 0.08),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 表单与账号面板使用的低对比战术磨砂底面（不覆盖 `Card` 语义，保证高对比与统一微倒角质感）。
class LoginTacticalSurface extends StatelessWidget {
  const LoginTacticalSurface({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 8, vertical: 20),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  static Color cardFillColor(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    return isDark
        ? const Color(0xFF1B1B1F).withValues(alpha: 0.90)
        : theme.colorScheme.surfaceContainerLow.withValues(alpha: 0.94);
  }

  static ShapeBorder cardShape(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.11)
        : theme.colorScheme.outlineVariant.withValues(alpha: 0.45);
    return RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(18),
      side: BorderSide(color: borderColor, width: 1),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accentColor = isDark
        ? EndfieldContourPainter.endfieldYellow
        : theme.colorScheme.primary;
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.11)
        : theme.colorScheme.outlineVariant.withValues(alpha: 0.45);

    return Container(
      decoration: BoxDecoration(
        color: cardFillColor(theme),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: borderColor, width: 1),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.36 : 0.06),
            blurRadius: 24,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: Stack(
        children: [
          // 顶部极细金光指示边（克制点缀，保持 Quiet Layered Utility 层级）
          Positioned(
            left: 20,
            top: 0,
            child: Container(
              width: 36,
              height: 2,
              color: accentColor.withValues(alpha: isDark ? 0.85 : 0.72),
            ),
          ),
          Padding(padding: padding, child: child),
        ],
      ),
    );
  }
}
