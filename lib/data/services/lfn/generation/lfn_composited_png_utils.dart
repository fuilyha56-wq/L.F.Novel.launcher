import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../../../core/utils/isolate_pool.dart';
import '../../metadata/image_metadata_container_codec.dart';
import '../artifacts/lfn_artifacts.dart';

/// Lossless PNG recompression helper for locally composited LFN inpaint and
/// focus-outpaint outputs that exceed [LfnArtifacts.maxOriginalBytes] at the
/// default fast zlib level 1.
///
/// Re-encodes pixel data losslessly at zlib level 6 (falling back to level 9)
/// while preserving all PNG `tEXt`, `iTXt`, `zTXt`, and `eXIf` metadata chunks
/// (including NovelAI `Comment`, `Description`, `Software`, and `Source`).
abstract final class LfnCompositedPngUtils {
  /// Reserve headroom so appending the encrypted V2 Ed25519 `LFN-Watermark`
  /// tEXt chunk (up to ~22 KiB when `imageData.commentGzip` is embedded) on
  /// `/api/images/editor-export` stays within [LfnArtifacts.maxOriginalBytes].
  static const int watermarkChunkReserveBytes = 32768;

  static const int defaultMaxUnsignedBytes =
      LfnArtifacts.maxOriginalBytes - watermarkChunkReserveBytes;

  static Future<Uint8List> ensureWithinByteLimit(
    Uint8List pngBytes, {
    int maxBytes = defaultMaxUnsignedBytes,
  }) {
    if (pngBytes.length <= maxBytes) {
      return Future<Uint8List>.value(pngBytes);
    }
    return ComputeGate().runIsolate(
      () => ensureWithinByteLimitSync(pngBytes, maxBytes: maxBytes),
      debugName: 'LFN composited PNG recompression',
    );
  }

  static Uint8List ensureWithinByteLimitSync(
    Uint8List pngBytes, {
    int maxBytes = defaultMaxUnsignedBytes,
  }) {
    if (pngBytes.length <= maxBytes) return pngBytes;
    if (!ImageMetadataContainerCodec.isPngHeader(pngBytes)) return pngBytes;
    final decoded = img.decodePng(pngBytes);
    if (decoded == null) return pngBytes;
    decoded.textData = null;

    var best = pngBytes;
    for (final level in const [6, 9]) {
      final reencoded = Uint8List.fromList(
        img.encodePng(decoded, level: level),
      );
      final candidate = _restoreMetadata(
        source: pngBytes,
        targetPng: reencoded,
      );
      if (candidate.length < best.length) {
        best = candidate;
      }
      if (best.length <= maxBytes) {
        return best;
      }
    }
    return best;
  }

  static Uint8List _restoreMetadata({
    required Uint8List source,
    required Uint8List targetPng,
  }) {
    try {
      return ImageMetadataContainerCodec.copySupportedMetadata(
        source: source,
        targetPng: targetPng,
      );
    } on FormatException {
      return targetPng;
    }
  }
}
