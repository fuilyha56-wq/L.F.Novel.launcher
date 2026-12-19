import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../../core/utils/exif_orientation.dart';
import '../../../core/utils/isolate_pool.dart';
import 'tiled_upscale_band_writer.dart';
import 'tiled_upscale_exception.dart';
import 'tiled_upscale_plan.dart';

/// Reflect-101 border mirroring (OpenCV `BORDER_REFLECT_101` / `gfedcb|abcdefgh|gfedcba`).
///
/// Used ONLY when `outputLength < tile.modelLength` (small single-tile images
/// padded to the 64px NovelAI dimension grid). For interior coordinates
/// `0 <= index < length`, returns `index` unchanged.
int reflect101(int index, int length) {
  if (length <= 1) return 0;
  if (index >= 0 && index < length) return index;
  final period = 2 * (length - 1);
  var wrapped = index % period;
  if (wrapped < 0) wrapped += period;
  return wrapped >= length ? period - wrapped : wrapped;
}

/// Upright decoded RGBA8 representation of a tiled upscale source image.
final class TiledUpscaleDecodedSource {
  const TiledUpscaleDecodedSource({
    required this.width,
    required this.height,
    required this.rgba,
    required this.opaque,
  });

  final int width;
  final int height;
  final Uint8List rgba;
  final bool opaque;

  /// Decodes upright RGBA8 pixels synchronously.
  static TiledUpscaleDecodedSource decodeSync(Uint8List bytes) {
    final decoded = ExifOrientation.decodeUpright(bytes);
    if (decoded == null ||
        decoded.width < 1 ||
        decoded.height < 1 ||
        decoded.numFrames != 1) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidSource,
        detail: 'decode_failed',
      );
    }
    final rgbaImage =
        decoded.format == img.Format.uint8 &&
            decoded.numChannels == 4 &&
            !decoded.hasPalette
        ? decoded
        : decoded.convert(
            format: img.Format.uint8,
            numChannels: 4,
            noAnimation: true,
          );
    final rgba = Uint8List.fromList(
      rgbaImage.getBytes(order: img.ChannelOrder.rgba),
    );
    var opaque = true;
    for (var i = 3; i < rgba.length; i += 4) {
      if (rgba[i] != 255) {
        opaque = false;
        break;
      }
    }
    return TiledUpscaleDecodedSource(
      width: rgbaImage.width,
      height: rgbaImage.height,
      rgba: rgba,
      opaque: opaque,
    );
  }

  /// Decodes upright RGBA8 pixels on a worker isolate via [ComputeGate].
  static Future<TiledUpscaleDecodedSource> decodeAsync(Uint8List bytes) =>
      ComputeGate().runCompute(
        decodeSync,
        Uint8List.fromList(bytes),
        debugLabel: 'tiled-upscale-decode',
      );
}

/// Global-phase separable Catmull-Rom / Keys bicubic resampler (`a = -0.5`).
///
/// Every tile pixel at local `(lx, ly)` samples source pixels at the EXACT
/// global output pixel center `(tile.outputX + lx + 0.5) / scale - 0.5`,
/// guaranteeing zero sub-pixel drift between overlapping tiles. Reflect-101
/// padding is applied only when `tile.modelWidth > tile.outputWidth` or
/// `tile.modelHeight > tile.outputHeight`.
abstract final class TiledUpscaleResampler {
  static const double _catmullRomA = -0.5;

