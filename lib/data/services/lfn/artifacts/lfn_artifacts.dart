import 'dart:convert';
import 'dart:typed_data';

import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/lfn/lfn_original_store.dart';
import '../../../../core/lfn/signed_artifact.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../repositories/gallery_folder_repository.dart';
import '../lfn_session.dart';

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

  static Future<void> _verify(LfnClient client, Uint8List value) async {
    final mime = switch (detectImageExtensionFromHeader(value)) {
      '.jpg' => 'image/jpeg',
      '.webp' => 'image/webp',
      '.png' => 'image/png',
      _ => throw const LfnException('artifact_format'),
    };
    final result = await client.post(
      '/api/images/verify-watermark',
      data: value,
      headers: {'content-type': mime},
    );
    if (result['valid'] != true || result['shaMatch'] != true) {
      throw const LfnException('artifact_invalid_signature');
    }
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
