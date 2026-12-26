import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// GPU 批处理模拟扩散去噪字符场（受 W.O.F NAI Studio MIT 实现启发，按 LFN + Endfield 视觉重构）。
///
/// 核心机制：
/// - 预烘焙纯白等宽字形图集（`ui.Image`），运行时零文字排版、单次 `Canvas.drawRawAtlas` 批处理绘制；
/// - 未解锁单元在 3D 价值噪声中缓慢演化，随预热 `progress` 跨过空间阈值时锁定为真实 NovelAI 提示词并触发金黄闪光；
/// - 桌面端鼠标移过时形成局部“去噪透镜”，实时揭示光标附近的提示词纹理；
/// - 严格遵循 Reduce Motion：禁用动画时不启动 `Ticker`、不调度额外帧，直接同步绘制对应进度的静止去噪帧。
class SplashDenoiseField extends StatefulWidget {
  const SplashDenoiseField({
    super.key,
    required this.progress,
    required this.isDark,
    required this.accentColor,
    required this.animate,
    this.pointer,
    this.clearRadiusX = 285.0,
    this.clearRadiusY = 205.0,
    this.avoidLeftRail = true,
  });

  final double progress;
  final bool isDark;
  final Color accentColor;
  final bool animate;
  final ValueListenable<Offset?>? pointer;
  final double clearRadiusX;
  final double clearRadiusY;
  final bool avoidLeftRail;

  @override
  State<SplashDenoiseField> createState() => _SplashDenoiseFieldState();
}

