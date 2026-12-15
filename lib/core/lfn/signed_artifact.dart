import 'dart:async';

import 'package:crypto/crypto.dart';

/// A trusted adapter must bind the verdict to the exact file it submitted.
/// The public verification response alone does NOT contain a file digest.
typedef ArtifactScope = ({String origin, String owner, int epoch});

enum ArtifactPurpose { original, metadataStripped }

typedef VerifiedTransfer = ({
  ArtifactScope scope,
  ArtifactPurpose purpose,
  String sha256Hex,
  int length,
  bool valid,
  bool shaMatch,
});

/// A byte-preservation check, not an implementation of server cryptography.
/// Only the trusted ingestion layer may supply verify; never deserialize a
/// verdict from a picker, drag event, image header, model response or tool.
final class SignedArtifact {
  SignedArtifact._(this._proof);

  final VerifiedTransfer _proof;
  String get digest => _proof.sha256Hex;
  int get length => _proof.length;

  static Future<SignedArtifact> admit({
    required ArtifactScope scope,
    required ArtifactPurpose purpose,
    required Future<VerifiedTransfer> Function() verify,
    required Stream<List<int>> Function() readStaged,
    required ArtifactScope Function() current,
  }) async {
    if (scope.origin.isEmpty || scope.owner.isEmpty || current() != scope) {
      throw StateError('Missing or expired artifact scope');
    }
    final proof = await verify();
    if (!proof.valid ||
        !proof.shaMatch ||
        proof.length <= 0 ||
        proof.purpose != purpose ||
        proof.scope != scope ||
        current() != scope) {
      throw StateError('Unverified image');
    }
    final result = SignedArtifact._(proof);
    await result.checkCopy(current: current, purpose: purpose, read: readStaged);
    return result;
  }

  /// Check private staging or a still-pending destination before publication.
  /// The caller must hold an exclusive lease through the atomic commit.
  Future<void> checkCopy({
    required ArtifactScope Function() current,
    required ArtifactPurpose purpose,
    required Stream<List<int>> Function() read,
  }) async {
    if (current() != _proof.scope || purpose != _proof.purpose) {
      throw StateError('Artifact scope or purpose changed');
    }
    var size = 0;
    final checked = read().map((chunk) {
      if (chunk.length > length - size) throw StateError('Image too long');
      size += chunk.length;
      return chunk;
    });
    final hash = await sha256.bind(checked).single;
    if (current() != _proof.scope ||
        size != length ||
        hash.toString() != digest) {
      throw StateError('Image changed before commit');
    }
  }
}