  /// Resamples [tile] synchronously into a `tile.modelWidth × tile.modelHeight`
  /// contiguous RGB8 buffer (length `modelWidth * modelHeight * 3`).
  static Uint8List sliceTileRgb({
    required TiledUpscaleDecodedSource source,
    required TiledUpscalePlan plan,
    required TiledUpscaleTile tile,
  }) {
    if (source.width != plan.sourceWidth ||
        source.height != plan.sourceHeight) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidSource,
        detail: 'source_plan_dimension_mismatch',
      );
    }
    return _resampleCroppedRgbaToRgb(
      cropRgba: source.rgba,
      cropWidth: source.width,
      cropX0: 0,
      cropY0: 0,
      sourceWidth: source.width,
      sourceHeight: source.height,
      opaque: source.opaque,
      scale: plan.scale,
      tileOutputX: tile.outputX,
      tileOutputY: tile.outputY,
      tileOutputWidth: tile.outputWidth,
      tileOutputHeight: tile.outputHeight,
      tileModelWidth: tile.modelWidth,
      tileModelHeight: tile.modelHeight,
    );
  }

  /// Resamples [tile] synchronously and encodes a PNG (`tile.modelWidth × tile.modelHeight`).
  static Uint8List sliceTilePng({
    required TiledUpscaleDecodedSource source,
    required TiledUpscalePlan plan,
    required TiledUpscaleTile tile,
    int zlibLevel = TiledUpscaleBandWriter.fastTileZlibLevel,
  }) {
    final rgb = sliceTileRgb(source: source, plan: plan, tile: tile);
    return TiledUpscaleBandWriter.encodeBytes(
      rgb,
      width: tile.modelWidth,
      height: tile.modelHeight,
      channels: 3,
      zlibLevel: zlibLevel,
    );
  }

  /// Crops only the minimal 4-tap source footprint for [tile] and executes
  /// Catmull-Rom resampling + PNG encoding in a background isolate.
  static Future<Uint8List> sliceTilePngAsync({
    required TiledUpscaleDecodedSource source,
    required TiledUpscalePlan plan,
    required TiledUpscaleTile tile,
    int zlibLevel = TiledUpscaleBandWriter.fastTileZlibLevel,
  }) {
    if (source.width != plan.sourceWidth ||
        source.height != plan.sourceHeight) {
      throw const TiledUpscaleException(
        TiledUpscaleException.invalidSource,
        detail: 'source_plan_dimension_mismatch',
      );
    }

    final (srcX0, srcX1) = _sourceFootprint(
      tileStart: tile.outputX,
      tileOutputLength: tile.outputWidth,
      needsPadding: tile.x.needsPadding,
      scale: plan.scale,
      sourceLength: source.width,
    );
    final (srcY0, srcY1) = _sourceFootprint(
      tileStart: tile.outputY,
      tileOutputLength: tile.outputHeight,
      needsPadding: tile.y.needsPadding,
      scale: plan.scale,
      sourceLength: source.height,
    );

    final cropWidth = srcX1 - srcX0 + 1;
    final cropHeight = srcY1 - srcY0 + 1;
    final cropRgba = Uint8List(cropWidth * cropHeight * 4);
    final srcRowBytes = source.width * 4;
    final cropRowBytes = cropWidth * 4;
    for (var y = 0; y < cropHeight; y++) {
      final srcOffset = (srcY0 + y) * srcRowBytes + srcX0 * 4;
      cropRgba.setRange(
        y * cropRowBytes,
        (y + 1) * cropRowBytes,
        source.rgba,
        srcOffset,
      );
    }

    final job = _TileSliceJob(
      cropRgba: cropRgba,
      cropWidth: cropWidth,
      cropX0: srcX0,
      cropY0: srcY0,
      sourceWidth: source.width,
      sourceHeight: source.height,
      opaque: source.opaque,
      scale: plan.scale,
      tileOutputX: tile.outputX,
      tileOutputY: tile.outputY,
      tileOutputWidth: tile.outputWidth,
      tileOutputHeight: tile.outputHeight,
      tileModelWidth: tile.modelWidth,
      tileModelHeight: tile.modelHeight,
      zlibLevel: zlibLevel,
    );
    return ComputeGate().runCompute(
      _runTileSliceJob,
      job,
      debugLabel: 'tiled-upscale-slice',
    );
  }

  static (int, int) _sourceFootprint({
    required int tileStart,
    required int tileOutputLength,
    required bool needsPadding,
    required int scale,
    required int sourceLength,
  }) {
    if (needsPadding) {
      return (0, sourceLength - 1);
    }
    final minSx = (tileStart + 0.5) / scale - 0.5;
    final maxSx = (tileStart + tileOutputLength - 1 + 0.5) / scale - 0.5;
    final minTap = (minSx.floor() - 1).clamp(0, sourceLength - 1);
    final maxTap = (maxSx.floor() + 2).clamp(0, sourceLength - 1);
    return (minTap, maxTap);
  }
}

final class _TileSliceJob {
  const _TileSliceJob({
    required this.cropRgba,
    required this.cropWidth,
    required this.cropX0,
    required this.cropY0,
    required this.sourceWidth,
    required this.sourceHeight,
    required this.opaque,
    required this.scale,
    required this.tileOutputX,
    required this.tileOutputY,
    required this.tileOutputWidth,
    required this.tileOutputHeight,
    required this.tileModelWidth,
    required this.tileModelHeight,
    required this.zlibLevel,
  });

