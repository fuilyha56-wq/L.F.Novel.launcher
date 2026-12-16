import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Keeps PNG rendering/animation chunks and handles the pixel-level NAI
/// carriers shared by PNG, JPEG and WebP once the frame has been decoded.
class PngShareSource {
  const PngShareSource(this.bytes, {this.animationLoopCount});

  final Uint8List bytes;
  final int? animationLoopCount;
  bool get isAnimated => animationLoopCount != null;

  // All four stealth headers are 15 ASCII bytes: 120 bits / 3 RGB channels.
  static const _headerPixels = 40;
  static const _headers = {
    'stealth_rgbcomp',
    'stealth_rgbinfo',
    'stealth_pngcomp',
    'stealth_pnginfo',
  };

  bool get canCarryRgbStealth {
    final header = ByteData.sublistView(bytes);
    final colorType = bytes[25];
    return const {2, 3, 6}.contains(colorType) &&
        header.getUint32(16) * header.getUint32(20) >= _headerPixels;
  }

  static bool hasRgbStealth(img.Image frame) {
    if (frame.width * frame.height < _headerPixels) return false;
    // NAI uses column-major order; some encoders traverse rows. Baking EXIF
    // orientation can move the original first pixel to any of the four corners.
    for (final columns in [true, false]) {
      for (var corner = 0; corner < 4; corner++) {
        final header = Uint8List(15);
        var bit = 0;
        for (var i = 0; i < _headerPixels; i++) {
          final x = columns ? i ~/ frame.height : i % frame.width;
          final y = columns ? i % frame.height : i ~/ frame.width;
          final pixel = frame.getPixel(
            corner.isOdd ? frame.width - 1 - x : x,
            corner >= 2 ? frame.height - 1 - y : y,
          );
          for (final value in [pixel.r, pixel.g, pixel.b]) {
            header[bit ~/ 8] |= (value.toInt() & 1) << (7 - bit % 8);
            bit++;
          }
          if (i == 2 && header.first != 0x73 /* s */) break;
        }
        if (bit == 120 && _headers.contains(String.fromCharCodes(header))) {
          return true;
        }
      }
    }
    return false;
  }

  /// Scrub the full carrier, not only the header or declared payload length.
  /// As before, erase the alpha bit plane unconditionally on alpha images.
  /// Preserve RGB samples exactly on frames without an RGB stealth header.
  static img.Image scrubPixels(img.Image image, {bool clearRgb = false}) {
    final raster = image.hasPalette
        ? image.convert(format: img.Format.uint8, numChannels: 4)
        : image;
    for (final frame in raster.frames) {
      frame.textData = null;
      frame.iccProfile = null;
      final rgb = clearRgb || hasRgbStealth(frame);
      final alpha = frame.numChannels == 2 || frame.numChannels == 4;
      if (!rgb && !alpha) continue;
      final mask = frame.bitsPerChannel == 16 ? 0xfffe : 0xfe;
      for (final pixel in frame) {
        if (rgb) {
          pixel
            ..r = pixel.r.toInt() & mask
            ..g = pixel.g.toInt() & mask
            ..b = pixel.b.toInt() & mask;
        }
        if (alpha) pixel.a = pixel.a.toInt() & mask;
      }
    }
    return raster;
  }

  static PngShareSource parse(Uint8List bytes) {
    const signature = [137, 80, 78, 71, 13, 10, 26, 10];
    if (bytes.length < signature.length ||
        Iterable<int>.generate(8).any((i) => bytes[i] != signature[i])) {
      throw const FormatException('PNG signature is missing');
    }
    final data = ByteData.sublistView(bytes);
    final output = BytesBuilder(copy: false)..add(bytes.sublist(0, 8));
    var offset = 8;
    int? animationLoopCount;
    var sawHeader = false;
    var sawImage = false;
    while (offset <= bytes.length - 12) {
      final length = data.getUint32(offset);
      if (length > bytes.length - offset - 12) {
        throw const FormatException('Truncated PNG chunk');
      }
      final type = String.fromCharCodes(bytes.sublist(offset + 4, offset + 8));
      if (!sawHeader && (type != 'IHDR' || length != 13)) {
        throw const FormatException('PNG must begin with IHDR');
      }
      if (type == 'IHDR') {
        if (sawHeader) throw const FormatException('Duplicate PNG IHDR');
        sawHeader = true;
      }
      if (type == 'IDAT') sawImage = true;
      if (type == 'acTL') {
        if (length != 8 || animationLoopCount != null || sawImage) {
          throw const FormatException('Invalid APNG animation control');
        }
        animationLoopCount = data.getUint32(offset + 12);
      }
      // Unknown critical chunks are retained so the decoder can reject them.
      // All non-rendering ancillary chunks and bytes after IEND are discarded.
      if ((bytes[offset + 4] & 0x20) == 0 ||
          const {'tRNS', 'acTL', 'fcTL', 'fdAT'}.contains(type)) {
        output.add(Uint8List.sublistView(bytes, offset, offset + length + 12));
      }
      offset += length + 12;
      if (type == 'IEND') {
        if (length != 0 || !sawImage) {
          throw const FormatException('Invalid PNG IEND or missing image data');
        }
        return PngShareSource(
          output.takeBytes(),
          animationLoopCount: animationLoopCount,
        );
      }
    }
    throw const FormatException('PNG IEND is missing');
  }
}
