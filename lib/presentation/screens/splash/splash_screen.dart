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

/// 启动画面（静谧外围虚线等高线 + 舒朗去噪字符场 + 极简圆形光环徽章）。
///
/// 遵循 Quiet Layered Utility 设计语言：
/// - 中央大面积留白聚焦图标、应用名与真实预热进度，不堆叠装饰标语或大块亮色条；
/// - 背景仅在外围保留稀疏平滑的虚线等高线与轻柔去噪提示词，桌面端滑过鼠标呈局部去噪透镜与轻微视差；
/// - 完整适配明暗与多主题语义色，并严格保持 Reduce Motion 零调度帧静止策略。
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
    final warmupState = ref.watch(warmupNotifierProvider);
    final progress = warmupState.progress;
    final clampedProgress = progress.progress.clamp(0.0, 1.0);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final accentColor = theme.colorScheme.primary;
    final surfaceColor = isDark
        ? EndfieldContourPainter.endfieldDarkSurface
        : theme.colorScheme.surface;
    final inkColor = isDark ? const Color(0xFFF2EFE9) : const Color(0xFF141414);
    final mutedColor = inkColor.withValues(alpha: 0.54);
    final viewPadding = MediaQuery.paddingOf(context);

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
            // 1. 外围稀疏虚线等高线 + 极淡中心单色微涟漪（中央区域自动留白淡出）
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
                      clearRadiusX: 300.0,
                      clearRadiusY: 215.0,
                    ),
                  ),
                ),
              ),
            ),
            // 2. 舒朗外围扩散去噪字符场（桌面鼠标滑过局部显现提示词纹理）
            Positioned.fill(
              child: IgnorePointer(
                child: SplashDenoiseField(
                  key: const ValueKey('splash_denoise_field'),
                  progress: clampedProgress,
                  isDark: isDark,
                  accentColor: accentColor,
                  animate: !reduceMotion,
                  pointer: reduceMotion ? null : _pointer,
                  clearRadiusX: 335.0,
                  clearRadiusY: 230.0,
                  avoidLeftRail: false,
                ),
              ),
            ),
            // 3. 居中主内容
            SafeArea(
              child: AdaptiveSlotLayout(
                builder: (context, areas) => SingleChildScrollView(
                  key: const ValueKey('splash_scroll_view'),
                  padding: EdgeInsets.fromLTRB(
                    areas.horizontalPadding,
                    20,
                    areas.horizontalPadding,
                    48,
                  ),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: (areas.constraints.maxHeight - 68)
                          .clamp(0.0, double.infinity)
                          .toDouble(),
                    ),
                    child: AdaptiveContentBounds(
                      maxWidth: 460,
                      alignment: Alignment.center,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          AnimatedBuilder(
                            animation: _fxController,
                            builder: (context, _) => SplashLogoEmblem(
                              size: 132,
                              breathAnimation: _breathAnimation,
                              fxPhase: reduceMotion ? 0.0 : _fxController.value,
                              isDark: isDark,
                              inkColor: inkColor,
                              accentColor: accentColor,
                              reduceMotion: reduceMotion,
                            ),
                          ),
                          const SizedBox(height: 22),
                          Text(
                            context.l10n.app_title,
                            textAlign: TextAlign.center,
                            style: theme.textTheme.headlineMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: inkColor,
                              letterSpacing: 0.4,
                            ),
                          ),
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
            // 4. 极轻右下角版本号
            Positioned(
              right: 22 + viewPadding.right,
              bottom: 18 + viewPadding.bottom,
              child: IgnorePointer(
                child: Text(
                  AppVersion.versionName,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: mutedColor.withValues(alpha: 0.68),
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.5,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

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

    return AdaptiveContentBounds(
      maxWidth: 380,
      child: Column(
        children: [
          if (error != null) ...[
            Icon(Icons.error_outline, color: theme.colorScheme.error, size: 28),
            const SizedBox(height: 12),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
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
                    constraints: const BoxConstraints(maxWidth: 268),
                    child: _MinimalHairlineProgressBar(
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
                  constraints: const BoxConstraints(minWidth: 42),
                  child: Text(
                    '$percentage%',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: inkColor.withValues(alpha: 0.84),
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
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        value: reduceMotion ? 0.72 : null,
                        strokeWidth: 1.6,
                        color: mutedColor,
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: Text(
                      translatedTask,
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: mutedColor),
                    ),
                  ),
                ],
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

/// 无外框 28 格微细分段进度条，跟随主题主色，前沿轻柔发光。
class _MinimalHairlineProgressBar extends StatelessWidget {
  const _MinimalHairlineProgressBar({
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
    final activeHeadColor = accentColor;
    final filledColor = accentColor.withValues(alpha: isDark ? 0.72 : 0.80);
    final emptyColor = inkColor.withValues(alpha: isDark ? 0.10 : 0.11);

    return SizedBox(
      height: 3.5,
      child: Row(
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
                  borderRadius: BorderRadius.circular(1.5),
                  color: i < filled
                      ? (i == filled - 1 && value < 1
                            ? activeHeadColor
                            : filledColor)
                      : emptyColor,
                  boxShadow: !reduceMotion && i == filled - 1 && value < 1
                      ? [
                          BoxShadow(
                            color: activeHeadColor.withValues(
                              alpha: isDark ? 0.42 : 0.30,
                            ),
                            blurRadius: 5,
                          ),
                        ]
                      : null,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
