import 'dart:convert';
import 'dart:typed_data';

import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/lfn/lfn_original_store.dart';
import '../../../../core/lfn/signed_artifact.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../repositories/gallery_folder_repository.dart';
import '../lfn_session.dart';

/// LFN image provenance taxonomy (`src/lib/image-provenance.ts`).
enum LfnImageProvenance {
  generated('generated'),
  processed('processed'),
  gallery('gallery'),
  shared('shared'),
  imported('imported');

  const LfnImageProvenance(this.value);

  final String value;

  static LfnImageProvenance? tryParse(Object? raw) {
    if (raw is! String) return null;
    for (final item in values) {
      if (item.value == raw) return item;
    }
    return null;
  }
}

/// Auxiliary alpha LSB + RGB FEC fallback verdict returned by
/// `POST /api/images/verify-watermark` when the V2 container signature fails or
/// is absent. Never grants `valid: true` or original-file authenticity.
class LfnAlphaWatermarkResult {
  const LfnAlphaWatermarkResult({
    this.kind,
    required this.pixelsMatch,
    this.recoveredPixels,
  });

  factory LfnAlphaWatermarkResult.fromJson(Map<String, dynamic> json) {
    return LfnAlphaWatermarkResult(
      kind: LfnImageProvenance.tryParse(json['kind']),
      pixelsMatch: json['pixelsMatch'] == true,
      recoveredPixels: (json['recoveredPixels'] as num?)?.toInt(),
    );
  }

  final LfnImageProvenance? kind;
  final bool pixelsMatch;
  final int? recoveredPixels;
}

/// Admin-only verified watermark claim subset returned by
/// `POST /api/images/verify-watermark` when caller holds `audits` permission.
class LfnWatermarkPayload {
  const LfnWatermarkPayload({
    this.schema,
    this.requestId,
    this.sha256,
    this.timestamp,
    this.model,
    this.domain,
    this.issuer,
    this.label,
    this.source,
    this.metadataStripped,
  });

  factory LfnWatermarkPayload.fromJson(Map<String, dynamic> json) {
    return LfnWatermarkPayload(
      schema: json['schema']?.toString(),
      requestId: json['requestId']?.toString(),
      sha256: json['sha256']?.toString(),
      timestamp: json['timestamp']?.toString(),
      model: json['model']?.toString(),
      domain: json['domain']?.toString(),
      issuer: json['issuer']?.toString(),
      label: json['label']?.toString(),
      source: json['source']?.toString(),
      metadataStripped: json['metadataStripped'] is bool
          ? json['metadataStripped'] as bool
          : null,
    );
  }

  final String? schema;
  final String? requestId;
  final String? sha256;
  final String? timestamp;
  final String? model;
  final String? domain;
  final String? issuer;
  final String? label;
  final String? source;
  final bool? metadataStripped;
}

/// Structured result of `POST /api/images/verify-watermark`.
class LfnWatermarkVerification {
  const LfnWatermarkVerification({
    required this.valid,
    required this.shaMatch,
    this.legacy = false,
    this.encrypted = false,
    this.kind,
    this.alphaEmbedded = false,
    this.alpha,
    this.recordFound,
    this.payload,
    this.error,
  });

  factory LfnWatermarkVerification.fromJson(Map<String, dynamic> json) {
    final alphaRaw = json['alpha'];
    final payloadRaw = json['payload'];
    return LfnWatermarkVerification(
      valid: json['valid'] == true,
      shaMatch: json['shaMatch'] == true,
      legacy: json['legacy'] == true,
      encrypted: json['encrypted'] == true,
      kind: LfnImageProvenance.tryParse(json['kind']),
      alphaEmbedded: json['alphaEmbedded'] == true,
      alpha: alphaRaw is Map<String, dynamic>
          ? LfnAlphaWatermarkResult.fromJson(alphaRaw)
          : (alphaRaw is Map
                ? LfnAlphaWatermarkResult.fromJson(
                    Map<String, dynamic>.from(alphaRaw),
                  )
                : null),
      recordFound: json['recordFound'] is bool
          ? json['recordFound'] as bool
          : null,
      payload: payloadRaw is Map<String, dynamic>
          ? LfnWatermarkPayload.fromJson(payloadRaw)
          : (payloadRaw is Map
                ? LfnWatermarkPayload.fromJson(
                    Map<String, dynamic>.from(payloadRaw),
                  )
                : null),
      error: json['error']?.toString(),
    );
  }

  final bool valid;
  final bool shaMatch;
  final bool legacy;
  final bool encrypted;
  final LfnImageProvenance? kind;
  final bool alphaEmbedded;
  final LfnAlphaWatermarkResult? alpha;
  final bool? recordFound;
  final LfnWatermarkPayload? payload;
  final String? error;

  bool get isVerifiedOriginal => valid && shaMatch;
}

/// Only submit originals obtained from this issuer, or user-selected files
/// after explicit confirmation. A public verdict is not proof of authorship.
abstract final class LfnArtifacts {
  static const maxOriginalBytes = LfnOriginalLease.maxBytes;

  static Future<bool> isProtected(Uint8List bytes) async =>
      LfnImageContainer.inspect(bytes) != LfnImageContainer.ordinary;

