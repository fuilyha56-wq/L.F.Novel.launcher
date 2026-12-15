import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../../core/lfn/tile_layout_v2.dart';
import 'local_redraw_renderer.dart';
import 'local_tile_band.dart';
import 'local_tile_diffusion.dart';
import 'local_tile_onnx.dart';

/// All sampling uses global pixel centres. Neighbouring tiles read the same
/// source pixels at their edges; no independent tile scaling or edge padding
/// is applied at internal grid boundaries.
Future<void> renderLocalTiles({
  required img.Image image,
  required TileLayoutV2 layout,
  required double strength,
  required LocalTileOnnx? model,
  required LocalTileDiffusion? redraw,
  required File scratch,
  required void Function(Uint8List row) writeRow,
  required void Function(int completed) onTile,
  required Future<void> Function() checkpoint,
}) async {
  if (!strength.isFinite || strength < 0 || strength > 1) {
    throw RangeError.value(
      strength,
      'strength',
      'Expected a value from 0 to 1',
    );
  }
  final scale = layout.scale;
  if (!image.isValid ||
      layout.outputWidth != image.width * scale ||
      layout.outputHeight != image.height * scale) {
    throw ArgumentError('Image dimensions do not match the tile layout');
  }
  // Borrow the decoded RGBA buffer; convert only non-RGBA8 inputs.
  final rgba =
      image.format == img.Format.uint8 &&
          image.numChannels == 4 &&
          !image.hasPalette
      ? image
      : image.convert(
          format: img.Format.uint8,
          numChannels: 4,
          noAnimation: true,
        );
  final src = rgba.toUint8List();
  final width = layout.outputWidth;
  if (redraw != null) {
    final opacity = _CubicRows(
      src,
      image.width,
      image.height,
      layout,
      0,
      colors: false,
      opaque: false,
    );
    await renderRedrawTiles(
      model: redraw,
      layout: layout,
      source: src,
      strength: strength,
      scratch: scratch,
      alpha: opacity.render,
      writeRow: writeRow,
      onTile: onTile,
      checkpoint: checkpoint,
    );
    return;
  }
  final network = model == null || strength == 0
      ? null
      : _NetworkTiles(model, image.width, image.height, src, scale, scratch);
  final opaque = await _isOpaque(src, checkpoint);
  final colors = network == null || strength < 1;
  final resize = colors || !opaque
      ? _CubicRows(
          src,
          image.width,
          image.height,
          layout,
          network == null ? strength : 0,
          colors: colors,
          opaque: opaque,
        )
      : null;
  final row = Uint8List(width * 4);
  if (opaque) {
    for (var p = 3; p < row.length; p += 4) {
      row[p] = 255;
    }
  }
  // Retain one row of native model outputs, without an enlarged RGB strip.
  // Splitting a model core into smaller bands repeats inference and changes
  // the context at every band boundary on very wide images.
  final band = network?.core ?? 1;
  final count = layout.count;
  var completed = 0;
  try {
    for (var top = 0; top < image.height; top += band) {
      final rows = math.min(band, image.height - top);
      if (network != null) {
        for (var left = 0; left < image.width; left += network.core) {
          await checkpoint();
          network.fill(left, top);
        }
      }
      for (var dy = 0; dy < rows * scale; dy++) {
        final y = top * scale + dy;
        if (y % 16 == 0) await checkpoint();
        resize?.render(y, row);
        network?.render(dy, row, strength);
        writeRow(row);
        // Progress is measured by completed output area in logical tile units;
        // physical inference windows may be smaller than the preview grid.
        final done = (y + 1) * count ~/ layout.outputHeight;
        if (done != completed) onTile(completed = done);
      }
    }
  } finally {
    network?.close();
  }
}

Future<bool> _isOpaque(
  Uint8List source,
  Future<void> Function() checkpoint,
) async {
  for (var start = 0; start < source.length; start += 1 << 20) {
    await checkpoint();
    final end = math.min(start + (1 << 20), source.length);
    for (var i = start + 3; i < end; i += 4) {
      if (source[i] != 255) return false;
    }
  }
  return true;
}

