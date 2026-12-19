import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../../core/utils/isolate_pool.dart';
import 'tiled_upscale_band_writer.dart';
import 'tiled_upscale_exception.dart';
import 'tiled_upscale_plan.dart';

/// 2-stage row-by-row seam-free tile stitcher backed by bounded Float32
/// row-strip accumulators (`<= maxTileEdge` rows resident in memory).
///
/// - **Stage 1 — Soft YCbCr Exposure & Color Alignment**:
///   Measures per-channel mean & std dev in BT.601 YCbCr across valid overlap
///   pixels (excluding both tiles' outer VAE artifact rims) and applies a
///   gently clamped affine transform (`gain ∈ [0.92, 1.08]`,
///   `bias ∈ [-12, 12]`).
/// - **Stage 2 — VAE-Rim-Discarding 2D Separable Raised-Cosine (Hann) Feathering**:
///   Zeros out the outer `min(16, overlap ~/ 4)` pixels along every interior
///   boundary and ramps smoothly (`C^1`) across the interior overlap so
///   adjacent weights form a partition of unity with zero border step spikes.
final class TiledUpscaleStitcher {
  TiledUpscaleStitcher({
    required this.plan,
    required void Function(Uint8List row) writeRow,
    this.outputChannels = 3,
    this.enableColorAlignment = true,
  }) : _writeRow = writeRow,
       _stripHeight = math.min(plan.outputHeight, plan.tileEdge),
       _rowStride = plan.outputWidth * 4 {
    if (outputChannels != 3 && outputChannels != 4) {
      throw ArgumentError('outputChannels must be 3 or 4');
    }
    _strip = Float32List(_stripHeight * _rowStride);
    _outRow = Uint8List(plan.outputWidth * outputChannels);
    if (outputChannels == 4) {
      for (var i = 3; i < _outRow.length; i += 4) {
        _outRow[i] = 255;
      }
    }
  }

  static const int maxVaeRimPixels = 16;
  static const double minGain = 0.92;
  static const double maxGain = 1.08;
  static const double maxBias = 12.0;
  static const int _minColorAlignmentSamples = 16;

  final TiledUpscalePlan plan;
  final int outputChannels;
  final bool enableColorAlignment;
  final void Function(Uint8List row) _writeRow;
  final int _stripHeight;
  final int _rowStride;
  late final Float32List _strip;
  late final Uint8List _outRow;
  final Map<int, Map<int, Float64List>> _fallbackByRow =
      <int, Map<int, Float64List>>{};

  int _flushedY = 0;
  int _lastRow = -1;
  int _lastCol = -1;
  bool _finished = false;

  /// Builds the 1D VAE-rim-discarding raised-cosine feathering weights for an
  /// axis of length [tileLength] with interior overlaps [overlapBefore] and
  /// [overlapAfter].
  static Float32List buildAxisWeights(
    int tileLength,
    int overlapBefore,
    int overlapAfter,
  ) {
    final weights = Float32List(tileLength);
    final hasBefore = overlapBefore > 0;
    final hasAfter = overlapAfter > 0;
    final rimBefore = hasBefore
        ? math.min(maxVaeRimPixels, overlapBefore ~/ 4)
        : 0;
    final rimAfter = hasAfter
        ? math.min(maxVaeRimPixels, overlapAfter ~/ 4)
        : 0;
    final beforeA = rimBefore;
    final beforeB = overlapBefore - 1 - rimBefore;
    final afterA = rimAfter;
    final afterB = overlapAfter - 1 - rimAfter;

    for (var i = 0; i < tileLength; i++) {
      double wBefore = 1.0;
      if (hasBefore) {
        if (i < beforeA) {
          wBefore = 0.0;
        } else if (i <= beforeB) {
          if (beforeB <= beforeA) {
            wBefore = 0.5;
          } else {
            final t = (i - beforeA) / (beforeB - beforeA);
            wBefore = 0.5 * (1.0 - math.cos(math.pi * t));
          }
        }
      }

      double wAfter = 1.0;
      if (hasAfter) {
        final distFromEnd = tileLength - 1 - i;
        if (distFromEnd < afterA) {
          wAfter = 0.0;
        } else if (distFromEnd <= afterB) {
          if (afterB <= afterA) {
            wAfter = 0.5;
          } else {
            final t = (distFromEnd - afterA) / (afterB - afterA);
            wAfter = 0.5 * (1.0 - math.cos(math.pi * t));
          }
        }
      }

      weights[i] = (wBefore * wAfter).toDouble();
    }
    return weights;
  }

