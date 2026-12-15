import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../data/models/watermark/watermark_preset.dart';
import '../../data/models/watermark/watermark_settings.dart';
import 'watermark_auto_placement.dart';
import 'watermark_font_catalog.dart';
import 'watermark_source_analysis.dart';
import 'watermark_tone.dart';

export '../../data/models/watermark/watermark_settings.dart'
    show WatermarkLayoutKind, WatermarkLayerKind;

class WatermarkResolvedLayer {
  const WatermarkResolvedLayer({
    required this.id,
    required this.kind,
    required this.bounds,
  });
  final String id;
  final WatermarkLayerKind kind;
  final Rect bounds;
}

class WatermarkSceneResult {
  const WatermarkSceneResult(this.layers);

  /// Back to front; hit testing deliberately reverses the paint order.
  final List<WatermarkResolvedLayer> layers;
  Rect? boundsFor(WatermarkLayerKind kind) =>
      layers.where((l) => l.kind == kind).firstOrNull?.bounds;
  Rect? boundsById(String id) =>
      layers.where((l) => l.id == id).firstOrNull?.bounds;
  String? hitTest(Offset point) =>
      layers.reversed.where((l) => l.bounds.contains(point)).firstOrNull?.id;
}

class WatermarkAutoDecision {
  const WatermarkAutoDecision({
    this.mirror = WatermarkMirror.none,
    this.tones = const {},
    this.filters = const {},
  });
  static const none = WatermarkAutoDecision();
  final WatermarkMirror mirror;
  final Map<String, WatermarkTextTone> tones;
  final Map<String, ColorFilter> filters;
  WatermarkTextTone? get textTone => tones['text'];
  ColorFilter? get logoFilter => filters['logo'];
}

class WatermarkScene {
  const WatermarkScene._();

  static WatermarkLayoutKind classify(Size size) {
    final ratio = size.width / size.height;
    if (ratio > 1.12) return WatermarkLayoutKind.landscape;
    if (ratio < 0.89) return WatermarkLayoutKind.portrait;
    return WatermarkLayoutKind.square;
  }

  static WatermarkLayout layoutFor(WatermarkSettings settings, Size size) {
    if (!settings.rememberLayoutsByOrientation) {
      return settings.universalLayout;
    }
    return switch (classify(size)) {
      WatermarkLayoutKind.portrait => settings.portraitLayout,
      WatermarkLayoutKind.square => settings.squareLayout,
      WatermarkLayoutKind.landscape => settings.landscapeLayout,
      WatermarkLayoutKind.universal => settings.universalLayout,
    };
  }

  static WatermarkSettings updateLayout(
    WatermarkSettings settings,
    WatermarkLayoutKind kind,
    WatermarkLayout layout,
  ) {
    if (!settings.rememberLayoutsByOrientation ||
        kind == WatermarkLayoutKind.universal) {
      return settings.copyWith(universalLayout: layout);
    }
    return switch (kind) {
      WatermarkLayoutKind.portrait => settings.copyWith(portraitLayout: layout),
      WatermarkLayoutKind.square => settings.copyWith(squareLayout: layout),
      WatermarkLayoutKind.landscape => settings.copyWith(
        landscapeLayout: layout,
      ),
      WatermarkLayoutKind.universal => settings.copyWith(
        universalLayout: layout,
      ),
    };
  }

  static WatermarkAutoDecision decide({
    required Size canvasSize,
    required WatermarkSettings settings,
    required WatermarkSourceAnalysis analysis,
    ui.Image? logo,
    WatermarkLogoLuminance? logoLuminance,
  }) => decidePreset(
    canvasSize: canvasSize,
    preset: WatermarkPreset.fromV1(settings, assetId: 'logo'),
    analysis: analysis,
    logos: {if (logo != null) 'logo': logo},
    luminance: {if (logoLuminance != null) 'logo': logoLuminance},
  );

