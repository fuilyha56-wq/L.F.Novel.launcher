import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// A row of square RGB8 predictions. Large rows use a job-private scratch
/// file instead of re-running inference or allocating an unbounded strip.
final class LocalTileBand {
  LocalTileBand(int columns, this._side, this._scratch, {int budgetMiB = 24})
    : _tiles = List<Uint8List?>.filled(columns, null),
      _cacheRows = (budgetMiB * 1024 * 1024) ~/ (columns * _side * 3) {
    if (_cacheRows >= _side) return;
    if (_cacheRows < 2) throw StateError('Model row exceeds tile cache');
    for (var i = 0; i < columns; i++) {
      _tiles[i] = Uint8List(_cacheRows * _side * 3);
    }
    _scratch.createSync(exclusive: true);
    try {
      _spill = _scratch.openSync(mode: FileMode.write);
    } catch (_) {
      _scratch.deleteSync();
      rethrow;
    }
  }

  final List<Uint8List?> _tiles;
  final int _side, _cacheRows;
  final File _scratch;
  RandomAccessFile? _spill;
  int _first = 0, _end = 0;
  int get length => _tiles.length;
  Uint8List operator [](int index) => _tiles[index]!;

  void put(int index, Uint8List rgb) {
    if (rgb.length != _side * _side * 3) {
      throw const FormatException('Invalid tile');
    }
    final store = _spill;
    if (store == null) {
      _tiles[index] = rgb;
      return;
    }
    _end = 0;
    store.setPositionSync(index * rgb.length);
    store.writeFromSync(rgb);
  }

  /// Returns the physical row within each cached tile. The caller must read
  /// it before requesting another row. Bilinear access needs the next row too.
  int loadRow(int row, {bool interpolate = false}) {
    final store = _spill;
    if (store == null) return row;
    if (row >= _first && row + (interpolate ? 1 : 0) < _end) {
      return row - _first;
    }
    _first = row;
    _end = math.min(_side, row + _cacheRows);
    final stride = _side * 3;
    final bytes = (_end - row) * stride;
    for (var i = 0; i < _tiles.length; i++) {
      store.setPositionSync((i * _side + row) * stride);
      var offset = 0;
      while (offset < bytes) {
        final read = store.readIntoSync(_tiles[i]!, offset, bytes);
        if (read == 0) throw const FileSystemException('Incomplete tile data');
        offset += read;
      }
    }
    return 0;
  }

  void close() {
    final store = _spill;
    if (store == null) return;
    _spill = null;
    try {
      store.closeSync();
    } finally {
      _scratch.deleteSync();
    }
  }
}
