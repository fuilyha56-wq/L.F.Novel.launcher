import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show Crc32;

/// Synchronous writer for the render isolate. All IDAT chunks belong to one
/// zlib stream. Neither the uncompressed canvas nor the PNG is held in memory.
final class LocalPngWriter {
  /// [carrier] is a single inspected source payload, not a signature for the
  /// new canvas. Stream it before IDAT without buffering the finished PNG.
  LocalPngWriter(File file, int width, this._height, {Uint8List? carrier}) {
    if (width <= 0 ||
        _height <= 0 ||
        width > 0x7fffffff ||
        _height > 0x7fffffff) {
      throw ArgumentError('Invalid PNG dimensions');
    }
    _rowBytes = width * 4 + 1;
    final rowsPerBatch = (256 * 1024) ~/ _rowBytes;
    _batch = Uint8List(_rowBytes * (rowsPerBatch > 0 ? rowsPerBatch : 1));
    _file = file.openSync(mode: FileMode.writeOnly);
    try {
      _file.writeFromSync(const [137, 80, 78, 71, 13, 10, 26, 10]);
      final header = ByteData(13)
        ..setUint32(0, width)
        ..setUint32(4, _height)
        ..setUint8(8, 8)
        ..setUint8(9, 6);
      _chunk(const [73, 72, 68, 82], header.buffer.asUint8List());
      if (carrier != null) _chunk(const [116, 69, 88, 116], carrier); // tEXt
      _stream = ZLibEncoder(level: 3).startChunkedConversion(
        _DataSink((bytes) {
          if (!_discardOutput) _chunk(const [73, 68, 65, 84], bytes);
        }),
      );
    } catch (_) {
      _file.closeSync();
      rethrow;
    }
  }

  final int _height;
  late final int _rowBytes;
  final ByteData _prefix = ByteData(8);
  final ByteData _checksum = ByteData(4);
  late final RandomAccessFile _file;
  late final ByteConversionSink _stream;
  late final Uint8List _batch;
  int _used = 0;
  int _rows = 0;
  bool _closed = false;
  bool _discardOutput = false;

  void _chunk(List<int> name, List<int> data) {
    _prefix.setUint32(0, data.length);
    _prefix.buffer.asUint8List().setRange(4, 8, name);
    final crc = Crc32()..add(name);
    if (data.isNotEmpty) crc.add(data);
    _file.writeFromSync(_prefix.buffer.asUint8List());
    if (data.isNotEmpty) _file.writeFromSync(data);
    _checksum.setUint32(0, crc.hash);
    _file.writeFromSync(_checksum.buffer.asUint8List());
  }

  void writeRow(Uint8List rgba) {
    if (_closed || _rows >= _height || rgba.length != _rowBytes - 1) {
      throw StateError('Invalid PNG scanline');
    }
    // PNG Sub filter: the predictor is the previous pixel of this row only.
    _batch[_used] = 1;
    final start = _used + 1;
    _batch.setRange(start, start + 4, rgba);
    for (var i = 4; i < rgba.length; i++) {
      _batch[start + i] = rgba[i] - rgba[i - 4];
    }
    _used += _rowBytes;
    if (_used == _batch.length) {
      _stream.add(_batch);
      _used = 0;
    }
    _rows++;
  }

  void finish() {
    if (_closed || _rows != _height) throw StateError('Incomplete PNG');
    _closed = true;
    try {
      if (_used != 0) _stream.addSlice(_batch, 0, _used, false);
      _stream.close();
      _chunk(const [73, 69, 78, 68], const []);
      _file.flushSync();
    } finally {
      _file.closeSync();
    }
  }

  void abort() {
    if (_closed) return;
    _closed = true;
    _discardOutput = true;
    try {
      _stream.close();
    } finally {
      _file.closeSync();
    }
  }
}

final class _DataSink implements Sink<List<int>> {
  const _DataSink(this.addBytes);
  final void Function(List<int>) addBytes;

  @override
  void add(List<int> data) {
    if (data.isNotEmpty) addBytes(data);
  }

  @override
  void close() {}
}
