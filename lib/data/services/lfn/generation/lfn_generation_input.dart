import 'dart:typed_data';

import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/network/request_builders/precise_reference_send_filter.dart';
import '../../../../core/services/anlas_calculator.dart';
import '../../../../core/utils/byte_content.dart';
import '../../../../core/utils/nai_api_utils.dart';
import '../../../models/image/image_params.dart';

/// Inputs for engines that cannot issue a new, verifiable LFN original.
/// LFN generation has its own request snapshot and output verification.
abstract final class LfnGenerationInput {
  static const protectedError = 'LFN: protected_input';

  // Only remember copies we own, never caller buffers or read-only views of
  // caller buffers. Batches and the direct transport can reuse the same copy.
  static final _checked = Expando<bool>();

  // Keep the same immutable instance across batches so the original
  // Expando-based reference builders can reuse their image preparation.
  static final _references = Expando<Uint8List>();

  static Uint8List freezeReference(Uint8List original) {
    final previous = _references[original];
    if (previous != null && ByteContent.equals(previous, original)) {
      return previous;
    }
    final frozen = Uint8List.fromList(original).asUnmodifiableView();
    if (NAIApiUtils.isKnownNormalizedPreciseReferencePng(original)) {
      NAIApiUtils.markNormalizedPreciseReferencePng(frozen);
    }
    _references[original] = frozen;
    return frozen;
  }

  static Uint8List snapshot(Uint8List bytes) {
    if (_checked[bytes] == true) return bytes;
    LfnImageContainer.guardLegacyOutput(bytes);
    final frozen = freezeReference(bytes);
    _checked[frozen] = true;
    return frozen;
  }

  /// Check before focused cropping, normalization and any paid Vibe encoding.
  /// Mirror the request builder: an inactive canvas, disabled references and
  /// already encoded Vibes do not send pixels and must not block generation.
  static ImageParams prepareLegacy(ImageParams params) {
    final source = params.sourceImage;
    final mask = params.maskImage;
    final precise = Set<PreciseReference>.identity()
      ..addAll(resolveSendablePreciseReferences(params));
    final usesVibes = AnlasCalculator.usesVibeReferences(params);
    return params.copyWith(
      sourceImage:
          source != null && params.action != ImageGenerationAction.generate
          ? snapshot(source)
          : source,
      maskImage: mask != null && params.action == ImageGenerationAction.infill
          ? snapshot(mask)
          : mask,
      preciseReferences: [
        for (final ref in params.preciseReferences)
          if (precise.contains(ref))
            ref.copyWith(image: snapshot(ref.image))
          else
            ref,
      ],
      vibeReferencesV4: [
        for (final vibe in params.vibeReferencesV4)
          if (usesVibes &&
              vibe.enabled &&
              vibe.rawImageData != null &&
              (!params.capabilities.supportsEncodedVibeTransfer ||
                  vibe.needsEncodingForModel(params.model)))
            vibe.copyWith(rawImageData: snapshot(vibe.rawImageData!))
          else
            vibe,
      ],
    );
  }
}
