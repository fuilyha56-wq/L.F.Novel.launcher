import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_version.dart';
import '../../../core/utils/localization_extension.dart';
import '../../adaptive/adaptive_layout.dart';
import '../../providers/warmup_provider.dart';
import '../../utils/warmup_message_localizer.dart';
import 'endfield_contour_painter.dart';
import 'splash_denoise_field.dart';
import 'splash_logo_emblem.dart';

/// 启动画面（终末地等高线测绘 + 扩散去噪字符场 + 流光金边徽章）。
///
/// 视觉层次由底至顶：
/// 1. 终末地三级平滑等高线、地形点阵、中心扩散畸变波（Distortion Waves）与径向遥测罗盘；
/// 2. GPU 批处理模拟扩散去噪提示词场（随预热进度解锁闪光，桌面鼠标悬停触发局部去噪透镜）；
/// 3. 左侧 `#FFFA00` 纵贯追踪进度轨与底部技术遥测栏；
/// 4. 中央流光金边徽章（Border Beam + Orbiting Orbs + 金属扫光）、34 格精密分段条与实时预热文案。
class SplashScreen extends ConsumerStatefulWidget {
  const SplashScreen({super.key});

  @override
  ConsumerState<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends ConsumerState<SplashScreen>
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
    final warmupState = ref.watch(warmupNotifierProvider);
    final progress = warmupState.progress;
    final clampedProgress = progress.progress.clamp(0.0, 1.0);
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

