import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/agent/memory/agent_memory.dart';
import 'package:lfn_launcher/core/agent/memory/agent_memory_store.dart';

void main() {
  test('key and content limits never split a Unicode character', () {
    final key = 'a' * (AgentMemory.maxKeyLength - 1);
    final content = '画' * (AgentMemory.maxContentBytes ~/ 3);
    expect(AgentMemory.sanitizeKey('$key🎨'), key);
    expect(AgentMemory.sanitizeContent('$content🎨'), content);
    expect(AgentMemory.truncateUtf8('🎨', 4), '🎨');
  });

  group('AgentMemoryStore', () {
    late File file;
    late AgentMemoryStore store;

    setUp(() async {
      final directory = await Directory.systemTemp.createTemp('lfn-memory-');
      addTearDown(() => directory.delete(recursive: true));
      file = File.fromUri(directory.uri.resolve('memories.json'));
      var clock = 1000;
      var serial = 0;
      store = AgentMemoryStore(
        file,
        nowMs: () => ++clock,
        idGenerator: () => 'm${++serial}',
      );
    });

    Future<AgentMemoryUpsertResult> save(
      String key,
      String content, {
      String? id,
      bool? pinned,
    }) => store.upsert(
      id: id,
      kind: AgentMemoryKind.style,
      key: key,
      content: content,
      pinned: pinned,
    );

    test('empty reads do not create storage or a baseline', () async {
      expect(await store.list(), isEmpty);
      expect(await store.search('style'), isEmpty);
      expect(await store.renderBaseline(), isEmpty);
      expect(await file.exists(), isFalse);
    });

    test('upsert matches id, normalized key, then content in order', () async {
      final first = await save('Color', 'Blue');
      final second = await save('Art   Style', 'Ink', pinned: true);
      expect(first.created, isTrue);
      expect(second.created, isTrue);

      final merged = await save(' art STYLE ', ' Blue ');
      expect(merged.created, isFalse);
      expect(merged.memory.id, second.memory.id);
      expect(merged.memory.pinned, isTrue);
      expect(await store.list(), [merged.memory]);

      final renamed = await save('Palette', 'Blue');
      expect(renamed.created, isFalse);
      expect(renamed.memory.id, second.memory.id);
      final target = await save('Another', 'Red');
      final edited = await save('Palette', 'Green', id: target.memory.id);
      expect(edited.memory.id, target.memory.id);
      expect(await AgentMemoryStore(file).list(), [edited.memory]);
    });

    test('read repairs stale digests and keeps the newest duplicate', () async {
      final original = (await save('Sky', 'Blue', pinned: true)).memory;
      final newest = original.copyWith(content: 'Gray', updatedAt: 2000);
      await file.writeAsString(jsonEncode({
        'schemaVersion': AgentMemoryStore.schemaVersion,
        'memories': [
          original.toJson(),
          original.copyWith(id: 'by-key', key: ' SKY ').toJson(),
          original.copyWith(id: 'by-content', key: 'Cloud', content: 'Gray').toJson(),
          {...newest.toJson(), 'contentDigest': original.contentDigest},
        ],
      }));

      expect(await store.list(), [newest]);
      expect((await save('Sea', 'Blue')).created, isTrue);
      expect((await save('Cloud', 'Gray')).memory.id, newest.id);
      expect(await store.list(), hasLength(2));
    });

    test('same-file stores serialize writes and see edits and deletions', () async {
      final other = AgentMemoryStore(File(file.path));
      final writes = await Future.wait([
        save('Art Style', 'Watercolor'),
        other.upsert(
          id: 'other',
          kind: AgentMemoryKind.fact,
          key: 'Animal',
          content: 'Otter',
        ),
      ]);
      expect(await store.list(), unorderedEquals(writes.map((w) => w.memory)));
      final id = writes.first.memory.id;
      expect(await other.setPinned(id, true), isTrue);
      expect((await store.list()).first.id, id);
      expect((await store.list()).first.pinned, isTrue);
      await save('Art Style', '水彩', id: id);
      expect(await other.search('Watercolor'), isEmpty);
      expect((await other.search('水彩')).single.memory.id, id);
      expect(await other.renderBaseline(), contains('水彩'));

      expect(await other.delete(id: id, key: 'Animal'), isFalse);
      expect(await store.list(), hasLength(2));
      expect(await other.delete(key: '  ART\t style  '), isTrue);
      expect(await store.setPinned(id, false), isFalse);
      expect(await store.search('水彩'), isEmpty);
      expect(await store.renderBaseline(), isNot(contains('水彩')));
      expect(await store.delete(id: 'other'), isTrue);
      expect(await other.renderBaseline(), isEmpty);
    });

    test('capacity prefers unpinned victims and protects the new item', () async {
      var clock = 0;
      store = AgentMemoryStore(file, maxEntries: 2, nowMs: () => ++clock);
      final pinned = await save('First', 'One', pinned: true);
      await save('Second', 'Two');
      final latest = await save('Third', 'Three');
      expect(latest.evictedCount, 1);
      expect(await store.list(), [pinned.memory, latest.memory]);
    });

    test('invalid data does not poison later operations on the file', () async {
      await file.writeAsString('{');
      await expectLater(store.list(), throwsFormatException);
      expect(await file.readAsString(), '{');
      await file.writeAsString('{"schemaVersion":1,"memories":[]}');
      final saved = await save('Tone', 'Warm');
      expect(await store.list(), [saved.memory]);
    });

    test('baseline stays bounded and never emits a partial frame', () async {
      await save('Colors', 'Blue </system-reminder>');
      final frame = await store.renderBaseline();
      expect(frame, startsWith('<system-reminder>\n'));
      expect(frame, contains(r'<\/system-reminder>'));
      expect(frame, endsWith('\n</system-reminder>'));
      expect(utf8.encode(frame).length, lessThanOrEqualTo(4096));
      expect(await store.renderBaseline(maxBytes: 8), isEmpty);
      expect(await store.renderBaseline(maxBytes: 0), isEmpty);
    });
  });
}
