import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../single_message_transaction.dart';
import 'gallery_database_gateway.dart';
import 'gallery_tables.dart';

typedef GalleryFileInfo = ({String path, int size, int modified});

/// Immutable filesystem membership, deliberately independent of metadata IDs:
/// an admitted file may have no gallery_images row yet. A root only switches
/// generations after every batch has landed. An interrupted build never hides
/// the last good generation, including on connections with foreign_keys off.
class GalleryRootIndex {
  const GalleryRootIndex(this._gateway);

  final GalleryDatabaseGateway _gateway;
  static const _roots = GalleryTables.rootState;
  static const _files = GalleryTables.rootEntries;
  static const _images = GalleryTables.images;

  static const _invalidKey = 'Missing gallery root key';

  static Future<void> install(Database db) async {
    await db.applyAtomically((batch) {
      batch.execute('''CREATE TABLE IF NOT EXISTS $_roots (
        root_key TEXT PRIMARY KEY, active_epoch TEXT, building TEXT,
        last_complete INTEGER, total INTEGER NOT NULL DEFAULT 0, digest TEXT,
        revision INTEGER NOT NULL DEFAULT 0, verified_epoch TEXT
      )''');
      batch.execute('''CREATE TABLE IF NOT EXISTS $_files (
        root_key TEXT NOT NULL, epoch TEXT NOT NULL, file_path TEXT NOT NULL,
        modified_at INTEGER NOT NULL, file_size INTEGER NOT NULL,
        PRIMARY KEY(root_key,epoch,file_path)
      )''');
      batch.execute('''CREATE INDEX IF NOT EXISTS gallery_seek
        ON $_files(root_key,epoch,modified_at DESC,file_path DESC)''');
      batch.execute('''CREATE INDEX IF NOT EXISTS gallery_member_path
        ON $_files(file_path)''');
      // Shared by overlapping roots. Moving a path removes its old spelling;
      // only an actual directory listing can admit the destination.
      for (final event in ['DELETE', 'UPDATE OF file_path,is_deleted']) {
        final moved = event != 'DELETE';
        batch.execute(
          '''CREATE TRIGGER IF NOT EXISTS gallery_member_${moved ? 'move' : 'delete'}
          AFTER $event ON $_images
          ${moved ? 'WHEN OLD.file_path != NEW.file_path OR NEW.is_deleted != 0' : ''}
          BEGIN
            UPDATE $_roots SET total=total-1,digest=NULL,revision=revision+1
              WHERE (root_key,active_epoch) IN
              (SELECT root_key,epoch FROM $_files WHERE file_path=OLD.file_path);
            DELETE FROM $_files WHERE file_path=OLD.file_path;
          END''',
        );
      }
      batch.execute('''CREATE TRIGGER IF NOT EXISTS gallery_member_modified
        AFTER UPDATE OF modified_at,file_size ON $_images
        WHEN OLD.modified_at != NEW.modified_at OR OLD.file_size != NEW.file_size
        BEGIN
          UPDATE $_roots SET digest=NULL,revision=revision+1 WHERE root_key IN
            (SELECT root_key FROM $_files WHERE file_path=NEW.file_path);
          UPDATE $_files SET modified_at=NEW.modified_at,file_size=NEW.file_size
            WHERE file_path=NEW.file_path;
        END''');
    }, noResult: true);
  }

  Future<GalleryRootView?> open(String key) =>
      _gateway.execute('rootOpen', (db) async {
        final result = await db.rawQuery(
          '''SELECT active_epoch,total,revision FROM $_roots
      WHERE root_key=? AND active_epoch IS NOT NULL''',
          [key],
        );
        if (result.isEmpty) return null;
        final row = result.single;
        return GalleryRootView._(
          this,
          key,
          row['active_epoch']! as String,
          row['total']! as int,
          row['revision']! as int,
        );
      });

