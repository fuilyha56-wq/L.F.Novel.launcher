import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_version.dart';
import '../../../core/utils/localization_extension.dart';
import '../../adaptive/adaptive_layout.dart';
import '../../providers/warmup_provider.dart';
import '../../utils/warmup_message_localizer.dart';
import 'endfield_contour_painter.dart';

/// 启动画面（终末地等高线与战术遥测风格）
///
/// 结合 Arknights: Endfield 官网加载界面的等高线地形、网格刻度与
/// 标志黄进度轨道，同时保留 LFN 品牌标识、分段进度与 Reduce Motion 静止策略。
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
      duration: const Duration(milliseconds: 2200),
    );
    _breathAnimation = Tween<double>(begin: 0.96, end: 1.04).animate(
      CurvedAnimation(parent: _breathController, curve: Curves.easeInOut),
    );

    _contourController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 26),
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
    final mutedColor = isDark
        ? Colors.white.withValues(alpha: 0.56)
        : const Color(0xFF141414).withValues(alpha: 0.56);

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
                              ? areas.horizontalPadding + 36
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
                            maxWidth: 560,
                            alignment: Alignment.center,
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                _buildLogo(),
                                const SizedBox(height: 20),
                                _buildTitle(theme, inkColor, accentColor),
                                const SizedBox(height: 16),
                                _buildTelemetryDivider(isDark),
                                const SizedBox(height: 28),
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
            right: 16 + MediaQuery.paddingOf(context).right,
            bottom: 16 + MediaQuery.paddingOf(context).bottom,
            child: Text(
              AppVersion.versionName,
              style: theme.textTheme.bodySmall?.copyWith(
                color: mutedColor.withValues(alpha: 0.7),
                fontWeight: FontWeight.w500,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLogo() => ScaleTransition(
    scale: _breathAnimation,
    child: Image.asset(
      'assets/icons/Icon.png',
      width: 112,
      height: 112,
      excludeFromSemantics: true,
    ),
  );

  Widget _buildTitle(ThemeData theme, Color inkColor, Color accentColor) =>
      Column(
        children: [
          Text(
            context.l10n.app_title,
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineMedium?.copyWith(
              fontWeight: FontWeight.bold,
              color: inkColor,
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: accentColor,
                  borderRadius: BorderRadius.circular(1),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  'TOPOGRAPHIC BOOT SEQUENCE',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: inkColor.withValues(alpha: 0.45),
                    letterSpacing: 1.8,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ],
      );

  Widget _buildTelemetryDivider(bool isDark) => Container(
    height: 1.5,
    constraints: const BoxConstraints(maxWidth: 420),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        colors: [
          Colors.transparent,
          (isDark ? Colors.white : Colors.black).withValues(alpha: 0.16),
          Colors.transparent,
        ],
      ),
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
      maxWidth: 480,
      child: Column(
        children: [
          if (error != null) ...[
            Icon(Icons.error_outline, color: theme.colorScheme.error, size: 28),
            const SizedBox(height: 12),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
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
                    constraints: const BoxConstraints(maxWidth: 280),
                    child: _EndfieldSegmentedBar(
                      value: clamped,
                      isDark: isDark,
                      accentColor: accentColor,
                      inkColor: inkColor,
                      reduceMotion: reduceMotion,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 44),
                  child: Text(
                    '$percentage%',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 14,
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
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        value: reduceMotion ? 0.72 : null,
                        strokeWidth: 2,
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
                color: mutedColor.withValues(alpha: 0.75),
                letterSpacing: 1.1,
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

/// 左侧贴边纵贯进度条（还原终末地加载页左侧 `#FFFA00` 进度轨道与追踪百分比）。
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
    final trackColor = (isDark ? Colors.white : Colors.black).withValues(
      alpha: 0.08,
    );
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 260);

    return Positioned(
      left: 0,
      top: 0,
      bottom: 0,
      width: 110,
      child: IgnorePointer(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final fillHeight = constraints.maxHeight * progress;
            final labelTop = (fillHeight - 24).clamp(
              24.0,
              (constraints.maxHeight - 68).clamp(24.0, double.infinity),
            );
            return Stack(
              children: [
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 10,
                  child: ColoredBox(color: trackColor),
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  width: 10,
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
                  left: 22,
                  top: labelTop,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        width: 4,
                        height: 20,
                        decoration: BoxDecoration(
                          color: railColor,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '${(progress * 100).round()}',
                            style: TextStyle(
                              fontSize: 22,
                              height: 1.0,
                              fontWeight: FontWeight.w700,
                              color: railColor,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'LOADING',
                            style: TextStyle(
                              fontSize: 9,
                              letterSpacing: 1.2,
                              color: (isDark ? Colors.white : Colors.black)
                                  .withValues(alpha: 0.42),
                            ),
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

/// 28 格分段进度条，结合终末地高亮前沿与清晰进度反馈。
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
        ? EndfieldContourPainter.endfieldYellow.withValues(alpha: 0.85)
        : inkColor.withValues(alpha: 0.82);
    final emptyColor = inkColor.withValues(alpha: 0.12);

    return SizedBox(
      height: 8,
      child: LayoutBuilder(
        builder: (context, constraints) => Stack(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < _segments; i++) ...[
                  if (i > 0) const SizedBox(width: 2.5),
                  Expanded(
                    child: AnimatedContainer(
                      duration: reduceMotion
                          ? Duration.zero
                          : const Duration(milliseconds: 180),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(1),
                        color: i < filled
                            ? (i == filled - 1 && value < 1
                                  ? activeHeadColor
                                  : filledColor)
                            : emptyColor,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}
