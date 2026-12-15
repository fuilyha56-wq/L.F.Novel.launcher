import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../utils/image_file_signature.dart';
import '../utils/isolate_pool.dart';
import 'lfn_image_container.dart';
import 'signed_artifact.dart';

/// A short-lived capability, not a persisted verification cache. A sidecar is
/// useful for identifying a local original but must never grant this lease.
final class LfnOriginalLease {
  LfnOriginalLease({
    required this.proof,
    required this.current,
    this.guest = false,
  });

  final bool guest;
  bool _claimed = false;
  bool _used = false;

  final SignedArtifact proof;
  final ArtifactScope Function() current;

  static const maxBytes = 25 * 1024 * 1024;
  static final _leases = <String, LfnOriginalLease>{};

  static Future<String> digest(Uint8List immutableBytes) =>
      ComputeGate().runIsolate(
        () => sha256.convert(immutableBytes).toString(),
        debugName: 'LFN original file digest',
      );

  static final _downloads = Expando<LfnOriginalLease>();

  void remember(Uint8List value) {
    current();
    _downloads[value] = this;
    if (guest) return;
    _leases.remove(proof.digest);
    if (_leases.length >= 64) _leases.remove(_leases.keys.first);
    _leases[proof.digest] = this;
  }

  static Future<LfnOriginalLease> require(Uint8List immutableBytes) async {
    if (immutableBytes.length > maxBytes) {
      throw const LfnProtectedImageException();
    }
    final download = _downloads[immutableBytes];
    if (download != null) {
      if (download.guest) {
        if (download._claimed) throw const LfnProtectedImageException();
        download._claimed = true;
      }
      download.current();
      return download;
    }
    final hash = await digest(immutableBytes);
    final lease = _leases[hash];
    if (lease == null) throw const LfnProtectedImageException();
    try {
      lease.current();
    } on Object {
      _leases.remove(hash);
      throw const LfnProtectedImageException();
    }
    return lease;
  }

  /// A recorded gallery path or sidecar is not proof that the file still
  /// contains the same original. Re-read it under the active session lease.
  Future<bool> matchesExistingFile(File file) async {
    if (guest) throw const LfnProtectedImageException();
    current();
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
      await proof.checkCopy(
        current: current,
        purpose: ArtifactPurpose.original,
        read: () => file.openRead(),
      );
      return true;
    } on FileSystemException {
      return false;
    } on StateError {
      current();
      return false;
    }
  }

  /// The caller supplies a new destination, never an existing original. The
  /// private .part and the destination share a directory and filesystem.
  Future<String> commit(
    Uint8List bytes,
    String path, {
    bool gallery = false,
  }) async {
    if (guest) {
      if (gallery || !_claimed || _used) {
        throw const LfnProtectedImageException();
      }
      _used = true;
    }
    final scope = current();
    final extension = detectImageExtensionFromHeader(bytes);
    if (extension == null ||
        p.extension(path).toLowerCase() != extension ||
        bytes.length != proof.length) {
      throw const LfnProtectedImageException();
    }
    final target = File(path);
    final id = const Uuid().v4();
    final part = File(p.join(target.parent.path, '.$id.part'));
    final sidecar = File('$path.lfn.json');
    await target.parent.create(recursive: true);
    await part.create(exclusive: true);
    var createdSidecar = false;
    var committed = false;
    try {
      current();
      await part.writeAsBytes(bytes, flush: true);
      await proof.checkCopy(
        current: current,
        purpose: ArtifactPurpose.original,
        read: () => part.openRead(),
      );
      if (gallery) {
        await sidecar.create(exclusive: true);
        createdSidecar = true;
        await sidecar.writeAsString(
          jsonEncode({
            'artifactId': id,
            'kind': 'original',
            'verificationVersion': 1,
            'ownerScope': sha256
                .convert(utf8.encode(jsonEncode([scope.origin, scope.owner])))
                .toString(),
            'sha256': proof.digest,
            'length': proof.length,
            'mime': extension == '.jpg'
                ? 'image/jpeg'
                : 'image/${extension.substring(1)}',
          }),
          flush: true,
        );
      }
      // No await in this section: an account transition in the main isolate
      // cannot interleave the last scope check with the final name change.
      current();
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FileSystemException('Destination already exists');
      }
      part.renameSync(path);
      committed = true;
      return path;
    } finally {
      if (!committed) {
        try {
          if (createdSidecar) await sidecar.delete();
        } finally {
          if (await part.exists()) await part.delete();
        }
      }
    }
  }

  Future<String> saveInGallery(Uint8List bytes, String root) {
    if (root.trim().isEmpty || !p.isAbsolute(root)) {
      throw const FileSystemException('Gallery directory unavailable');
    }
    final ext = detectImageExtensionFromHeader(bytes);
    return commit(
      bytes,
      p.join(root, 'LFN', '${const Uuid().v4()}$ext'),
      gallery: true,
    );
  }
}
