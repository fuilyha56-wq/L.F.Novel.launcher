import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:nai_launcher/core/database/database_manager.dart';
import 'package:nai_launcher/core/lfn/lfn_original_store.dart';
import 'package:nai_launcher/core/utils/decoded_image_size.dart';
import 'package:nai_launcher/core/utils/isolate_pool.dart';
import 'package:path/path.dart' as p;

import '../artifacts/lfn_artifacts.dart';
import '../lfn_session.dart';
import 'lfn_tile_job.dart';
import 'lfn_tile_plan.dart';

const _chunk = 4 * 1024 * 1024;

/// Read a single open file version. A short read or a growing source invalidates
/// the selection rather than silently uploading a different file or a prefix.
Stream<Uint8List> _readFile(String path, int length) async* {
  try {
    final reader = await File(path).open();
    try {
      if (await reader.length() != length) {
        throw const LfnException('tiled_source');
      }
      for (var start = 0; start < length; start += _chunk) {
        final count = math.min(_chunk, length - start);
        final bytes = await reader.read(count);
        if (bytes.length != count) throw const LfnException('tiled_source');
        yield bytes;
      }
      if (await reader.length() != length) {
        throw const LfnException('tiled_source');
      }
    } finally {
      await reader.close();
    }
  } on FileSystemException {
    throw const LfnException('tiled_source');
  }
}

/// Only preview-sized selections retain their encoded bytes. Header, preview,
/// whole-file hash and per-upload-chunk hashes come from exactly the same read.
final class LfnTileSource {
  LfnTileSource._(
    this.size,
    this.length,
    this.digest,
    this.file,
    this._bytes, [
    this._chunkHashes = const [],
  ]);

  final List<String> _chunkHashes;

  final (int, int) size;
  final int length;
  final String digest;
  final File? file;
  final Uint8List? _bytes;
  Uint8List? get previewBytes => _bytes;

  LfnTilePlan plan(int scale) => LfnTilePlan(size.$1, size.$2, scale);

  static Future<LfnTileSource> fromBytes(Uint8List input) async {
    final size = DecodedImageSize.readHeader(input);
    if (size == null) throw const LfnException('tiled_source');
    final bytes = Uint8List.fromList(input).asUnmodifiableView();
    return LfnTileSource._(
      size,
      bytes.length,
      await LfnOriginalLease.digest(bytes),
      null,
      bytes,
    );
  }

  static Future<LfnTileSource> fromFile(File file) async {
    final length = await file.length();
    if (length < 1 || length > 6 * 1024 * 1024 * 1024) {
      throw const LfnException('tiled_source');
    }
    final path = file.path;
    final (
      size,
      digest,
      hashes,
      preview,
    ) = await ComputeGate().runIsolate(() async {
      final chunks = <String>[];
      final buffer = length <= LfnArtifacts.maxOriginalBytes
          ? BytesBuilder(copy: false)
          : null;
      (int, int)? header;
      final stream = _readFile(path, length).map((chunk) {
        if (chunks.isEmpty) {
          header = DecodedImageSize.readHeader(chunk);
          if (header == null && buffer == null) {
            throw const LfnException('tiled_source');
          }
        }
        buffer?.add(chunk);
        chunks.add(sha256.convert(chunk).toString());
        return chunk;
      });
      final hash = (await sha256.bind(stream).single).toString();
      final bytes = buffer?.takeBytes();
      final geometry =
          header ?? (bytes == null ? null : DecodedImageSize.readHeader(bytes));
      if (geometry == null) throw const LfnException('tiled_source');
      return (geometry, hash, chunks, bytes);
    });
    return LfnTileSource._(
      size,
      length,
      digest,
      file,
      preview?.asUnmodifiableView(),
      hashes,
    );
  }

  Stream<Uint8List> _chunks() async* {
    final path = file?.path;
    if (path == null) {
      for (var start = 0; start < length; start += _chunk) {
        yield Uint8List.sublistView(
          _bytes!,
          start,
          math.min(start + _chunk, length),
        );
      }
      return;
    }
    var index = 0;
    await for (final bytes in _readFile(path, length)) {
      // A size or mtime comparison would miss same-length edits. Validate the
      // exact private buffer before PUT, not just the server's final digest.
      if (await LfnOriginalLease.digest(bytes) != _chunkHashes[index++]) {
        throw const LfnException('tiled_source');
      }
      yield bytes;
    }
  }

