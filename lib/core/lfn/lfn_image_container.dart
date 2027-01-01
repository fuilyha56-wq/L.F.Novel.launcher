import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../utils/image_file_signature.dart';

/// A carrier is a reason to protect a file, never evidence of authenticity.
/// This check has no dependency on a session, filename, sidecar or decoder.
enum LfnImageContainer {
  ordinary,
  carrier,
  suspect,
  unknown;

  /// Opaque, non-image resources still pass through legacy file workflows.
  /// New image transformations must additionally reject [unknown].
  bool get hasMarker => this == carrier || this == suspect;

  static const _keyword = 'LFN-Watermark';

  static bool _matches(Uint8List bytes, int start, String value) {
    if (start < 0 || start + value.length > bytes.length) return false;
    for (var i = 0; i < value.length; i++) {
      if (bytes[start + i] != value.codeUnitAt(i)) return false;
    }
    return true;
  }

  static bool _contains(Uint8List bytes, int start, int end, String value) {
    for (var i = start; i <= end - value.length; i++) {
      if (bytes[i] == 76 && _matches(bytes, i, value)) return true;
    }
    return false;
  }

  /// [onCarrier] receives the half-open range of a single, unambiguous
  /// carrier payload (including its keyword, excluding framing and padding).
  /// Report only after the entire container has passed structural inspection.
  static LfnImageContainer inspect(
    Uint8List bytes, {
    void Function(int start, int end)? onCarrier,
  }) => _inspect(bytes, onCarrier: onCarrier);

  /// Losslessly removes a single valid `LFN-Watermark` carrier chunk from a
  /// PNG, JPEG, or WebP container so third-party APIs never receive LFN's
  /// encrypted provenance token. Suspect (corrupted/duplicate/ambiguous)
  /// containers are always rejected with [LfnProtectedImageException].
  static ({Uint8List bytes, Uint8List? carrierPayload}) stripCarrier(
    Uint8List bytes,
  ) {
    int? payloadStart;
    int? payloadEnd;
    int? chunkStart;
    int? chunkEnd;
    final status = _inspect(
      bytes,
      onCarrier: (start, end) {
        payloadStart = start;
        payloadEnd = end;
      },
      onCarrierChunk: (start, end) {
        chunkStart = start;
        chunkEnd = end;
      },
    );
    if (status == suspect) {
      throw const LfnProtectedImageException();
    }
    if (status != carrier ||
        payloadStart == null ||
        payloadEnd == null ||
        chunkStart == null ||
        chunkEnd == null) {
      return (
        bytes: Uint8List.fromList(bytes).asUnmodifiableView(),
        carrierPayload: null,
      );
    }
    final payload = Uint8List.fromList(
      Uint8List.sublistView(bytes, payloadStart!, payloadEnd!),
    ).asUnmodifiableView();
    final removedLen = chunkEnd! - chunkStart!;
    final stripped = Uint8List(bytes.length - removedLen);
    stripped.setRange(0, chunkStart!, bytes, 0);
    stripped.setRange(chunkStart!, stripped.length, bytes, chunkEnd!);
    if (detectImageExtensionFromHeader(bytes) == '.webp') {
      final view = ByteData.sublistView(stripped);
      final riffSize = view.getUint32(4, Endian.little);
      if (riffSize < removedLen) {
        throw const LfnProtectedImageException();
      }
      view.setUint32(4, riffSize - removedLen, Endian.little);
    }
    if (_inspect(stripped) != ordinary) {
      throw const LfnProtectedImageException();
    }
    return (
      bytes: stripped.asUnmodifiableView(),
      carrierPayload: payload,
    );
  }

  /// Only for explicit online stripping: the server can replace an ambiguous
  /// carrier, but must never receive a partial image or an appended payload.
  static bool canStripMetadata(Uint8List bytes) =>
      _inspect(bytes, exactImage: true) != unknown;

  /// A response needs exactly one non-empty carrier, even for unsigned input.
  /// The carrier itself is not evidence of a valid signature.
  static bool hasStripResponseCarrier(Uint8List bytes) =>
      _inspect(bytes, exactImage: true) == carrier;

