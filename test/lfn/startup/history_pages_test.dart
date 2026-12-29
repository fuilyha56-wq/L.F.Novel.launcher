import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/core/database/datasources/gallery_data_source.dart';
import 'package:lfn_launcher/core/storage/generation_history_box_storage.dart';
import 'package:lfn_launcher/data/services/gallery/gallery_favorite_batch.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/presentation/providers/image_generation_provider.dart';
import 'package:lfn_launcher/presentation/services/generation_history_storage_service.dart';

const _order = 'generation_history_v1_order';
const _prefix = 'generation_history_v1_record_';

class _CountingBox extends GenerationHistoryBoxStorage {
  final values = <String, Object?>{};
  int recordsRead = 0;
  int bytesRead = 0;
  Completer<void>? blockReads;

  @override
  bool isOpen = true;
  int opens = 0;

  @override
  Future<void> ensureOpen() async {
    opens++;
    isOpen = true;
  }

  @override
  Future<Object?> read(String key) async {
    if (blockReads case final gate?) await gate.future;
    final result = values[key];
    if (key.startsWith(_prefix)) {
      recordsRead++;
      if (result is Map && result['bytes'] is Uint8List) {
        bytesRead += (result['bytes'] as Uint8List).length;
      }
    }
    return result;
  }

  @override
  Future<List<String>> keysWithPrefix(String prefix) async =>
      values.keys.where((key) => key.startsWith(prefix)).toList();

  @override
  Future<void> put(String key, Object? value) async {
    values[key] = value;
  }

  @override
  Future<void> putAll(Map<String, Object?> entries) async =>
      values.addAll(entries);

  @override
  Future<void> deleteAll(Iterable<String> keys) async {
    for (final key in keys) {
      values.remove(key);
    }
  }
}

class _Source extends Mock implements GalleryDataSource {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _CountingBox box;
  late GenerationHistoryStorageService storage;
  final originals = [
    for (var i = 0; i < 50; i++)
      GeneratedImage(
        id: 'item$i',
        bytes: Uint8List.fromList([137, 80, 78, 71, 0, 255, i, 0]),
        width: 64,
        height: 64,
        filePath: 'local/$i.png',
        preserveOriginalBytesOnSave: true,
      ),
  ];
  final ids = originals.map((image) => image.id).toList();

  setUp(() async {
    box = _CountingBox();
    await GenerationHistoryStorageService(
      boxStorage: box,
    ).persistImages(changedImages: originals, order: ids);
    storage = GenerationHistoryStorageService(boxStorage: box);
  });

  test(
    'first page reads exactly 6/50 v1 records and no hidden bytes',
    () async {
      final page = await storage.readPage(skipIds: const {});
      expect(page.images.map((image) => image.id), ids.take(6));
      expect(page.remaining, 44);
      expect(box.recordsRead, 6);
      expect(box.bytesRead, 48);
      expect(box.values[_order], ids);
      for (final (i, result) in page.images.indexed) {
        expect(result.bytes, orderedEquals([137, 80, 78, 71, 0, 255, i, 0]));
        expect(result.preserveOriginalBytesOnSave, isTrue);
        expect(result.filePath, originals[i].filePath);
      }
    },
  );

  test(
    'mobile preview stops on its byte budget without losing the next page',
    () async {
      box.isOpen = false;
      final limited = GenerationHistoryStorageService(
        boxStorage: box,
        firstPageByteBudget: 16,
      );
      final first = await limited.readPage(skipIds: const {});
      expect(box.opens, 1);
      expect(box.bytesRead, 16);
      expect(first.images.map((item) => item.id), ids.take(2));
      expect(first.remaining, 48);
      final next = await limited.readPage(skipIds: first.visited);
      expect(next.images.map((item) => item.id), ids.skip(2).take(6));
      expect((await limited.load()).map((item) => item.id), ids);
      expect(box.opens, 1);
    },
  );

  test(
    'first oversized image still gives a preview and preserves every unseen ID',
    () async {
      final limited = GenerationHistoryStorageService(
        boxStorage: box,
        firstPageByteBudget: 1,
      );
      final first = await limited.readPage(skipIds: const {});
      expect(first.images.single.id, ids.first);
      expect(first.remaining, 49);
      expect(box.recordsRead, 1);
      expect(box.values[_order], ids);
    },
  );

  test(
    'a save or clear before deferred startup opens storage before touching the order',
    () async {
      box.isOpen = false;
      final save = storage.persistImages(
        changedImages: [originals.last],
        order: [ids.last],
      );
      final first = storage.readPage(skipIds: const {});
      await save;
      expect((await first).images.first.id, ids.last);
      expect(box.opens, 1);
      expect(box.values[_order], [ids.last, ...ids.take(49)]);
      box.isOpen = false;
      await storage.clear();
      expect(box.opens, 2);
      expect((await storage.readPage(skipIds: const {})).images, isEmpty);
    },
  );

