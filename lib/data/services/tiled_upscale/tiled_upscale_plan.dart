import 'dart:math' as math;

import 'tiled_upscale_exception.dart';

/// A single 1D tile span along either the X or Y axis of the target canvas.
///
/// Every segment stays strictly inside `[0, outputLength)`. When
/// `outputLength < maxTileEdge` and is not aligned to the 64px model grid,
/// [modelLength] is rounded up to a multiple of 64 (min 64, max [maxTileEdge])
/// so the resampler appends reflect-101 padding on the right/bottom and the
/// stitcher crops cleanly back to [length].
final class TiledUpscaleAxisSegment {
  const TiledUpscaleAxisSegment({
    required this.index,
    required this.start,
    required this.length,
    required this.modelLength,
    required this.overlapBefore,
    required this.overlapAfter,
  });

  final int index;
  final int start;
  final int length;
  final int modelLength;
  final int overlapBefore;
  final int overlapAfter;

  int get end => start + length;
  bool get needsPadding => modelLength > length;
  int get paddingAfter => modelLength - length;
}

/// A single 2D tile in a [TiledUpscalePlan].
final class TiledUpscaleTile {
  const TiledUpscaleTile({
    required this.index,
    required this.row,
    required this.column,
    required this.x,
    required this.y,
  });

  final int index;
  final int row;
  final int column;
  final TiledUpscaleAxisSegment x;
  final TiledUpscaleAxisSegment y;

  int get outputX => x.start;
  int get outputY => y.start;
  int get outputWidth => x.length;
  int get outputHeight => y.length;
  int get outputRight => x.end;
  int get outputBottom => y.end;
  int get modelWidth => x.modelLength;
  int get modelHeight => y.modelLength;
  int get overlapLeft => x.overlapBefore;
  int get overlapRight => x.overlapAfter;
  int get overlapTop => y.overlapBefore;
  int get overlapBottom => y.overlapAfter;
  bool get needsPadding => x.needsPadding || y.needsPadding;
}

/// Plans a 1D seam-free axis with guaranteed interior overlap `>= minOverlap`
/// and zero out-of-bounds clamping.
///
/// Guarantees:
/// - If `outputLength <= maxTileEdge`: returns a single segment `[0, outputLength)`
///   with `modelLength` rounded up to the 64px NovelAI dimension grid.
/// - If `outputLength > maxTileEdge`: uses uniform shift-back tile starts so
///   every tile has exact length `maxTileEdge`, stays strictly inside
///   `[0, outputLength)`, and every adjacent interior pair overlaps by at least
///   `minOverlap` (never `0px`). For example, `2048` with default `1024`/`128`
///   produces 3 tiles starting at `0, 512, 1024` with `512px` overlap.
List<TiledUpscaleAxisSegment> planSeamFreeAxis(
  int outputLength, {
  int maxTileEdge = TiledUpscalePlan.maxTileEdge,
  int minOverlap = TiledUpscalePlan.defaultMinOverlap,
}) {
  if (outputLength < 1) {
    throw const TiledUpscaleException(
      TiledUpscaleException.invalidSize,
      detail: 'output_length_non_positive',
    );
  }
  if (maxTileEdge < TiledUpscalePlan.dimensionGrid ||
      maxTileEdge % TiledUpscalePlan.dimensionGrid != 0) {
    throw const TiledUpscaleException(
      TiledUpscaleException.invalidParameters,
      detail: 'invalid_max_tile_edge',
    );
  }
  if (minOverlap < 0 || minOverlap >= maxTileEdge) {
    throw const TiledUpscaleException(
      TiledUpscaleException.invalidParameters,
      detail: 'invalid_min_overlap',
    );
  }

  if (outputLength <= maxTileEdge) {
    final aligned =
        ((outputLength + TiledUpscalePlan.dimensionGrid - 1) ~/
            TiledUpscalePlan.dimensionGrid) *
        TiledUpscalePlan.dimensionGrid;
    final modelLength = math
        .max(TiledUpscalePlan.dimensionGrid, aligned)
        .clamp(TiledUpscalePlan.dimensionGrid, maxTileEdge);
    return List<TiledUpscaleAxisSegment>.unmodifiable([
      TiledUpscaleAxisSegment(
        index: 0,
        start: 0,
        length: outputLength,
        modelLength: modelLength,
        overlapBefore: 0,
        overlapAfter: 0,
      ),
    ]);
  }

  final maxStride = maxTileEdge - minOverlap;
  final count = math.max(2, ((outputLength - minOverlap) / maxStride).ceil());
  final span = outputLength - maxTileEdge;

  final starts = List<int>.generate(count, (i) {
    if (i == 0) return 0;
    if (i == count - 1) return span;
    return (span * i / (count - 1)).round();
  }, growable: false);

  final segments = List<TiledUpscaleAxisSegment>.generate(count, (i) {
    final start = starts[i];
    final overlapBefore = i == 0 ? 0 : (starts[i - 1] + maxTileEdge) - start;
    final overlapAfter =
        i == count - 1 ? 0 : (start + maxTileEdge) - starts[i + 1];
    return TiledUpscaleAxisSegment(
      index: i,
      start: start,
      length: maxTileEdge,
      modelLength: maxTileEdge,
      overlapBefore: overlapBefore,
      overlapAfter: overlapAfter,
    );
  }, growable: false);

  return List<TiledUpscaleAxisSegment>.unmodifiable(segments);
}