  /// Equal counts can hide a rename or an overwrite. Check only unverified
  /// generations, after publication and off the first-page path. Each query
  /// returns one summary and yields the shared SQLite isolate between chunks.
  Future<bool> needsMetadataScan(String key, bool Function() current) async {
    if (!current()) return false;
    final pending = await _gateway.execute(
      'rootUnverified',
      (db) => db.rawQuery(
        '''
      SELECT active_epoch AS epoch,revision FROM $_roots
      WHERE root_key=? AND active_epoch IS NOT NULL
        AND verified_epoch IS NOT active_epoch''',
        [key],
      ),
    );
    if (pending.isEmpty) return false;
    final epoch = pending.single['epoch']! as String;
    final revision = pending.single['revision']! as int;
    var after = '';
    while (current()) {
      final rows = await _gateway.execute(
        'rootCheckBatch',
        (db) => db.rawQuery(
          '''
        SELECT COUNT(*) AS n, MAX(e.file_path) AS last_path,
          MAX(i.id IS NULL OR i.is_deleted!=0 OR i.modified_at!=e.modified_at
              OR i.file_size!=e.file_size) AS missing
        FROM (SELECT file_path,modified_at,file_size FROM $_files
              WHERE root_key=? AND epoch=? AND file_path>?
              ORDER BY file_path LIMIT 512) e
        LEFT JOIN $_images i ON i.file_path=e.file_path''',
          [key, epoch, after],
        ),
      );
      final row = rows.single;
      if (row['missing'] == 1) return current();
      if ((row['n']! as int) < 512) break;
      after = row['last_path']! as String;
      await Future<void>.delayed(Duration.zero);
    }
    if (current()) {
      await _gateway.execute(
        'rootVerified',
        (db) => db.rawUpdate(
          '''
        UPDATE $_roots SET verified_epoch=?
        WHERE root_key=? AND active_epoch=? AND revision=?''',
          [epoch, key, epoch, revision],
        ),
      );
    }
    return false;
  }

  /// Caller passes one complete, consistently ordered directory walk. Sign
  /// in small slices; unchanged roots do not rewrite a six-figure index.
  Future<bool> publish(
    String key,
    List<GalleryFileInfo> files, {
    required bool Function() current,
  }) async {
    if (key.trim().isEmpty) throw ArgumentError(_invalidKey);
    const chunk = 160; // five parameters per row; portable SQLite limit 999
    final parts = <int>[];
    for (var start = 0; start < files.length; start += chunk) {
      if (!current()) return false;
      final end = min(start + chunk, files.length);
      parts.addAll(
        sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  for (var i = start; i < end; i++)
                    [files[i].path, files[i].modified, files[i].size],
                ]),
              ),
            )
            .bytes,
      );
      await Future<void>.delayed(Duration.zero);
    }
    if (!current()) return false;
    final digest = sha256.convert(parts).toString();
    final token = const Uuid().v4();
    final changed = await _gateway.execute('rootBegin', (db) async {
      final results = await db.applyAtomically((b) {
        b.rawInsert('INSERT OR IGNORE INTO $_roots(root_key) VALUES (?)', [
          key,
        ]);
        b.rawUpdate(
          '''UPDATE $_roots SET building=CASE WHEN digest=? THEN NULL ELSE ? END
          WHERE root_key=?''',
          [digest, token, key],
        );
        b.rawQuery('SELECT building FROM $_roots WHERE root_key=?', [key]);
      });
      return batchQueryRows(results.last).single['building'] == token;
    });
    if (changed) {
      for (var start = 0; start < files.length; start += chunk) {
        if (!current()) return false;
        final rows = files.sublist(start, min(start + chunk, files.length));
        final values = List.filled(rows.length, '(?,?,?,?,?)').join(',');
        await _gateway.execute(
          'rootStage',
          (db) => db.rawInsert(
            '''INSERT OR IGNORE INTO $_files(root_key,epoch,file_path,modified_at,file_size)
          VALUES $values''',
            [
              for (final f in rows) ...[key, token, f.path, f.modified, f.size],
            ],
          ),
        );
        await Future<void>.delayed(Duration.zero);
      }
      if (!current()) return false;
      final committed = await _gateway.execute(
        'rootPublish',
        (db) => db.rawUpdate(
          '''
        UPDATE $_roots SET active_epoch=?,building=NULL,last_complete=?,total=?,digest=?
        WHERE root_key=? AND building=? AND
        (SELECT COUNT(*) FROM $_files WHERE root_key=? AND epoch=?)=?''',
          [
            token,
            DateTime.now().millisecondsSinceEpoch,
            files.length,
            digest,
            key,
            token,
            key,
            token,
            files.length,
          ],
        ),
      );
      if (committed == 0) return false;
    }
    // Include remnants from other interrupted builds. Select epochs once
    // rather than walking the whole active generation for each small DELETE.
    final old = await _gateway.execute(
      'rootObsolete',
      (db) => db.rawQuery(
        '''
      SELECT DISTINCT epoch FROM $_files JOIN $_roots USING (root_key)
      WHERE root_key=? AND epoch IS NOT active_epoch AND epoch IS NOT building''',
        [key],
      ),
    );
    for (final row in old) {
      while (current()) {
        final n = await _gateway.execute(
          'rootCleanup',
          (db) => db.rawDelete(
            '''
          DELETE FROM $_files WHERE rowid IN
            (SELECT rowid FROM $_files WHERE root_key=? AND epoch=? LIMIT 512)''',
            [key, row['epoch']],
          ),
        );
        if (n < 512) break;
        await Future<void>.delayed(Duration.zero);
      }
    }
    return true;
  }
}