  final Uint8List cropRgba;
  final int cropWidth;
  final int cropX0;
  final int cropY0;
  final int sourceWidth;
  final int sourceHeight;
  final bool opaque;
  final int scale;
  final int tileOutputX;
  final int tileOutputY;
  final int tileOutputWidth;
  final int tileOutputHeight;
  final int tileModelWidth;
  final int tileModelHeight;
  final int zlibLevel;
}

Uint8List _runTileSliceJob(_TileSliceJob job) {
  final rgb = _resampleCroppedRgbaToRgb(
    cropRgba: job.cropRgba,
    cropWidth: job.cropWidth,
    cropX0: job.cropX0,
    cropY0: job.cropY0,
    sourceWidth: job.sourceWidth,
    sourceHeight: job.sourceHeight,
    opaque: job.opaque,
    scale: job.scale,
    tileOutputX: job.tileOutputX,
    tileOutputY: job.tileOutputY,
    tileOutputWidth: job.tileOutputWidth,
    tileOutputHeight: job.tileOutputHeight,
    tileModelWidth: job.tileModelWidth,
    tileModelHeight: job.tileModelHeight,
  );
  return TiledUpscaleBandWriter.encodeBytes(
    rgb,
    width: job.tileModelWidth,
    height: job.tileModelHeight,
    channels: 3,
    zlibLevel: job.zlibLevel,
  );
}

final class _CubicAxisTable {
  _CubicAxisTable({
    required int modelLength,
    required int outputStart,
    required int outputLength,
    required int scale,
    required int sourceLength,
    required int cropStart,
  }) : indices = Int32List(modelLength * 4),
       weights = Float32List(modelLength * 4) {
    const a = TiledUpscaleResampler._catmullRomA;
    final maxSrc = sourceLength - 1;
    for (var i = 0; i < modelLength; i++) {
      final reflected = reflect101(i, outputLength);
      final globalPos = outputStart + reflected;
      final sx = (globalPos + 0.5) / scale - 0.5;
      final base = sx.floor();
      final t = sx - base;
      final u = 1.0 - t;
      final j = i * 4;
      for (var k = 0; k < 4; k++) {
        indices[j + k] = (base + k - 1).clamp(0, maxSrc) - cropStart;
      }
      weights[j] = a * t * u * u;
      weights[j + 1] = 1.0 + t * t * ((a + 2.0) * t - a - 3.0);
      weights[j + 2] = 1.0 + u * u * ((a + 2.0) * u - a - 3.0);
      weights[j + 3] = a * u * t * t;
    }
  }

  final Int32List indices;
  final Float32List weights;
}

