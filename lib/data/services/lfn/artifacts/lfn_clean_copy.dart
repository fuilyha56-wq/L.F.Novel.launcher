import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:nai_png_codec/nai_png_codec.dart';

import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/utils/decoded_image_size.dart';
import '../../../../core/utils/exif_orientation.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/isolate_pool.dart';
import '../../../../core/utils/png_share_source.dart';

/// Clean copies are always new static PNGs. No clipboard settings, watermark
/// renderer, metadata composer or fallback to the source bytes participate.
abstract final class LfnCleanCopy {
  static const maxBytes = 32 * 1024 * 1024;
  static const maxPixels = 16777216;

  static Future<Uint8List> create(Uint8List original) async {
    // There is no parent-hash/derivative proof in the current public API.
    // In particular /metadata-strip returning a generic re-sign is insufficient.
    if (original.isEmpty || original.length > maxBytes) {
      throw const FormatException('Invalid image size');
    }
    LfnImageContainer.guardLegacyOutput(original);
    final data = TransferableTypedData.fromList([original]);
    return ComputeGate().runIsolate(
      () => _clean(data.materialize().asUint8List()),
      debugName: 'LFN clean copy',
    );
  }

  static Uint8List _clean(Uint8List bytes) {
    if (LfnImageContainer.inspect(bytes) != LfnImageContainer.ordinary) {
      throw const FormatException('Invalid image container');
    }
    final extension = detectImageExtensionFromHeader(bytes);
    var source = bytes;
    switch (extension) {
      case '.png':
        final png = PngShareSource.parse(bytes);
        if (png.isAnimated || bytes[24] > 8) {
          throw const FormatException('Unsupported PNG');
        }
        source = png.bytes;
      case '.webp':
        final data = ByteData.sublistView(bytes);
        for (var pos = 12; pos + 8 <= bytes.length;) {
          final type = data.getUint32(pos);
          if (type == 0x414e494d || type == 0x414e4d46) {
            throw const FormatException('Animated WebP');
          }
          final length = data.getUint32(pos + 4, Endian.little);
          pos += length + (length & 1) + 8;
        }
      case '.jpg':
        break;
      default:
        throw const FormatException('Unsupported image format');
    }
    final size = DecodedImageSize.readHeader(source);
    if (size == null ||
        size.$1 < 1 ||
        size.$2 < 1 ||
        size.$1 > maxPixels ~/ size.$2) {
      throw const FormatException('Unsupported canvas size');
    }
    final decoded = ExifOrientation.decodeUpright(source);
    if (decoded == null ||
        decoded.hasAnimation ||
        decoded.bitsPerChannel > 8 ||
        decoded.width != size.$1 ||
        decoded.height != size.$2) {
      throw const FormatException('Unsupported raster');
    }
    final rgba = decoded.convert(format: img.Format.uint8, numChannels: 4);
    final pixels = rgba.getBytes(order: img.ChannelOrder.rgba);
    // Scrub the entire NAI carrier, not just a detected header. A cropped or
    // partially overwritten image may still contain a recoverable payload.
    for (var i = 0; i < pixels.length; i += 4) {
      pixels[i] &= 0xfe;
      pixels[i + 1] &= 0xfe;
      pixels[i + 2] &= 0xfe;
      pixels[i + 3] |= 1;
    }
    return encodePngRgba(pixels, rgba.width, rgba.height);
  }
}