  Future<String> upload(LfnSession session, CancelToken? token) async {
    void check() {
      session.checkCurrent();
      if (token?.isCancelled == true) {
        throw const LfnException('tiled_cancelled');
      }
    }

    check();
    final client = session.client;
    var response = await client.post(
      tileSource,
      data: {'bytes': length, 'digest': digest},
      cancelToken: token,
    );
    final id = response['id'];
    if (id is! String || id.isEmpty) throw const LfnException('tiled_protocol');
    // Even a cache hit must still refer to the file the user selected.
    if (response.containsKey('preview')) {
      check();
      if (file != null) {
        await for (final _ in _chunks()) {
          check();
        }
      }
    } else {
      var finalizing = false;
      try {
        check();
        var offset = 0;
        await for (final chunk in _chunks()) {
          check();
          final ack = await client.put(
            tileSource,
            query: {'id': id, 'offset': offset},
            data: chunk,
            cancelToken: token,
          );
          check();
          if (ack['offset'] is! int || ack['offset'] != offset + chunk.length) {
            throw const LfnException('tiled_offset', status: 409);
          }
          offset = ack['offset'] as int;
        }
        check();
        finalizing = true;
        response = await client.post(
          tileSource,
          query: {'id': id},
          cancelToken: token,
        );
      } catch (error) {
        // A lost finalization response may already have made this source
        // reusable by other drafts. Only delete a definitely incomplete upload.
        final rejected =
            error is LfnException &&
            const {400, 409, 413, 415, 422}.contains(error.status);
        if (session.isCurrent && (!finalizing || rejected)) {
          try {
            await client.delete(tileSource, query: {'id': id});
          } on LfnException {
            // The server also expires abandoned uploads. Keep the first error.
          }
        }
        rethrow;
      }
    }
    check();
    if (response['id'] != id ||
        response['width'] != size.$1 ||
        response['height'] != size.$2) {
      throw const LfnException('tiled_geometry');
    }
    return id;
  }
}

/// A path from a previous run proves neither that the user still has the file
/// nor that the file has not been edited. A resumed delivery must also renew
/// the signature verdict in its current session, not trust the journal alone.
Future<void> checkTileReceipt(
  LfnSession session,
  TileJob job,
  bool renew,
) async {
  session.checkCurrent();
  final path = job.savedPath!;
  const changed = LfnException('artifact_delivery_changed');
  final file = File(path);
  if (!p.isAbsolute(path) ||
      await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
    throw changed;
  }
  final stat = await file.stat();
  final length = stat.size;
  if (length <= 0 || length > LfnArtifacts.maxOriginalBytes) throw changed;
  if (renew) {
    // Bounded even if another process replaces the file with a larger one.
    final buffer = BytesBuilder(copy: false);
    await for (final part in file.openRead(0, length)) {
      buffer.add(part);
    }
    final bytes = buffer.takeBytes();
    if (bytes.length != length) throw changed;
    try {
      await validateTileOriginal(job, bytes);
    } on LfnException {
      throw changed;
    }
    session.checkCurrent();
    await LfnArtifacts.verifyOriginal(session, bytes);
  } else {
    final digest = await ComputeGate().runIsolate(
      () async =>
          (await sha256.bind(File(path).openRead(0, length)).single).toString(),
    );
    if (!job.original!.endsWith('/$digest.png')) throw changed;
  }
  final current = await file.stat();
  if (current.size != length ||
      current.modified != stat.modified ||
      current.changed != stat.changed ||
      await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
    throw changed;
  }
  session.checkCurrent();
}

/// Registration is idempotent and does not modify the saved PNG.
Future<void> registerTileOriginal(LfnSession session, TileJob job) async {
  session.checkCurrent();
  final path = job.savedPath!;
  final stat = await File(path).stat();
  if (stat.size <= 0 || stat.size > LfnArtifacts.maxOriginalBytes) {
    throw const LfnException('artifact_delivery_changed');
  }
  final ds = (await DatabaseManager.initialize()).galleryDataSource;
  if (ds == null) throw const LfnException('artifact_index');
  if (await ds.getImageIdByPath(path) == null) {
    session.checkCurrent();
    final plan = job.plan;
    await ds.upsertImage(
      filePath: path,
      fileName: p.basename(path),
      fileSize: stat.size,
      createdAt: stat.modified,
      modifiedAt: stat.modified,
      width: plan.outputWidth,
      height: plan.outputHeight,
      aspectRatio: plan.outputWidth / plan.outputHeight,
    );
  }
  session.checkCurrent();
}

/// Bind the downloaded body to the specific job's content-addressed PNG before
/// the shared artifact service verifies the issuer and atomically commits it.
Future<void> validateTileOriginal(TileJob job, Uint8List bytes) async {
  final path = job.original;
  if (bytes.length > LfnArtifacts.maxOriginalBytes) {
    throw const LfnException('tiled_size', status: 413);
  }
  if (path == null ||
      !job.validOriginal(path) ||
      bytes.length < 57 ||
      DecodedImageSize.readHeader(bytes) !=
          (job.plan.outputWidth, job.plan.outputHeight)) {
    throw const LfnException('tiled_original');
  }
  final view = ByteData.sublistView(bytes);
  var image = false;
  var ended = false;
  for (var start = 8; start <= bytes.length - 12;) {
    final length = view.getUint32(start);
    final end = start + length + 12;
    final kind = view.getUint32(start + 4);
    if (end > bytes.length ||
        (start == 8 && (kind != 0x49484452 || length != 13)) ||
        (start != 8 && kind == 0x49484452) ||
        kind == 0x6163544c) {
      throw const LfnException('tiled_original');
    }
    if (kind == 0x49444154 && length > 0) image = true;
    if (kind == 0x49454e44) {
      ended =
          end == bytes.length &&
          length == 0 &&
          view.getUint32(end - 4) == 0xae426082;
      break;
    }
    start = end;
  }
  if (!image ||
      !ended ||
      !path.endsWith('/${await LfnOriginalLease.digest(bytes)}.png')) {
    throw const LfnException('tiled_original');
  }
}