  /// Feeds one tile in strict row-major order (`row` 0..rows-1, `col` 0..cols-1).
  ///
  /// When the tile was padded to the 64px model grid (`pixelWidth > tile.outputWidth`
  /// or `pixelHeight > tile.outputHeight`), only the valid top-left
  /// `tile.outputWidth × tile.outputHeight` region is consumed.
  void addTile(
    TiledUpscaleTile tile,
    Uint8List pixels, {
    required int pixelWidth,
    required int pixelHeight,
    required int pixelChannels,
  }) {
    if (_finished) {
      throw StateError('Stitcher already finished');
    }
    if (tile.row < _lastRow ||
        (tile.row == _lastRow && tile.column <= _lastCol)) {
      throw StateError(
        'Tiles must be fed in strict row-major order '
        '(got row=${tile.row}, col=${tile.column} after '
        'row=$_lastRow, col=$_lastCol)',
      );
    }
    if (pixelChannels != 3 && pixelChannels != 4) {
      throw ArgumentError('pixelChannels must be 3 or 4');
    }
    final tileW = tile.outputWidth;
    final tileH = tile.outputHeight;
    if (pixelWidth < tileW ||
        pixelHeight < tileH ||
        pixels.length < pixelWidth * pixelHeight * pixelChannels) {
      throw const TiledUpscaleException(
        TiledUpscaleException.failed,
        detail: 'tile_dimension_mismatch',
      );
    }

    // Flush all rows strictly above this tile's top edge before reusing their
    // ring slots.
    while (_flushedY < tile.outputY) {
      _flushRow(_flushedY);
      _flushedY++;
    }

    _lastRow = tile.row;
    _lastCol = tile.column;

    final alignment = enableColorAlignment && (tile.row > 0 || tile.column > 0)
        ? _estimateYCbCrAlignment(
            tile: tile,
            pixels: pixels,
            pixelWidth: pixelWidth,
            pixelChannels: pixelChannels,
          )
        : null;

    final wx = buildAxisWeights(tileW, tile.overlapLeft, tile.overlapRight);
    final wy = buildAxisWeights(tileH, tile.overlapTop, tile.overlapBottom);
    final srcRowStride = pixelWidth * pixelChannels;

    for (var ly = 0; ly < tileH; ly++) {
      final gy = tile.outputY + ly;
      final wyVal = wy[ly];
      final ringRowBase = (gy % _stripHeight) * _rowStride;
      final srcRowBase = ly * srcRowStride;

      for (var lx = 0; lx < tileW; lx++) {
        final srcPos = srcRowBase + lx * pixelChannels;
        var r = pixels[srcPos].toDouble();
        var g = pixels[srcPos + 1].toDouble();
        var b = pixels[srcPos + 2].toDouble();

        if (alignment != null) {
          final y = 0.299 * r + 0.587 * g + 0.114 * b;
          final cb = -0.168736 * r - 0.331264 * g + 0.5 * b + 128.0;
          final cr = 0.5 * r - 0.418688 * g - 0.081312 * b + 128.0;

          final ny = y * alignment.gainY + alignment.biasY;
          final ncb = cb * alignment.gainCb + alignment.biasCb - 128.0;
          final ncr = cr * alignment.gainCr + alignment.biasCr - 128.0;

          r = (ny + 1.402 * ncr).clamp(0.0, 255.0);
          g = (ny - 0.344136 * ncb - 0.714136 * ncr).clamp(0.0, 255.0);
          b = (ny + 1.772 * ncb).clamp(0.0, 255.0);
        }

        final w = wx[lx] * wyVal;
        final gx = tile.outputX + lx;
        final dest = ringRowBase + gx * 4;
        if (w > 0.0) {
          _strip[dest] += r * w;
          _strip[dest + 1] += g * w;
          _strip[dest + 2] += b * w;
          _strip[dest + 3] += w;
        } else if (_strip[dest + 3] == 0.0) {
          final rowMap = _fallbackByRow.putIfAbsent(
            gy,
            () => <int, Float64List>{},
          );
          final entry = rowMap.putIfAbsent(gx, () => Float64List(4));
          entry[0] += r;
          entry[1] += g;
          entry[2] += b;
          entry[3] += 1.0;
        }
      }
    }
  }

