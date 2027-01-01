import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:image/image.dart' as img;
import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/database/datasources/gallery_root_index.dart';
import 'package:lfn_launcher/core/database/datasources/gallery_tables.dart';
import 'package:lfn_launcher/data/models/gallery/local_image_record.dart';
import 'package:lfn_launcher/data/models/gallery/nai_image_metadata.dart';
import 'package:lfn_launcher/data/services/gallery/gallery_filter_service.dart';
import 'package:lfn_launcher/data/services/gallery/gallery_image_files.dart';
import 'package:lfn_launcher/data/services/gallery/gallery_stream_scanner.dart';
import 'package:lfn_launcher/data/services/gallery/local_gallery_query.dart';
import 'package:lfn_launcher/data/services/gallery/local_gallery_repository.dart';
import 'package:lfn_launcher/data/services/gallery/unified_gallery_service.dart';
import 'package:lfn_launcher/data/services/metadata/isolate_metadata_service.dart';
import 'package:lfn_launcher/presentation/providers/local_gallery_provider.dart';
import 'package:path/path.dart' as p;

import '../../helpers/gallery_database_sandbox.dart';

class _LiveGallery extends Mock implements LocalGalleryService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sandbox = useGalleryDatabaseSandbox('gallery_root_index_');
  late GalleryRootIndex index;
  late Directory root;
  late String key;

  bool current() => true;
  GalleryFileInfo file(int number, {int? timestamp}) => (
    path: p.join(root.path, '${number.toString().padLeft(6, '0')}.png'),
    size: 1000 + number,
    modified: timestamp ?? number ~/ 15,
  );

  setUp(() async {
    root = await Directory(p.join(sandbox.root.path, 'root_%')).create();
    index = sandbox.dataSource.roots;
    key = LocalGalleryRepository.rootKey(root.path);
  });

  test(
    'keyset ties, arbitrary jumps, page-size change and root isolation',
    () async {
      final members = List.generate(381, (i) => file(380 - i));
      expect(await index.open(key), isNull);
      expect(await index.publish(key, members, current: current), isTrue);
      expect(
        await index.publish('${key}x', [file(999)], current: current),
        isTrue,
      );
      final view = (await index.open(key))!;
      expect(view.total, members.length);
      expect(await view.read(0, 17), members.take(17));
      expect(await view.read(1, 17), members.skip(17).take(17));
      expect(await view.read(5, 17), members.skip(85).take(17));
      expect(await view.read(1, 25), members.skip(25).take(25));
      final result = <GalleryFileInfo>[];
      for (var page = 0; page < 8; page++) {
        result.addAll(await view.read(page, 50));
      }
      expect(result, members);
      expect(await view.read(8, 50), isEmpty);
      expect(await index.publish(key, members, current: current), isTrue);
      expect((await index.open(key))!.epoch, view.epoch);
      expect(await index.publish(key, [], current: current), isTrue);
      expect((await index.open(key))!.total, 0);
      expect(await view.read(0, 50), isEmpty);
      expect((await index.open('${key}x'))!.total, 1);
    },
  );

  test(
    'interruption and duplicate paths never promote partial membership',
    () async {
      final original = [file(1)];
      await index.publish(key, original, current: current);
      final previous = (await index.open(key))!;
      var checkpoints = 0;
      final changed = List.generate(400, (i) => file(401 - i));
      final incomplete = await index.publish(
        key,
        changed,
        current: () => ++checkpoints <= 5,
      );
      expect(incomplete, isFalse);
      expect(
        await index.publish(key, [file(7), file(7)], current: current),
        isFalse,
      );
      expect((await index.open(key))!.epoch, previous.epoch);
      expect(await previous.read(0, 50), original);
      await index.publish(key, changed, current: current);
      expect((await index.open(key))!.total, changed.length);
      expect(await previous.read(0, 50), isEmpty);
    },
  );

  test(
    'the live repository publishes once and releases stale scan proofs',
    () async {
      final repo = LocalGalleryRepository(dataSource: sandbox.dataSource)
        ..cacheRootIndex = true;
      addTearDown(repo.invalidateListing);
      final filePath = file(1).path;
      await File(filePath).writeAsBytes([1, 2, 3]);
      await repo.findGalleryFiles(root.path);
      final stats = repo.takeStats();
      expect(stats[filePath]?.size, 3);
      expect(repo.takeStats(), isEmpty);
      expect(repo.isCompleteListing(root.path, stats), isTrue);
      expect(await repo.needsMetadataScan(root.path, stats), isTrue);
      final saved = (await index.open(key))!;
      expect(saved.total, 1);
      expect((await saved.read(0, 50)).single.path, filePath);
      await repo.findGalleryFiles(root.path);
      expect(repo.isCompleteListing(root.path, stats), isFalse);
      final next = repo.takeStats();
      expect(await repo.needsMetadataScan(root.path, next), isTrue);
      expect((await index.open(key))?.epoch, saved.epoch);
      repo.invalidateListing();
      expect(repo.isCompleteListing(root.path, next), isFalse);
    },
  );

  test('equal counts cannot hide a replacement or changed file', () async {
    final member = file(1);
    await index.publish(key, [member], current: current);
    expect(await index.needsMetadataScan(key, current), isTrue);
    await sandbox.dataSource.upsertImage(
      filePath: member.path,
      fileName: p.basename(member.path),
      fileSize: member.size,
      createdAt: DateTime.utc(2026),
      modifiedAt: DateTime.fromMillisecondsSinceEpoch(member.modified),
    );
    expect(await index.needsMetadataScan(key, current), isFalse);
    expect(await index.needsMetadataScan(key, current), isFalse);
    await index.publish(key, [file(1, timestamp: 23)], current: current);
    expect(await index.needsMetadataScan(key, current), isTrue);
    await index.publish(key, [file(2)], current: current);
    expect(await index.needsMetadataScan(key, () => false), isFalse);
    expect(await index.needsMetadataScan(key, current), isTrue);
  });

  test(
    'overlapping roots and favorite counts follow metadata changes',
    () async {
      final member = file(1);
      final other = file(6);
      final source = sandbox.dataSource;
      Future<int> upsert(int modified) => source.upsertImage(
        filePath: member.path,
        fileName: p.basename(member.path),
        fileSize: member.size,
        createdAt: DateTime(2026),
        modifiedAt: DateTime.fromMillisecondsSinceEpoch(modified),
      );
      final id = await upsert(0);
      await index.publish(key, [other, member], current: current);
      await index.publish('nested', [member], current: current);
      expect(await source.toggleFavorite(id), isTrue);
      expect(await (await index.open(key))!.countFavorites(), 1);
      await upsert(9999);
      for (final name in [key, 'nested']) {
        final view = (await index.open(name))!;
        final first = (await view.read(0, 1)).single;
        expect(first.path, member.path);
        expect(first.modified, 9999);
      }
      await source.batchMarkAsDeleted([member.path]);
      expect((await index.open(key))!.total, 1);
      expect((await index.open('nested'))!.total, 0);
      expect(await (await index.open(key))!.countFavorites(), 0);
    },
  );

  GalleryStreamScanner createScanner() {
    final metadata = IsolateMetadataService.forTesting();
    final scanner = GalleryStreamScanner.forTesting(
      dataSource: sandbox.dataSource,
      metadataService: metadata,
    );
    addTearDown(() async {
      await scanner.dispose();
      metadata.dispose();
    });
    return scanner;
  }

  test(
    'a plain PNG replacing a tagged file retires both search indexes',
    () async {
      final source = sandbox.dataSource;
      final member = file(1);
      final before = DateTime.utc(2025);
      final id = await source.upsertImageWithMetadata(
        filePath: member.path,
        fileName: p.basename(member.path),
        fileSize: member.size,
        createdAt: before,
        modifiedAt: before,
        metadata: const NaiImageMetadata(prompt: 'lighthouse'),
        statusWithoutMetadata: MetadataStatus.failed,
        lastScannedAt: before,
      );
      expect(await source.toggleFavorite(id), isTrue);
      expect(await source.searchFullText('lighthouse'), [id]);
      expect(await source.advancedSearch(textQuery: 'lighthouse'), [id]);
      final image = await File(
        member.path,
      ).writeAsBytes(img.encodePng(img.Image(width: 2, height: 2)));
      final scanner = createScanner();
      await scanner.startScanning(root);
      expect(await source.getImageIdByPath(member.path), id);
      expect((await source.getImageById(id))?.fileSize, await image.length());
      expect(await source.isFavorite(id), isTrue);
      expect((await source.getMetadataByImageIds([id]))[id], isNull);
      expect(await source.searchFullText('lighthouse'), isEmpty);
      expect(await source.advancedSearch(textQuery: 'lighthouse'), isEmpty);
      await source.upsertMetadata(
        id,
        const NaiImageMetadata(prompt: 'sailboat'),
      );
      expect(await source.searchFullText('sailboat'), [id]);
    },
  );

  LocalGalleryQuery liveQuery() => LocalGalleryQuery(
    repository: LocalGalleryRepository(dataSource: sandbox.dataSource),
    filterService: GalleryFilterService(sandbox.dataSource),
  );

  test('newer favorites outside the root do not hide its only match', () async {
    final source = sandbox.dataSource;
    final local = File(p.join(root.path, 'seaside.png'));
    for (var i = 0; i < 6; i++) {
      final path = i == 0
          ? local.path
          : p.join(sandbox.root.path, 'other', 'seaside$i.png');
      final id = await source.upsertImage(
        filePath: path,
        fileName: p.basename(path),
        fileSize: 12,
        createdAt: DateTime.utc(2025),
        modifiedAt: DateTime.utc(2025, 1, 1 + i),
      );
      await source.toggleFavorite(id);
    }
    final query = liveQuery()..replaceAll([local]);
    for (final criteria in const [
      FilterCriteria(showFavoritesOnly: true),
      FilterCriteria(albumId: 'favorites'),
      FilterCriteria(minFileSize: 10),
      FilterCriteria(searchQuery: 'seaside', showFavoritesOnly: true),
      FilterCriteria(searchQuery: 'seaside', albumId: 'favorites'),
    ]) {
      await query.applyFilter(criteria);
      expect(query.getFilteredImagePaths(), [
        local.path,
      ], reason: criteria.cacheKey);
    }
    await source.toggleFavorite((await source.getImageIdByPath(local.path))!);
    await query.applyFilter(const FilterCriteria(showFavoritesOnly: true));
    expect(query.getFilteredImagePaths(), isEmpty);
    expect(await query.getPage(6), isEmpty);
    query.clear();
    expect(await query.getPage(6), isEmpty);
  });

  test('a broad text hit set is limited only after other criteria', () async {
    final source = sandbox.dataSource;
    await source.execute(
      'seedBroadTextSearch',
      (db) => db.execute('''
      WITH RECURSIVE seq(n) AS (
        SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n < 1200
      )
      INSERT INTO ${GalleryTables.images} (
        file_path,file_name,file_size,created_at,modified_at,indexed_at
      ) SELECT 'library/'||n||'.png','sailboat'||n||'.png',n,1,n,n FROM seq
    '''),
    );
    final oldest = (await source.getImageIdByPath('library/1.png'))!;
    await source.toggleFavorite(oldest);
    final results = await source.advancedSearch(
      textQuery: 'sailboat',
      limit: -1,
    );
    expect(results, hasLength(1200));
    expect(results.last, oldest);
    expect(await source.getImagePathsByIds(results), hasLength(1200));
    expect(
      await source.advancedSearch(
        textQuery: 'sailboat',
        favoritesOnly: true,
        limit: 1,
      ),
      [oldest],
    );
    expect(
      await source.advancedSearch(
        textQuery: 'sailboat',
        maxFileSize: 2,
        limit: 1,
      ),
      [results[1198]],
    );
  });

  test(
    'a partial scan never deletes unseen or unrelated gallery records',
    () async {
      final source = sandbox.dataSource;
      final scanner = createScanner();
      final sameRoot = file(1).path;
      final hidden = p.join(root.path, '.hidden', 'old.png');
      final otherRoot = p.join(sandbox.root.path, 'other', 'other.png');
      for (final path in [sameRoot, hidden, otherRoot]) {
        await source.upsertImage(
          filePath: path,
          fileName: p.basename(path),
          fileSize: 1,
          createdAt: DateTime(2026),
          modifiedAt: DateTime(2026),
        );
      }
      await scanner.startScanning(
        root,
        fileSnapshot: const [],
        unreadDirectories: [root],
      );
      expect(await source.countImages(), 3);
      await scanner.startScanning(
        root,
        fileSnapshot: const [],
        isCompleteSnapshot: () => false,
      );
      expect(await source.countImages(), 3);
      await scanner.startScanning(root);
      expect(await source.getImageIdByPath(sameRoot), isNull);
      expect(await source.getImageIdByPath(hidden), isNotNull);
      expect(await source.getImageIdByPath(otherRoot), isNotNull);
    },
  );

  for (final copies in [1, 2]) {
    test(
      'only a unique rename inherits the original favorite ($copies targets)',
      () async {
        final scanner = createScanner();
        final source = sandbox.dataSource;
        final bytes = img.encodePng(img.Image(width: 2, height: 2));
        final original = file(0).path;
        final whenSaved = DateTime.utc(2026);
        final oldId = await source.upsertImage(
          filePath: original,
          fileName: p.basename(original),
          fileSize: bytes.length,
          createdAt: whenSaved,
          modifiedAt: whenSaved,
        );
        expect(await source.toggleFavorite(oldId), isTrue);
        for (var i = 1; i <= copies; i++) {
          final destination = await File(file(i).path).writeAsBytes(bytes);
          await destination.setLastModified(whenSaved);
        }
        await scanner.startScanning(root);
        expect(await source.getImageIdByPath(original), isNull);
        expect(await source.countImages(), copies);
        for (var i = 1; i <= copies; i++) {
          final id = (await source.getImageIdByPath(file(i).path))!;
          expect(id == oldId, copies == 1);
          expect(await source.isFavorite(id), copies == 1);
        }
      },
    );
  }

  test('first and adjacent pages use the seek index, no temp sort', () async {
    for (final seek in [false, true]) {
      final sql = GalleryRootView.pageSql(seek: seek, jump: false);
      expect(sql.toUpperCase(), isNot(contains('OFFSET')));
      final plans = await sandbox.dataSource.execute(
        'explainGallerySeek',
        (db) => db.rawQuery('EXPLAIN QUERY PLAN $sql', [
          key,
          'epoch',
          key,
          'epoch',
          100000,
          0,
          if (seek) ...[123, file(6).path],
          50,
        ]),
      );
      final plan = plans.map((row) => row['detail']).join('\n');
      expect(plan, contains('gallery_seek'));
      expect(plan, isNot(contains('TEMP B-TREE')));
      expect(plan, isNot(contains('SCAN gallery_root_entries')));
    }
  });

  test(
    'sidebar, initial page and next page never create the live service',
    () async {
      final settings = await Hive.openBox(StorageKeys.settingsBox);
      await settings.put(StorageKeys.imageSavePath, root.path);
      final members = List.generate(111, (i) => file(111 - i));
      await index.publish(key, members, current: current);
      final idle = <Future<void> Function()>[];
      var created = 0;
      final container = ProviderContainer(
        overrides: [
          galleryServiceProvider.overrideWith(() {
            created++;
            throw StateError('a full scan ran on the critical path');
          }),
          localGalleryNotifierProvider.overrideWith(
            () => LocalGalleryNotifier(scheduleReconcile: idle.add),
          ),
        ],
      );
      final gallery = container.read(localGalleryNotifierProvider.notifier);
      try {
        final badge = gallery.getTotalFavoriteCount();
        final first = gallery.initialize();
        expect(gallery.initialize(), same(first));
        await first;
        expect(await badge, 0);
        final state = container.read(localGalleryNotifierProvider);
        expect(state.error, isNull);
        expect(state.totalCount, 111);
        expect(state.totalPages, 3);
        expect(state.currentImages.first.size, members.first.size);
        expect(
          state.currentImages.map((image) => image.path),
          members.take(50).map((item) => item.path),
        );
        await gallery.loadNextPage();
        expect(
          container.read(localGalleryNotifierProvider).currentImages.first.path,
          members[50].path,
        );
        await gallery.setPageSize(20);
        expect(
          container.read(localGalleryNotifierProvider).currentImages,
          hasLength(20),
        );
        expect(idle, hasLength(1));
        expect(created, 0);
      } finally {
        container.dispose();
      }
      await idle.single();
      expect(created, 0);
    },
  );

  test(
    'a malformed snapshot page falls back once to the live gallery',
    () async {
      final settings = await Hive.openBox<dynamic>(StorageKeys.settingsBox);
      await settings.put(StorageKeys.imageSavePath, root.path);
      await index.publish(key, [file(1)], current: current);
      await sandbox.dataSource.execute(
        'corruptTestEntry',
        (db) => db.update(
          GalleryTables.rootEntries,
          {'file_size': 'corrupt'},
          where: 'root_key = ?',
          whereArgs: [key],
        ),
      );
      final service = _LiveGallery();
      final live = LocalImageRecord(
        path: file(2).path,
        size: 2,
        modifiedAt: DateTime.utc(2026),
      );
      when(service.initialize).thenAnswer((_) async => [File(live.path)]);
      when(service.dispose).thenAnswer((_) async {});
      when(() => service.isInitialized).thenReturn(true);
      when(() => service.totalCount).thenReturn(1);
      when(() => service.filteredCount).thenReturn(1);
      when(
        () => service.getPage(0, pageSize: 50),
      ).thenAnswer((_) async => [live]);
      final idle = <Future<void> Function()>[];
      final container = ProviderContainer(
        overrides: [
          galleryServiceProvider.overrideWith(
            () => GalleryService(createService: () => service),
          ),
          localGalleryNotifierProvider.overrideWith(
            () => LocalGalleryNotifier(scheduleReconcile: idle.add),
          ),
        ],
      );
      addTearDown(container.dispose);
      final gallery = container.read(localGalleryNotifierProvider.notifier);
      await gallery.initialize();
      expect(container.read(localGalleryNotifierProvider).error, isNull);
      expect(container.read(localGalleryNotifierProvider).currentImages, [
        live,
      ]);
      expect(gallery.lastSynchronizedAt, isNotNull);
      expect(idle, isEmpty);
      verify(service.initialize).called(1);
      // Unchanged files must repair corrupt data rather than reusing its digest.
      expect(await index.publish(key, [file(1)], current: current), isTrue);
      expect(await (await index.open(key))!.read(0, 50), [file(1)]);
    },
  );

  test(
    'one traversal yields a partial page and records failed directories',
    () async {
      final child = Directory(p.join(root.path, 'broken'));
      final listing = GalleryDirectorySnapshot(root.path);
      var traversals = 0;
      final policy = GalleryImageFiles(
        listDirectory: (dir) async* {
          traversals++;
          if (dir.path == child.path) {
            throw const FileSystemException('offline');
          }
          yield child;
          yield Directory(p.join(dir.path, '.cache'));
          yield File(p.join(dir.path, 'not-an-image.txt'));
          for (var i = 0; i < 60; i++) {
            yield File(file(i).path);
          }
        },
      );
      final previews = <List<File>>[];
      final files = await policy.list(
        root,
        onFirstPage: previews.add,
        onDirectory: listing.record,
        onIncompleteDirectory: listing.skip,
      );
      expect(previews.single, hasLength(50));
      expect(traversals, 2);
      expect(files, hasLength(60));
      expect(listing.directCounts[root.path], 60);
      expect(listing.incomplete, {child.path});
    },
  );
}