  static LfnImageContainer _inspect(
    Uint8List bytes, {
    void Function(int start, int end)? onCarrier,
    void Function(int start, int end)? onCarrierChunk,
    bool exactImage = false,
  }) {
    final header = detectImageExtensionFromHeader(bytes);
    if (exactImage && !const {'.png', '.jpg', '.webp'}.contains(header)) {
      return unknown;
    }
    final view = ByteData.sublistView(bytes);
    var count = 0;
    var carrierStart = 0;
    var carrierEnd = 0;
    var carrierChunkStart = 0;
    var carrierChunkEnd = 0;
    var suspicious = false;
    var image = false;

    LfnImageContainer invalid() {
      // In exact-image mode, suspect is reserved for carrier ambiguity in a
      // complete image. A keyword in a broken container cannot make it valid.
      if (exactImage) return unknown;
      return count != 0 ||
              suspicious ||
              _contains(bytes, 0, bytes.length, _keyword) ||
              _contains(bytes, 0, bytes.length, 'LFNW')
          ? suspect
          : unknown;
    }

    LfnImageContainer finish(int end) {
      if (!image || (exactImage && end != bytes.length)) return invalid();
      if (suspicious ||
          count > 1 ||
          _contains(bytes, end, bytes.length, _keyword) ||
          _contains(bytes, end, bytes.length, 'LFNW')) {
        return suspect;
      }
      if (count == 0) return ordinary;
      onCarrier?.call(carrierStart, carrierEnd);
      onCarrierChunk?.call(carrierChunkStart, carrierChunkEnd);
      return carrier;
    }

    void payload(
      int start,
      int end, {
      bool reserved = false,
      int removeStart = 0,
      int removeEnd = 0,
    }) {
      if (end > start + _keyword.length + 1 &&
          _matches(bytes, start, '$_keyword\x00')) {
        count++;
        carrierStart = start;
        carrierEnd = end;
        carrierChunkStart = removeStart;
        carrierChunkEnd = removeEnd;
      } else if (reserved ||
          _contains(bytes, start, end, _keyword) ||
          (end - start >= 4 && _matches(bytes, start, 'LFN-'))) {
        suspicious = true;
      }
    }

    switch (header) {
      case '.png':
        var offset = 8;
        while (offset <= bytes.length - 12) {
          final size = view.getUint32(offset);
          final type = view.getUint32(offset + 4);
          final data = offset + 8;
          final end = data + size;
          if (end + 4 > bytes.length) return invalid();
          if (offset == 8 && (size != 13 || type != 0x49484452)) {
            return invalid();
          }
          if (exactImage && type == 0x49484452 &&
              (offset != 8 || view.getUint32(data) == 0 ||
                  view.getUint32(data + 4) == 0)) {
            return invalid(); // Duplicate IHDR or empty canvas.
          }
          switch (type) {
            case 0x49444154: // IDAT
              if (!exactImage || size > 0) image = true;
            case 0x74455874: // tEXt
              payload(data, end, removeStart: offset, removeEnd: end + 4);
            case 0x49454e44: // IEND
              return size == 0 ? finish(end + 4) : invalid();
            default:
              if (_contains(bytes, data, end, _keyword)) suspicious = true;
          }
          offset = end + 4;
        }
      case '.webp':
        final limit = view.getUint32(4, Endian.little) + 8;
        if (limit > bytes.length) return invalid();
        var offset = 12;
        while (offset <= limit - 8) {
          final size = view.getUint32(offset + 4, Endian.little);
          final type = view.getUint32(offset);
          final end = offset + 8 + size;
          if (end > limit) return invalid();
          if (type == 0x4c464e57) {
            // LFNW
            payload(
              offset + 8,
              end,
              reserved: true,
              removeStart: offset,
              removeEnd: end + (size & 1),
            );
          } else if (type == 0x56503820 ||
              type == 0x5650384c ||
              type == 0x414e4d46) {
            // VP8 / VP8L / ANMF
            if (exactImage) {
              final start = offset + 8;
              final valid = switch (type) {
                0x56503820 => size >= 10 &&
                    bytes[start + 3] == 0x9d &&
                    bytes[start + 4] == 0x01 &&
                    bytes[start + 5] == 0x2a,
                0x5650384c => size >= 5 && bytes[start] == 0x2f,
                _ => size >= 16 + 8, // Frame header and a nested image chunk.
              };
              if (!valid) return invalid();
            }
            image = true;
          } else if (_contains(bytes, offset + 8, end, _keyword)) {
            suspicious = true;
          }
          offset = end + (size & 1);
        }
        if (offset == limit) return finish(offset);
      case '.jpg':
        var offset = 2;
        var scan = false;
        var hasFrame = false;
        while (offset < bytes.length) {
          if (scan) {
            final start = offset;
            offset = bytes.indexOf(0xff, start);
            if (exactImage && offset > start) image = true;
          }
          if (offset < 0 || bytes[offset] != 0xff) return invalid();
          final markerStart = offset;
          while (offset < bytes.length && bytes[offset] == 0xff) {
            offset++;
          }
          if (offset == bytes.length) return invalid();
          final marker = bytes[offset++];
          if (scan && (marker == 0 || (marker >= 0xd0 && marker <= 0xd7))) {
            if (exactImage && marker == 0) image = true; // Escaped 0xff.
            continue;
          }
          if (marker == 0xd9) return finish(offset);
          if (marker == 1) continue;
          if (marker < 0xc0 || marker == 0xd8 || offset + 2 > bytes.length) {
            return invalid();
          }
          final size = view.getUint16(offset);
          final end = offset + size;
          if (size < 2 || end > bytes.length) return invalid();
          if (exactImage) {
            if (marker >= 0xd0 && marker <= 0xd7) return invalid();
            // SOF markers exclude the Huffman, extension and arithmetic tables.
            if (marker < 0xd0 && marker != 0xc4 && marker != 0xc8 && marker != 0xcc) {
              if (size < 11 || size != 8 + 3 * bytes[offset + 7] ||
                  view.getUint16(offset + 5) == 0) {
                return invalid();
              }
              hasFrame = true;
            }
            if (marker == 0xda &&
                (!hasFrame || size < 8 || size != 6 + 2 * bytes[offset + 2])) {
              return invalid();
            }
          }
          if (marker == 0xef) {
            payload(
              offset + 2,
              end,
              removeStart: markerStart,
              removeEnd: end,
            );
          } else if (_contains(bytes, offset + 2, end, _keyword)) {
            suspicious = true;
          }
          if (!exactImage && marker == 0xda) image = true;
          scan = marker == 0xda || (scan && marker == 0xdc);
          offset = end;
        }
      case '.gif':
        if (bytes.length > 13 && bytes.last == 0x3b) {
          image = true;
          return finish(0);
        }
      case '.bmp':
        if (bytes.length >= 26 &&
            view.getUint32(2, Endian.little) <= bytes.length) {
          image = true;
          return finish(0);
        }
    }
    return invalid();
  }

