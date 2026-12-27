import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// 两个图片库导出的单卷 ZIP32（STORE / DEFLATE）。在后台 isolate 内
/// 顺序读取；先限定目录、文件数和体积，再接触任何一个条目的压缩数据。
/// 不用 ZipDecoder 预解码：它可能在调用方检查之前展开链接或合并同名项。
class ImageZipArchive {
  ImageZipArchive._(this._input);

  static const maxImages = 10000;
  static const maxImageBytes = 128 * 1024 * 1024;
  static const _maxExpandedBytes = 2 * 1024 * 1024 * 1024;
  static const _maxDirectoryBytes = 8 * 1024 * 1024;
  static const maxArchiveBytes = _maxExpandedBytes + 16 * 1024 * 1024;

  final RandomAccessFile _input;

  static Future<T> read<T>(
    String path,
    Future<T> Function(Map<String, ImageZipEntry> files) consume,
  ) async {
    final input = File(path).openSync();
    try {
      final archive = ImageZipArchive._(input);
      return await consume(archive._readDirectory());
    } finally {
      input.closeSync();
    }
  }

  ByteData _read(int offset, int length) {
    _input.setPositionSync(offset);
    final bytes = _input.readSync(length);
    if (bytes.length != length) throw const FormatException('Truncated ZIP');
    return ByteData.sublistView(bytes);
  }

  ({int offset, int length, int count}) _findDirectory() {
    final length = _input.lengthSync();
    if (length < 22 || length > maxArchiveBytes) {
      throw const FormatException('Invalid ZIP size');
    }
    // EOCD 之后至多有 65535 字节注释。
    final start = math.max(0, length - 65557);
    final tail = _read(start, length - start);
    for (var i = tail.lengthInBytes - 22; i >= 0; i--) {
      if (tail.u32(i) != 0x06054b50 ||
          start + i + 22 + tail.u16(i + 20) != length) {
        continue;
      }
      final count = tail.u16(i + 10);
      final size = tail.u32(i + 12);
      final offset = tail.u32(i + 16);
      if (tail.u32(i + 4) != 0 ||
          tail.u16(i + 8) != count ||
          count < 1 ||
          count > maxImages + 2 || // 精准参考库另有清单和可选 images/。
          size > _maxDirectoryBytes ||
          size < 46 * count ||
          offset + size != start + i) {
        break;
      }
      return (offset: offset, length: size, count: count);
    }
    throw const FormatException('Unsupported or invalid ZIP directory');
  }

  Map<String, ImageZipEntry> _readDirectory() {
    final directory = _findDirectory();
    final data = _read(directory.offset, directory.length);
    final names = <String>{};
    final files = <String, ImageZipEntry>{};
    var cursor = 0;
    var total = 0;
    for (var i = 0; i < directory.count; i++) {
      if (cursor + 46 > directory.length || data.u32(cursor) != 0x02014b50) {
        throw const FormatException('Invalid ZIP entry');
      }
      final nameLength = data.u16(cursor + 28);
      final next =
          cursor +
          46 +
          nameLength +
          data.u16(cursor + 30) +
          data.u16(cursor + 32);
      if (nameLength == 0 || nameLength > 1024 || next > directory.length) {
        throw const FormatException('Invalid ZIP filename');
      }
      final name = data.nameAt(cursor + 46, nameLength);
      final mode = (data.u32(cursor + 38) >> 16) & 0xf000;
      final size = data.u32(cursor + 24);
      total += size;
      if (!names.add(name.toLowerCase()) ||
          data.u16(cursor + 34) != 0 ||
          (mode != 0 && mode != 0x8000 && mode != 0x4000) ||
          (mode == 0x4000 && !name.endsWith('/')) ||
          size > maxImageBytes ||
          total > _maxExpandedBytes) {
        throw const FormatException('Unsupported or excessive ZIP entries');
      }
      files[name] = _readEntry(data, cursor, name, directory.offset);
      cursor = next;
    }
    if (cursor != directory.length) {
      throw const FormatException('Invalid ZIP directory length');
    }
    return files;
  }

  ImageZipEntry _readEntry(ByteData data, int i, String name, int end) {
    final flags = data.u16(i + 8);
    final method = data.u16(i + 10);
    final crc = data.u32(i + 16);
    final compressed = data.u32(i + 20);
    final size = data.u32(i + 24);
    final offset = data.u32(i + 42);
    if ((flags & ~0x080e) != 0 || // 拒绝加密；只允许 UTF-8、描述符和压缩级别。
        (method != 0 && method != 8) ||
        (method == 0 && size != compressed) ||
        compressed > maxImageBytes + 1024 * 1024 ||
        offset + 30 > end) {
      throw const FormatException('Unsupported ZIP compression or size');
    }
    final local = _read(offset, 30);
    final nameLength = local.u16(26);
    final start = offset + 30 + nameLength + local.u16(28);
    if (local.u32(0) != 0x04034b50 ||
        local.u16(6) != flags ||
        local.u16(8) != method ||
        start + compressed > end ||
        nameLength != data.u16(i + 28) ||
        _read(offset + 30, nameLength).nameAt(0, nameLength) != name ||
        ((flags & 8) == 0 &&
            (local.u32(14) != crc ||
                local.u32(18) != compressed ||
                local.u32(22) != size))) {
      throw const FormatException('Inconsistent ZIP entry headers');
    }
    return ImageZipEntry._(_input, start, compressed, method, crc, size);
  }
}

extension on ByteData {
  int u16(int offset) => getUint16(offset, Endian.little);
  int u32(int offset) => getUint32(offset, Endian.little);
  String nameAt(int start, int length) =>
      utf8.decode(Uint8List.sublistView(this, start, start + length));
}

class ImageZipEntry {
  const ImageZipEntry._(
    this._input,
    this._offset,
    this._compressed,
    this._method,
    this._crc,
    this.size,
  );

  final RandomAccessFile _input;
  final int _offset;
  final int _compressed;
  final int _method;
  final int _crc;
  final int size;

  Stream<List<int>> _raw() async* {
    _input.setPositionSync(_offset);
    // 压缩输入用较小的块，限制单次 zlib 转换的最大膨胀量。
    final block = _method == 8 ? 4096 : 65536;
    var remaining = _compressed;
    while (remaining > 0) {
      final bytes = _input.readSync(math.min(block, remaining));
      if (bytes.isEmpty) throw const FormatException('Truncated ZIP entry');
      remaining -= bytes.length;
      yield bytes;
    }
  }

  Stream<List<int>> verifiedChunks() async* {
    var crc = 0;
    var actual = 0;
    final chunks = _method == 8 ? ZLibDecoder(raw: true).bind(_raw()) : _raw();
    await for (final chunk in chunks) {
      actual += chunk.length;
      // 目录已限制全包声明总量；每项的实际输出不得超过已预留的大小。
      if (actual > size) throw const FormatException('ZIP size exceeded');
      crc = getCrc32(chunk, crc);
      yield chunk;
    }
    if (actual != size || crc != _crc) {
      throw const FormatException('ZIP size or checksum mismatch');
    }
  }

  /// 只向调用方的独立暂存路径写入，返回文件头，避免整图进入内存。
  Future<Uint8List> stage(File destination) async {
    final header = BytesBuilder();
    final output = destination.openSync(mode: FileMode.write);
    try {
      await for (final chunk in verifiedChunks()) {
        if (header.length < 32) {
          header.add(chunk.take(32 - header.length).toList());
        }
        output.writeFromSync(chunk);
      }
      return header.takeBytes();
    } finally {
      output.closeSync();
    }
  }
}
