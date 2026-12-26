import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../splash/endfield_contour_painter.dart';
import '../splash/splash_denoise_field.dart';
import '../splash/splash_logo_emblem.dart';

/// 登录页与启动页统一的极简外围虚线等高线 + 舒朗去噪字符场背景容器。
///
/// 相比启动页进一步扩大中央留白遮罩，确保各类登录表单、快速账号卡片与按钮区
/// 处于完全安静的高对比区域；桌面端移动鼠标时触发轻柔视差与局部去噪透镜。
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
      duration: const Duration(milliseconds: 2800),
    );
    _breathAnimation = Tween<double>(begin: 0.985, end: 1.015).animate(
      CurvedAnimation(parent: _breathController, curve: Curves.easeInOut),
    );

    _contourController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 36),
    );

    _fxController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 9),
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
    final accentColor = theme.colorScheme.primary;
    final surfaceColor = isDark
        ? EndfieldContourPainter.endfieldDarkSurface
        : theme.colorScheme.surface;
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
            // 1. 外围稀疏虚线等高线（扩大中央净空遮罩，完全避让登录卡片）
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
                      clearRadiusX: 365.0,
                      clearRadiusY: 300.0,
                      showTelemetryDetails: false,
                    ),
                  ),
                ),
              ),
            ),
            // 2. 外围舒朗去噪字符场（中央净空，仅在宽屏两侧与鼠标悬停处轻柔浮现）
            Positioned.fill(
              child: IgnorePointer(
                child: SplashDenoiseField(
                  key: const ValueKey('login_denoise_field'),
                  progress: clampedProgress,
                  isDark: isDark,
                  accentColor: accentColor,
                  animate: !reduceMotion,
                  pointer: reduceMotion ? null : _pointer,
                  clearRadiusX: 390.0,
                  clearRadiusY: 325.0,
                  avoidLeftRail: false,
                ),
              ),
            ),
            // 3. 登录主体内容
            widget.builder(context, _breathAnimation, _fxController),
          ],
        ),
      ),
    );
  }
}

/// 登录页极简头部：圆形细光环图标 + 清晰应用标题，零多余装饰标语。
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
    final accentColor = theme.colorScheme.primary;
    final inkColor = isDark ? const Color(0xFFF2EFE9) : const Color(0xFF141414);

    return Column(
      children: [
        AnimatedBuilder(
          animation: fxAnimation,
          builder: (context, _) => SplashLogoEmblem(
            size: 104,
            breathAnimation: breathAnimation,
            fxPhase: reduceMotion ? 0.0 : fxAnimation.value,
            isDark: isDark,
            inkColor: inkColor,
            accentColor: accentColor,
            reduceMotion: reduceMotion,
          ),
        ),
        const SizedBox(height: 14),
        Text(
          context.l10n.app_title,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.w600,
            color: inkColor,
            letterSpacing: 0.4,
          ),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }
}

/// 遵循 Quiet Layered Utility 的低对比色面容器（微细兜底边 + 柔和景深，去掉多余亮条）。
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
        ? const Color(0xFF1C1C1F).withValues(alpha: 0.92)
        : theme.colorScheme.surfaceContainerLow.withValues(alpha: 0.96);
  }

  static ShapeBorder cardShape(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : theme.colorScheme.outlineVariant.withValues(alpha: 0.32);
    return RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(18),
      side: BorderSide(color: borderColor, width: 0.85),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : theme.colorScheme.outlineVariant.withValues(alpha: 0.32);

    return Container(
      decoration: BoxDecoration(
        color: cardFillColor(theme),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: borderColor, width: 0.85),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.32 : 0.05),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      padding: padding,
      child: child,
    );
  }
}