  /// Flushes all remaining scanlines to [_writeRow].
  void finish() {
    if (_finished) return;
    _finished = true;
    while (_flushedY < plan.outputHeight) {
      _flushRow(_flushedY);
      _flushedY++;
    }
    _fallbackByRow.clear();
  }

  _YCbCrAffine? _estimateYCbCrAlignment({
    required TiledUpscaleTile tile,
    required Uint8List pixels,
    required int pixelWidth,
    required int pixelChannels,
  }) {
    final tileW = tile.outputWidth;
    final tileH = tile.outputHeight;
    final rimLeft = tile.overlapLeft > 0
        ? math.min(maxVaeRimPixels, tile.overlapLeft ~/ 4)
        : 0;
    final rimRight = tile.overlapRight > 0
        ? math.min(maxVaeRimPixels, tile.overlapRight ~/ 4)
        : 0;
    final rimTop = tile.overlapTop > 0
        ? math.min(maxVaeRimPixels, tile.overlapTop ~/ 4)
        : 0;
    final rimBottom = tile.overlapBottom > 0
        ? math.min(maxVaeRimPixels, tile.overlapBottom ~/ 4)
        : 0;

    final xStart = rimLeft;
    final xEnd = tileW - rimRight;
    final yStart = rimTop;
    final yEnd = tileH - rimBottom;
    if (xEnd <= xStart || yEnd <= yStart) return null;

    var count = 0;
    var sumCY = 0.0;
    var sumCCb = 0.0;
    var sumCCr = 0.0;
    var sumCY2 = 0.0;
    var sumCCb2 = 0.0;
    var sumCCr2 = 0.0;

    var sumTY = 0.0;
    var sumTCb = 0.0;
    var sumTCr = 0.0;
    var sumTY2 = 0.0;
    var sumTCb2 = 0.0;
    var sumTCr2 = 0.0;

    final srcRowStride = pixelWidth * pixelChannels;

    for (var ly = yStart; ly < yEnd; ly++) {
      final gy = tile.outputY + ly;
      final ringRowBase = (gy % _stripHeight) * _rowStride;
      final srcRowBase = ly * srcRowStride;

      for (var lx = xStart; lx < xEnd; lx++) {
        final dest = ringRowBase + (tile.outputX + lx) * 4;
        final accumW = _strip[dest + 3];
        if (accumW <= 1e-6) continue;

        final invW = 1.0 / accumW;
        final cr = _strip[dest] * invW;
        final cg = _strip[dest + 1] * invW;
        final cbv = _strip[dest + 2] * invW;

        final cY = 0.299 * cr + 0.587 * cg + 0.114 * cbv;
        final cCb = -0.168736 * cr - 0.331264 * cg + 0.5 * cbv + 128.0;
        final cCr = 0.5 * cr - 0.418688 * cg - 0.081312 * cbv + 128.0;

        final srcPos = srcRowBase + lx * pixelChannels;
        final tr = pixels[srcPos].toDouble();
        final tg = pixels[srcPos + 1].toDouble();
        final tb = pixels[srcPos + 2].toDouble();

        final tY = 0.299 * tr + 0.587 * tg + 0.114 * tb;
        final tCb = -0.168736 * tr - 0.331264 * tg + 0.5 * tb + 128.0;
        final tCr = 0.5 * tr - 0.418688 * tg - 0.081312 * tb + 128.0;

        count++;
        sumCY += cY;
        sumCCb += cCb;
        sumCCr += cCr;
        sumCY2 += cY * cY;
        sumCCb2 += cCb * cCb;
        sumCCr2 += cCr * cCr;

        sumTY += tY;
        sumTCb += tCb;
        sumTCr += tCr;
        sumTY2 += tY * tY;
        sumTCb2 += tCb * tCb;
        sumTCr2 += tCr * tCr;
      }
    }

    if (count < _minColorAlignmentSamples) return null;

    final invN = 1.0 / count;
    final (gainY, biasY) = _channelAffine(
      sumC: sumCY,
      sumC2: sumCY2,
      sumT: sumTY,
      sumT2: sumTY2,
      invN: invN,
    );
    final (gainCb, biasCb) = _channelAffine(
      sumC: sumCCb,
      sumC2: sumCCb2,
      sumT: sumTCb,
      sumT2: sumTCb2,
      invN: invN,
    );
    final (gainCr, biasCr) = _channelAffine(
      sumC: sumCCr,
      sumC2: sumCCr2,
      sumT: sumTCr,
      sumT2: sumTCr2,
      invN: invN,
    );

    if ((gainY - 1.0).abs() < 1e-5 &&
        (gainCb - 1.0).abs() < 1e-5 &&
        (gainCr - 1.0).abs() < 1e-5 &&
        biasY.abs() < 1e-4 &&
        biasCb.abs() < 1e-4 &&
        biasCr.abs() < 1e-4) {
      return null;
    }

    return _YCbCrAffine(
      gainY: gainY,
      biasY: biasY,
      gainCb: gainCb,
      biasCb: biasCb,
      gainCr: gainCr,
      biasCr: biasCr,
    );
  }