  static Uint8List _snapshot(Uint8List bytes) {
    if (bytes.length > maxOriginalBytes) {
      throw const LfnException('artifact_too_large', status: 413);
    }
    final value = Uint8List.fromList(bytes).asUnmodifiableView();
    if (value.isEmpty ||
        LfnImageContainer.inspect(value) != LfnImageContainer.carrier) {
      throw const LfnException('artifact_signature_missing');
    }
    return value;
  }

  static String _mimeFor(Uint8List value) =>
      switch (detectImageExtensionFromHeader(value)) {
        '.jpg' => 'image/jpeg',
        '.webp' => 'image/webp',
        '.png' => 'image/png',
        _ => throw const LfnException('artifact_format'),
      };

  static Future<LfnWatermarkVerification> _verify(
    LfnClient client,
    Uint8List value, {
    bool requireValid = true,
  }) async {
    final mime = _mimeFor(value);
    final result = await client.post(
      '/api/images/verify-watermark',
      data: value,
      headers: {'content-type': mime},
    );
    final verification = LfnWatermarkVerification.fromJson(result);
    if (requireValid && !verification.isVerifiedOriginal) {
      throw const LfnException('artifact_invalid_signature');
    }
    return verification;
  }

  /// Queries `POST /api/images/verify-watermark` for any supported image
  /// (including files without a container `LFN-Watermark` chunk so server-side
  /// alpha LSB + RGB FEC fallback can inspect them). Never grants an
  /// [LfnOriginalLease].
  static Future<LfnWatermarkVerification> inspectWatermark(
    LfnClient client,
    Uint8List bytes,
  ) async {
    if (bytes.isEmpty) {
      throw const LfnException('artifact_format');
    }
    if (bytes.length > maxOriginalBytes) {
      throw const LfnException('artifact_too_large', status: 413);
    }
    final value = Uint8List.fromList(bytes).asUnmodifiableView();
    return _verify(client, value, requireValid: false);
  }

  /// A guest can preview same-origin media. An explicit download may also
  /// request a one-use desktop export tied to the current dialog and access.
  static Future<Uint8List> verifyPublicOriginal(
    LfnClient client,
    Uint8List bytes, {
    bool Function()? isCurrent,
  }) async {
    if (isCurrent == null) {
      final value = _snapshot(bytes);
      await _verify(client, value);
      return value;
    }
    final origin = client.origin;
    ArtifactScope current() {
      if (!isCurrent() || client.origin != origin) {
        throw const LfnException('artifact_scope_changed');
      }
      return (
        origin: origin,
        owner: 'online-download',
        epoch: identityHashCode(client),
      );
    }

    final value = await _admit(client, bytes, current, guest: true);
    current();
    return value.bytes;
  }

  static ArtifactScope Function() _scopeGuard(LfnSession session) {
    final expected = (
      origin: session.origin,
      owner: jsonEncode([session.accountId, session.ownerId]),
      epoch: session.epoch,
    );
    return () {
      session.checkCurrent();
      if (!session.isCurrent ||
          session.accountId.isEmpty ||
          session.ownerId.isEmpty ||
          session.origin.isEmpty ||
          session.origin != session.client.origin ||
          session.epoch != expected.epoch ||
          session.origin != expected.origin ||
          jsonEncode([session.accountId, session.ownerId]) != expected.owner) {
        throw const LfnException('artifact_scope_changed');
      }
      return expected;
    };
  }

  static Future<({Uint8List bytes, LfnOriginalLease lease})> _admit(
    LfnClient client,
    Uint8List bytes,
    ArtifactScope Function() current, {
    bool guest = false,
  }) async {
    final scope = current();
    final value = _snapshot(bytes);
    final proof = await SignedArtifact.admit(
      scope: scope,
      current: current,
      purpose: ArtifactPurpose.original,
      readStaged: () => _stagedChunks(value),
      verify: () async {
        // The public response does not contain a digest of the signed file.
        // Hash the same private, immutable byte view used as the request body.
        final hash = await LfnOriginalLease.digest(value);
        current();
        await _verify(client, value);
        current();
        return (
          scope: scope,
          purpose: ArtifactPurpose.original,
          sha256Hex: hash,
          length: value.length,
          valid: true,
          shaMatch: true,
        );
      },
    );
    final lease = LfnOriginalLease(proof: proof, current: current, guest: guest)
      ..remember(value);
    return (bytes: value, lease: lease);
  }

  static Stream<List<int>> _stagedChunks(Uint8List value) async* {
    const stride = 256 * 1024;
    for (var i = 0; i < value.length; i += stride) {
      final end = i + stride;
      yield Uint8List.sublistView(
        value,
        i,
        end < value.length ? end : value.length,
      );
      if (end < value.length) await Future<void>.delayed(Duration.zero);
    }
  }

  static Future<Uint8List> verifyOriginal(
    LfnSession session,
    Uint8List bytes,
  ) async {
    final admitted = await _admit(session.client, bytes, _scopeGuard(session));
    session.checkCurrent();
    return admitted.bytes;
  }

  static Future<String> saveOriginal(
    LfnSession session,
    Uint8List bytes,
  ) async {
    final admitted = await _admit(session.client, bytes, _scopeGuard(session));
    final root = await GalleryFolderRepository.instance.getRootPath();
    session.checkCurrent();
    if (root == null) throw const LfnException('artifact_gallery_missing');
    return admitted.lease.saveInGallery(admitted.bytes, root);
  }
}
