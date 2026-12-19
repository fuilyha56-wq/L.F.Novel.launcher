import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_band_writer.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_plan.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_resampler.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_stitcher.dart';

/// Generates a smooth continuous RGB canvas with subtle 2D gradient & wave
/// texture so any seam step spike or VAE rim artifact stands out sharply.
Uint8List _generateSmoothCanvas(int width, int height) {
  final rgb = Uint8List(width * height * 3);
  for (var y = 0; y < height; y++) {
    final fy = y / math.max(1, height - 1);
    for (var x = 0; x < width; x++) {
      final fx = x / math.max(1, width - 1);
      final pos = (y * width + x) * 3;
      final r = 70.0 + 110.0 * fx + 18.0 * math.sin(fy * math.pi * 2.0);
      final g = 80.0 + 95.0 * fy + 16.0 * math.cos(fx * math.pi * 2.0);
      final b = 100.0 + 80.0 * (0.5 * fx + 0.5 * fy);
      rgb[pos] = r.round().clamp(0, 255);
      rgb[pos + 1] = g.round().clamp(0, 255);
      rgb[pos + 2] = b.round().clamp(0, 255);
    }
  }
  return rgb;
}

/// Extracts a tile from [canvas], optionally applying per-tile luminance/color
/// shifts and heavy noisy VAE border artifacts on every interior edge.
Uint8List _extractPerturbedTile({
  required Uint8List canvas,
  required int canvasWidth,
  required TiledUpscaleTile tile,
  int shiftR = 0,
  int shiftG = 0,
  int shiftB = 0,
  bool injectVaeRimArtifacts = false,
}) {
  final w = tile.modelWidth;
  final h = tile.modelHeight;
  final out = Uint8List(w * h * 3);

  for (var ly = 0; ly < h; ly++) {
    final cy = tile.outputY + reflect101(ly, tile.outputHeight);
    for (var lx = 0; lx < w; lx++) {
      final cx = tile.outputX + reflect101(lx, tile.outputWidth);
      final srcPos = (cy * canvasWidth + cx) * 3;
      final dstPos = (ly * w + lx) * 3;

      var r = canvas[srcPos] + shiftR;
      var g = canvas[srcPos + 1] + shiftG;
      var b = canvas[srcPos + 2] + shiftB;

      if (injectVaeRimArtifacts) {
        final onLeftRim = tile.overlapLeft > 0 && lx < 16;
        final onRightRim = tile.overlapRight > 0 && lx >= tile.outputWidth - 16;
        final onTopRim = tile.overlapTop > 0 && ly < 16;
        final onBottomRim =
            tile.overlapBottom > 0 && ly >= tile.outputHeight - 16;
        if (onLeftRim || onRightRim || onTopRim || onBottomRim) {
          final sign = ((lx + ly) & 1) == 0 ? 1 : -1;
          r += sign * 75;
          g -= sign * 65;
          b += sign * 80;
        }
      }

      out[dstPos] = r.clamp(0, 255);
      out[dstPos + 1] = g.clamp(0, 255);
      out[dstPos + 2] = b.clamp(0, 255);
    }
  }
  return out;
}

/// Computes the maximum 1-pixel horizontal and vertical luminance step across
/// the entire decoded image.
double _maxAdjacentLuminanceStep(img.Image image) {
  double luma(int x, int y) {
    final p = image.getPixel(x, y);
    return 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
  }

  var maxStep = 0.0;
  for (var y = 0; y < image.height; y++) {
    for (var x = 0; x < image.width; x++) {
      final cur = luma(x, y);
      if (x + 1 < image.width) {
        final step = (cur - luma(x + 1, y)).abs();
        if (step > maxStep) maxStep = step;
      }
      if (y + 1 < image.height) {
        final step = (cur - luma(x, y + 1)).abs();
        if (step > maxStep) maxStep = step;
      }
    }
  }
  return maxStep;
}