/// Four-tap Keys cubic kernel, with a controllable sharpening lobe. Use the
/// same weights on premultiplied colour and alpha to avoid dark fringes.
final class _Axis {
  _Axis(int length, int scale, double detail)
    : indices = Int32List(length * scale * 4),
      weights = Float32List(length * scale * 4) {
    final a = -0.5 - detail * 0.5;
    for (var i = 0; i < length * scale; i++) {
      final x = (i + 0.5) / scale - 0.5;
      final base = x.floor();
      final t = x - base;
      final u = 1 - t;
      final j = 4 * i;
      for (var k = 0; k < 4; k++) {
        indices[j + k] = (base + k - 1).clamp(0, length - 1);
      }
      weights[j] = a * t * u * u;
      weights[j + 1] = 1 + t * t * ((a + 2) * t - a - 3);
      weights[j + 2] = 1 + u * u * ((a + 2) * u - a - 3);
      weights[j + 3] = a * u * t * t;
    }
  }
  final Int32List indices;
  final Float32List weights;
}

final class _CubicRows {
  _CubicRows(
    this.source,
    this.width,
    int height,
    TileLayoutV2 layout,
    double detail, {
    required this.colors,
    required this.opaque,
  }) : x = _Axis(width, layout.scale, detail),
       y = _Axis(height, layout.scale, detail),
       channels = colors ? (opaque ? 3 : 4) : 1,
       cache = List.generate(
         4,
         (_) =>
             Float32List(layout.outputWidth * (colors ? (opaque ? 3 : 4) : 1)),
       );

  final Uint8List source;
  final int width;
  final _Axis x, y;
  final bool colors, opaque;
  final int channels;
  final List<Float32List> cache;
  final _keys = List.filled(4, -1);

  Float32List _line(int sy) {
    final slot = sy % 4;
    final result = cache[slot];
    if (_keys[slot] == sy) return result;
    _keys[slot] = sy;
    final start = sy * width * 4;
    for (var j = 0, dest = 0; j < x.indices.length; j += 4, dest += channels) {
      if (!colors) {
        var alpha = 0.0;
        for (var i = j; i < j + 4; i++) {
          alpha += x.weights[i] * source[start + x.indices[i] * 4 + 3];
        }
        result[dest] = alpha;
      } else {
        var r = 0.0, g = 0.0, b = 0.0, alpha = 0.0;
        for (var i = j; i < j + 4; i++) {
          final pos = start + x.indices[i] * 4;
          final w = x.weights[i] * (opaque ? 1 : source[pos + 3]);
          r += source[pos] * w;
          g += source[pos + 1] * w;
          b += source[pos + 2] * w;
          alpha += w;
        }
        result[dest] = r;
        result[dest + 1] = g;
        result[dest + 2] = b;
        if (!opaque) result[dest + 3] = alpha;
      }
    }
    return result;
  }

  void render(int row, Uint8List out) {
    final j = row * 4;
    final a = _line(y.indices[j]);
    final b = _line(y.indices[j + 1]);
    final c = _line(y.indices[j + 2]);
    final d = _line(y.indices[j + 3]);
    final wa = y.weights[j], wb = y.weights[j + 1];
    final wc = y.weights[j + 2], wd = y.weights[j + 3];
    for (var p = 0, offset = 0; p < out.length; p += 4, offset += channels) {
      final i = colors ? offset + 3 : offset;
      final alpha = opaque
          ? 255.0
          : a[i] * wa + b[i] * wb + c[i] * wc + d[i] * wd;
      out[p + 3] = alpha.round().clamp(0, 255);
      if (out[p + 3] == 0) {
        out[p] = out[p + 1] = out[p + 2] = 0;
        continue;
      }
      if (!colors) continue;
      for (var channel = 0; channel < 3; channel++) {
        final k = offset + channel;
        final value = a[k] * wa + b[k] * wb + c[k] * wc + d[k] * wd;
        out[p + channel] = (opaque ? value : value / alpha).round().clamp(
          0,
          255,
        );
      }
    }
  }
}

/// Feed a halo on all four sides to the model, then copy only its centre to
/// the scanline. The final partial row/column never changes the sampling phase.
final class _NetworkTiles {
  _NetworkTiles(
    this.model,
    this.width,
    this.height,
    this.source,
    this.scale,
    this.scratch,
  ) : halo = math.min(24, model.edge ~/ 8),
      input = img.Image(width: model.edge, height: model.edge, numChannels: 4) {
    _inputBytes = input.toUint8List();
  }