Uint8List _resampleCroppedRgbaToRgb({
  required Uint8List cropRgba,
  required int cropWidth,
  required int cropX0,
  required int cropY0,
  required int sourceWidth,
  required int sourceHeight,
  required bool opaque,
  required int scale,
  required int tileOutputX,
  required int tileOutputY,
  required int tileOutputWidth,
  required int tileOutputHeight,
  required int tileModelWidth,
  required int tileModelHeight,
}) {
  final xAxis = _CubicAxisTable(
    modelLength: tileModelWidth,
    outputStart: tileOutputX,
    outputLength: tileOutputWidth,
    scale: scale,
    sourceLength: sourceWidth,
    cropStart: cropX0,
  );
  final yAxis = _CubicAxisTable(
    modelLength: tileModelHeight,
    outputStart: tileOutputY,
    outputLength: tileOutputHeight,
    scale: scale,
    sourceLength: sourceHeight,
    cropStart: cropY0,
  );

  final workChannels = opaque ? 3 : 4;
  final cache = List<Float32List>.generate(
    4,
    (_) => Float32List(tileModelWidth * workChannels),
    growable: false,
  );
  final cacheKeys = List<int>.filled(4, -1);

  Float32List horizontalLine(int localSy) {
    final slot = localSy & 3;
    final line = cache[slot];
    if (cacheKeys[slot] == localSy) return line;
    cacheKeys[slot] = localSy;

    final rowOffset = localSy * cropWidth * 4;
    final xIndices = xAxis.indices;
    final xWeights = xAxis.weights;

    if (opaque) {
      for (var lx = 0, j = 0, dest = 0; lx < tileModelWidth; lx++, j += 4, dest += 3) {
        final p0 = rowOffset + xIndices[j] * 4;
        final p1 = rowOffset + xIndices[j + 1] * 4;
        final p2 = rowOffset + xIndices[j + 2] * 4;
        final p3 = rowOffset + xIndices[j + 3] * 4;
        final w0 = xWeights[j];
        final w1 = xWeights[j + 1];
        final w2 = xWeights[j + 2];
        final w3 = xWeights[j + 3];
        line[dest] =
            cropRgba[p0] * w0 +
            cropRgba[p1] * w1 +
            cropRgba[p2] * w2 +
            cropRgba[p3] * w3;
        line[dest + 1] =
            cropRgba[p0 + 1] * w0 +
            cropRgba[p1 + 1] * w1 +
            cropRgba[p2 + 1] * w2 +
            cropRgba[p3 + 1] * w3;
        line[dest + 2] =
            cropRgba[p0 + 2] * w0 +
            cropRgba[p1 + 2] * w1 +
            cropRgba[p2 + 2] * w2 +
            cropRgba[p3 + 2] * w3;
      }
    } else {
      for (var lx = 0, j = 0, dest = 0; lx < tileModelWidth; lx++, j += 4, dest += 4) {
        var r = 0.0;
        var g = 0.0;
        var b = 0.0;
        var alpha = 0.0;
        for (var k = 0; k < 4; k++) {
          final pos = rowOffset + xIndices[j + k] * 4;
          final aVal = cropRgba[pos + 3];
          final w = xWeights[j + k] * aVal;
          r += cropRgba[pos] * w;
          g += cropRgba[pos + 1] * w;
          b += cropRgba[pos + 2] * w;
          alpha += w;
        }
        line[dest] = r;
        line[dest + 1] = g;
        line[dest + 2] = b;
        line[dest + 3] = alpha;
      }
    }
    return line;
  }

  final output = Uint8List(tileModelWidth * tileModelHeight * 3);
  final yIndices = yAxis.indices;
  final yWeights = yAxis.weights;

  for (var ly = 0; ly < tileModelHeight; ly++) {
    final j = ly * 4;
    final l0 = horizontalLine(yIndices[j]);
    final l1 = horizontalLine(yIndices[j + 1]);
    final l2 = horizontalLine(yIndices[j + 2]);
    final l3 = horizontalLine(yIndices[j + 3]);
    final w0 = yWeights[j];
    final w1 = yWeights[j + 1];
    final w2 = yWeights[j + 2];
    final w3 = yWeights[j + 3];
    final outRow = ly * tileModelWidth * 3;

    if (opaque) {
      for (var lx = 0, src = 0, dst = outRow; lx < tileModelWidth; lx++, src += 3, dst += 3) {
        output[dst] =
            (l0[src] * w0 + l1[src] * w1 + l2[src] * w2 + l3[src] * w3)
                .round()
                .clamp(0, 255);
        output[dst + 1] =
            (l0[src + 1] * w0 +
                    l1[src + 1] * w1 +
                    l2[src + 1] * w2 +
                    l3[src + 1] * w3)
                .round()
                .clamp(0, 255);
        output[dst + 2] =
            (l0[src + 2] * w0 +
                    l1[src + 2] * w1 +
                    l2[src + 2] * w2 +
                    l3[src + 2] * w3)
                .round()
                .clamp(0, 255);
      }
    } else {
      for (var lx = 0, src = 0, dst = outRow; lx < tileModelWidth; lx++, src += 4, dst += 3) {
        final alpha =
            l0[src + 3] * w0 +
            l1[src + 3] * w1 +
            l2[src + 3] * w2 +
            l3[src + 3] * w3;
        if (alpha <= 1e-3) {
          output[dst] = 0;
          output[dst + 1] = 0;
          output[dst + 2] = 0;
          continue;
        }
        final invAlpha = 1.0 / math.max(alpha, 1e-3);
        final r =
            (l0[src] * w0 + l1[src] * w1 + l2[src] * w2 + l3[src] * w3) *
            invAlpha;
        final g =
            (l0[src + 1] * w0 +
                l1[src + 1] * w1 +
                l2[src + 1] * w2 +
                l3[src + 1] * w3) *
            invAlpha;
        final b =
            (l0[src + 2] * w0 +
                l1[src + 2] * w1 +
                l2[src + 2] * w2 +
                l3[src + 2] * w3) *
            invAlpha;
        output[dst] = r.round().clamp(0, 255);
        output[dst + 1] = g.round().clamp(0, 255);
        output[dst + 2] = b.round().clamp(0, 255);
      }
    }
  }

  return output;
}
