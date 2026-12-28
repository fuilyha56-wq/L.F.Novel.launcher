import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderException;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/queue_index_box.dart';
import 'package:lfn_launcher/core/storage/queue_state_storage.dart';
import 'package:lfn_launcher/core/storage/replication_queue_blob_store.dart';
import 'package:lfn_launcher/core/storage/replication_queue_blob_store_provider.dart';
import 'package:lfn_launcher/core/storage/replication_queue_startup_gate.dart';
import 'package:lfn_launcher/core/storage/replication_queue_storage.dart';
import 'package:lfn_launcher/core/storage/storage_file_system.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/models/queue/replication_task.dart';
import 'package:lfn_launcher/data/models/queue/replication_task_generation_snapshot.dart';
import 'package:lfn_launcher/data/services/replication_queue_snapshot_migration.dart';
import 'package:lfn_launcher/presentation/providers/replication_queue_provider.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  final source = Uint8List.fromList(List.generate(64, (index) => index));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('queue_startup_test_');
    Hive.init(root.path);
  });

  tearDown(() async {
    ReplicationQueueStartupGate.reset();
    await Hive.close();
    await root.delete(recursive: true);
  });

  ReplicationQueueBlobStore store({
    StorageFileSystem fileSystem = const StorageFileSystem(),
    QueueBlobWorker? worker,
  }) => ReplicationQueueBlobStore(
    resolveDirectory: () async =>
        p.join(root.path, ReplicationQueueBlobStore.directoryName),
    fileSystem: fileSystem,
    worker:
        worker ??
        <T>(FutureOr<T> Function() task, {String? debugName}) async => task(),
  );

  Future<String> writeLegacyQueue() async {
    final index = jsonEncode({
      'tasks': [
        {
          ...ReplicationTask(
            id: 'legacy',
            prompt: 'legacy',
            createdAt: DateTime.utc(2026, 10, 1),
          ).toJson(),
          'generationSnapshot': {
            'schemaVersion': 1,
            'params': const ImageParams(prompt: 'legacy').toJson(),
            'sourceImage': base64Encode(source),
          },
        },
      ],
    });
    final box = await Hive.openBox<String>(StorageKeys.replicationQueueBox);
    await box.put(StorageKeys.replicationQueueData, index);
    await box.close();
    return index;
  }

  ReplicationTask loadQueuedTask() {
    final container = ProviderContainer(
      overrides: [replicationQueueBlobStoreProvider.overrideWithValue(store())],
    );
    addTearDown(container.dispose);
    return container.read(replicationQueueNotifierProvider).tasks.single;
  }

  test('reading the queue before the startup migration ends is an error', () {
    ReplicationQueueStartupGate.close();
    final container = ProviderContainer(
      overrides: [replicationQueueBlobStoreProvider.overrideWithValue(store())],
    );
    addTearDown(container.dispose);

    expect(
      () => ReplicationQueueStorage().load(),
      throwsA(isA<AssertionError>()),
    );
    expect(
      () => QueueStateStorage().loadFailedTasks(),
      throwsA(isA<AssertionError>()),
    );
    expect(
      () => container.read(replicationQueueNotifierProvider),
      throwsA(
        isA<ProviderException>().having(
          (error) => error.exception,
          'exception',
          isA<AssertionError>(),
        ),
      ),
    );
  });

  test('the queue opens only after its snapshots are migrated', () async {
    await writeLegacyQueue();
    ReplicationQueueStartupGate.close();
    final openWhileMigrating = <bool>[];

    await prepareReplicationQueue(
      hivePath: root.path,
      blobStore: store(
        worker: <T>(FutureOr<T> Function() task, {String? debugName}) async {
          openWhileMigrating.add(ReplicationQueueStartupGate.isOpen);
          return task();
        },
      ),
    );

    expect(openWhileMigrating, [false]);
    expect(ReplicationQueueStartupGate.isOpen, isTrue);
    final task = loadQueuedTask();
    expect(
      task.generationSnapshot!['schemaVersion'],
      ReplicationTaskGenerationSnapshot.schemaVersion,
    );
    final params = await ReplicationTaskGenerationSnapshot.decode(
      task.generationSnapshot!,
      store(),
    );
    expect(params.sourceImage, source);
  });

  test(
    'mobile queue compaction preserves current values and pending writes',
    () async {
      const name = StorageKeys.queueExecutionStateBox;
      const key = StorageKeys.queueExecutionStateData;
      const failed = StorageKeys.queueFailedTasksData;
      final old = await Hive.openLazyBox<String>(name);
      final stale = 'x' * (1 << 20);
      for (var i = 0; i < 9; i++) {
        await old.put(key, stale);
      }
      await old.put(key, 'latest');
      await old.put(failed, 'failed tasks');
      final file = File(old.path!);
      await old.close();
      expect(await file.length(), greaterThan(8 << 20));

      final indexes = QueueIndexBoxes();
      await indexes.openLazy(root.path);
      final compacting = indexes.state.compact();
      expect(indexes.state.get(key), 'latest');
      final writing = indexes.state.put(key, 'updated');
      await Future.wait([compacting, writing]);
      expect(await file.length(), lessThan(1024));
      expect(indexes.state.get(key), 'updated');
      await Hive.close();
      await indexes.openLazy(root.path);
      expect(indexes.state.get(key), 'updated');
      expect(indexes.state.get(failed), 'failed tasks');
    },
  );

  test(
    'mobile queue with an unreadable value stays intact and cannot be swept',
    () async {
      const name = StorageKeys.replicationQueueBox;
      const key = StorageKeys.replicationQueueData;
      final old = await Hive.openBox<dynamic>(name);
      await old.put(key, 123);
      await old.close();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final indexes = container.read(queueIndexBoxesProvider);
      var scheduled = false;
      await prepareReplicationQueue(
        hivePath: root.path,
        blobStore: store(),
        lazyIndexes: indexes,
        deferMaintenance: (_) => scheduled = true,
      );
      final queue = container.read(replicationQueueStorageProvider);
      expect(queue.load(), isEmpty);
      expect(queue.lastLoadUnreadable, isTrue);
      expect(scheduled, isFalse);
      await expectLater(queue.save([]), throwsA(isA<HiveError>()));
      await Hive.close();
      expect((await Hive.openBox<dynamic>(name)).get(key), 123);
    },
  );

  test(
    'mobile lazy indexes migrate legacy pictures and preserve newer writes across reopen',
    () async {
      await writeLegacyQueue();
      final box = await Hive.openBox<String>(
        StorageKeys.queueExecutionStateBox,
      );
      // 过去的执行历史不属于首屏索引，不应被压缩或写入丢掉。
      await box.put(StorageKeys.queueExecutionHistory, 'keep');
      await box.close();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      Future<void> start() async {
        ReplicationQueueStartupGate.close();
        await prepareReplicationQueue(
          hivePath: root.path,
          blobStore: store(),
          lazyIndexes: container.read(queueIndexBoxesProvider),
        );
      }

      await start();
      expect(
        Hive.lazyBox<String>(StorageKeys.replicationQueueBox).isOpen,
        isTrue,
      );
      final queue = container.read(replicationQueueStorageProvider);
      final state = container.read(queueStateStorageProvider);
      final migrated = queue.load().single;
      expect(migrated.generationSnapshot!['schemaVersion'], 2);
      expect(
        container.read(replicationQueueNotifierProvider).tasks.single.id,
        'legacy',
      );
      await state.saveFailedTasks([migrated]);
      await state.saveExecutionState(
        const QueueExecutionStateData(completedCount: 3),
      );
      await queue.clear();
      expect(queue.load(), isEmpty);
      expect(state.loadExecutionState().completedCount, 3);
      expect(state.loadFailedTasks().single.id, 'legacy');
      await Hive.close();
      await start();
      expect(container.read(replicationQueueStorageProvider).load(), isEmpty);
      expect(
        container.read(queueStateStorageProvider).loadFailedTasks().single.id,
        'legacy',
      );
      expect(
        container
            .read(queueStateStorageProvider)
            .loadExecutionState()
            .completedCount,
        3,
      );
      final reopened = Hive.lazyBox<String>(StorageKeys.queueExecutionStateBox);
      expect(await reopened.get(StorageKeys.queueExecutionHistory), 'keep');
    },
  );

  test('idle sweep skips a queue changed after migration', () async {
    await writeLegacyQueue();
    final indexes = QueueIndexBoxes();
    final blobs = store();
    late Future<void> Function() maintenance;
    await prepareReplicationQueue(
      hivePath: root.path,
      blobStore: blobs,
      lazyIndexes: indexes,
      deferMaintenance: (action) => maintenance = action,
    );
    final lease = await blobs.put([
      Uint8List.fromList([4, 3, 2]),
    ]);
    final digest = lease.refs.single.sha256;
    lease.release();
    final file = File(p.join(await blobs.directory(), digest));
    await indexes.queue.put(StorageKeys.replicationQueueData, '{"tasks":[]}');
    await maintenance();
    expect(await file.exists(), isTrue);
  });

  test('a read while the gate is closed is remembered for the run', () {
    ReplicationQueueStartupGate.close();
    expect(
      () => ReplicationQueueStartupGate.checkReadable('early reader'),
      throwsA(isA<AssertionError>()),
    );
    ReplicationQueueStartupGate.open();
    ReplicationQueueStartupGate.checkReadable('late reader');

    expect(ReplicationQueueStartupGate.readWhileClosed, isTrue);
    ReplicationQueueStartupGate.reset();
    expect(ReplicationQueueStartupGate.readWhileClosed, isFalse);
  });

  for (final readEarly in [true, false]) {
    test('an early read ${readEarly ? 'keeps' : 'does not keep'} images '
        'through the migration sweep and later saves', () async {
      await writeLegacyQueue();
      final blobDirectory = p.join(
        root.path,
        ReplicationQueueBlobStore.directoryName,
      );
      final orphanBytes = Uint8List.fromList(List.filled(9, 7));
      final orphan = sha256.convert(orphanBytes).toString();
      await Directory(blobDirectory).create(recursive: true);
      await File(p.join(blobDirectory, orphan)).writeAsBytes(orphanBytes);
      ReplicationQueueStartupGate.close();
      if (readEarly) {
        expect(
          () => ReplicationQueueStartupGate.checkReadable('early reader'),
          throwsA(isA<AssertionError>()),
        );
      }
      final blobs = store();
      await prepareReplicationQueue(hivePath: root.path, blobStore: blobs);
      final container = ProviderContainer(
        overrides: [replicationQueueBlobStoreProvider.overrideWithValue(blobs)],
      );
      addTearDown(container.dispose);

      // 删除唯一任务的保存会成功，平时随后的清扫会删掉它的图片
      final migrated = container
          .read(replicationQueueNotifierProvider)
          .tasks
          .single;
      expect(
        await container
            .read(replicationQueueNotifierProvider.notifier)
            .remove(migrated.id),
        isTrue,
      );
      await blobs.idle;

      final names = Directory(
        blobDirectory,
      ).listSync().map((entity) => p.basename(entity.path)).toSet();
      expect(
        names,
        readEarly ? {orphan, sha256.convert(source).toString()} : isEmpty,
      );
    });
  }

  test('a failed migration still opens the queue as it was', () async {
    final legacy = await writeLegacyQueue();
    ReplicationQueueStartupGate.close();

    await prepareReplicationQueue(
      hivePath: root.path,
      blobStore: store(fileSystem: _FailingWrites()),
    );

    expect(ReplicationQueueStartupGate.isOpen, isTrue);
    expect(
      Hive.box<String>(
        StorageKeys.replicationQueueBox,
      ).get(StorageKeys.replicationQueueData),
      legacy,
    );
    expect(loadQueuedTask().generationSnapshot!['schemaVersion'], 1);
  });
}

class _FailingWrites extends StorageFileSystem {
  @override
  Future<void> writeBytes(String path, Uint8List bytes) async =>
      throw FileSystemException('injected write failure', path);
}