  /// File-only legacy shortcuts must not trust the path or a previously
  /// prepared thumbnail. Stream in bounded chunks and preserve boundary text.
  static Future<bool> fileHasMarker(File file) async {
    var carry = '';
    var first = true;
    var webp = false;
    await for (final chunk in latin1.decoder.bind(file.openRead())) {
      final text = carry + chunk;
      if (first) {
        webp =
            text.length >= 12 &&
            text.startsWith('RIFF') &&
            text.startsWith('WEBP', 8);
        first = false;
      }
      if (text.contains(_keyword) || (webp && text.contains('LFNW'))) {
        return true;
      }
      carry = text.length <= _keyword.length
          ? text
          : text.substring(text.length - _keyword.length);
    }
    return false;
  }

  /// A transformation must recognize the original payload *before* any
  /// sanitizer can erase metadata or turn an opaque file into a plain PNG.
  static Future<void> guardFile(File file, {bool transform = false}) async {
    if (transform) {
      if (await file.length() > 32 * 1024 * 1024) {
        throw const LfnProtectedImageException();
      }
      guardLegacyOutput(await file.readAsBytes(), transform: true);
    } else if (await fileHasMarker(file)) {
      throw const LfnProtectedImageException();
    }
  }

  static bool blocksOutput(Uint8List bytes, {required bool transform}) {
    final result = inspect(bytes);
    return transform ? result != ordinary : result.hasMarker;
  }

  static void guardLegacyOutput(Uint8List bytes, {bool transform = false}) {
    if (blocksOutput(bytes, transform: transform)) {
      throw const LfnProtectedImageException();
    }
  }
}

class LfnProtectedImageException implements Exception {
  const LfnProtectedImageException();

  @override
  String toString() => 'LFN: original file verification required';
}