  final LocalTileOnnx model;
  final int width, height, scale, halo;
  final Uint8List source;
  final img.Image input;
  late final Uint8List _inputBytes;
  final File scratch;
  LocalTileBand? _band;
  int _side = 0;
  int _factor = 0;
  late final Int32List _positions;
  late final Float64List _weights;
  int get core => model.edge - 2 * halo;

  void fill(int left, int top) {
    final edge = model.edge;
    final bytes = _inputBytes;
    final start = left - halo;
    final first = math.max(0, -start);
    final end = math.min(edge, width - start);
    for (var j = 0; j < edge; j++) {
      final sy = (top + j - halo).clamp(0, height - 1);
      final dest = j * edge * 4;
      final sourceRow = sy * width * 4;
      bytes.setRange(
        dest + first * 4,
        dest + end * 4,
        source,
        sourceRow + (start + first) * 4,
      );
      for (var i = 0; i < first; i++) {
        bytes.setRange(dest + i * 4, dest + i * 4 + 4, source, sourceRow);
      }
      for (var i = end; i < edge; i++) {
        bytes.setRange(
          dest + i * 4,
          dest + i * 4 + 4,
          source,
          sourceRow + (width - 1) * 4,
        );
      }
    }
    final output = model.predict(input);
    _acceptOutput(output);
    _band!.put(left ~/ core, output.toUint8List());
  }

  void close() => _band?.close();

  void _acceptOutput(img.Image output) {
    final edge = model.edge;
    if (output.width != output.height ||
        output.width % edge != 0 ||
        output.width < edge ||
        output.hasPalette ||
        output.format != img.Format.uint8 ||
        output.numChannels != 3 ||
        (_side != 0 && output.width != _side)) {
      throw const FormatException('Expected a constant-scale RGB8 ONNX output');
    }
    if (_side == 0) {
      _side = output.width;
      _factor = _side ~/ edge;
      _band = LocalTileBand((width - 1) ~/ core + 1, _side, scratch);
      if (_factor != scale) {
        _positions = Int32List(core * scale);
        _weights = Float64List(core * scale);
        for (var i = 0; i < _positions.length; i++) {
          final x = _factor * halo + (i + 0.5) * _factor / scale - 0.5;
          _positions[i] = x.floor();
          _weights[i] = x - _positions[i];
        }
      }
    }
  }

  void render(int row, Uint8List out, double strength) {
    final stride = _side * 3;
    final direct = _factor == scale;
    final tiles = _band!;
    final sy = tiles.loadRow(
      direct ? _factor * halo + row : _positions[row],
      interpolate: !direct,
    );
    final ty = direct ? 0.0 : _weights[row];
    for (var tile = 0; tile < tiles.length; tile++) {
      final rgb = tiles[tile];
      final left = tile * core;
      final length = math.min(core, width - left) * scale;
      var dest = left * scale * 4;
      for (var i = 0; i < length; i++, dest += 4) {
        if (out[dest + 3] == 0) continue;
        final sx = direct ? _factor * halo + i : _positions[i];
        final base = sy * stride + sx * 3;
        if (direct && strength == 1) {
          out[dest] = rgb[base];
          out[dest + 1] = rgb[base + 1];
          out[dest + 2] = rgb[base + 2];
          continue;
        }
        final tx = direct ? 0.0 : _weights[i];
        for (var c = 0; c < 3; c++) {
          final k = base + c;
          final double value;
          if (direct) {
            value = rgb[k].toDouble();
          } else {
            final upper = rgb[k] + (rgb[k + 3] - rgb[k]) * tx;
            final lower =
                rgb[k + stride] + (rgb[k + stride + 3] - rgb[k + stride]) * tx;
            value = upper + (lower - upper) * ty;
          }
          out[dest + c] =
              (strength == 1
                      ? value
                      : out[dest + c] + (value - out[dest + c]) * strength)
                  .round()
                  .clamp(0, 255);
        }
      }
    }
  }
}