class _SplashDenoiseFieldState extends State<SplashDenoiseField>
    with SingleTickerProviderStateMixin {
  static const String _alphabet =
      ' .·:;,_-/|+*=~^()[]{}<>'
      '0123456789'
      'abcdefghijklmnopqrstuvwxyz'
      'ABCDEFGHIJKLMNOPQRSTUVWXYZ';

  static const String _noisePool = ' .·:·.0123456789abcdef';

  static const String _promptStream =
      'masterpiece, best quality, 1girl, solo, cinematic lighting, '
      'topographic contours, depth of field, volumetric glow, '
      'nai-diffusion-4-5-full, v5, sampler: k_euler_ancestral, '
      'steps: 28, cfg: 5.0, seed: 2481937562, 832x1216, '
      'love for nai studio, {{high detail}}, crisp lineart, '
      'golden hour, latent_space, denoise telemetry, ';

  static final Map<int, int> _charToGlyph = _buildCharMap();
  static final List<int> _noiseGlyphs = _buildGlyphIndices(_noisePool);
  static final List<int> _promptGlyphs = _buildGlyphIndices(_promptStream);

  static Map<int, int> _buildCharMap() {
    final map = <int, int>{};
    for (var i = 0; i < _alphabet.length; i++) {
      map[_alphabet.codeUnitAt(i)] = i;
    }
    return map;
  }

  static List<int> _buildGlyphIndices(String source) {
    final out = <int>[];
    for (var i = 0; i < source.length; i++) {
      out.add(_charToGlyph[source.codeUnitAt(i)] ?? 0);
    }
    return out;
  }

  final _DenoiseFieldState _field = _DenoiseFieldState();
  final ValueNotifier<int> _repaintTick = ValueNotifier<int>(0);
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;

  _GlyphAtlas? _atlas;
  double _atlasScale = 0;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final dpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 2.5);
    if ((dpr - _atlasScale).abs() > 0.15 || _atlas == null) {
      _rebuildAtlas(dpr);
    }
  }

  @override
  void didUpdateWidget(covariant SplashDenoiseField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animate != widget.animate) {
      _syncTicker();
    }
    if ((oldWidget.progress - widget.progress).abs() > 1e-4) {
      _field.updateProgress(
        widget.progress.clamp(0.0, 1.0),
        recordFlashes: widget.animate,
      );
      if (widget.animate) {
        _repaintTick.value++;
      }
    }
  }

  void _syncTicker() {
    if (widget.animate) {
      _ticker ??= createTicker(_onTick);
      if (!_ticker!.isActive) {
        _lastTick = Duration.zero;
        _ticker!.start();
      }
    } else {
      _ticker?.stop();
    }
  }

  void _onTick(Duration elapsed) {
    // 30fps 轻量刷新，避免在启动预热期与 SQLite/Provider 初始化争抢主线程
    if (elapsed - _lastTick < const Duration(milliseconds: 33)) return;
    final dt = _lastTick == Duration.zero
        ? 0.033
        : ((elapsed - _lastTick).inMicroseconds / 1e6).clamp(0.0, 0.1);
    _lastTick = elapsed;
    _field.advance(dt, widget.progress.clamp(0.0, 1.0));
    _repaintTick.value++;
  }

  void _rebuildAtlas(double scale) {
    final old = _atlas;
    _atlasScale = scale;
    _atlas = _buildGlyphAtlas(scale);
    old?.dispose();
  }

  _GlyphAtlas? _buildGlyphAtlas(double scale) {
    try {
      const cellW = 10.0;
      const cellH = 16.0;
      const count = _alphabet.length;
      final pxCellW = (cellW * scale).ceil();
      final pxCellH = (cellH * scale).ceil();
      final imgW = pxCellW * count;
      final imgH = pxCellH;

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.scale(scale, scale);

      const style = TextStyle(
        color: Colors.white,
        fontSize: 10.5,
        height: 1.0,
        fontWeight: FontWeight.w500,
        fontFamilyFallback: ['Consolas', 'JetBrains Mono', 'Menlo', 'monospace'],
      );

      final tp = TextPainter(textDirection: TextDirection.ltr);
      for (var i = 0; i < count; i++) {
        tp
          ..text = TextSpan(text: _alphabet[i], style: style)
          ..layout();
        final dx = i * (pxCellW / scale) + (cellW - tp.width) * 0.5;
        final dy = (cellH - tp.height) * 0.5;
        tp.paint(canvas, Offset(dx, dy));
      }

      final picture = recorder.endRecording();
      final image = picture.toImageSync(imgW, imgH);
      picture.dispose();

      return _GlyphAtlas(
        image: image,
        pxCellW: pxCellW.toDouble(),
        pxCellH: pxCellH.toDouble(),
        scale: scale,
        glyphCount: count,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _repaintTick.dispose();
    _atlas?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final listenables = <Listenable>[
      if (widget.animate) _repaintTick,
      if (widget.animate && widget.pointer != null) widget.pointer!,
    ];
    final repaint = listenables.isEmpty ? null : Listenable.merge(listenables);

    return RepaintBoundary(
      child: CustomPaint(
        painter: _DenoiseFieldPainter(
          atlas: _atlas,
          field: _field,
          progress: widget.progress.clamp(0.0, 1.0),
          isDark: widget.isDark,
          accentColor: widget.accentColor,
          animate: widget.animate,
          pointer: widget.animate ? widget.pointer : null,
          clearRadiusX: widget.clearRadiusX,
          clearRadiusY: widget.clearRadiusY,
          avoidLeftRail: widget.avoidLeftRail,
          noiseGlyphs: _noiseGlyphs,
          promptGlyphs: _promptGlyphs,
          repaint: repaint,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _GlyphAtlas {
  const _GlyphAtlas({
    required this.image,
    required this.pxCellW,
    required this.pxCellH,
    required this.scale,
    required this.glyphCount,
  });

  final ui.Image image;
  final double pxCellW;
  final double pxCellH;
  final double scale;
  final int glyphCount;

  void dispose() => image.dispose();
}

class _DenoiseFieldState {
  int cols = 0;
  int rows = 0;
  double time = 0.0;
  double lastProgress = 0.0;

  Int32List targetGlyph = Int32List(0);
  Float32List threshold = Float32List(0);
  Float32List flashAt = Float32List(0);
  Uint8List unlocked = Uint8List(0);

  Float32List transforms = Float32List(0);
  Float32List rects = Float32List(0);
  Int32List colors = Int32List(0);

  void ensureGrid(
    int nextCols,
    int nextRows,
    List<int> promptGlyphs,
    double initialProgress,
  ) {
    if (cols == nextCols && rows == nextRows) return;
    cols = nextCols;
    rows = nextRows;
    final count = cols * rows;

    targetGlyph = Int32List(count);
    threshold = Float32List(count);
    flashAt = Float32List(count);
    unlocked = Uint8List(count);
    transforms = Float32List(count * 4);
    rects = Float32List(count * 4);
    colors = Int32List(count);

    final promptLen = promptGlyphs.length;
    final invCols = cols > 1 ? 1.0 / (cols - 1) : 1.0;
    final invRows = rows > 1 ? 1.0 / (rows - 1) : 1.0;

    for (var r = 0; r < rows; r++) {
      final ny = r * invRows;
      // 每行交错偏移，让提示词流呈现有机排布而非对齐重复
      final rowShift = (r * 19 + (r % 3) * 7) % promptLen;
      for (var c = 0; c < cols; c++) {
        final idx = r * cols + c;
        final nx = c * invCols;
        targetGlyph[idx] = promptGlyphs[(rowShift + c) % promptLen];

        // 空间相干去噪阈值：由中心向四周有机扩散 + 细微团块随机性
        final dx = (nx - 0.5) * 1.15;
        final dy = (ny - 0.46) * 1.15;
        final radial = math.sqrt(dx * dx + dy * dy).clamp(0.0, 1.0);
        final cluster = _valueNoise2D(c * 0.14 + 3.1, r * 0.18 + 1.7);
        final grain = _hash2D(c, r);
        final thr =
            (radial * 0.48 + cluster * 0.36 + grain * 0.16).clamp(0.03, 0.97);
        threshold[idx] = thr;
        flashAt[idx] = -10.0;
        unlocked[idx] = thr <= initialProgress ? 1 : 0;
      }
    }
    lastProgress = initialProgress;
  }

  void updateProgress(double progress, {required bool recordFlashes}) {
    final count = cols * rows;
    if (count == 0) {
      lastProgress = progress;
      return;
    }
    for (var i = 0; i < count; i++) {
      final isNowUnlocked = threshold[i] <= progress;
      if (isNowUnlocked && unlocked[i] == 0) {
        unlocked[i] = 1;
        if (recordFlashes) {
          flashAt[i] = time;
        }
      } else if (!isNowUnlocked && unlocked[i] == 1) {
        unlocked[i] = 0;
        flashAt[i] = -10.0;
      }
    }
    lastProgress = progress;
  }

  void advance(double dt, double progress) {
    time += dt;
    if ((progress - lastProgress).abs() > 1e-4) {
      updateProgress(progress, recordFlashes: true);
    }
  }

  static double _hash2D(int x, int y) {
    var h = x * 374761393 + y * 668265263;
    h = (h ^ (h >> 13)) * 1274126177;
    return ((h ^ (h >> 16)) & 0x7FFFFFFF) / 0x7FFFFFFF;
  }

  static double _valueNoise2D(double x, double y) {
    final x0 = x.floor();
    final y0 = y.floor();
    final fx = x - x0;
    final fy = y - y0;
    final sx = fx * fx * (3.0 - 2.0 * fx);
    final sy = fy * fy * (3.0 - 2.0 * fy);

    final v00 = _hash2D(x0, y0);
    final v10 = _hash2D(x0 + 1, y0);
    final v01 = _hash2D(x0, y0 + 1);
    final v11 = _hash2D(x0 + 1, y0 + 1);

    final a = v00 + (v10 - v00) * sx;
    final b = v01 + (v11 - v01) * sx;
    return a + (b - a) * sy;
  }
}

class _DenoiseFieldPainter extends CustomPainter {
  const _DenoiseFieldPainter({
    required this.atlas,
    required this.field,
    required this.progress,
    required this.isDark,
    required this.accentColor,
    required this.animate,
    required this.pointer,
    required this.clearRadiusX,
    required this.clearRadiusY,
    required this.avoidLeftRail,
    required this.noiseGlyphs,
    required this.promptGlyphs,
    super.repaint,
  });

  final _GlyphAtlas? atlas;
  final _DenoiseFieldState field;
  final double progress;
  final bool isDark;
  final Color accentColor;
  final bool animate;
  final ValueListenable<Offset?>? pointer;
  final double clearRadiusX;
  final double clearRadiusY;
  final bool avoidLeftRail;
  final List<int> noiseGlyphs;
  final List<int> promptGlyphs;

  static const double _colPitch = 13.0;
  static const double _rowPitch = 20.0;
  static const double _lensRadius = 122.0;

  @override
  void paint(Canvas canvas, Size size) {
    final currentAtlas = atlas;
    if (currentAtlas == null || size.isEmpty) return;

    final cols = (size.width / _colPitch).floor().clamp(16, 128);
    final rows = (size.height / _rowPitch).floor().clamp(12, 54);
    field.ensureGrid(cols, rows, promptGlyphs, progress);
    if (!animate && (field.lastProgress - progress).abs() > 1e-4) {
      field.updateProgress(progress, recordFlashes: false);
    }

    final dxStep = size.width / cols;
    final dyStep = size.height / rows;
    final invScale = 1.0 / currentAtlas.scale;
    final pxW = currentAtlas.pxCellW;
    final pxH = currentAtlas.pxCellH;

    final inkRgb = isDark ? 0xFFFFFF : 0x141414;
    final accentRgb = accentColor.toARGB32() & 0x00FFFFFF;
    final cursor = pointer?.value;
    final hasCursor = cursor != null && animate;
    final time = animate ? field.time : 0.0;

    // 中心安全区椭圆参数（柔和避让中央主视觉或登录表单，保证前景零干扰）
    final heroCx = size.width * 0.5;
    final heroCy = size.height * 0.48;
    final heroRx = math.min(size.width * 0.40, clearRadiusX);
    final heroRy = math.min(size.height * 0.42, clearRadiusY);
    final hasLeftRail =
        avoidLeftRail && size.width >= 720 && size.height >= 420;

    final transforms = field.transforms;
    final rects = field.rects;
    final colors = field.colors;
    final noiseLen = noiseGlyphs.length;

    var drawn = 0;

    for (var r = 0; r < rows; r++) {
      final y = r * dyStep + (dyStep - 16.0) * 0.5;
      final edgeY = _edgeFade(y, size.height, 26.0);
      if (edgeY <= 0.02) continue;

      final hDy = (y - heroCy) / heroRy;
      final hDy2 = hDy * hDy;

      for (var c = 0; c < cols; c++) {
        final x = c * dxStep + (dxStep - 10.0) * 0.5;
        final edgeX = _edgeFade(x, size.width, 28.0);
        if (edgeX <= 0.02) continue;

        // 避让左侧纵贯进度轨
        var railMask = 1.0;
        if (hasLeftRail && x < 118.0) {
          railMask = ((x - 42.0) / 76.0).clamp(0.0, 1.0);
        }
        if (railMask <= 0.02) continue;

        final hDx = (x - heroCx) / heroRx;
        final heroDist = math.sqrt(hDx * hDx + hDy2);
        // 内部柔和淡出至 0，外缘 0.72..1.38 平滑过渡到 1.0
        final heroMask = _smoothstep(0.68, 1.36, heroDist);
        final spatialMask = edgeX * edgeY * railMask * heroMask;
        if (spatialMask <= 0.025) continue;

        final idx = r * cols + c;
        final isUnlocked = field.unlocked[idx] == 1;

        // 桌面鼠标交互：光标附近形成圆形“去噪透镜”
        var lens = 0.0;
        if (hasCursor) {
          final pdx = x - cursor.dx;
          final pdy = y - cursor.dy;
          final pDistSq = pdx * pdx + pdy * pdy;
          if (pDistSq < _lensRadius * _lensRadius) {
            final pDist = math.sqrt(pDistSq);
            lens = _smoothstep(_lensRadius, 12.0, pDist);
          }
        }

        // 解锁闪光衰减（约 0.52 秒完成金色闪光回落）
        final flashAge = time - field.flashAt[idx];
        final flash =
            animate && flashAge >= 0.0 && flashAge < 0.52
                ? math.pow(1.0 - flashAge / 0.52, 1.8).toDouble()
                : 0.0;

        // 微弱巡航扩散前沿呼吸（仅动画态）
        final isDenoised = isUnlocked || lens > 0.32;
        int glyphIndex;
        double alpha;
        int rgb;

        if (isDenoised) {
          glyphIndex = field.targetGlyph[idx];
          if (glyphIndex == 0) continue; // 空格跳过批处理以省顶点

          final baseAlpha = isDark ? 0.21 : 0.19;
          final energy = math.max(flash, lens * 0.85);
          alpha =
              (baseAlpha + energy * (isDark ? 0.58 : 0.52)) *
              (0.45 + 0.55 * spatialMask);
          rgb = energy > 0.22 ? accentRgb : inkRgb;
        } else {
          // 3D 价值噪声驱动的潜空间漂移字符
          final n = _noise3D(c * 0.22, r * 0.28, time * 0.65);
          final nIdx = ((n * noiseLen).floor()).clamp(0, noiseLen - 1);
          glyphIndex = noiseGlyphs[nIdx];
          if (glyphIndex == 0) continue;

          // 接近当前去噪前沿的单元格略微提亮，形成活体边缘感
          final frontier = (1.0 - (field.threshold[idx] - progress).abs() * 8.0)
              .clamp(0.0, 1.0);
          alpha =
              ((isDark ? 0.065 : 0.062) +
                  frontier * (isDark ? 0.075 : 0.065) +
                  lens * 0.20) *
              spatialMask;
          rgb = frontier > 0.45 || lens > 0.15 ? accentRgb : inkRgb;
        }

        final alphaByte = (alpha.clamp(0.0, 0.92) * 255).round();
        if (alphaByte <= 3) continue;

        final o = drawn * 4;
        transforms[o] = invScale;
        transforms[o + 1] = 0.0;
        transforms[o + 2] = x;
        transforms[o + 3] = y;

        final srcLeft = glyphIndex * pxW;
        rects[o] = srcLeft;
        rects[o + 1] = 0.0;
        rects[o + 2] = srcLeft + pxW;
        rects[o + 3] = pxH;

        colors[drawn] = (alphaByte << 24) | rgb;
        drawn++;
      }
    }

    if (drawn == 0) return;

    canvas.drawRawAtlas(
      currentAtlas.image,
      Float32List.sublistView(transforms, 0, drawn * 4),
      Float32List.sublistView(rects, 0, drawn * 4),
      Int32List.sublistView(colors, 0, drawn),
      BlendMode.modulate,
      Offset.zero & size,
      Paint()..filterQuality = FilterQuality.low,
    );
  }

  static double _edgeFade(double coord, double extent, double margin) {
    final d = math.min(coord, extent - coord);
    return (d / margin).clamp(0.0, 1.0);
  }

  static double _smoothstep(double edge0, double edge1, double x) {
    final t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
  }

  static double _hash3D(int x, int y, int z) {
    var h = x * 374761393 + y * 668265263 + z * 2147483647;
    h = (h ^ (h >> 13)) * 1274126177;
    return ((h ^ (h >> 16)) & 0x7FFFFFFF) / 0x7FFFFFFF;
  }

  static double _noise3D(double x, double y, double z) {
    final x0 = x.floor();
    final y0 = y.floor();
    final z0 = z.floor();
    final fx = x - x0;
    final fy = y - y0;
    final fz = z - z0;
    final sx = fx * fx * (3.0 - 2.0 * fx);
    final sy = fy * fy * (3.0 - 2.0 * fy);
    final sz = fz * fz * (3.0 - 2.0 * fz);

    double lerpLayer(int zz) {
      final a =
          _hash3D(x0, y0, zz) +
          (_hash3D(x0 + 1, y0, zz) - _hash3D(x0, y0, zz)) * sx;
      final b =
          _hash3D(x0, y0 + 1, zz) +
          (_hash3D(x0 + 1, y0 + 1, zz) - _hash3D(x0, y0 + 1, zz)) * sx;
      return a + (b - a) * sy;
    }

    final v0 = lerpLayer(z0);
    final v1 = lerpLayer(z0 + 1);
    return v0 + (v1 - v0) * sz;
  }

  @override
  bool shouldRepaint(covariant _DenoiseFieldPainter oldDelegate) =>
      oldDelegate.atlas != atlas ||
      oldDelegate.progress != progress ||
      oldDelegate.isDark != isDark ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.animate != animate ||
      oldDelegate.pointer != pointer ||
      oldDelegate.clearRadiusX != clearRadiusX ||
      oldDelegate.clearRadiusY != clearRadiusY ||
      oldDelegate.avoidLeftRail != avoidLeftRail;
}