  static WatermarkAutoDecision decidePreset({
    required Size canvasSize,
    required WatermarkPreset preset,
    required WatermarkSourceAnalysis analysis,
    required Map<String, ui.Image> logos,
    required Map<String, WatermarkLogoLuminance?> luminance,
    WatermarkLayoutKind? direction,
    WatermarkMirror? fixedMirror,
  }) {
    if (!preset.usesSourceAnalysis) return WatermarkAutoDecision.none;
    final kind = preset.direction(direction ?? classify(canvasSize));
    final layers = _measure(preset, canvasSize, kind, logos);
    if (layers.isEmpty) return WatermarkAutoDecision.none;
    WatermarkRegionStats regionOf(Rect bounds) => analysis.regionStats(
      Rect.fromLTRB(
        bounds.left / canvasSize.width,
        bounds.top / canvasSize.height,
        bounds.right / canvasSize.width,
        bounds.bottom / canvasSize.height,
      ),
    );
    Map<String, Rect> resolve(WatermarkMirror mirror) =>
        _resolveBounds(layers, preset, kind, canvasSize, mirror);
    try {
      // Keep the drag transform stable, but keep sampling tone at the moved bounds.
      final mirror =
          fixedMirror ??
          (preset.autoPlacement
              ? WatermarkAutoPlacement.choose({
                  for (final candidate in WatermarkMirror.values)
                    candidate: resolve(candidate).values.fold<double>(
                      0,
                      (cost, b) =>
                          cost +
                          WatermarkAutoPlacement.placementCost(regionOf(b)),
                    ),
                })
              : WatermarkMirror.none);
      final bounds = resolve(mirror);
      final tones = <String, WatermarkTextTone>{};
      final filters = <String, ColorFilter>{};
      for (final measured in layers) {
        final layer = measured.layer;
        final background = regionOf(bounds[layer.id]!).meanLightness;
        if (background == null || !layer.autoTone) continue;
        final text = layer.text;
        final brightness = luminance[layer.assetId];
        if (text != null) {
          tones[layer.id] = WatermarkTextTone.forBackground(
            background: background,
            contrast: text.toneContrast,
          );
        } else if (brightness != null) {
          filters[layer.id] = brightness.filterFor(
            WatermarkTone.targets(
              background: background,
              contrast: layer.logo!.toneContrast,
            ).foreground,
          );
        }
      }
      return WatermarkAutoDecision(
        mirror: mirror,
        tones: tones,
        filters: filters,
      );
    } finally {
      for (final l in layers) {
        l.textPainter?.dispose();
      }
    }
  }

  static WatermarkSceneResult paint({
    required Canvas canvas,
    required Size canvasSize,
    required WatermarkSettings settings,
    ui.Image? logo,
    WatermarkAutoDecision decision = WatermarkAutoDecision.none,
  }) => paintPreset(
    canvas: canvas,
    canvasSize: canvasSize,
    preset: WatermarkPreset.fromV1(settings, assetId: 'logo'),
    logos: {if (logo != null) 'logo': logo},
    decision: decision,
  );

  static WatermarkSceneResult paintPreset({
    required Canvas canvas,
    required Size canvasSize,
    required WatermarkPreset preset,
    required Map<String, ui.Image> logos,
    WatermarkAutoDecision decision = WatermarkAutoDecision.none,
    WatermarkLayoutKind? direction,
  }) {
    final kind = preset.direction(direction ?? classify(canvasSize));
    final layers = _measure(preset, canvasSize, kind, logos);
    final result = <WatermarkResolvedLayer>[];
    try {
      final bounds = _resolveBounds(
        layers,
        preset,
        kind,
        canvasSize,
        decision.mirror,
      );
      for (final measured in layers) {
        final layer = measured.layer;
        final rect = bounds[layer.id]!;
        if (rect.isEmpty) continue;
        if (layer.text case final style?) {
          final text = decision.tones[layer.id]?.applyTo(style) ?? style;
          _paintText(
            canvas,
            measured.textPainter!,
            rect,
            text,
            decision.mirror.alignment(text.alignment),
            canvasSize.shortestSide,
          );
        } else {
          _paintLogo(
            canvas,
            logos[layer.assetId]!,
            rect,
            layer.logo!.opacity,
            decision.filters[layer.id],
          );
        }
        result.add(
          WatermarkResolvedLayer(id: layer.id, kind: layer.kind, bounds: rect),
        );
      }
      return WatermarkSceneResult(result);
    } finally {
      for (final l in layers) {
        l.textPainter?.dispose();
      }
    }
  }

