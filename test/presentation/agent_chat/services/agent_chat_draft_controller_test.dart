import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/agent/resources/agent_chat_resource_draft_store.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/providers/agent_chat_state.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/agent_chat_draft_controller.dart';

void main() {
  late Directory tempDir;
  late _RecordingLocalStorage storage;
  late AgentChatState state;
  late AgentChatDraftController controller;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('agent_chat_draft_ctrl_');
    storage = _RecordingLocalStorage();
    state = const AgentChatState(activeSessionId: 'session-a');
    controller = AgentChatDraftController(
      resourceStore: AgentChatResourceDraftStore(
        File('${tempDir.path}${Platform.pathSeparator}drafts.json'),
      ),
      localStorage: storage,
      readState: () => state,
      writeState: (next) => state = next,
      createResourceResolver: () =>
          throw UnimplementedError('Not needed for draft tests'),
      isMounted: () => true,
    );
  });

  tearDown(() {
    controller.dispose();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('debounces storage writes by 300ms while updating state immediately', () {
    fakeAsync((async) {
      controller.setComposerText('h');
      expect(state.composerText, 'h');
      expect(storage.writes, isEmpty);

      async.elapse(const Duration(milliseconds: 150));
      controller.setComposerText('he');
      expect(state.composerText, 'he');
      expect(storage.writes, isEmpty);

      async.elapse(const Duration(milliseconds: 200));
      expect(storage.writes, isEmpty);

      async.elapse(const Duration(milliseconds: 100));
      expect(storage.writes, [('agent_chat_composer_draft:session-a', 'he')]);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('loadSession flushes pending dirty draft before loading next session', () async {
    storage.values['agent_chat_composer_draft:session-b'] = 'saved b';

    controller.setComposerText('unsaved a');
    expect(storage.writes, isEmpty);

    final loaded = await controller.loadSession('session-b');
    expect(loaded.composerText, 'saved b');
    expect(storage.writes, [
      ('agent_chat_composer_draft:session-a', 'unsaved a'),
    ]);
  });

  test('clearComposerText cancels pending debounce and persists empty draft', () {
    fakeAsync((async) {
      controller.setComposerText('to be sent');
      expect(state.composerText, 'to be sent');
      expect(storage.writes, isEmpty);

      var cleared = false;
      controller.clearComposerText().then((_) => cleared = true);
      async.flushMicrotasks();

      expect(cleared, isTrue);
      expect(state.composerText, isEmpty);
      expect(storage.writes, [('agent_chat_composer_draft:session-a', '')]);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('dispose cancels pending timer and flushes dirty draft immediately', () {
    fakeAsync((async) {
      controller.setComposerText('closing draft');
      expect(storage.writes, isEmpty);

      controller.dispose();
      async.flushMicrotasks();

      expect(storage.writes, [
        ('agent_chat_composer_draft:session-a', 'closing draft'),
      ]);
      expect(async.pendingTimers, isEmpty);
    });
  });
}

class _RecordingLocalStorage extends LocalStorageService {
  final Map<String, Object?> values = {};
  final List<(String, Object?)> writes = [];

  @override
  T? getSetting<T>(String key, {T? defaultValue}) {
    final value = values[key];
    return value == null ? defaultValue : value as T;
  }

  @override
  Future<void> setSetting<T>(String key, T value) async {
    values[key] = value;
    writes.add((key, value));
  }
}
