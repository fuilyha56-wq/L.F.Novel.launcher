import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/database/datasources/translation_data_source.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test('中文翻译搜索返回英文标签、分类和计数', () async {
    sqfliteFfiInit();
    final database = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
    );
    final dataSource = TranslationDataSource(database: database);
    addTearDown(dataSource.dispose);
    await database.execute('''
      CREATE TABLE tags (
        name TEXT PRIMARY KEY,
        category INTEGER NOT NULL,
        cn_name TEXT,
        post_count INTEGER NOT NULL
      )
    ''');
    await database.insert('tags', {
      'name': 'white_hair',
      'category': 0,
      'cn_name': '白发',
      'post_count': 956400,
    });
    await database.insert('tags', {
      'name': 'red_eyes',
      'category': 0,
      'cn_name': '白发红眼',
      'post_count': 1047308,
    });

    final matches = await dataSource.search(
      '白发',
      matchTag: false,
      matchTranslation: true,
    );

    expect(matches.first.tag, 'white_hair');
    expect(matches.first.translation, '白发');
    expect(matches.first.category, 0);
    expect(matches.first.count, 956400);
  });

  test('中文反查只取精确命中，同名按热度与标签名排序，跨批保留结果', () async {
    sqfliteFfiInit();
    final database = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    final source = TranslationDataSource(database: database);
    addTearDown(source.dispose);
    await database.execute('''
      CREATE TABLE tags(name TEXT, cn_name TEXT, category INTEGER, post_count INTEGER)
    ''');
    await database.execute('''
      INSERT INTO tags VALUES
        ('cat_ears', '猫耳', 0, 100), ('kitten', '猫', 0, 5),
        ('kitty', '猫', 0, 20), ('cat', '猫', 0, 20),
        (' ', '猫', 0, 200), (NULL, '猫', 0, 300),
        ('blue_eyes', '蓝眼睛', 0, 10), ('missing', NULL, 0, 10),
        ('blank', char(9) || char(10), 0, 1)
    ''');

    expect(await source.query('blank'), isNull);
    expect(await source.queryBatch(['blank', 'missing', 'cat']), {'cat': '猫'});
    expect(await source.queryChineseToEnglishBatch(['', '  ']), isEmpty);
    final result = await source.queryChineseToEnglishBatch([
      ' 猫 ', '猫', '蓝眼', '猫%',
      for (var i = 0; i < 400; i++) '未命中$i',
      '蓝眼睛',
    ]);
    expect(result, {'猫': 'cat', '蓝眼睛': 'blue_eyes'});
  });

  test('文件操作等待正在执行的查询，后续查询等文件操作结束再打开', () async {
    sqfliteFfiInit();
    final scratch = await Directory('tool/.tmp').create(recursive: true);
    final temp = await scratch.absolute.createTemp('translation_reader_');
    final source = TranslationDataSource(
      applicationSupportDirectory: () async => temp,
    );
    final file = await source.databaseFile;
    await file.parent.create(recursive: true);
    final db = await databaseFactoryFfi.openDatabase(file.path);
    try {
      await db.execute(
        'CREATE TABLE tags(name TEXT, cn_name TEXT, category INTEGER, post_count INTEGER)',
      );
    } finally {
      await db.close();
    }
    addTearDown(() async {
      await source.dispose();
      await temp.delete(recursive: true);
    });

    final started = Completer<void>();
    final finishRead = Completer<void>();
    final order = <String>[];
    final first = source.read(0, (database) async {
      started.complete();
      await finishRead.future;
      final rows = await database.rawQuery('SELECT 1 AS n');
      order.add('read');
      return rows.single['n'] as int;
    });
    await started.future;
    final change = source.withDatabaseClosed(() async {
      await file.rename('${file.path}.backup');
      order.add('change');
    });
    final next = source.getCount().then((value) {
      order.add('next');
      return value;
    });
    finishRead.complete();
    await Future.wait([
      first.then((value) => expect(value, 1)),
      change,
      next.then((value) => expect(value, 0)),
    ]);
    expect(order, ['read', 'change', 'next']);
  });

  test('query 与 queryBatch 跳过画师分类条目，queryArtistTags 返回画师标签', () async {
    sqfliteFfiInit();
    final database = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
    );
    final source = TranslationDataSource(database: database);
    addTearDown(source.dispose);
    await database.execute('''
      CREATE TABLE tags(name TEXT, cn_name TEXT, category INTEGER, post_count INTEGER)
    ''');
    await database.execute('''
      INSERT INTO tags VALUES
        ('solo', '单人', 0, 1000),
        ('watakokyu', '我呼吸', 1, 500),
        ('chen_bin', '陈斌', 1, 400),
        ('loundraw', 'loundraw', 1, 300)
    ''');

    expect(await source.query('solo'), '单人');
    expect(await source.query('watakokyu'), isNull);
    expect(await source.query('chen_bin'), isNull);
    expect(
      await source.queryBatch(['solo', 'watakokyu', 'chen_bin', 'loundraw']),
      {'solo': '单人'},
    );
    expect(
      await source.queryArtistTags([
        'solo',
        'watakokyu',
        'chen_bin',
        'loundraw',
        'missing',
      ]),
      {'watakokyu', 'chen_bin', 'loundraw'},
    );
  });
}