  static List<_MeasuredLayer> _measure(
    WatermarkPreset preset,
    Size size,
    WatermarkLayoutKind kind,
    Map<String, ui.Image> logos,
  ) {
    final measured = <_MeasuredLayer>[];
    for (final layer in preset.ordered(kind)) {
      if (!layer.visible) continue;
      final placement = layer.placements[kind]!;
      if (layer.text case final style?) {
        final painter = _buildTextPainter(style, placement, size);
        measured.add(_MeasuredLayer(layer, placement, painter.size, painter));
      } else if (logos[layer.assetId] case final image?) {
        measured.add(
          _MeasuredLayer(layer, placement, _logoSize(image, placement, size)),
        );
      }
    }
    return measured;
  }

  static Map<String, Rect> _resolveBounds(
    List<_MeasuredLayer> layers,
    WatermarkPreset preset,
    WatermarkLayoutKind kind,
    Size size,
    WatermarkMirror mirror,
  ) {
    final measured = {for (final l in layers) l.layer.id: l};
    final result = {
      for (final l in layers)
        l.layer.id: _anchoredRect(l.size, mirror.placement(l.placement), size),
    };
    for (final group in preset.groups) {
      // Layout order belongs to the group, not the z-order of its members.
      final members = group.members.map((id) => measured[id]).nonNulls.toList();
      if (members.isEmpty) continue;
      final anchor = preset.layer(group.anchorLayerId).placements[kind]!;
      final rects = _resolveGroup(
        members,
        size,
        group.composition,
        mirror.placement(anchor),
        reversed:
            group.composition.arrangement ==
                WatermarkLayerArrangement.horizontal
            ? mirror.flipsX
            : mirror.flipsY,
      );
      for (final (i, l) in members.indexed) {
        result[l.layer.id] = rects[i];
      }
    }
    return result;
  }

  static TextPainter _buildTextPainter(
    WatermarkTextStyle style,
    WatermarkPlacement placement,
    Size canvasSize,
  ) {
    final shortEdge = math.min(canvasSize.width, canvasSize.height);
    final margin = placement.marginRatio * shortEdge;
    final maxWidth = math.max(1.0, canvasSize.width - margin * 2);
    final maxHeight = math.max(1.0, canvasSize.height - margin * 2);
    var fontSize = math.max(1.0, placement.sizeRatio * shortEdge);
    var painter = _createTextPainter(style, fontSize)
      ..layout(maxWidth: maxWidth);
    final scale = math.min(
      1.0,
      math.min(maxWidth / painter.width, maxHeight / painter.height),
    );
    if (scale < 1) {
      fontSize *= scale;
      painter.dispose();
      painter = _createTextPainter(style, fontSize)..layout(maxWidth: maxWidth);
    }
    return painter;
  }

  static TextPainter _createTextPainter(
    WatermarkTextStyle style,
    double fontSize,
  ) => TextPainter(
    text: TextSpan(
      text: style.text,
      style: TextStyle(
        fontFamily: WatermarkFontCatalog.contains(style.fontFamily)
            ? style.fontFamily
            : WatermarkFontCatalog.options.first.family,
        fontFamilyFallback: WatermarkFontCatalog.fallbackFamilies,
        fontSize: fontSize,
        height: 1.05,
        letterSpacing: style.letterSpacingRatio * fontSize,
      ),
    ),
    textAlign: _textAlign(style.alignment),
    textDirection: TextDirection.ltr,
    maxLines: 8,
    ellipsis: '…',
  );

