import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/autocomplete/local_first_prompt_translation.dart';
import 'package:lfn_launcher/core/autocomplete/tag_translation_lookup.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/core/storage/secure_storage_service.dart';
import 'package:lfn_launcher/core/utils/prompt_literal_mask.dart';
import 'package:lfn_launcher/data/models/prompt_assistant/assistant_execution_settings.dart';
import 'package:lfn_launcher/data/models/prompt_assistant/prompt_assistant_models.dart';
import 'package:lfn_launcher/presentation/prompt_assistant/providers/prompt_assistant_config_provider.dart';
import 'package:lfn_launcher/presentation/prompt_assistant/services/prompt_assistant_api_client.dart';
import 'package:lfn_launcher/presentation/prompt_assistant/services/prompt_assistant_service.dart';
import 'package:lfn_launcher/presentation/prompt_assistant/services/provider_adapters/prompt_assistant_adapter.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_settings_notifiers.dart';

import '../../../helpers/memory_local_storage.dart';

class _Secure extends Fake implements SecureStorageService {
  @override
  Future<String?> getPromptAssistantApiKey(String providerId) async => null;
}

class _Api extends Fake implements PromptAssistantApiClient {
  final requests = <PromptAssistantRequest>[];
  final replies = <Completer<String>>[];
  Completer<void>? started;
  int waitForCount = 0;
  Stream<StreamingChunk> Function(PromptAssistantRequest)? respond;

  @override
  void cancelCurrentRequest({String? sessionId}) {}

  @override
  Stream<StreamingChunk> complete({
    required PromptAssistantRequest request,
  }) async* {
    requests.add(request);
    if (respond case final handler?) {
      yield* handler(request);
      return;
    }
    final reply = Completer<String>();
    replies.add(reply);
    if (requests.length == waitForCount) started?.complete();
    final result = await Future.any([
      reply.future,
      request.cancelToken!.whenCancel.then<String>((error) => throw error),
    ]);
    yield StreamingChunk(delta: result);
    yield const StreamingChunk(delta: '', done: true);
  }

  void finish(int index) {
    final tags =
        (jsonDecode(
                  (requests[index].userParts.first as PromptAssistantTextPart)
                      .text,
                )
                as List)
            .cast<String>();
    replies[index].complete(jsonEncode({for (final tag in tags) tag: '译$tag'}));
  }
}

