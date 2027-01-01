import 'dart:typed_data';

import '../../../../core/lfn/lfn_image_carrier.dart';
import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/network/request_builders/precise_reference_send_filter.dart';
import '../../../../core/services/anlas_calculator.dart';
import '../../../../core/utils/byte_content.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/nai_api_utils.dart';
import '../../../models/image/image_params.dart';

/// Inputs for engines that cannot issue a new, verifiable LFN original.
///
/// Suspect (corrupted/duplicate/ambiguous) LFN containers are always rejected.
/// Valid LFN carriers are stripped cleanly before outbound upload so third-party
/// APIs never receive LFN's encrypted provenance token, while the opaque
/// carrier payload is retained in memory so PNG outputs carry the provenance
/// chunk back without forging a fresh signature.
abstract final class LfnGenerationInput {
  static const protectedError = 'LFN: protected_input';

  // Only remember copies we own, never caller buffers or read-only views of
  // caller buffers. Batches and the direct transport can reuse the same copy.
  static final _checked = Expando<bool>();

  // Opaque carrier payload stripped from a checked snapshot (~1-2 KB), keyed
  // weakly by the frozen stripped bytes so outputs can retain provenance
  // without holding multi-MB source images in memory.
  static final _carrierPayloads = Expando<Uint8List>();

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

  /// Validates [bytes], rejects suspect LFN containers, and returns an
  /// immutable outbound copy with any valid `LFN-Watermark` carrier stripped
  /// (attaching the opaque payload weakly for [preserveCarrier]).
  static Uint8List snapshot(Uint8List bytes) {
    if (_checked[bytes] == true) return bytes;
    final stripped = LfnImageContainer.stripCarrier(bytes);
    final Uint8List frozen;
    if (stripped.carrierPayload == null) {
      frozen = freezeReference(bytes);
    } else {
      frozen = stripped.bytes;
      if (NAIApiUtils.isKnownNormalizedPreciseReferencePng(bytes)) {
        NAIApiUtils.markNormalizedPreciseReferencePng(frozen);
      }
      _carrierPayloads[frozen] = stripped.carrierPayload!;
    }
    _checked[frozen] = true;
    return frozen;
  }

  /// Returns the opaque `LFN-Watermark\x00<token>` payload associated with
  /// [bytes], whether already stripped by [snapshot] or still embedded in
  /// [bytes]. Rejects suspect containers.
  static Uint8List? carrierPayloadOf(Uint8List bytes) {
    final remembered = _carrierPayloads[bytes];
    if (remembered != null) return remembered;
    Uint8List? payload;
    final container = LfnImageContainer.inspect(
      bytes,
      onCarrier: (start, end) {
        payload = Uint8List.fromList(
          Uint8List.sublistView(bytes, start, end),
        ).asUnmodifiableView();
      },
    );
    if (container == LfnImageContainer.suspect) {
      throw const LfnProtectedImageException();
    }
    return payload;
  }

  /// Extracts the primary opaque carrier payload from the active inputs of
  /// [params], mirroring [prepareLegacy] so inactive tabs or disabled
  /// references never tag unrelated outputs.
  static Uint8List? carrierPayloadForParams(ImageParams params) {
    final source = params.sourceImage;
    if (source != null && params.action != ImageGenerationAction.generate) {
      final payload = carrierPayloadOf(source);
      if (payload != null) return payload;
    }
    for (final ref in resolveSendablePreciseReferences(params)) {
      final payload = carrierPayloadOf(ref.image);
      if (payload != null) return payload;
    }
    if (AnlasCalculator.usesVibeReferences(params)) {
      for (final vibe in params.vibeReferencesV4) {
        if (vibe.enabled &&
            vibe.rawImageData != null &&
            (!params.capabilities.supportsEncodedVibeTransfer ||
                vibe.needsEncodingForModel(params.model))) {
          final payload = carrierPayloadOf(vibe.rawImageData!);
          if (payload != null) return payload;
        }
      }
    }
    final mask = params.maskImage;
    if (mask != null && params.action == ImageGenerationAction.infill) {
      final payload = carrierPayloadOf(mask);
      if (payload != null) return payload;
    }
    return null;
  }

  /// Writes [carrierPayload] back onto an ordinary PNG [output] without
  /// re-encoding pixels or altering NovelAI metadata chunks.
  static Uint8List preserveCarrier(
    Uint8List? carrierPayload,
    Uint8List output,
  ) {
    if (carrierPayload == null) return output;
    if (detectImageExtensionFromHeader(output) != '.png') return output;
    if (LfnImageContainer.inspect(output) != LfnImageContainer.ordinary) {
      return output;
    }
    return LfnImageCarrier.preservePayload(carrierPayload, output);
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