  static TextAlign _textAlign(WatermarkTextAlignment alignment) =>
      switch (alignment) {
        WatermarkTextAlignment.left => TextAlign.left,
        WatermarkTextAlignment.center => TextAlign.center,
        WatermarkTextAlignment.right => TextAlign.right,
      };

  static Size _logoSize(
    ui.Image logo,
    WatermarkPlacement placement,
    Size canvasSize,
  ) {
    final shortEdge = math.min(canvasSize.width, canvasSize.height);
    final longest = math.max(1, math.max(logo.width, logo.height));
    final scale = placement.sizeRatio * shortEdge / longest;
    return Size(logo.width * scale, logo.height * scale);
  }

  static List<Rect> _resolveGroup(
    List<_MeasuredLayer> layers,
    Size canvasSize,
    WatermarkComposition composition,
    WatermarkPlacement placement, {
    required bool reversed,
  }) {
    final shortEdge = math.min(canvasSize.width, canvasSize.height);
    final gap = composition.gapRatio * shortEdge;
    final horizontal =
        composition.arrangement == WatermarkLayerArrangement.horizontal;
    final rawSize = horizontal
        ? Size(
            layers.fold<double>(0, (value, layer) => value + layer.size.width) +
                gap * math.max(0, layers.length - 1),
            layers.fold<double>(
              0,
              (value, layer) => math.max(value, layer.size.height),
            ),
          )
        : Size(
            layers.fold<double>(
              0,
              (value, layer) => math.max(value, layer.size.width),
            ),
            layers.fold<double>(
                  0,
                  (value, layer) => value + layer.size.height,
                ) +
                gap * math.max(0, layers.length - 1),
          );
    final margin = placement.marginRatio * shortEdge;
    final scale = math.min(
      1.0,
      math.min(
        (canvasSize.width - margin * 2) / rawSize.width,
        (canvasSize.height - margin * 2) / rawSize.height,
      ),
    );
    final groupSize = rawSize * scale;
    final groupRect = _anchoredRect(
      groupSize,
      placement.copyWith(sizeRatio: 1),
      canvasSize,
    );
    final order = List<int>.generate(layers.length, (index) => index);
    final result = List<Rect>.filled(layers.length, Rect.zero);
    var cursor = 0.0;
    for (final index in reversed ? order.reversed : order) {
      final size = layers[index].size * scale;
      final offset = horizontal
          ? Offset(
              groupRect.left + cursor,
              groupRect.center.dy - size.height / 2,
            )
          : Offset(
              groupRect.center.dx - size.width / 2,
              groupRect.top + cursor,
            );
      result[index] = offset & size;
      cursor += (horizontal ? size.width : size.height) + gap * scale;
    }
    return result;
  }

  static Rect _anchoredRect(
    Size size,
    WatermarkPlacement placement,
    Size canvasSize,
  ) {
    final shortEdge = math.min(canvasSize.width, canvasSize.height);
    final margin = placement.marginRatio * shortEdge;
    final available = Rect.fromLTWH(
      margin,
      margin,
      math.max(0, canvasSize.width - margin * 2),
      math.max(0, canvasSize.height - margin * 2),
    );
    final anchor = _anchorPoint(placement.anchor, available);
    final pivot = _anchorPivot(placement.anchor, size);
    final raw =
        anchor -
        pivot +
        Offset(
          placement.offsetXRatio * shortEdge,
          placement.offsetYRatio * shortEdge,
        );
    final left = raw.dx.clamp(
      0.0,
      math.max(0.0, canvasSize.width - size.width),
    );
    final top = raw.dy.clamp(
      0.0,
      math.max(0.0, canvasSize.height - size.height),
    );
    return Offset(left.toDouble(), top.toDouble()) & size;
  }

  static Offset _anchorPoint(WatermarkAnchor anchor, Rect rect) =>
      switch (anchor) {
        WatermarkAnchor.topLeft => rect.topLeft,
        WatermarkAnchor.topCenter => rect.topCenter,
        WatermarkAnchor.topRight => rect.topRight,
        WatermarkAnchor.centerLeft => rect.centerLeft,
        WatermarkAnchor.center => rect.center,
        WatermarkAnchor.centerRight => rect.centerRight,
        WatermarkAnchor.bottomLeft => rect.bottomLeft,
        WatermarkAnchor.bottomCenter => rect.bottomCenter,
        WatermarkAnchor.bottomRight => rect.bottomRight,
      };

