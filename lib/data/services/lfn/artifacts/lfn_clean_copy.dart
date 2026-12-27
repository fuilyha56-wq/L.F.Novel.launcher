import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:nai_png_codec/nai_png_codec.dart';

import '../../../../core/lfn/lfn_image_carrier.dart';
import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/utils/decoded_image_size.dart';
import '../../../../core/utils/exif_orientation.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/isolate_pool.dart';
import '../../../../core/utils/png_share_source.dart';
import '../lfn_client.dart';

/// Explicit clean-copy requests only. Never upload on preview or prefetch,
/// and never retry a failed authenticated request in a different session.
abstract final class LfnCleanCopy {
  static const maxBytes = 32 * 1024 * 1024;
  static const maxLosslessBytes = 128 * 1024 * 1024;
  static const maxPixels = 16777216;

  static Future<Uint8List> create(
    Uint8List original, {
    LfnSession? session,
  }) async {
    _checkLength(original);
    if (session != null) return _stripWithSession(session, original);
    final data = TransferableTypedData.fromList([original]);
    return ComputeGate().runIsolate(
      () => _clean(data.materialize().asUint8List()),
      debugName: 'LFN clean copy',
    );
  }

  /// Losslessly signs a modified image export (such as visible watermark or
  /// redaction with preserved metadata) via `/api/images/editor-export` without
  /// re-encoding pixels or stripping NAI metadata chunks.
  static Future<Uint8List> signLossless(
    Uint8List image, {
    required LfnSession session,
  }) async {
    _checkLength(image, limit: maxLosslessBytes);
    final client = session.client;
    final scope = (
      session.accountId,
      session.ownerId,
      session.origin,
      session.epoch,
    );
    void checkCurrent() {
      session.checkCurrent();
      if (!session.isCurrent ||
          !identical(session.client, client) ||
          session.origin != client.origin ||
          (session.accountId, session.ownerId, session.origin, session.epoch) !=
              scope) {
        throw const LfnException('session_changed');
      }
    }

    checkCurrent();
    final source = Uint8List.fromList(image).asUnmodifiableView();
    final mimeType = formatOf(source).mimeType;
    if (!LfnImageContainer.canStripMetadata(source)) {
      throw const FormatException('Invalid export source');
    }
    final response = await client.postImageWithHeaders(
      '/api/images/editor-export',
      data: source,
      mimeType: mimeType,
      headers: const {'X-LFN-Export-Source': 'editor'},
      maxBytes: maxLosslessBytes,
    );
    checkCurrent();
    final bytes = response.bytes;
    _checkLength(bytes, limit: maxLosslessBytes);
    if (formatOf(bytes).mimeType != response.mimeType) {
      throw const FormatException('Image response type mismatch');
    }
    if (!LfnImageContainer.hasStripResponseCarrier(bytes)) {
      throw const FormatException('Invalid image response carrier');
    }
    return bytes;
  }

  static void _checkLength(Uint8List bytes, {int limit = maxBytes}) {
    if (bytes.isEmpty || bytes.length > limit) {
      throw const FormatException('Invalid image size');
    }
  }

  /// Suggested extension and MIME always describe the actual output, not the
  /// source filename. A server may convert an image during stripping.
  static ({String extension, String mimeType}) formatOf(Uint8List bytes) =>
      switch (detectImageExtensionFromHeader(bytes)) {
        '.png' => (extension: 'png', mimeType: 'image/png'),
        '.jpg' => (extension: 'jpg', mimeType: 'image/jpeg'),
        '.webp' => (extension: 'webp', mimeType: 'image/webp'),
        _ => throw const FormatException('Unsupported image format'),
      };

  static LfnImageContainer _inspect(Uint8List bytes) {
    final container = LfnImageContainer.inspect(bytes);
    if (container == LfnImageContainer.suspect) {
      throw const LfnProtectedImageException();
    }
    if (container == LfnImageContainer.unknown) {
      throw const FormatException('Invalid image container');
    }
    return container;
  }

  static Future<Uint8List> _stripWithSession(
    LfnSession session,
    Uint8List original,
  ) async {
    final client = session.client;
    final scope = (session.accountId, session.ownerId, session.origin, session.epoch);
    void checkCurrent() {
      session.checkCurrent();
      if (!session.isCurrent ||
          !identical(session.client, client) ||
          session.origin != client.origin ||
          (session.accountId, session.ownerId, session.origin, session.epoch) != scope) {
        throw const LfnException('session_changed');
      }
    }

    checkCurrent();
    final source = Uint8List.fromList(original).asUnmodifiableView();
    final mimeType = formatOf(source).mimeType;
    if (!LfnImageContainer.canStripMetadata(source)) {
      throw const FormatException('Invalid strip source');
    }
    final response = await client.postImage(
      '/api/images/metadata-strip',
      data: source,
      mimeType: mimeType,
      maxBytes: maxBytes,
    );
    checkCurrent();
    final bytes = response.bytes;
    _checkLength(bytes);
    if (formatOf(bytes).mimeType != response.mimeType) {
      throw const FormatException('Image response type mismatch');
    }
    if (!LfnImageContainer.hasStripResponseCarrier(bytes)) {
      throw const FormatException('Invalid image response carrier');
    }
    return bytes;
  }

  static Uint8List _clean(Uint8List bytes) {
    final container = _inspect(bytes);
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
    final png = encodePngRgba(pixels, rgba.width, rgba.height);
    return container == LfnImageContainer.carrier
        ? LfnImageCarrier.preserve(bytes, png)
        : png;
  }
}
