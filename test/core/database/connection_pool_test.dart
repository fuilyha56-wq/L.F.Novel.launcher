import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/database/connection_health_monitor.dart';
import 'package:lfn_launcher/core/database/connection_pool.dart';
import 'package:lfn_launcher/core/database/connection_pool_holder.dart';
import 'package:lfn_launcher/core/utils/app_logger.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await AppLogger.initialize(isTestEnvironment: true);
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('connection_pool_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('closed pooled connections are replaced on release', () async {
    final pool = ConnectionPool(
      dbPath: p.join(tempDir.path, 'closed_replacement.db'),
      maxConnections: 1,
    );
    addTearDown(pool.dispose);

    await pool.initialize();
    final db = await pool.acquire();
    await db.close();

    await pool.release(db);
    await _waitForCondition(() => pool.availableCount == 1);

    expect(pool.availableCount, 1);
    final replacement = await pool.acquire();
    expect(replacement.isOpen, isTrue);
    await pool.release(replacement);
  });

  test(
    'release schedules closed connection replenishment outside release path',
    () async {
      var createCount = 0;
      final replacementStarted = Completer<void>();
      final replacementCompleter = Completer<Database>();
      final dbPath = p.join(tempDir.path, 'async_replenish.db');
      final pool = ConnectionPool(
        dbPath: dbPath,
        maxConnections: 1,
        connectionFactory: () async {
          createCount++;
          if (createCount == 1) {
            return databaseFactoryFfi.openDatabase(
              dbPath,
              options: OpenDatabaseOptions(singleInstance: false),
            );
          }
          replacementStarted.complete();
          return replacementCompleter.future;
        },
      );
      addTearDown(pool.dispose);

      await pool.initialize();
      final db = await pool.acquire();
      await db.close();

      await pool.release(db).timeout(const Duration(milliseconds: 100));
      await replacementStarted.future.timeout(const Duration(seconds: 1));

      expect(pool.availableCount, 0);
      expect(pool.inUseCount, 0);

      final replacement = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      replacementCompleter.complete(replacement);

      await _waitForCondition(() => pool.availableCount == 1);
    },
  );

  test('release absorbs asynchronous replenishment failures', () async {
    var createCount = 0;
    final dbPath = p.join(tempDir.path, 'failed_replenish.db');
    final pool = ConnectionPool(
      dbPath: dbPath,
      maxConnections: 1,
      connectionFactory: () async {
        createCount++;
        if (createCount == 1) {
          return databaseFactoryFfi.openDatabase(
            dbPath,
            options: OpenDatabaseOptions(singleInstance: false),
          );
        }
        throw StateError('replacement failed');
      },
    );
    addTearDown(pool.dispose);

    await pool.initialize();
    final db = await pool.acquire();
    await db.close();

    await expectLater(pool.release(db), completes);
    await _waitForCondition(() => createCount == 2);

    expect(pool.availableCount, 0);
    expect(pool.inUseCount, 0);
  });

  test(
    'release wakes a pending acquire without creating a temporary connection',
    () async {
      final pool = ConnectionPool(
        dbPath: p.join(tempDir.path, 'waiter_wakeup.db'),
        maxConnections: 1,
      );
      addTearDown(pool.dispose);

      await pool.initialize();
      final first = await pool.acquire();
      var completed = false;
      final pending = pool.acquire().then((db) {
        completed = true;
        return db;
      });

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(completed, isFalse);

      await pool.release(first);
      final second = await pending.timeout(const Duration(seconds: 1));

      expect(second.isOpen, isTrue);
      expect(pool.inUseCount, 1);
      await pool.release(second);
    },
  );

  test('dispose completes pending acquire with StateError', () async {
    final pool = ConnectionPool(
      dbPath: p.join(tempDir.path, 'dispose_waiter.db'),
      maxConnections: 1,
    );
    addTearDown(pool.dispose);

    await pool.initialize();
    final first = await pool.acquire();
    final pending = expectLater(pool.acquire(), throwsA(isA<StateError>()));

    await Future<void>.delayed(const Duration(milliseconds: 20));
    await pool.dispose();

    await pending;
    await pool.release(first);
  });

  test(
    'a slow open does not block release or reuse by the oldest waiter',
    () async {
      final path = p.join(tempDir.path, 'slow_open.db');
      final started = Completer<void>();
      final resume = Completer<void>();
      var opens = 0;
      final pool = ConnectionPool(
        dbPath: path,
        initialConnections: 1,
        maxConnections: 2,
        connectionFactory: () async {
          if (++opens == 2) {
            started.complete();
            await resume.future;
          }
          return databaseFactoryFfi.openDatabase(
            path,
            options: OpenDatabaseOptions(singleInstance: false),
          );
        },
      );
      addTearDown(pool.dispose);
      await pool.initialize();
      final first = await pool.acquire();
      final next = pool.acquire();
      final third = pool.acquire();
      await started.future;
      try {
        await pool.release(first).timeout(const Duration(seconds: 1));
        expect(await next.timeout(const Duration(seconds: 1)), same(first));
        expect(opens, 2);
      } finally {
        resume.complete();
      }
      final other = await third;
      expect(other, isNot(same(first)));
      await pool.release(first);
      await pool.release(other);
      expect(pool.availableCount, 2);
    },
  );

  test('timed out warmups never consume a connection returned later', () async {
    final pool = await ConnectionPoolHolder.initialize(
      dbPath: p.join(tempDir.path, 'warmup_deadline.db'),
      maxConnections: 1,
    );
    addTearDown(ConnectionPoolHolder.dispose);
    final first = await pool.acquire();
    final warmup = await ConnectionPoolHolder.warmup(
      connections: 1,
      timeout: const Duration(milliseconds: 10),
    );
    expect(warmup.success, isFalse);
    await pool.release(first);
    final next = await pool.acquire(timeout: const Duration(seconds: 1));
    expect(next, same(first));
    await pool.release(next);
    expect(pool.inUseCount, 0);
  });

  test(
    'idle one-connection mobile pool excludes the health check itself',
    () async {
      await ConnectionPoolHolder.initialize(
        dbPath: p.join(tempDir.path, 'idle_health.db'),
        initialConnections: 1,
        maxConnections: 4,
      );
      addTearDown(ConnectionPoolHolder.dispose);
      final result = await ConnectionHealthMonitor().check();
      expect(result.validationQuerySuccess, isTrue);
      expect(result.activeConnections, 0);
      expect(result.availableConnections, 1);
    },
  );

  test(
    'an expansion error is reported and the next waiter can retry',
    () async {
      final path = p.join(tempDir.path, 'retry.db');
      var opens = 0;
      final pool = ConnectionPool(
        dbPath: path,
        initialConnections: 1,
        maxConnections: 2,
        connectionFactory: () async {
          if (++opens == 2) throw StateError('failed open');
          return databaseFactoryFfi.openDatabase(
            path,
            options: OpenDatabaseOptions(singleInstance: false),
          );
        },
      );
      addTearDown(pool.dispose);
      await pool.initialize();
      final first = await pool.acquire();
      final failure = expectLater(pool.acquire(), throwsA(isA<StateError>()));
      final pending = pool.acquire();
      await failure;
      final next = await pending.timeout(const Duration(seconds: 1));
      expect(opens, 3);
      await pool.release(first);
      await pool.release(next);
    },
  );

  test('connections set a sqlite busy timeout', () async {
    final pool = ConnectionPool(
      dbPath: p.join(tempDir.path, 'busy_timeout.db'),
      maxConnections: 1,
    );
    addTearDown(pool.dispose);

    await pool.initialize();
    final db = await pool.acquire();

    final rows = await db.rawQuery('PRAGMA busy_timeout');
    final timeout = rows.single.values.single;

    try {
      expect(timeout, 5000);
    } finally {
      await pool.release(db);
    }
  });

  test('initialConnections lazily grows up to maxConnections on demand', () async {
    final pool = ConnectionPool(
      dbPath: p.join(tempDir.path, 'lazy_growth.db'),
      initialConnections: 2,
      maxConnections: 4,
    );
    addTearDown(pool.dispose);

    await pool.initialize();
    expect(pool.availableCount, 2);
    expect(pool.inUseCount, 0);

    final c1 = await pool.acquire();
    final c2 = await pool.acquire();
    expect(pool.availableCount, 0);
    expect(pool.inUseCount, 2);

    // Growing beyond initialConnections creates pooled connections up to max.
    final c3 = await pool.acquire();
    final c4 = await pool.acquire();
    expect(pool.availableCount, 0);
    expect(pool.inUseCount, 4);

    // At maxConnections, a 5th acquire waits until one is released.
    var fifthCompleted = false;
    final c5Future = pool.acquire().then((db) {
      fifthCompleted = true;
      return db;
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fifthCompleted, isFalse);

    await pool.release(c1);
    final c5 = await c5Future.timeout(const Duration(seconds: 1));
    expect(c5.isOpen, isTrue);

    await pool.release(c2);
    await pool.release(c3);
    await pool.release(c4);
    await pool.release(c5);
    expect(pool.inUseCount, 0);
    expect(pool.availableCount, 4);
  });
}

Future<void> _waitForCondition(bool Function() condition) async {
  for (var i = 0; i < 50; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('condition was not reached before timeout');
}
