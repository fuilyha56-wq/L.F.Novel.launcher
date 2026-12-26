import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_version.dart';
import '../../../core/utils/localization_extension.dart';
import '../../adaptive/adaptive_layout.dart';
import '../../providers/warmup_provider.dart';
import '../../utils/warmup_message_localizer.dart';
import 'endfield_contour_painter.dart';

/// 启动画面（终末地等高线与战术测绘风格）
///
/// 结合 Arknights: Endfield 官网加载界面的三级平滑等高线、地形点阵、
/// 径向遥测罗盘与标志黄纵贯进度轨，同时保留 LFN 图标、分段进度条与
/// Reduce Motion 完全静止策略。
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
    } else {
      _breathController
        ..stop()
        ..value = 0.5;
      _contourController
        ..stop()
        ..value = 0.0;
    }
  }

  @override
  void dispose() {
    _breathController.dispose();
    _contourController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final warmupState = ref.watch(warmupNotifierProvider);
    final progress = warmupState.progress;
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

    return Scaffold(
      backgroundColor: surfaceColor,
      body: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: AnimatedBuilder(
                animation: _contourController,
                builder: (context, _) => CustomPaint(
                  key: const ValueKey('splash_contour_canvas'),
                  painter: EndfieldContourPainter(
                    isDark: isDark,
                    phase: reduceMotion ? 0.0 : _contourController.value,
                    progress: progress.progress,
                    accentColor: accentColor,
                  ),
                ),
              ),
            ),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              final showLeftRail =
                  constraints.maxWidth >= 720 &&
                  constraints.maxHeight >= 420 &&
                  MediaQuery.viewInsetsOf(context).bottom == 0;
              return Stack(
                children: [
                  if (showLeftRail)
                    _EndfieldLeftProgressRail(
                      progress: progress.progress.clamp(0.0, 1.0),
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
                                _buildLogoFrame(inkColor, accentColor),
                                const SizedBox(height: 22),
                                _buildTitle(theme, inkColor, accentColor),
                                const SizedBox(height: 18),
                                _buildTelemetryDivider(isDark, accentColor),
                                const SizedBox(height: 26),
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
                ],
              );
            },
          ),
          Positioned(
            right: 22 + MediaQuery.paddingOf(context).right,
            bottom: 18 + MediaQuery.paddingOf(context).bottom,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 4,
                  height: 10,
                  color: (isDark
                          ? EndfieldContourPainter.endfieldYellow
                          : accentColor)
                      .withValues(alpha: 0.7),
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
        ],
      ),
    );
  }

  /// 带极细四角瞄准框的 Logo 展示区（零重边框，呼应工业测绘美学）。
  Widget _buildLogoFrame(Color inkColor, Color accentColor) {
    return SizedBox(
      width: 132,
      height: 132,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CustomPaint(
            size: const Size.square(132),
            painter: _LogoReticlePainter(
              lineColor: inkColor.withValues(alpha: 0.22),
              accentColor: accentColor.withValues(alpha: 0.75),
            ),
          ),
          ScaleTransition(
            scale: _breathAnimation,
            child: Image.asset(
              'assets/icons/Icon.png',
              width: 104,
              height: 104,
              excludeFromSemantics: true,
            ),
          ),
        ],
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
                  'TOPOGRAPHIC TELEMETRY // SYS.INIT',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: inkColor.withValues(alpha: 0.48),
                    letterSpacing: 1.9,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ],
      );

  Widget _buildTelemetryDivider(bool isDark, Color accentColor) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 420),
    child: Row(
      children: [
        Container(
          width: 16,
          height: 2,
          color: accentColor.withValues(alpha: isDark ? 0.85 : 0.72),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Container(
            height: 1,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  (isDark ? Colors.white : Colors.black).withValues(alpha: 0.24),
                  (isDark ? Colors.white : Colors.black).withValues(alpha: 0.08),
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
                    constraints: const BoxConstraints(maxWidth: 296),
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

class _LogoReticlePainter extends CustomPainter {
  const _LogoReticlePainter({
    required this.lineColor,
    required this.accentColor,
  });

  final Color lineColor;
  final Color accentColor;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..color = lineColor;
    const arm = 12.0;
    final w = size.width;
    final h = size.height;

    // 四个精致折角
    canvas
      ..drawLine(Offset.zero, const Offset(arm, 0), p)
      ..drawLine(Offset.zero, const Offset(0, arm), p)
      ..drawLine(Offset(w - arm, 0), Offset(w, 0), p)
      ..drawLine(Offset(w, 0), Offset(w, arm), p)
      ..drawLine(Offset(0, h - arm), Offset(0, h), p)
      ..drawLine(Offset(0, h), Offset(arm, h), p)
      ..drawLine(Offset(w - arm, h), Offset(w, h), p)
      ..drawLine(Offset(w, h - arm), Offset(w, h), p);

    // 左上与右下微亮点缀
    final accentPaint = Paint()..color = accentColor;
    canvas
      ..drawRect(const Rect.fromLTWH(0, 0, 3.5, 3.5), accentPaint)
      ..drawRect(Rect.fromLTWH(w - 3.5, h - 3.5, 3.5, 3.5), accentPaint);
  }

  @override
  bool shouldRepaint(covariant _LogoReticlePainter oldDelegate) =>
      oldDelegate.lineColor != lineColor ||
      oldDelegate.accentColor != accentColor;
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
                            '${(progress * 100).round().toString().padLeft(2, '0')}',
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

/// 28 格精密分段进度条，带上下微细轨道框与高亮前沿块。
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

  static const int _segments = 28;

  @override
  Widget build(BuildContext context) {
    final filled = (value * _segments).round().clamp(0, _segments);
    final activeHeadColor = isDark
        ? EndfieldContourPainter.endfieldYellow
        : accentColor;
    final filledColor = isDark
        ? EndfieldContourPainter.endfieldYellow.withValues(alpha: 0.82)
        : inkColor.withValues(alpha: 0.84);
    final emptyColor = inkColor.withValues(alpha: 0.11);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 3),
      decoration: BoxDecoration(
        border: Border.symmetric(
          horizontal: BorderSide(
            color: inkColor.withValues(alpha: 0.14),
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
              if (i > 0) const SizedBox(width: 2),
              Expanded(
                child: AnimatedContainer(
                  duration: reduceMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 180),
                  color: i < filled
                      ? (i == filled - 1 && value < 1
                            ? activeHeadColor
                            : filledColor)
                      : emptyColor,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