  test('a prepend and an eviction between pages preserve unseen IDs', () async {
    final first = await storage.readPage(skipIds: const {});
    storage.acknowledgePage(first.images);
    final fresh = GeneratedImage(
      id: 'fresh',
      bytes: Uint8List.fromList([7]),
      width: 64,
      height: 64,
    );
    await storage.persistImages(
      changedImages: [fresh],
      order: [fresh.id, ...first.visited],
    );
    final loaded = {fresh.id, ...first.visited};
    while (true) {
      final next = await storage.readPage(skipIds: loaded);
      expect(next.visited.intersection(loaded), isEmpty);
      loaded.addAll(next.visited);
      if (next.remaining == 0) break;
      expect(next.visited, isNotEmpty);
    }
    expect(loaded.toList(), ['fresh', ...ids.take(49)]);
    expect(box.recordsRead, 49);
    expect(box.values.containsKey('$_prefix${ids.last}'), isFalse);
    expect((await storage.load()).map((image) => image.id), loaded.toList());
  });

  test(
    'bad, duplicate, and missing entries do not leave the preview empty',
    () async {
      box.values[_order] = [ids.first, ids.first, ...ids.skip(1)];
      box.values['$_prefix${ids.first}'] = 'bad';
      box.values.remove('$_prefix${ids[1]}');
      final first = await storage.readPage(skipIds: const {});
      expect(first.images.map((image) => image.id), ids.skip(2).take(6));
      expect(first.remaining, 42);
      expect(box.recordsRead, 8);
      final second = await storage.readPage(skipIds: first.visited);
      expect(second.images.first.id, ids[8]);
      expect(box.recordsRead, 14);
    },
  );

  ProviderContainer createContainer() {
    final container = ProviderContainer(
      overrides: [
        generationHistoryStorageServiceProvider.overrideWithValue(storage),
        lfnSessionProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test(
    'first and subsequent pages coalesce, complete reads retain preview',
    () async {
      final container = createContainer();
      final generation = container.read(
        imageGenerationNotifierProvider.notifier,
      );
      final first = generation.restoreFirstHistoryPage();
      expect(generation.restoreFirstHistoryPage(), same(first));
      await first;
      expect(box.recordsRead, 6);
      expect(generation.remainingHistory, 44);
      expect(
        container.read(imageGenerationNotifierProvider).displayImages.single.id,
        ids.first,
      );
      await generation.restoreFirstHistoryPage();
      expect(box.recordsRead, 6);
      generation.updateDisplayImages([originals[3]]);
      final next = generation.loadNextHistoryPage();
      expect(generation.loadNextHistoryPage(), same(next));
      await next;
      expect(box.recordsRead, 12);
      await generation.ensureGenerationHistoryRestored();
      final result = container.read(imageGenerationNotifierProvider);
      expect(result.history.map((image) => image.id), ids);
      expect(result.displayImages.single.id, ids[3]);
      expect(generation.remainingHistory, 0);
      expect(box.recordsRead, 50);
    },
  );

  test(
    'clearing during the second page invalidates its late completion',
    () async {
      final container = createContainer();
      final generation = container.read(
        imageGenerationNotifierProvider.notifier,
      );
      await generation.restoreFirstHistoryPage();
      final gate = box.blockReads = Completer<void>();
      final page = generation.loadNextHistoryPage();
      generation.clearHistory();
      gate.complete();
      await page;
      await storage.flush();
      final cleared = container.read(imageGenerationNotifierProvider);
      expect(cleared.history, isEmpty);
      expect(cleared.displayImages, isEmpty);
      expect(cleared.displayWidth, isNull);
      expect(cleared.displayHeight, isNull);
      expect(generation.remainingHistory, 0);
      expect(await storage.load(), isEmpty);
    },
  );

  test('queued clear after a page read leaves no hidden history', () async {
    final gate = box.blockReads = Completer<void>();
    final stalePage = storage.readPage(skipIds: const {});
    final clear = storage.clear();
    gate.complete();
    await stalePage;
    await clear;
    expect(box.values.keys, [_order]);
    expect(await storage.load(), isEmpty);
  });

  test(
    'same-frame favorite lookups share a pair of batched SQL calls',
    () async {
      final source = _Source();
      when(
        () => source.getImageIdsByPaths(any()),
      ).thenAnswer((_) async => {'a.png': 4, 'b.png': 5, 'missing.png': null});
      when(
        () => source.getFavoritesByImageIds(any()),
      ).thenAnswer((_) async => {4: true, 5: false});
      final favorites = GalleryFavoriteBatch(source);
      final a = favorites.read('a.png');
      expect(favorites.read('a.png'), same(a));
      expect(
        await Future.wait([
          a,
          favorites.read('b.png'),
          favorites.read('missing.png'),
        ]),
        [true, false, false],
      );
      verify(
        () => source.getImageIdsByPaths(['a.png', 'b.png', 'missing.png']),
      ).called(1);
      verify(() => source.getFavoritesByImageIds([4, 5])).called(1);
      verifyNoMoreInteractions(source);
    },
  );
}
