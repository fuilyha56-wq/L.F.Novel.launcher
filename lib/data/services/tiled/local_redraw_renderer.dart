import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../../core/lfn/tile_layout_v2.dart';
import 'local_tile_band.dart';
import 'local_tile_diffusion.dart';

const _core = TileLayoutV2.redrawCore;
const _halo = TileLayoutV2.redrawHalo;
const _side = TileLayoutV2.redrawEdge;
const _fade = _halo ~/ 2;

/// Diffusion windows are aligned to the same 8-pixel latent grid. Keep 32 px
/// of context outside each blend, and cross-fade the inner 64 px in both axes.
Future<void> renderRedrawTiles({
  required LocalTileDiffusion model,
  required TileLayoutV2 layout,
  required Uint8List source,
  required double strength,
  required File scratch,
  required void Function(int y, Uint8List row) alpha,
  required void Function(Uint8List row) writeRow,
  required void Function(int completed) onTile,
  required Future<void> Function() checkpoint,
}) async {
  final width = layout.outputWidth;
  final height = layout.outputHeight;
  final input = Float32List(_side * _side * 3);
  final row = Uint8List(width * 4);
  final current = Uint8List(width * 3);
  final previous = Uint8List(width * 3);
  final bands = <LocalTileBand>[];
  try {
    for (var i = 0; i < math.min(2, layout.rows); i++) {
      bands.add(
        LocalTileBand(
          layout.columns,
          _side,
          File('${scratch.path}.$i'),
          budgetMiB: 12,
        ),
      );
    }
    for (var r = 0; r < layout.rows; r++) {
      final top = r * _core;
      final band = bands[r % 2];
      for (var c = 0; c < layout.columns; c++) {
        await checkpoint();
        final index = r * layout.columns + c;
        final tile = layout.tileAt(index);
        final x = tile.x.coreStart - _halo;
        final y = tile.y.coreStart - _halo;
        _sampleImage(source, layout, x, y, input);
        await checkpoint();
        band.put(c, await model.redraw(input, x, y, strength, checkpoint));
        if (index + 1 < layout.count) onTile(index + 1);
      }
      final end = r == layout.rows - 1 ? height : top + _core - _fade;
      for (var y = math.max(0, top - _fade); y < end; y++) {
        if (y % 8 == 0) await checkpoint();
        final localY = y - top + _halo;
        _join(band, localY, current);
        final overlap = r > 0 && y < top + _fade;
        if (overlap) _join(bands[(r - 1) % 2], localY + _core, previous);
        final weight = overlap ? _weight(y - top) : 1.0;
        alpha(y, row);
        for (var x = 0; x < width; x++) {
          final rgba = x * 4;
          if (row[rgba + 3] == 0) continue;
          for (var c = 0; c < 3; c++) {
            final k = x * 3 + c;
            row[rgba + c] = overlap
                ? _mix(previous[k], current[k], weight)
                : current[k];
          }
        }
        writeRow(row);
      }
    }
    onTile(layout.count);
  } finally {
    try {
      if (bands.isNotEmpty) bands.first.close();
    } finally {
      if (bands.length == 2) bands.last.close();
    }
  }
}

double _weight(int delta) {
  final t = (delta + _fade + .5) / (2 * _fade);
  return t * t * (3 - 2 * t);
}

int _mix(int a, int b, double t) => (a + (b - a) * t).round();

void _join(LocalTileBand band, int y, Uint8List dest) {
  const stride = _side * 3;
  final start = band.loadRow(y) * stride;
  final width = dest.length ~/ 3;
  for (var c = 0; c < band.length; c++) {
    final tile = band[c];
    final left = c * _core;
    final end = math.min(width, left + _core + _fade);
    final solid = c == 0 ? 0 : math.min(end, left + _fade);
    for (var x = math.max(0, left - _fade); x < solid; x++) {
      final mix = _weight(x - left);
      final from = start + (x - left + _halo) * 3;
      for (var k = 0; k < 3; k++) {
        final i = x * 3 + k;
        dest[i] = _mix(dest[i], tile[from + k], mix);
      }
    }
    if (solid < end) {
      dest.setRange(
        solid * 3,
        end * 3,
        tile,
        start + (solid - left + _halo) * 3,
      );
    }
  }
}

/// Resample only the requested source window, never allocate the upscaled
/// canvas. Composite transparent pixels against neutral grey for the VAE;
/// output opacity is sampled separately from the original by the caller.
void _sampleImage(
  Uint8List source,
  TileLayoutV2 layout,
  int left,
  int top,
  Float32List planes,
) {
  final scale = layout.scale;
  final width = layout.outputWidth ~/ scale;
  final height = layout.outputHeight ~/ scale;
  double pixel(int index, int channel) =>
      (source[index + channel] / 127.5 - 1) * (source[index + 3] / 255);
  for (var j = 0; j < _side; j++) {
    final y = ((top + j + .5) / scale - .5).clamp(0.0, height - 1.0);
    final y0 = y.floor();
    final y1 = math.min(y0 + 1, height - 1);
    final ty = y - y0;
    for (var i = 0; i < _side; i++) {
      final x = ((left + i + .5) / scale - .5).clamp(0.0, width - 1.0);
      final x0 = x.floor();
      final x1 = math.min(x0 + 1, width - 1);
      final tx = x - x0;
      final a = (y0 * width + x0) * 4, b = (y0 * width + x1) * 4;
      final c = (y1 * width + x0) * 4, d = (y1 * width + x1) * 4;
      for (var k = 0; k < 3; k++) {
        final upper = pixel(a, k) * (1 - tx) + pixel(b, k) * tx;
        final lower = pixel(c, k) * (1 - tx) + pixel(d, k) * tx;
        planes[k * _side * _side + j * _side + i] =
            upper * (1 - ty) + lower * ty;
      }
    }
  }
}
