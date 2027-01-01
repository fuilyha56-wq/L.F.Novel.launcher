import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

import '../utils/image_file_signature.dart';
import 'lfn_image_container.dart';

/// Retains opaque LFN provenance across an explicit local PNG conversion.
/// Copying a carrier does not verify it or re-sign the changed image.
abstract final class LfnImageCarrier {
  static const _prefix = 'LFN-Watermark\x00';

  static Uint8List preserve(Uint8List original, Uint8List output) {
    Uint8List? payload;
    final source = LfnImageContainer.inspect(
      original,
      onCarrier: (start, end) {
        payload = Uint8List.sublistView(original, start, end);
      },
    );
    if (source == LfnImageContainer.suspect) {
      throw const FormatException('Ambiguous LFN carrier');
    }
    final data = payload;
    if (data == null) return output;
    return preservePayload(data, output);
  }

  /// Inserts a previously extracted opaque `LFN-Watermark\x00<token>` payload
  /// right after PNG `IHDR` without decoding the proof or altering other
  /// metadata chunks.
  static Uint8List preservePayload(Uint8List payload, Uint8List output) {
    if (payload.length <= _prefix.length) {
      throw const FormatException('Invalid LFN carrier payload');
    }
    for (var i = 0; i < _prefix.length; i++) {
      if (payload[i] != _prefix.codeUnitAt(i)) {
        throw const FormatException('Invalid LFN carrier payload');
      }
    }

    // Keep a newer carrier (e.g. a server-issued derivative) byte for byte.
    final target = LfnImageContainer.inspect(output);
    if (target == LfnImageContainer.carrier) return output;
    if (target != LfnImageContainer.ordinary ||
        detectImageExtensionFromHeader(output) != '.png') {
      throw const FormatException('Expected a PNG output');
    }

    // inspect() requires the 8-byte PNG signature followed by a 13-byte IHDR.
    // Insert one tEXt immediately after IHDR, without decoding the proof or
    // copying any other metadata from the source.
    const insertAt = 8 + 12 + 13;
    final end = insertAt + 8 + payload.length;
    final bytes = Uint8List(output.length + payload.length + 12);
    final view = ByteData.sublistView(bytes);
    bytes.setRange(0, insertAt, output);
    view.setUint32(insertAt, payload.length);
    view.setUint32(insertAt + 4, 0x74455874); // tEXt
    bytes.setRange(insertAt + 8, end, payload);
    view.setUint32(
      end,
      getCrc32(Uint8List.sublistView(bytes, insertAt + 4, end)),
    );
    bytes.setRange(end + 4, bytes.length, output, insertAt);
    return bytes;
  }
}