  static (double gain, double bias) _channelAffine({
    required double sumC,
    required double sumC2,
    required double sumT,
    required double sumT2,
    required double invN,
  }) {
    final muC = sumC * invN;
    final muT = sumT * invN;
    final varC = math.max(0.0, sumC2 * invN - muC * muC);
    final varT = math.max(0.0, sumT2 * invN - muT * muT);
    final sigmaC = math.sqrt(varC);
    final sigmaT = math.sqrt(varT);

    // Avoid spurious contrast scaling on flat/near-constant overlap patches.
    final double gain;
    if (sigmaT < 1e-2 || sigmaC < 1e-2) {
      gain = 1.0;
    } else {
      gain = (sigmaC / math.max(sigmaT, 1e-3)).clamp(minGain, maxGain);
    }
    final bias = (muC - gain * muT).clamp(-maxBias, maxBias);
    return (gain, bias);
  }

  void _flushRow(int gy) {
    final ringRowBase = (gy % _stripHeight) * _rowStride;
    final fallbackRow = _fallbackByRow.remove(gy);
    final outStride = outputChannels;
    final width = plan.outputWidth;

    for (var gx = 0, src = ringRowBase, dst = 0; gx < width; gx++, src += 4, dst += outStride) {
      final w = _strip[src + 3];
      int r;
      int g;
      int b;
      if (w > 0.0) {
        final invW = 1.0 / w;
        r = (_strip[src] * invW).round().clamp(0, 255);
        g = (_strip[src + 1] * invW).round().clamp(0, 255);
        b = (_strip[src + 2] * invW).round().clamp(0, 255);
      } else {
        final fb = fallbackRow?[gx];
        if (fb != null && fb[3] > 0.0) {
          final invCount = 1.0 / fb[3];
          r = (fb[0] * invCount).round().clamp(0, 255);
          g = (fb[1] * invCount).round().clamp(0, 255);
          b = (fb[2] * invCount).round().clamp(0, 255);
        } else {
          r = 0;
          g = 0;
          b = 0;
        }
      }
      _outRow[dst] = r;
      _outRow[dst + 1] = g;
      _outRow[dst + 2] = b;

      _strip[src] = 0.0;
      _strip[src + 1] = 0.0;
      _strip[src + 2] = 0.0;
      _strip[src + 3] = 0.0;
    }

    _writeRow(_outRow);
  }

  /// Stitches on-disk tile PNG files (keyed by `tile.index`) directly into
  /// [outputPath] on a background isolate so main-isolate RAM stays flat.
  static Future<void> stitchTileFilesToFile({
    required TiledUpscalePlan plan,
    required Map<int, String> tilePaths,
    required String outputPath,
    int outputChannels = 3,
    bool enableColorAlignment = true,
    int zlibLevel = TiledUpscaleBandWriter.defaultZlibLevel,
  }) {
    final pathsSnapshot = Map<int, String>.unmodifiable(tilePaths);
    return ComputeGate().runIsolate(
      () => _stitchTileFilesSync(
        plan: plan,
        tilePaths: pathsSnapshot,
        outputPath: outputPath,
        outputChannels: outputChannels,
        enableColorAlignment: enableColorAlignment,
        zlibLevel: zlibLevel,
      ),
      debugName: 'tiled-upscale-stitch',
    );
  }