    return Scaffold(
      backgroundColor: surfaceColor,
      body: MouseRegion(
        opaque: false,
        onHover: reduceMotion
            ? null
            : (event) => _pointer.value = event.localPosition,
        onExit: reduceMotion ? null : (_) => _pointer.value = null,
        child: Stack(
          children: [
            // 1. 终末地三级平滑等高线 + 扩散畸变波 + 视差遥测罗盘
            Positioned.fill(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _backgroundRepaint,
                  builder: (context, _) => CustomPaint(
                    key: const ValueKey('splash_contour_canvas'),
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
            // 2. GPU 批处理扩散去噪提示词场（含进度解锁金光与鼠标去噪透镜）
            Positioned.fill(
              child: IgnorePointer(
                child: SplashDenoiseField(
                  key: const ValueKey('splash_denoise_field'),
                  progress: clampedProgress,
                  isDark: isDark,
                  accentColor: accentColor,
                  animate: !reduceMotion,
                  pointer: reduceMotion ? null : _pointer,
                ),
              ),
            ),
            // 3. 左轨 + 中央主视觉
            LayoutBuilder(
              builder: (context, constraints) {
                final showLeftRail =
                    constraints.maxWidth >= 720 &&
                    constraints.maxHeight >= 420 &&
                    keyboardInset == 0;
                final showBottomTelemetry =
                    constraints.maxWidth >= 680 &&
                    constraints.maxHeight >= 420 &&
                    keyboardInset == 0;
                return Stack(
                  children: [
                    if (showLeftRail)
                      _EndfieldLeftProgressRail(
                        progress: clampedProgress,
                        isDark: isDark,
                        accentColor: accentColor,
                        reduceMotion: reduceMotion,
                      ),
                    SafeArea(
                      child: AdaptiveSlotLayout(
                        builder: (context, areas) => SingleChildScrollView(
                          key: const ValueKey('splash_scroll_view'),
                          padding: EdgeInsets.fromLTRB(
                            showLeftRail
                                ? areas.horizontalPadding + 42
                                : areas.horizontalPadding,
                            16,
                            areas.horizontalPadding,
                            48,
                          ),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              minHeight: (areas.constraints.maxHeight - 64)
                                  .clamp(0.0, double.infinity)
                                  .toDouble(),
                            ),
                            child: AdaptiveContentBounds(
                              maxWidth: 540,
                              alignment: Alignment.center,
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  AnimatedBuilder(
                                    animation: _fxController,
                                    builder: (context, _) => SplashLogoEmblem(
                                      breathAnimation: _breathAnimation,
                                      fxPhase: reduceMotion
                                          ? 0.0
                                          : _fxController.value,
                                      isDark: isDark,
                                      inkColor: inkColor,
                                      accentColor: accentColor,
                                      reduceMotion: reduceMotion,
                                    ),
                                  ),
                                  const SizedBox(height: 20),
                                  _buildTitle(theme, inkColor, accentColor),
                                  const SizedBox(height: 18),
                                  _buildTelemetryDivider(isDark, accentColor),
                                  const SizedBox(height: 24),
                                  _buildProgressSection(
                                    theme: theme,
                                    isDark: isDark,
                                    accentColor: accentColor,
                                    inkColor: inkColor,
                                    mutedColor: mutedColor,
                                    progress: progress,
                                    subTaskMessage: warmupState.subTaskMessage,
                                    error: warmupState.error,
                                    reduceMotion: reduceMotion,
                                  ),
                                  const SizedBox(height: 16),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (showBottomTelemetry)
                      Positioned(
                        left: (showLeftRail ? 76.0 : 24.0) + viewPadding.left,
                        bottom: 18 + viewPadding.bottom,
                        child: IgnorePointer(
                          child: Text(
                            'SEED 2481937562  ·  DENOISE '
                            '${(1.0 - clampedProgress).toStringAsFixed(2)}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: mutedColor.withValues(alpha: 0.62),
                              letterSpacing: 1.2,
                              fontWeight: FontWeight.w500,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
            // 4. 右下角版本徽标
            Positioned(
              right: 22 + viewPadding.right,
              bottom: 18 + viewPadding.bottom,
              child: IgnorePointer(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 4,
                      height: 10,
                      color: (isDark
                              ? EndfieldContourPainter.endfieldYellow
                              : accentColor)
                          .withValues(alpha: 0.72),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      AppVersion.versionName,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: mutedColor.withValues(alpha: 0.78),
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.6,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTitle(ThemeData theme, Color inkColor, Color accentColor) =>
      Column(
        children: [
          Text(
            context.l10n.app_title,
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineMedium?.copyWith(
              fontWeight: FontWeight.w700,
              color: inkColor,
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                color: accentColor,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  'DIFFUSION DENOISE // TOPOGRAPHIC BOOT',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: inkColor.withValues(alpha: 0.50),
                    letterSpacing: 1.85,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ],
      );

  Widget _buildTelemetryDivider(bool isDark, Color accentColor) =>
      ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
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
                      (isDark ? Colors.white : Colors.black)
                          .withValues(alpha: 0.26),
                      (isDark ? Colors.white : Colors.black)
                          .withValues(alpha: 0.08),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );

  Widget _buildProgressSection({
    required ThemeData theme,
    required bool isDark,
    required Color accentColor,
    required Color inkColor,
    required Color mutedColor,
    required WarmupProgress progress,
    required String? subTaskMessage,
    required String? error,
    required bool reduceMotion,
  }) {
    final l10n = context.l10n;
    final translatedTask = WarmupMessageLocalizer.localizeTask(
      l10n,
      progress.currentTask,
    );
    final clamped = progress.progress.clamp(0.0, 1.0);
    final percentage = (clamped * 100).toInt();
    final step = (clamped * 28).round();

    return AdaptiveContentBounds(
      maxWidth: 460,
      child: Column(
        children: [
          if (error != null) ...[
            Icon(Icons.error_outline, color: theme.colorScheme.error, size: 28),
            const SizedBox(height: 12),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Text(
                WarmupMessageLocalizer.localizeError(l10n, error),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: mutedColor),
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const ValueKey('warmup_retry'),
              onPressed: () {
                ref.read(warmupNotifierProvider.notifier).retry();
              },
              icon: const Icon(Icons.refresh),
              label: Text(l10n.common_retry),
            ),
          ] else ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 304),
                    child: _EndfieldSegmentedBar(
                      value: clamped,
                      isDark: isDark,
                      accentColor: accentColor,
                      inkColor: inkColor,
                      reduceMotion: reduceMotion,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 46),
                  child: Text(
                    '$percentage%',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: isDark
                          ? EndfieldContourPainter.endfieldYellow
                          : accentColor,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            AnimatedSwitcher(
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 200),
              child: Row(
                key: ValueKey(progress.currentTask),
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!progress.isComplete) ...[
                    SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(
                        value: reduceMotion ? 0.72 : null,
                        strokeWidth: 1.8,
                        color: mutedColor,
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: Text(
                      translatedTask,
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: mutedColor),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'STEP ${step.toString().padLeft(2, '0')}/28',
              style: theme.textTheme.labelSmall?.copyWith(
                color: mutedColor.withValues(alpha: 0.72),
                letterSpacing: 1.4,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            if (subTaskMessage != null && !progress.isComplete) ...[
              const SizedBox(height: 8),
              Text(
                WarmupMessageLocalizer.localizeSubTask(l10n, subTaskMessage),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: mutedColor.withValues(alpha: 0.75),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// 左侧贴边纵贯进度轨（还原终末地加载页 `#FFFA00` 纵轨 + 双竖杠括号 + 追踪百分比）。
class _EndfieldLeftProgressRail extends StatelessWidget {
  const _EndfieldLeftProgressRail({
    required this.progress,
    required this.isDark,
    required this.accentColor,
    required this.reduceMotion,
  });

  final double progress;
  final bool isDark;
  final Color accentColor;
  final bool reduceMotion;

  @override
  Widget build(BuildContext context) {
    final railColor = isDark
        ? EndfieldContourPainter.endfieldYellow
        : accentColor;
    final ink = isDark ? Colors.white : const Color(0xFF141414);
    final trackColor = ink.withValues(alpha: 0.08);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 280);
    final percentText = (progress * 100).round().toString().padLeft(2, '0');

    return Positioned(
      left: 0,
      top: 0,
      bottom: 0,
      width: 124,
      child: IgnorePointer(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final fillHeight = constraints.maxHeight * progress;
            final labelTop = (fillHeight - 28).clamp(
              32.0,
              (constraints.maxHeight - 78).clamp(32.0, double.infinity),
            );
            return Stack(
              children: [
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 7,
                  child: ColoredBox(color: trackColor),
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  width: 7,
                  child: AnimatedContainer(
                    duration: duration,
                    curve: Curves.easeOutCubic,
                    height: fillHeight,
                    color: railColor,
                  ),
                ),
                AnimatedPositioned(
                  duration: duration,
                  curve: Curves.easeOutCubic,
                  left: 20,
                  top: labelTop,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        width: 4,
                        height: 22,
                        decoration: BoxDecoration(
                          color: railColor,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(width: 9),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            percentText,
                            style: TextStyle(
                              fontSize: 24,
                              height: 0.95,
                              fontWeight: FontWeight.w700,
                              color: railColor,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          const SizedBox(height: 4),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 3,
                                height: 8,
                                color: ink.withValues(alpha: 0.35),
                              ),
                              const SizedBox(width: 2),
                              Container(
                                width: 1.5,
                                height: 8,
                                color: ink.withValues(alpha: 0.22),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                'LOADING',
                                style: TextStyle(
                                  fontSize: 8.5,
                                  letterSpacing: 1.3,
                                  fontWeight: FontWeight.w600,
                                  color: ink.withValues(alpha: 0.44),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 34 格精密分段进度条，带上下微细轨道框与发光高亮前沿块。
class _EndfieldSegmentedBar extends StatelessWidget {
  const _EndfieldSegmentedBar({
    required this.value,
    required this.isDark,
    required this.accentColor,
    required this.inkColor,
    required this.reduceMotion,
  });

  final double value;
  final bool isDark;
  final Color accentColor;
  final Color inkColor;
  final bool reduceMotion;

  static const int _segments = 34;

  @override
  Widget build(BuildContext context) {
    final filled = (value * _segments).round().clamp(0, _segments);
    final activeHeadColor = isDark
        ? EndfieldContourPainter.endfieldYellow
        : accentColor;
    final filledColor = isDark
        ? EndfieldContourPainter.endfieldYellow.withValues(alpha: 0.80)
        : inkColor.withValues(alpha: 0.84);
    final emptyColor = inkColor.withValues(alpha: 0.11);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 3),
      decoration: BoxDecoration(
        border: Border.symmetric(
          horizontal: BorderSide(
            color: inkColor.withValues(alpha: 0.16),
            width: 1,
          ),
        ),
      ),
      child: SizedBox(
        height: 7,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < _segments; i++) ...[
              if (i > 0) const SizedBox(width: 1.8),
              Expanded(
                child: AnimatedContainer(
                  duration: reduceMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 180),
                  decoration: BoxDecoration(
                    color: i < filled
                        ? (i == filled - 1 && value < 1
                              ? activeHeadColor
                              : filledColor)
                        : emptyColor,
                    boxShadow: !reduceMotion && i == filled - 1 && value < 1
                        ? [
                            BoxShadow(
                              color: activeHeadColor.withValues(
                                alpha: isDark ? 0.65 : 0.45,
                              ),
                              blurRadius: 6,
                              spreadRadius: 0.4,
                            ),
                          ]
                        : null,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