void main() {
  group('TiledUpscaleStitcher quantitative seam & round-trip verification', () {
    test('buildAxisWeights discards 16px VAE rim and forms exact partition of unity', () {
      const length = 1024;
      const overlap = 512;
      final wLeftTile = TiledUpscaleStitcher.buildAxisWeights(
        length,
        0,
        overlap,
      );
      final wRightTile = TiledUpscaleStitcher.buildAxisWeights(
        length,
        overlap,
        0,
      );

      // Outer rims of interior boundary are strictly zeroed.
      for (var i = 0; i < 16; i++) {
        expect(wRightTile[i], 0.0);
        expect(wLeftTile[length - 1 - i], 0.0);
      }
      // Overlap sum across all 512 overlap positions equals 1.0 to float precision.
      for (var lxRight = 0; lxRight < overlap; lxRight++) {
        final lxLeft = (length - overlap) + lxRight;
        expect(wLeftTile[lxLeft] + wRightTile[lxRight], closeTo(1.0, 1e-5));
      }
    });

    test('2x2 grid with +-15 color/exposure shifts and 16px noisy VAE rims produces smooth seam-free PNG', () {
      // 2x2 grid: 1600x1600 with 1024px tiles -> 448px overlap on both axes.
      final plan = TiledUpscalePlan.create(
        sourceWidth: 800,
        sourceHeight: 800,
        scale: 2,
      );
      expect(plan.columns, 2);
      expect(plan.rows, 2);

      final groundTruth = _generateSmoothCanvas(
        plan.outputWidth,
        plan.outputHeight,
      );
      const shifts = <(int, int, int)>[
        (0, 0, 0),
        (15, 11, -12),
        (-14, -9, 13),
        (12, -13, 15),
      ];

      final tempDir = Directory.systemTemp.createTempSync('tiled_stitch_2x2_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final outFile = File('${tempDir.path}/stitched_2x2.png');

      TiledUpscaleStitcher.stitchRgbTilesToFile(
        plan: plan,
        outputFile: outFile,
        loadTilePixels: (tile) {
          final (sr, sg, sb) = shifts[tile.index];
          return _extractPerturbedTile(
            canvas: groundTruth,
            canvasWidth: plan.outputWidth,
            tile: tile,
            shiftR: sr,
            shiftG: sg,
            shiftB: sb,
            injectVaeRimArtifacts: true,
          );
        },
      );

      final decoded = img.decodePng(outFile.readAsBytesSync());
      expect(decoded, isNotNull);
      expect(decoded!.width, 1600);
      expect(decoded.height, 1600);

      final maxStep = _maxAdjacentLuminanceStep(decoded);
      // Without VAE-rim discard maxStep exceeds 70; without feathering/YCbCr
      // alignment maxStep exceeds 14. Smooth 2-stage stitching keeps it tiny.
      expect(maxStep, lessThan(3.0));
    });

    test('3x3 grid (1024x1024 @ 2x = 2048x2048) with +-15 shifts and 16px VAE rims is seam-free', () {
      final plan = TiledUpscalePlan.create(
        sourceWidth: 1024,
        sourceHeight: 1024,
        scale: 2,
      );
      expect(plan.columns, 3);
      expect(plan.rows, 3);

      final groundTruth = _generateSmoothCanvas(
        plan.outputWidth,
        plan.outputHeight,
      );
      const shifts = <(int, int, int)>[
        (0, 0, 0),
        (14, 10, -11),
        (-13, 12, 9),
        (-12, -14, 10),
        (15, -10, -15),
        (-11, 13, -12),
        (10, -15, 14),
        (-15, 11, 13),
        (13, 14, -10),
      ];

      final tempDir = Directory.systemTemp.createTempSync('tiled_stitch_3x3_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final outFile = File('${tempDir.path}/stitched_3x3.png');

      TiledUpscaleStitcher.stitchRgbTilesToFile(
        plan: plan,
        outputFile: outFile,
        loadTilePixels: (tile) {
          final (sr, sg, sb) = shifts[tile.index];
          return _extractPerturbedTile(
            canvas: groundTruth,
            canvasWidth: plan.outputWidth,
            tile: tile,
            shiftR: sr,
            shiftG: sg,
            shiftB: sb,
            injectVaeRimArtifacts: true,
          );
        },
      );

      final decoded = img.decodePng(outFile.readAsBytesSync());
      expect(decoded, isNotNull);
      expect(decoded!.width, 2048);
      expect(decoded.height, 2048);

      final maxStep = _maxAdjacentLuminanceStep(decoded);
      expect(maxStep, lessThan(3.5));
    });

    test('identical overlapping tiles round-trip losslessly (zero pixel error)', () {
      // Custom small maxTileEdge to test fast multi-tile + 3-way overlap too.
      final plan = TiledUpscalePlan.create(
        sourceWidth: 240,
        sourceHeight: 240,
        scale: 2,
        maxTileEdge: 256,
        minOverlap: 64,
      );
      expect(plan.columns, 3);
      expect(plan.rows, 3);

      final groundTruth = _generateSmoothCanvas(
        plan.outputWidth,
        plan.outputHeight,
      );

      final stitched = TiledUpscaleStitcher.stitchRgbTilesToBuffer(
        plan: plan,
        loadTilePixels: (tile) => _extractPerturbedTile(
          canvas: groundTruth,
          canvasWidth: plan.outputWidth,
          tile: tile,
        ),
      );

      expect(stitched.length, groundTruth.length);
      var maxDiff = 0;
      for (var i = 0; i < groundTruth.length; i++) {
        final d = (stitched[i] - groundTruth[i]).abs();
        if (d > maxDiff) maxDiff = d;
      }
      expect(maxDiff, 0);
    });

    test('padded single tile crops cleanly back to exact outputWidth x outputHeight', () {
      final plan = TiledUpscalePlan.create(
        sourceWidth: 100,
        sourceHeight: 75,
        scale: 2,
      );
      expect(plan.tileCount, 1);
      expect(plan.tileAt(0).modelWidth, 256);
      expect(plan.tileAt(0).modelHeight, 192);

      final groundTruth = _generateSmoothCanvas(
        plan.outputWidth,
        plan.outputHeight,
      );
      final paddedTile = _extractPerturbedTile(
        canvas: groundTruth,
        canvasWidth: plan.outputWidth,
        tile: plan.tileAt(0),
      );

      final tempDir = Directory.systemTemp.createTempSync('tiled_stitch_1x1_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final outFile = File('${tempDir.path}/stitched_1x1.png');

      TiledUpscaleStitcher.stitchRgbTilesToFile(
        plan: plan,
        outputFile: outFile,
        loadTilePixels: (_) => paddedTile,
      );

      final decoded = img.decodePng(outFile.readAsBytesSync());
      expect(decoded, isNotNull);
      expect(decoded!.width, 200);
      expect(decoded.height, 150);

      for (var y = 0; y < 150; y++) {
        for (var x = 0; x < 200; x++) {
          final p = decoded.getPixel(x, y);
          final pos = (y * 200 + x) * 3;
          expect(p.r.toInt(), groundTruth[pos]);
          expect(p.g.toInt(), groundTruth[pos + 1]);
          expect(p.b.toInt(), groundTruth[pos + 2]);
        }
      }
    });

    test('TiledUpscaleResampler produces bit-identical overlap pixels with zero sub-pixel drift', () async {
      final srcImage = img.Image(width: 240, height: 180, numChannels: 4);
      for (var y = 0; y < srcImage.height; y++) {
        for (var x = 0; x < srcImage.width; x++) {
          srcImage.setPixelRgba(
            x,
            y,
            (x * 7 + y * 3) & 0xff,
            (x * 5 + y * 11) & 0xff,
            (x * 13 + y * 2) & 0xff,
            255,
          );
        }
      }
      final srcPng = TiledUpscaleBandWriter.encodeBytes(
        Uint8List.fromList(srcImage.getBytes(order: img.ChannelOrder.rgba)),
        width: srcImage.width,
        height: srcImage.height,
        channels: 4,
      );

      final decodedSource = TiledUpscaleDecodedSource.decodeSync(srcPng);
      final plan = TiledUpscalePlan.create(
        sourceWidth: 240,
        sourceHeight: 180,
        scale: 2,
        maxTileEdge: 256,
        minOverlap: 64,
      );

      final tile0 = plan.tileAtGrid(0, 0);
      final tile1 = plan.tileAtGrid(0, 1);
      final rgb0 = TiledUpscaleResampler.sliceTileRgb(
        source: decodedSource,
        plan: plan,
        tile: tile0,
      );
      final rgb1 = TiledUpscaleResampler.sliceTileRgb(
        source: decodedSource,
        plan: plan,
        tile: tile1,
      );

      // Compare every overlapping global pixel between tile 0 and tile 1.
      final overlapStart = tile1.outputX;
      final overlapEnd = tile0.outputRight;
      expect(overlapEnd - overlapStart, greaterThanOrEqualTo(64));

      for (var y = 0; y < tile0.outputHeight; y++) {
        for (var gx = overlapStart; gx < overlapEnd; gx++) {
          final lx0 = gx - tile0.outputX;
          final lx1 = gx - tile1.outputX;
          final p0 = (y * tile0.modelWidth + lx0) * 3;
          final p1 = (y * tile1.modelWidth + lx1) * 3;
          expect(rgb0[p0], rgb1[p1]);
          expect(rgb0[p0 + 1], rgb1[p1 + 1]);
          expect(rgb0[p0 + 2], rgb1[p1 + 2]);
        }
      }

      // Async isolate path matches sync path bit-for-bit.
      final asyncPng = await TiledUpscaleResampler.sliceTilePngAsync(
        source: decodedSource,
        plan: plan,
        tile: tile1,
      );
      final syncPng = TiledUpscaleResampler.sliceTilePng(
        source: decodedSource,
        plan: plan,
        tile: tile1,
      );
      expect(asyncPng, orderedEquals(syncPng));
    });
  });
}