void main() {
  late MemoryLocalStorage storage;
  late ProviderContainer container;
  late _Api api;
  late PromptAssistantService service;

  ProviderContainer createContainer() => ProviderContainer(
    overrides: [
      localStorageServiceProvider.overrideWithValue(storage),
      secureStorageServiceProvider.overrideWithValue(_Secure()),
      promptAssistantServiceProvider.overrideWith(
        (ref) => PromptAssistantService(
          ref: ref,
          apiClient: api,
          localFirstTranslation: LocalFirstPromptTranslationPipeline(
            TagTranslationLookup.fromResolver(
              (_) async => {},
              chineseToEnglishResolver: (_) async => {'蓝眼睛': 'blue_eyes'},
            ),
          ),
        ),
      ),
    ],
  );

  setUp(() async {
    api = _Api();
    storage = MemoryLocalStorage();
    final config = PromptAssistantConfigState.defaults();
    storage.values[StorageKeys.promptAssistantConfigJson] = config
        .copyWith(
          providers: [ProviderPreset.deepseek.createConfig(id: 'deepseek')],
          models: [
            const ModelConfig(
              providerId: 'deepseek',
              name: 'deepseek-v4-flash',
              displayName: 'DeepSeek',
              forTask: AssistantTaskType.translate,
            ),
          ],
          routing: config.routing.copyWithTask(
            taskType: AssistantTaskType.translate,
            providerId: 'deepseek',
            model: 'deepseek-v4-flash',
          ),
        )
        .encode();
    container = createContainer();
    container.read(promptAssistantConfigProvider);
    await Future<void>.delayed(Duration.zero);
    service = container.read(promptAssistantServiceProvider);
  });
  tearDown(() => container.dispose());

  String requestText(PromptAssistantRequest request) =>
      (request.userParts.first as PromptAssistantTextPart).text;

  void protectLiterals() => container
      .read(protectPromptSegmentsOnTranslateSettingsProvider.notifier)
      .set(true);

  test('both preferences default off and done may carry text', () async {
    expect(container.read(zhToEnLocalTranslationSettingsProvider), isFalse);
    expect(
      container.read(protectPromptSegmentsOnTranslateSettingsProvider),
      isFalse,
    );
    const input = '蓝眼睛, "HELLO", <alias>';
    api.respond = (_) => Stream.fromIterable(const [
      StreamingChunk(delta: 'blue'),
      StreamingChunk(delta: ' eyes', done: true),
      StreamingChunk(delta: 'late'),
    ]);
    final translated = await service
        .translatePrompt(input, sessionId: 'default')
        .toList();
    expect(requestText(api.requests.single), input);
    expect(translated.map((c) => c.delta), ['blue', ' eyes', '']);
    expect(translated.last.done, isTrue);

    protectLiterals();
    final plain = await service.optimizePrompt('cat', sessionId: 'plain').toList();
    expect(plain.map((c) => c.delta), ['blue', ' eyes', '']);
    expect(api.requests.last.systemPrompt, isNot(contains('placeholder')));
  });

  test('all prompt actions restore split markers before publishing', () async {
    protectLiterals();
    const input = '蓝眼睛, "HELLO", <alias>, /*disabled:hidden*/, text: A, B';
    final masked = PromptLiteralMask.of(input, protectDisabled: true);
    final reply = masked.text.replaceFirst('蓝眼睛', 'blue eyes');
    api.respond = (request) async* {
      expect(requestText(request), contains(masked.text));
      expect(requestText(request), isNot(contains('hidden')));
      expect(requestText(request), isNot(contains('HELLO')));
      expect(requestText(request), isNot(contains('text: A')));
      expect(request.systemPrompt, contains('original order'));
      for (var i = 0; i < reply.length; i++) {
        yield StreamingChunk(delta: reply[i], done: i == reply.length - 1);
      }
    };
    for (final stream in [
      service.translatePrompt(input, sessionId: 'translate'),
      service.optimizePrompt(input, sessionId: 'optimize'),
      service.customPrompt(input, sessionId: 'custom', userRequest: 'edit'),
      service.replaceCharacterPrompt(
        input,
        sessionId: 'replace',
        characterName: 'Alice',
        characterPrompt: '1girl',
      ),
    ]) {
      final chunks = await stream.toList();
      expect(chunks.map((c) => c.delta), [
        input.replaceFirst('蓝眼睛', 'blue eyes'),
        '',
      ]);
      expect(chunks.last.done, isTrue);
    }
    expect(api.requests, hasLength(4));
  });

  test('normal close restores multi-digit markers and kaomoji', () async {
    protectLiterals();
    final input = [for (var i = 0; i < 10; i++) '<alias$i>', '^_^'].join(', ');
    api.respond = (request) async* {
      final masked = requestText(request);
      expect(masked, isNot(contains('^_^')));
      expect(masked, endsWith('\uE00010\uE001'));
      yield StreamingChunk(delta: masked.substring(0, masked.length - 2));
      yield StreamingChunk(delta: masked.substring(masked.length - 2));
    };
    final result = await service.optimizePrompt(input, sessionId: 'eof').toList();
    expect(result.map((c) => c.delta), [input, '']);
    expect(result.last.done, isTrue);
  });

  test('transport error discards even a complete masked prefix', () async {
    protectLiterals();
    api.respond = (request) async* {
      yield StreamingChunk(delta: requestText(request));
      throw StateError('interrupted');
    };
    await expectLater(
      service.optimizePrompt('cat, <alias>', sessionId: 'interrupted'),
      emitsInOrder([emitsError(isA<StateError>()), emitsDone]),
    );
  });

  test('strict restoration preserves existing private-use characters', () {
    const prompt = '\uE0000\uE001, "HELLO", <alias>';
    final mask = PromptLiteralMask.of(prompt);
    expect(mask.restoreStrict(mask.text), prompt);
    expect(() => mask.restoreStrict('${mask.text}\uE001'), throwsFormatException);
  });

  for (final (reason, reply) in [
    ('missing', '\uE0000\uE001'),
    ('duplicate', '\uE0000\uE001\uE0000\uE001\uE0001\uE001'),
    ('reordered', '\uE0001\uE001\uE0000\uE001'),
    ('unknown', '\uE0000\uE001\uE00099\uE001'),
    ('partial', '\uE0000\uE001\uE0001'),
    ('malformed', '\uE00000\uE001\uE0001\uE001'),
  ]) {
    test('a $reason marker fails without publishing any delta', () async {
      protectLiterals();
      api.respond = (_) => Stream.fromIterable([
        const StreamingChunk(delta: 'prefix'),
        StreamingChunk(delta: reply, done: true),
      ]);
      await expectLater(
        service.optimizePrompt('"HELLO", <alias>', sessionId: 'bad'),
        emitsInOrder([emitsError(isA<FormatException>()), emitsDone]),
      );
    });
  }

  test('a cancelled transport cannot flush or replace a new task', () async {
    protectLiterals();
    final started = Completer<void>();
    final release = Completer<void>();
    api.respond = (request) async* {
      if (!started.isCompleted) {
        yield const StreamingChunk(delta: 'old \uE000');
        started.complete();
        await release.future;
        yield const StreamingChunk(delta: '0\uE001', done: true);
      } else {
        yield const StreamingChunk(delta: 'new', done: true);
      }
    };
    final pending = expectLater(
      service.optimizePrompt('"HELLO"', sessionId: 'same'),
      emitsInOrder([emitsError(isA<DioException>()), emitsDone]),
    );
    await started.future;
    await service.cancelCurrentTask(sessionId: 'same');
    final next = await service.optimizePrompt('cat', sessionId: 'same').toList();
    release.complete();
    await pending;
    expect(next.first.delta, 'new');
    expect(api.requests.first.cancelToken!.isCancelled, isTrue);
    expect(api.requests.last.cancelToken!.isCancelled, isFalse);
  });

  test('reverse fallback validates only missing segments before caching', () async {
    protectLiterals();
    container.read(zhToEnLocalTranslationSettingsProvider.notifier).set(true);
    const input = '1.2::蓝眼睛::, 未知, "HELLO", <alias>, cat';
    const longLabel = 'an extremely detailed portrait (medium) with warm '
        'lighting and a pale blue background';
    var response = '\uE0000\uE001';
    api.respond = (request) async* {
      expect(jsonDecode(requestText(request)), ['未知']);
      yield StreamingChunk(delta: jsonEncode({'未知': response}), done: true);
    };
    Future<String> translate() => service
        .translatePrompt(input, sessionId: 'reverse')
        .map((chunk) => chunk.delta)
        .join();
    await expectLater(translate(), throwsFormatException);
    response = longLabel;
    const expected = '1.2::blue_eyes::, $longLabel, "HELLO", <alias>, cat';
    expect(await translate(), expected);
    expect(await translate(), expected);
    expect(api.requests, hasLength(2));
    expect(
      () => PromptAssistantService.validateTagTranslationResponse(
        jsonEncode({'cat': longLabel}),
        ['cat'],
      ),
      throwsFormatException,
    );
  });

  test(
    'one-shot prompt optimization keeps the fallback model replay capability',
    () async {
      final config = container.read(promptAssistantConfigProvider.notifier);
      const task = AssistantTaskType.llm;
      var routing = container.read(promptAssistantConfigProvider).routing;
      routing = routing.copyWithTask(
        taskType: task,
        providerId: 'missing-provider',
        model: 'missing-model',
      );
      await config.setRouting(
        routing.copyWith(thinkingLevels: {task: AssistantThinkingLevel.high}),
      );
      api.waitForCount = 1;
      api.started = Completer<void>();
      final result = service
          .optimizePrompt('prompt', sessionId: 'one-shot')
          .toList();
      await api.started!.future;
      final request = api.requests.single;
      api.replies.single.complete('optimized');
      expect((await result).first.delta, 'optimized');
      expect(request.model, 'deepseek-v4-flash');
      expect(request.reasoningRequest!.preserveReasoningContent, isTrue);
      expect(request.reasoningRequest!.enabled, isNull);
      expect(request.maxOutputTokens, isNull);
    },
  );

  test(
    'all missing tags are batched concurrently and rendered in original order',
    () async {
      api.waitForCount = 3;
      api.started = Completer<void>();
      final tags = List.generate(19, (i) => 'tag_$i');
      final future = service
          .translatePrompt(tags.join(', '), sessionId: 'translation')
          .toList();
      await api.started!.future;
      expect(api.requests.length, 3);
      for (final request in api.requests) {
        expect(request.allowConcurrentInSession, isTrue);
        final reasoning = request.reasoningRequest!;
        expect(reasoning.enabled, isNull);
        expect(reasoning.preserveReasoningContent, isTrue);
        expect(request.maxOutputTokens, request.modelMaxOutputTokens);
      }
      for (final index in [2, 0, 1]) {
        api.finish(index);
      }
      final chunks = await future;
      expect(
        chunks.map((chunk) => chunk.delta).join(),
        tags.map((tag) => '译$tag').join(', '),
      );
    },
  );

  test(
    'cancelling an operation stops every batch and a subsequent run succeeds',
    () async {
      api.waitForCount = 2;
      api.started = Completer<void>();
      final pending = service.translateTags(
        List.generate(16, (i) => 'tag_$i'),
        sessionId: 'same',
      );
      final assertion = expectLater(pending, throwsA(isA<DioException>()));
      await api.started!.future;
      await service.cancelCurrentTask(sessionId: 'same');
      await assertion;
      expect(
        api.requests.every((request) => request.cancelToken!.isCancelled),
        isTrue,
      );
      api.waitForCount = 3;
      api.started = Completer<void>();
      final next = service.translateTags(['new_tag'], sessionId: 'same');
      await api.started!.future;
      api.finish(2);
      expect((await next).translations, {'new_tag': '译new_tag'});
    },
  );

  test(
    'provider modes and per-task thinking survive notifier storage reload',
    () async {
      final notifier = container.read(promptAssistantConfigProvider.notifier);
      final existing = container
          .read(promptAssistantConfigProvider)
          .providers
          .first;
      expect(existing.concurrency.mode, AssistantConcurrencyMode.automatic);
      await notifier.upsertProvider(
        existing.copyWith(
          concurrency: const AssistantConcurrencySettings(
            mode: AssistantConcurrencyMode.manual,
            maxConcurrentRequests: 9,
          ),
        ),
      );
      await notifier.upsertProvider(
        ProviderPreset.gemini.createConfig(id: 'gemini'),
      );
      await notifier.setRouting(
        container
            .read(promptAssistantConfigProvider)
            .routing
            .copyWith(
              thinkingLevels: {
                AssistantTaskType.translate: AssistantThinkingLevel.high,
              },
            ),
      );
      container.dispose();
      container = createContainer();
      container.read(promptAssistantConfigProvider);
      await Future<void>.delayed(Duration.zero);
      final restored = container.read(promptAssistantConfigProvider);
      expect(
        restored.providers.first.concurrency.mode,
        AssistantConcurrencyMode.manual,
      );
      expect(restored.providers.first.concurrency.maxConcurrentRequests, 9);
      expect(
        restored.providers.last.concurrency.mode,
        AssistantConcurrencyMode.automatic,
      );
      expect(
        restored.routing.thinkingFor(AssistantTaskType.translate),
        AssistantThinkingLevel.high,
      );
      service = container.read(promptAssistantServiceProvider);
      api.waitForCount = 1;
      api.started = Completer<void>();
      final pending = service.translateTags(['tag'], sessionId: 'thinking');
      await api.started!.future;
      expect(api.requests.single.reasoningRequest?.enabled, isTrue);
      expect(api.requests.single.reasoningRequest?.effort, 'high');
      api.finish(0);
      await pending;
      expect(
        restored.routing
            .copyWithTask(
              taskType: AssistantTaskType.translate,
              providerId: 'gemini',
              model: 'gemini-2.5-flash',
            )
            .thinkingFor(AssistantTaskType.translate),
        AssistantThinkingLevel.automatic,
      );
    },
  );

  test(
    'restored task reasoning only reaches the selected provider and model',
    () async {
      const model = 'gemini-carbon';
      const task = AssistantTaskType.translate;
      final config = container.read(promptAssistantConfigProvider.notifier);
      for (final id in ['relay', 'backup']) {
        await config.upsertProvider(
          ProviderPreset.openaiCompatibleChat.createConfig(id: id),
        );
        await config.addProviderModels(id, [model], source: ModelSource.manual);
      }
      await config.setTaskThinkingLevel(
        task,
        'relay',
        model,
        AssistantThinkingLevel.medium,
      );
      container.dispose();
      container = createContainer();
      service = container.read(promptAssistantServiceProvider);
      final restored = container.read(promptAssistantConfigProvider);
      expect(
        restored.providers
            .firstWhere((p) => p.id == 'relay')
            .modelReasoningFormats[model],
        ModelReasoningFormat.chatEffort,
      );
      Future<void> translate(String session) async {
        final index = api.requests.length;
        api.waitForCount = index + 1;
        api.started = Completer<void>();
        final pending = service.translateTags([session], sessionId: session);
        await api.started!.future;
        api.finish(index);
        await pending;
      }

      await translate('first_tag');
      final notifier = container.read(promptAssistantConfigProvider.notifier);
      await notifier.setRouting(
        restored.routing.copyWithTask(
          taskType: task,
          providerId: 'backup',
          model: model,
        ),
      );
      await translate('second_tag');
      expect(
        api.requests.map((r) => (r.provider.id, r.reasoningRequest?.effort)),
        [('relay', 'medium'), ('backup', null)],
      );
    },
  );

  test(
    'one invalid batch fails the operation without leaking other requests',
    () async {
      api.waitForCount = 2;
      api.started = Completer<void>();
      final pending = service.translateTags(
        List.generate(16, (i) => 'tag_$i'),
        sessionId: 'invalid',
      );
      final assertion = expectLater(pending, throwsFormatException);
      await api.started!.future;
      api.replies.first.complete('{}');
      await assertion;
      expect(api.requests.last.cancelToken!.isCancelled, isTrue);
    },
  );
}
