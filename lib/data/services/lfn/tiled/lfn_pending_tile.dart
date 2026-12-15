import 'dart:io';
import 'dart:typed_data';

import 'package:nai_launcher/core/lfn/lfn_image_container.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../lfn_session.dart';
import 'lfn_tile_job.dart';
import 'lfn_tile_transfer.dart';

/// Device-local retry buffer for an already purchased original. No gallery
/// entry, image extension, sidecar or delivery capability is created here.
/// One exclusive journal owns at most one pending original and its atomic write.
final class PendingTileOriginal {
  const PendingTileOriginal({this.supportDirectory});

  final Directory? supportDirectory;
  // Match the HTTP client's bound; never read an unbounded replacement file.
  static const _maxBytes = 128 * 1024 * 1024;

  Future<File> _file(String scope, TileJob job, {bool create = false}) async {
    final root = supportDirectory ?? await getApplicationSupportDirectory();
    final directory = Directory(p.join(root.path, 'lfn-tiled-pending'));
    if (create) await directory.create(recursive: true);
    final type = await FileSystemEntity.type(
      directory.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.directory &&
        (create || type != FileSystemEntityType.notFound)) {
      throw const LfnException('artifact_save');
    }
    final id = hashString('$scope:${job.key}:${job.original}');
    return File(p.join(directory.path, '$id.pending'));
  }

  /// The caller has already matched the whole PNG to the job's SHA-256.
  /// A carrier is necessary for a retry, never evidence of authenticity.
  Future<void> retain(
    String scope,
    TileJob job,
    Uint8List bytes, {
    required Future<void> Function() checkpoint,
  }) async {
    if (bytes.length > _maxBytes ||
        LfnImageContainer.inspect(bytes) != LfnImageContainer.carrier) {
      throw const LfnException('tiled_original');
    }
    final file = await _file(scope, job, create: true);
    final part = File('${file.path}.part');
    // Resolve the private storage location before flagging the journal. An
    // unavailable provider must not strand a server-only retry behind cleanup.
    await checkpoint();
    await _delete(part);
    await part.create(exclusive: true);
    try {
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(file.path);
    } finally {
      await _delete(part);
    }
  }

  /// Always repeat the content-address and geometry checks. A missing or
  /// corrupted buffer can be replaced only from the original job URL.
  Future<Uint8List?> read(String scope, TileJob job) async {
    try {
      final file = await _file(scope, job);
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final size = await file.length();
      if (size < 1 || size > _maxBytes) return null;
      final buffer = BytesBuilder(copy: false);
      await for (final part in file.openRead(0, size)) {
        buffer.add(part);
      }
      if (buffer.length != size) return null;
      final bytes = buffer.takeBytes().asUnmodifiableView();
      await validateTileOriginal(job, bytes);
      return bytes;
    } on Exception {
      // This is an optional cache: even a platform storage failure must leave
      // delivery from the retained server job available.
      return null;
    }
  }

  Future<void> clear(String scope, TileJob job) async {
    final file = await _file(scope, job);
    await _delete(File('${file.path}.part'));
    await _delete(file);
  }

  static Future<void> _delete(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file) {
      throw const LfnException('artifact_save');
    }
    await file.delete();
  }
}