  static Offset _anchorPivot(WatermarkAnchor anchor, Size size) =>
      switch (anchor) {
        WatermarkAnchor.topLeft => Offset.zero,
        WatermarkAnchor.topCenter => Offset(size.width / 2, 0),
        WatermarkAnchor.topRight => Offset(size.width, 0),
        WatermarkAnchor.centerLeft => Offset(0, size.height / 2),
        WatermarkAnchor.center => Offset(size.width / 2, size.height / 2),
        WatermarkAnchor.centerRight => Offset(size.width, size.height / 2),
        WatermarkAnchor.bottomLeft => Offset(0, size.height),
        WatermarkAnchor.bottomCenter => Offset(size.width / 2, size.height),
        WatermarkAnchor.bottomRight => Offset(size.width, size.height),
      };

  static void _paintText(
    Canvas canvas,
    TextPainter metrics,
    Rect bounds,
    WatermarkTextStyle style,
    WatermarkTextAlignment alignment,
    double shortEdge,
  ) {
    // 组合超出画布时整组缩小，描边与阴影随文字一起缩放
    canvas
      ..save()
      ..translate(bounds.left, bounds.top)
      ..scale(bounds.width / metrics.width);
    final baseText = metrics.text as TextSpan;
    final alpha = style.opacity.clamp(0.0, 1.0);
    final textAlign = _textAlign(alignment);
    if (style.strokeWidthRatio > 0) {
      final stroke = TextPainter(
        text: TextSpan(
          text: style.text,
          style: baseText.style?.copyWith(
            foreground: Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = style.strokeWidthRatio * shortEdge
              ..strokeJoin = StrokeJoin.round
              ..color = Color(style.strokeColorArgb).withValues(alpha: alpha),
          ),
        ),
        textAlign: textAlign,
        textDirection: TextDirection.ltr,
        maxLines: metrics.maxLines,
        ellipsis: metrics.ellipsis,
      )..layout(maxWidth: metrics.width);
      stroke.paint(canvas, Offset.zero);
      stroke.dispose();
    }
    final fill = TextPainter(
      text: TextSpan(
        text: style.text,
        style: baseText.style?.copyWith(
          color: Color(style.colorArgb).withValues(alpha: alpha),
          shadows: [
            Shadow(
              color: Color(style.shadowColorArgb).withValues(alpha: alpha),
              blurRadius: style.shadowBlurRatio * shortEdge,
              offset: Offset(
                style.shadowOffsetXRatio * shortEdge,
                style.shadowOffsetYRatio * shortEdge,
              ),
            ),
          ],
        ),
      ),
      textAlign: textAlign,
      textDirection: TextDirection.ltr,
      maxLines: metrics.maxLines,
      ellipsis: metrics.ellipsis,
    )..layout(maxWidth: metrics.width);
    fill.paint(canvas, Offset.zero);
    fill.dispose();
    canvas.restore();
  }

  static void _paintLogo(
    Canvas canvas,
    ui.Image logo,
    Rect destination,
    double opacity,
    ColorFilter? colorFilter,
  ) {
    canvas.drawImageRect(
      logo,
      Rect.fromLTWH(0, 0, logo.width.toDouble(), logo.height.toDouble()),
      destination,
      Paint()
        ..filterQuality = FilterQuality.high
        ..colorFilter = colorFilter
        ..color = Colors.white.withValues(alpha: opacity.clamp(0.0, 1.0)),
    );
  }
}

class _MeasuredLayer {
  const _MeasuredLayer(
    this.layer,
    this.placement,
    this.size, [
    this.textPainter,
  ]);
  final WatermarkLayer layer;
  final WatermarkPlacement placement;
  final Size size;
  final TextPainter? textPainter;
}