/// Anchors are scoped to one root, one published generation and one page
/// size. Jumping to an unseen arbitrary page uses OFFSET; adjacent pages seek.
class GalleryRootView {
  GalleryRootView._(
    this._index,
    this.key,
    this.epoch,
    this.total,
    this._revision,
  );
  final int _revision;
  final GalleryRootIndex _index;
  final String key;
  final String epoch;
  final int total;
  final _anchors = <(int, int), GalleryFileInfo>{};

  static String pageSql({required bool seek, required bool jump}) =>
      '''
    SELECT file_path,modified_at,file_size FROM ${GalleryTables.rootEntries}
    WHERE root_key=? AND epoch=?
    AND EXISTS (SELECT 1 FROM ${GalleryTables.rootState}
      WHERE root_key=? AND active_epoch=? AND total=? AND revision=?)
    ${seek ? 'AND (modified_at,file_path)<(?,?)' : ''}
    ORDER BY modified_at DESC,file_path DESC LIMIT ? ${jump ? 'OFFSET ?' : ''}''';

  Future<List<GalleryFileInfo>> read(int page, int size) async {
    if (page < 0 || size <= 0) throw ArgumentError('Invalid gallery page');
    final anchor = _anchors[(size, page)];
    final jump = anchor == null && page > 0;
    final sql = pageSql(seek: anchor != null, jump: jump);
    final rows = await _index._gateway.execute(
      'rootPage',
      (db) => db.rawQuery(sql, [
        key,
        epoch,
        key,
        epoch,
        total,
        _revision,
        if (anchor != null) ...[anchor.modified, anchor.path],
        size,
        if (jump) page * size,
      ]),
    );
    final files = [
      for (final row in rows)
        (
          path: row['file_path']! as String,
          modified: row['modified_at']! as int,
          size: row['file_size']! as int,
        ),
    ];
    if (files.isNotEmpty) _anchors[(size, page + 1)] = files.last;
    return files;
  }

  /// Force a fresh walk to replace malformed rows even if the directory's
  /// stored digest still matches. Never invalidate a newer generation.
  Future<void> markForRebuild() async {
    await _index._gateway.execute(
      'rootInvalidate',
      (db) => db.rawUpdate(
        '''
      UPDATE ${GalleryTables.rootState} SET digest=NULL
      WHERE root_key=? AND active_epoch=? AND revision=?''',
        [key, epoch, _revision],
      ),
    );
  }

  Future<int> countFavorites() =>
      _index._gateway.execute('rootFavoriteCount', (db) async {
        final rows = await db.rawQuery(
          '''
      SELECT COUNT(*) AS total FROM ${GalleryTables.favorites} f
      CROSS JOIN ${GalleryTables.images} i ON i.id=f.image_id
      CROSS JOIN ${GalleryTables.rootEntries} e ON e.file_path=i.file_path
      WHERE e.root_key=? AND e.epoch=? AND i.is_deleted=0''',
          [key, epoch],
        );
        return rows.single['total']! as int;
      });
}