/// Complete 2D seam-free tile layout for a tiled upscale run.
final class TiledUpscalePlan {
  TiledUpscalePlan._({
    required this.sourceWidth,
    required this.sourceHeight,
    required this.scale,
    required this.outputWidth,
    required this.outputHeight,
    required this.tileEdge,
    required this.minOverlap,
    required this.xSegments,
    required this.ySegments,
    required this.tiles,
  });

  static const int maxTileEdge = 1024;
  static const int defaultMinOverlap = 128;
  static const int minScale = 2;
  static const int maxScale = 6;
  static const int maxOutputDimension = 16384;
  static const int dimensionGrid = 64;

  static List<TiledUpscaleAxisSegment> planAxis(
    int outputLength, {
    int maxTileEdge = TiledUpscalePlan.maxTileEdge,
    int minOverlap = TiledUpscalePlan.defaultMinOverlap,
  }) => planSeamFreeAxis(
    outputLength,
    maxTileEdge: maxTileEdge,
    minOverlap: minOverlap,
  );

  factory TiledUpscalePlan.create({
    required int sourceWidth,
    required int sourceHeight,
    required int scale,
    int maxTileEdge = TiledUpscalePlan.maxTileEdge,
    int minOverlap = TiledUpscalePlan.defaultMinOverlap,
  }) {
    if (sourceWidth < 1 || sourceHeight < 1) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidSource,
        detail: 'invalid_source_dimensions',
      );
    }
    if (scale < minScale || scale > maxScale) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidParameters,
        detail: 'scale_out_of_range',
      );
    }
    if (sourceWidth > maxOutputDimension ~/ scale ||
        sourceHeight > maxOutputDimension ~/ scale) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidSize,
        detail: 'output_exceeds_max_dimension',
      );
    }

    final outputWidth = sourceWidth * scale;
    final outputHeight = sourceHeight * scale;
    final xSegments = planSeamFreeAxis(
      outputWidth,
      maxTileEdge: maxTileEdge,
      minOverlap: minOverlap,
    );
    final ySegments = planSeamFreeAxis(
      outputHeight,
      maxTileEdge: maxTileEdge,
      minOverlap: minOverlap,
    );

    final tiles = <TiledUpscaleTile>[];
    var index = 0;
    for (var row = 0; row < ySegments.length; row++) {
      final y = ySegments[row];
      for (var column = 0; column < xSegments.length; column++) {
        tiles.add(
          TiledUpscaleTile(
            index: index++,
            row: row,
            column: column,
            x: xSegments[column],
            y: y,
          ),
        );
      }
    }

    return TiledUpscalePlan._(
      sourceWidth: sourceWidth,
      sourceHeight: sourceHeight,
      scale: scale,
      outputWidth: outputWidth,
      outputHeight: outputHeight,
      tileEdge: maxTileEdge,
      minOverlap: minOverlap,
      xSegments: xSegments,
      ySegments: ySegments,
      tiles: List<TiledUpscaleTile>.unmodifiable(tiles),
    );
  }

  final int sourceWidth;
  final int sourceHeight;
  final int scale;
  final int outputWidth;
  final int outputHeight;
  final int tileEdge;
  final int minOverlap;
  final List<TiledUpscaleAxisSegment> xSegments;
  final List<TiledUpscaleAxisSegment> ySegments;
  final List<TiledUpscaleTile> tiles;

  int get columns => xSegments.length;
  int get rows => ySegments.length;
  int get tileCount => tiles.length;

  TiledUpscaleTile tileAt(int index) => tiles[index];

  TiledUpscaleTile tileAtGrid(int row, int column) =>
      tiles[row * columns + column];
}
