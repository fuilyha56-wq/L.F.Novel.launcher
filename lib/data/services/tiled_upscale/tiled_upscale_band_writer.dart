import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// Bounded-memory streaming PNG encoder using the PNG Sub filter and native
/// zlib compression (default level 3).
///
/// Adapted from `local_png_writer.dart` so large 4×–6× stitched images write
/// scanline-by-scanline to disk without holding uncompressed full-canvas RGBA
/// buffers in memory. Supports both 3-channel RGB (`colorType = 2`) and
/// 4-channel RGBA (`colorType = 6`).
final class TiledUpscaleBandWriter {
  TiledUpscaleBandWriter(
    File file,
    int width,
    this._height, {
    int channels = 3,
    int zlibLevel = defaultZlibLevel,
    Uint8List? textChunkData,
  }) : _channels = channels,
       _sink = _FileChunkSink(file) {
    _initialize(
      width: width,
      height: _height,
      channels: channels,
      zlibLevel: zlibLevel,
      textChunkData: textChunkData,
    );
  }

  TiledUpscaleBandWriter._toMemory({
    required int width,
    required int height,
    required int channels,
    required int zlibLevel,
    required BytesBuilder builder,
    Uint8List? textChunkData,
  }) : _height = height,
       _channels = channels,
       _sink = _MemoryChunkSink(builder) {
    _initialize(
      width: width,
      height: height,
      channels: channels,
      zlibLevel: zlibLevel,
      textChunkData: textChunkData,
    );
  }

  static const int defaultZlibLevel = 3;
  static const int fastTileZlibLevel = 1;
  static const int _batchTargetBytes = 256 * 1024;
  static const List<int> _pngSignature = <int>[137, 80, 78, 71, 13, 10, 26, 10];
  static const List<int> _ihdrType = <int>[73, 72, 68, 82];
  static const List<int> _textType = <int>[116, 69, 88, 116];
  static const List<int> _idatType = <int>[73, 68, 65, 84];
  static const List<int> _iendType = <int>[73, 69, 78, 68];

  final int _height;
  final int _channels;
  final _PngChunkSink _sink;
  late final int _rowBytes;
  late final int _payloadBytes;
  final ByteData _prefix = ByteData(8);
  final ByteData _checksum = ByteData(4);
  late final ByteConversionSink _stream;
  late final Uint8List _batch;
  int _used = 0;
  int _rows = 0;
  bool _closed = false;
  bool _discardOutput = false;

  int get rowsWritten => _rows;
  int get height => _height;
  int get channels => _channels;

  /// Encodes a contiguous RGB8 or RGBA8 buffer directly into PNG bytes in memory
  /// using the same native zlib Sub-filter pipeline (ideal for fast 1024×1024
  /// tile uploads and tests).
  static Uint8List encodeBytes(
    Uint8List pixels, {
    required int width,
    required int height,
    int channels = 3,
    int zlibLevel = fastTileZlibLevel,
  }) {
    final rowLength = width * channels;
    if (pixels.length != rowLength * height) {
      throw ArgumentError(
        'Expected ${rowLength * height} pixel bytes for '
        '${width}x$height@$channels, got ${pixels.length}',
      );
    }
    // Must copy because _prefix and _checksum scratch buffers are reused across chunks.
    final builder = BytesBuilder(copy: true);
    final writer = TiledUpscaleBandWriter._toMemory(
      width: width,
      height: height,
      channels: channels,
      zlibLevel: zlibLevel,
      builder: builder,
    );
    try {
      for (var y = 0; y < height; y++) {
        writer.writeRow(
          Uint8List.sublistView(pixels, y * rowLength, (y + 1) * rowLength),
        );
      }
      writer.finish();
      return builder.takeBytes();
    } catch (_) {
      writer.abort();
      rethrow;
    }
  }