  /// Stitches in-memory RGB8 or RGBA8 tile buffers directly to a PNG [File]
  /// synchronously (useful for tests and local tools).
  static void stitchRgbTilesToFile({
    required TiledUpscalePlan plan,
    required File outputFile,
    required Uint8List Function(TiledUpscaleTile tile) loadTilePixels,
    int tileChannels = 3,
    int outputChannels = 3,
    bool enableColorAlignment = true,
    int zlibLevel = TiledUpscaleBandWriter.defaultZlibLevel,
  }) {
    final writer = TiledUpscaleBandWriter(
      outputFile,
      plan.outputWidth,
      plan.outputHeight,
      channels: outputChannels,
      zlibLevel: zlibLevel,
    );
    try {
      final stitcher = TiledUpscaleStitcher(
        plan: plan,
        writeRow: writer.writeRow,
        outputChannels: outputChannels,
        enableColorAlignment: enableColorAlignment,
      );
      for (final tile in plan.tiles) {
        final pixels = loadTilePixels(tile);
        stitcher.addTile(
          tile,
          pixels,
          pixelWidth: tile.modelWidth,
          pixelHeight: tile.modelHeight,
          pixelChannels: tileChannels,
        );
      }
      stitcher.finish();
      writer.finish();
    } catch (_) {
      writer.abort();
      rethrow;
    }
  }

  /// Stitches in-memory tile buffers into raw RGB8/RGBA8 bytes (for tests).
  static Uint8List stitchRgbTilesToBuffer({
    required TiledUpscalePlan plan,
    required Uint8List Function(TiledUpscaleTile tile) loadTilePixels,
    int tileChannels = 3,
    int outputChannels = 3,
    bool enableColorAlignment = true,
  }) {
    final rowBytes = plan.outputWidth * outputChannels;
    final out = Uint8List(rowBytes * plan.outputHeight);
    var y = 0;
    final stitcher = TiledUpscaleStitcher(
      plan: plan,
      writeRow: (row) {
        out.setRange(y * rowBytes, (y + 1) * rowBytes, row);
        y++;
      },
      outputChannels: outputChannels,
      enableColorAlignment: enableColorAlignment,
    );
    for (final tile in plan.tiles) {
      final pixels = loadTilePixels(tile);
      stitcher.addTile(
        tile,
        pixels,
        pixelWidth: tile.modelWidth,
        pixelHeight: tile.modelHeight,
        pixelChannels: tileChannels,
      );
    }
    stitcher.finish();
    return out;
  }
}

void _stitchTileFilesSync({
  required TiledUpscalePlan plan,
  required Map<int, String> tilePaths,
  required String outputPath,
  required int outputChannels,
  required bool enableColorAlignment,
  required int zlibLevel,
}) {
  final writer = TiledUpscaleBandWriter(
    File(outputPath),
    plan.outputWidth,
    plan.outputHeight,
    channels: outputChannels,
    zlibLevel: zlibLevel,
  );
  try {
    final stitcher = TiledUpscaleStitcher(
      plan: plan,
      writeRow: writer.writeRow,
      outputChannels: outputChannels,
      enableColorAlignment: enableColorAlignment,
    );
    for (final tile in plan.tiles) {
      final path = tilePaths[tile.index];
      if (path == null) {
        throw TiledUpscaleException(
          TiledUpscaleException.failed,
          detail: 'missing_tile_${tile.index}',
        );
      }
      final pngBytes = File(path).readAsBytesSync();
      final decoded = img.decodeImage(pngBytes);
      if (decoded == null || decoded.width < 1 || decoded.height < 1) {
        throw TiledUpscaleException(
          TiledUpscaleException.failed,
          detail: 'invalid_tile_image_${tile.index}',
        );
      }
      final img.Image normalized;
      final int channels;
      if (!decoded.hasPalette &&
          decoded.format == img.Format.uint8 &&
          (decoded.numChannels == 3 || decoded.numChannels == 4)) {
        normalized = decoded;
        channels = decoded.numChannels;
      } else {
        normalized = decoded.convert(
          format: img.Format.uint8,
          numChannels: 3,
          noAnimation: true,
        );
        channels = 3;
      }
      stitcher.addTile(
        tile,
        normalized.toUint8List(),
        pixelWidth: normalized.width,
        pixelHeight: normalized.height,
        pixelChannels: channels,
      );
    }
    stitcher.finish();
    writer.finish();
  } catch (_) {
    writer.abort();
    rethrow;
  }
}

final class _YCbCrAffine {
  const _YCbCrAffine({
    required this.gainY,
    required this.biasY,
    required this.gainCb,
    required this.biasCb,
    required this.gainCr,
    required this.biasCr,
  });

  final double gainY;
  final double biasY;
  final double gainCb;
  final double biasCb;
  final double gainCr;
  final double biasCr;
}