  void _initialize({
    required int width,
    required int height,
    required int channels,
    required int zlibLevel,
    Uint8List? textChunkData,
  }) {
    if (width <= 0 ||
        height <= 0 ||
        width > 0x7fffffff ||
        height > 0x7fffffff) {
      _sink.close();
      throw ArgumentError('Invalid PNG dimensions: ${width}x$height');
    }
    if (channels != 3 && channels != 4) {
      _sink.close();
      throw ArgumentError('PNG channels must be 3 (RGB) or 4 (RGBA)');
    }
    _payloadBytes = width * channels;
    _rowBytes = _payloadBytes + 1;
    final rowsPerBatch = _batchTargetBytes ~/ _rowBytes;
    _batch = Uint8List(_rowBytes * (rowsPerBatch > 0 ? rowsPerBatch : 1));

    try {
      _sink.write(_pngSignature);
      final header = ByteData(13)
        ..setUint32(0, width)
        ..setUint32(4, height)
        ..setUint8(8, 8) // 8-bit per channel
        ..setUint8(9, channels == 4 ? 6 : 2); // RGBA or RGB
      _chunk(_ihdrType, header.buffer.asUint8List());
      if (textChunkData != null && textChunkData.isNotEmpty) {
        _chunk(_textType, textChunkData);
      }
      _stream = ZLibEncoder(level: zlibLevel).startChunkedConversion(
        _DataSink((bytes) {
          if (!_discardOutput) _chunk(_idatType, bytes);
        }),
      );
    } catch (_) {
      _closed = true;
      _sink.close();
      rethrow;
    }
  }

  void _chunk(List<int> name, List<int> data) {
    _prefix.setUint32(0, data.length);
    _prefix.buffer.asUint8List().setRange(4, 8, name);
    var crc = getCrc32(name);
    if (data.isNotEmpty) crc = getCrc32(data, crc);
    _sink.write(_prefix.buffer.asUint8List());
    if (data.isNotEmpty) _sink.write(data);
    _checksum.setUint32(0, crc);
    _sink.write(_checksum.buffer.asUint8List());
  }

  /// Writes one uncompressed RGB8 or RGBA8 scanline (length `width * channels`).
  void writeRow(Uint8List row) {
    if (_closed || _rows >= _height || row.length != _payloadBytes) {
      throw StateError(
        'Invalid PNG scanline (row=$_rows/$_height, '
        'len=${row.length}, expected=$_payloadBytes)',
      );
    }
    // PNG Sub filter (type 1): each byte is predicted by the same channel of
    // the immediately preceding pixel on the same scanline.
    _batch[_used] = 1;
    final start = _used + 1;
    final bpp = _channels;
    _batch.setRange(start, start + bpp, row);
    for (var i = bpp; i < row.length; i++) {
      _batch[start + i] = (row[i] - row[i - bpp]) & 0xff;
    }
    _used += _rowBytes;
    if (_used == _batch.length) {
      _stream.add(_batch);
      _used = 0;
    }
    _rows++;
  }

  /// Flushes the zlib stream, writes the `IEND` chunk, and closes the output.
  void finish() {
    if (_closed || _rows != _height) {
      throw StateError('Incomplete PNG ($_rows/$_height rows written)');
    }
    _closed = true;
    try {
      if (_used != 0) _stream.addSlice(_batch, 0, _used, false);
      _stream.close();
      _chunk(_iendType, const <int>[]);
      _sink.flush();
    } finally {
      _sink.close();
    }
  }

  /// Safely aborts writing without throwing on partial rows.
  void abort() {
    if (_closed) return;
    _closed = true;
    _discardOutput = true;
    try {
      _stream.close();
    } finally {
      _sink.close();
    }
  }
}

abstract interface class _PngChunkSink {
  void write(List<int> bytes);
  void flush();
  void close();
}

final class _FileChunkSink implements _PngChunkSink {
  _FileChunkSink(File file) : _raf = file.openSync(mode: FileMode.writeOnly);

  final RandomAccessFile _raf;

  @override
  void write(List<int> bytes) => _raf.writeFromSync(bytes);

  @override
  void flush() => _raf.flushSync();

  @override
  void close() => _raf.closeSync();
}

final class _MemoryChunkSink implements _PngChunkSink {
  _MemoryChunkSink(this._builder);

  final BytesBuilder _builder;

  @override
  void write(List<int> bytes) => _builder.add(bytes);

  @override
  void flush() {}

  @override
  void close() {}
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
