import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/agent/agent_media_display_policy.dart';
import 'package:lfn_launcher/core/agent/agent_types.dart';
import 'package:lfn_launcher/core/agent/audit/audit_sink.dart';
import 'package:lfn_launcher/core/agent/harness/harness_messages.dart';
import 'package:lfn_launcher/core/agent/permissions/permissions.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/services/lfn/tiled/lfn_tile_quote.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_backend.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_exception.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_plan.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_request.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/models/agent_chat_prompt_envelope.dart';
import 'package:lfn_launcher/presentation/agent_chat/providers/agent_chat_state.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/agent_tool_permission_controller.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/agent_tool_registry_builder.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/generation_workspace_path_resolver.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/tiled_upscale_toolbox.dart';
import 'package:lfn_launcher/presentation/mcp/services/mcp_external_tool_registry_factory.dart';

Matcher code(String value) =>
    isA<TiledUpscaleException>().having((e) => e.code, 'code', value);

const _name = TiledUpscaleToolbox.name;
const _args = <String, dynamic>{'factor': 2, 'attachment_index': 1};
const _local = {
  'version': 1,
  'kind': 'localGalleryImage',
  'source': 'local_gallery',
  'resourceId': '17',
};

BeforeToolCallContext _call([
  String id = 'call',
  Map<String, dynamic> args = _args,
  List<Message> contextMessages = const [],
]) {
  final call = ToolCallContent(id: id, name: _name, arguments: args);
  return BeforeToolCallContext(
    toolCall: call,
    args: args,
    assistantMessage: AssistantMessage(
      content: [call],
      stopReason: StopReason.toolUse,
    ),
    context: AgentContext(systemPrompt: '', messages: contextMessages),
  );
}

String _resultText(AgentToolResult result) => result.content
    .whereType<ToolResultTextContent>()
    .map((part) => part.text)
    .join();

final class _FakeBackend implements TiledUpscaleTileBackend {
  _FakeBackend({
    this.kind = TiledUpscaleBackendKind.lfn,
    this.anlasCost = 12,
    this.lfnAff = 3.0,
    this.lfnSettlement = LfnSettlement.aff,
    this.isFree = false,
    this.insufficientBalance = false,
    this.rejectProtected = false,
    this.renderDelay = Duration.zero,
    this.renderError,
  });

  @override
  final TiledUpscaleBackendKind kind;
  final int anlasCost;
  final double lfnAff;
  final LfnSettlement lfnSettlement;
  final bool isFree;
  final bool insufficientBalance;
  final bool rejectProtected;
  final Duration renderDelay;
  final TiledUpscaleException? renderError;

  final List<TiledUpscaleTileInput> rendered = <TiledUpscaleTileInput>[];
  int quoteCount = 0;

  @override
  void guardSource(Uint8List sourceBytes) {
    if (rejectProtected) {
      throw const TiledUpscaleException(TiledUpscaleException.protectedSource);
    }
  }

  @override
  Future<List<TiledUpscaleModelOption>> loadAvailableModels({
    CancelToken? cancelToken,
  }) async => const [
    TiledUpscaleModelOption(
      nativeModelId: ImageModels.animeDiffusionV45Full,
      label: 'NAI Diffusion V4.5 Full',
      wireId: 'nai-v4.5-full',
    ),
    TiledUpscaleModelOption(
      nativeModelId: ImageModels.animeDiffusionV5FullMedium,
      label: 'NAI Diffusion V5 Full (Medium)',
      wireId: 'nai-v5-full-medium',
    ),
  ];

  @override
  Future<int> resolveConcurrency(
    TiledUpscaleRequest request, {
    CancelToken? cancelToken,
  }) async => kind == TiledUpscaleBackendKind.nai ? 1 : 2;

  @override
  Future<TiledUpscaleQuote> quote({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    CancelToken? cancelToken,
  }) async {
    quoteCount++;
    if (kind == TiledUpscaleBackendKind.lfn) {
      return TiledUpscaleQuote(
        backend: TiledUpscaleBackendKind.lfn,
        tileCount: plan.tileCount,
        outputWidth: plan.outputWidth,
        outputHeight: plan.outputHeight,
        rows: plan.rows,
        columns: plan.columns,
        effectiveSteps: request.effectiveSteps,
        concurrencyLimit: 4,
        lfnQuote: LfnTileQuote(
          requests: plan.tileCount,
          packageAff: 0,
          personalAff: isFree ? 0 : lfnAff,
          anlas: 0,
          settlement: lfnSettlement,
        ),
        insufficientBalance: insufficientBalance,
      );
    }
    return TiledUpscaleQuote(
      backend: TiledUpscaleBackendKind.nai,
      tileCount: plan.tileCount,
      outputWidth: plan.outputWidth,
      outputHeight: plan.outputHeight,
      rows: plan.rows,
      columns: plan.columns,
      effectiveSteps: request.effectiveSteps,
      concurrencyLimit: 1,
      anlasCost: isFree ? 0 : anlasCost,
      isOpusFree: isFree,
      insufficientBalance: insufficientBalance,
    );
  }

  @override
  Future<Uint8List> renderTile(
    TiledUpscaleTileInput input, {
    CancelToken? cancelToken,
  }) async {
    if (renderDelay > Duration.zero) {
      await Future<void>.delayed(renderDelay);
    }
    if (cancelToken?.isCancelled == true) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    if (renderError != null) throw renderError!;
    rendered.add(input);
    return input.pngBytes;
  }

  @override
  Future<({Uint8List? bytes, bool signed})> watermarkStitchedPng(
    File stitchedPngFile, {
    CancelToken? cancelToken,
  }) async => (bytes: null, signed: false);
}

void main() {
  late Directory root;
  late TiledUpscaleToolbox box;
  late _FakeBackend? backend;
  late String chat, gallery;
  late List<Message> messages;
  late Uint8List original;
  late AgentToolRegistry registry;
  late AgentToolPermissionController permissions;
  late List<AgentToolApprovalRequest> prompts;
  late bool allow;
  late int runStarts;
  late int runEnds;
  late int billingRefreshes;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('lfn-agent-tile-');
    chat = 'chat';
    gallery = root.path;
    allow = true;
    prompts = [];
    runStarts = 0;
    runEnds = 0;
    billingRefreshes = 0;
    backend = _FakeBackend();
    original = img.encodePng(img.Image(width: 64, height: 64));
    messages = [
      UserMessage(
        content: [
          UserImageContent(
            ImageContent(
              source: ImageSource.base64(
                mimeType: 'image/png',
                base64Data: base64Encode(original),
              ),
            ),
          ),
        ],
      ),
    ];
    box = TiledUpscaleToolbox(
      activeChat: () => chat,
      messages: () => messages,
      resolveImage: (_) async => original,
      workspace: GenerationWorkspacePathResolver(workspaceDir: root.path),
      indexOriginal: (_) async => 17,
      galleryRoot: () async => gallery,
      resolveBackend: () => backend,
      service: TiledUpscaleService(
        resolveGalleryRoot: () async => gallery,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: root,
      ),
      onRunStart: () => runStarts++,
      onRunEnd: () => runEnds++,
      onBillingDirty: (_) => billingRefreshes++,
    );
    registry = AgentToolRegistry(
      tools: [box.tool()],
      catalog: AgentToolPermissionCatalog(
        toolNames: const [_name],
        descriptors: [describeAgentToolPermission(_name)],
      ),
      policy: agentPermissionPolicy(
        safeMode: false,
        fullAccess: true,
        chargeApproval: AgentChargeApproval.confirmEach,
      ),
    );
    permissions = AgentToolPermissionController(
      auditSink: MemoryAgentAuditSink(),
      estimateAnlas: (_, _) async => fail('Unexpected billing call'),
      describeFileTargets: (_, _) => const [],
      chargeConfirmThreshold: () => 1000,
      isMounted: () => true,
      tiledUpscaleToolbox: box,
      onApprovalChanged: (prompt) {
        if (prompt == null) return;
        prompts.add(prompt);
        permissions.resolveApproval(prompt.toolCallId, allow);
      },
    )..configure(registry);
  });

  tearDown(() async {
    permissions.dispose();
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  test(
    'computes live LFN quote before approval, executes cleanly, tracks activity and refreshes billing',
    () async {
      final tool = registry.tools.single;
      expect(tool.label, 'Tiled Upscale');
      expect(tool.executionMode, ToolExecutionMode.sequential);
      expect(agentToolDisplaysMedia(tool.name), isTrue);
      expect(McpExternalToolSurface.filter(registry).tools, isEmpty);
      expect(
        registry.catalog.decide(
          toolName: tool.name,
          policy: registry.policy,
          estimatedAnlas: 0,
        ),
        AgentPermissionDecision.ask,
      );

      // Cannot execute without prior approval.
      expect((await tool.execute('call', _args)).isError, isTrue);

      // Denial blocks execution.
      allow = false;
      expect((await permissions.beforeToolCall(_call(), null))?.block, isTrue);
      expect((await tool.execute('call', _args)).isError, isTrue);

      // Approval exposes live quote, model, grid, and default strength 0.10.
      allow = true;
      expect(await permissions.beforeToolCall(_call(), null), isNull);
      expect(prompts, hasLength(2));
      final prompt = prompts.last;
      expect(prompt.estimatedAnlas, isNull);
      expect(prompt.args['source'], '#1');
      expect(prompt.args['input'], '64×64');
      expect(prompt.args['output'], '128×128');
      expect(prompt.args['tiles'], 1);
      expect(prompt.args['strength'], 0.10);
      expect(prompt.args['steps'], 28);
      expect(prompt.args['cfg'], 5.0);
      expect(prompt.args['sampler'], Samplers.kEulerAncestral);
      expect(prompt.args['model'], 'NAI Diffusion V4.5 Full');
      expect(prompt.args['cost'], '3 AFF');
      expect(prompt.args['sha256'], hasLength(64));

      final result = await tool.execute('call', _args);
      expect(result.isError, isFalse);
      final decoded = jsonDecode(_resultText(result)) as Map<String, dynamic>;
      expect(decoded['ok'], isTrue);
      expect(decoded['width'], 128);
      expect(decoded['height'], 128);
      expect(decoded['tiles'], 1);
      expect(decoded['resource_ref'], isA<Map>());
      expect(runStarts, 1);
      expect(runEnds, 1);
      expect(billingRefreshes, 1);

      // Grant is single-use.
      expect((await tool.execute('call', _args)).isError, isTrue);
    },
  );

  test(
    'supports NAI backend with Anlas estimate and full Web parameter schema (including V5 Medium 14-step lock)',
    () async {
      backend = _FakeBackend(
        kind: TiledUpscaleBackendKind.nai,
        anlasCost: 24,
      );
      const richArgs = <String, dynamic>{
        'factor': 3,
        'attachment_index': 1,
        'model': 'nai-v5-full-medium',
        'prompt': 'crisp lineart',
        'negative_prompt': 'blurry',
        'strength': 0.15,
        'steps': 40,
        'cfg': 6.5,
        'sampler': Samplers.kEuler,
        'seed': 12345,
        'concurrency': 2,
      };
      expect(
        await permissions.beforeToolCall(_call('nai-call', richArgs), null),
        isNull,
      );
      final prompt = prompts.last;
      expect(prompt.estimatedAnlas, 24);
      expect(prompt.args['cost'], '24 Anlas');
      expect(prompt.args['steps'], 14);
      expect(prompt.args['sampler'], Samplers.kEulerAncestral);
      expect(prompt.args['seed'], 12345);
      expect(prompt.args['prompt'], 'crisp lineart');

      final res = await registry.tools.single.execute('nai-call', richArgs);
      expect(res.isError, isFalse);
      expect(backend!.rendered, hasLength(1));
      expect(backend!.rendered.single.request.effectiveSteps, 14);
      expect(backend!.rendered.single.seed, 12345);
    },
  );

  test(
    'blocks signed-out, protected NAI source, and insufficient credits before approval',
    () async {
      backend = null;
      final noAuth = await permissions.beforeToolCall(_call('no-auth'), null);
      expect(noAuth?.block, isTrue);
      expect(noAuth?.reason, contains('tiled_auth_required'));

      backend = _FakeBackend(
        kind: TiledUpscaleBackendKind.nai,
        rejectProtected: true,
      );
      final protected = await permissions.beforeToolCall(_call('prot'), null);
      expect(protected?.block, isTrue);
      expect(protected?.reason, contains('tiled_protected_source'));

      backend = _FakeBackend(insufficientBalance: true);
      final broke = await permissions.beforeToolCall(_call('broke'), null);
      expect(broke?.block, isTrue);
      expect(broke?.reason, contains('tiled_insufficient_credits'));
      expect(prompts, isEmpty);
    },
  );

  test('propagates tile execution error and cancellation cleanly', () async {
    backend = _FakeBackend(
      renderError: const TiledUpscaleException(
        TiledUpscaleException.rateLimit,
        status: 429,
      ),
    );
    expect(await permissions.beforeToolCall(_call('err'), null), isNull);
    final errRes = await registry.tools.single.execute('err', _args);
    expect(errRes.isError, isTrue);
    expect(_resultText(errRes), contains('tiled_rate_limit'));
    expect(runStarts, 1);
    expect(runEnds, 1);

    backend = _FakeBackend(
      isFree: true,
      renderDelay: const Duration(milliseconds: 200),
    );
    expect(await permissions.beforeToolCall(_call('abort'), null), isNull);
    expect(prompts.last.args['is_free'], isTrue);
    final abort = AbortController();
    final pending = registry.tools.single.execute('abort', _args, abort.signal);
    abort.abort();
    final cancelRes = await pending;
    expect(cancelRes.isError, isTrue);
    expect(_resultText(cancelRes), contains('tiled_cancelled'));
  });

  test(
    'a catalog change invalidates a pending confirmation',
    () async {
      final next = AgentToolRegistry(
        tools: registry.tools,
        policy: registry.policy,
        catalog: AgentToolPermissionCatalog(
          toolNames: const [_name],
          descriptors: [describeAgentToolPermission(_name)],
        ),
      );
      final pending = permissions.beforeToolCall(_call(), null);
      permissions.configure(next);
      expect((await pending)?.block, isTrue);
      expect(prompts, isEmpty);
    },
  );

  test(
    'read-only generation, file or local gallery blocks before the save',
    () async {
      for (final domain in [
        AgentPermissionDomain.generation,
        AgentPermissionDomain.file,
        AgentPermissionDomain.localGallery,
      ]) {
        permissions.configure(
          AgentToolRegistry(
            tools: registry.tools,
            catalog: registry.catalog,
            policy: AgentPermissionPolicy({
              ...registry.policy.modes,
              domain: AgentAccessMode.readOnly,
            }),
          ),
        );
        expect(
          (await permissions.beforeToolCall(_call(), null))?.block,
          isTrue,
        );
      }
      expect(prompts, isEmpty);
    },
  );

  test('a stale pending grant never blocks or authorizes a new chat', () async {
    final old = await box.prepare('call', _args, null);
    chat = 'new-chat';
    final current = await box.prepare('new-call', _args, null);
    expect(box.resolve(old, true), isFalse);
    expect(box.isPending(current), isTrue);
    box.cancel();
    expect(box.isPending(current), isFalse);
    expect(box.resolve(current, true), isFalse);
  });

  test(
    'a clear text follow-up can use the preceding sole attachment',
    () async {
      final sent = DateTime(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch;
      final followUp = DateTime(2026, 1, 2, 3, 5, 6).millisecondsSinceEpoch;
      final history = [
        UserMessage(
          timestamp: sent,
          content: [
            UserImageContent(
              ImageContent(
                source: ImageSource.base64(
                  mimeType: 'image/png',
                  base64Data: base64Encode(original),
                ),
              ),
            ),
          ],
        ),
        UserMessage.text('把刚才的图分块放大', timestamp: followUp),
      ];
      final approval = await box.prepare(
        'history',
        const {'factor': 2, 'attachment_index': 1, 'strength': 0.25},
        null,
        turnMessages: history,
      );
      expect(approval.summary['source'], contains('History ·'));
      expect(approval.summary['source'], contains('#1'));
      expect(approval.summary['strength'], 0.25);
    },
  );

  test(
    'reject remote sources, mixed selectors, unsupported parameters and older attachments',
    () async {
      for (final params in <Map<String, dynamic>>[
        {'factor': 2},
        {..._args, 'image_path': 'verified.png'},
        {..._args, 'factor': 7},
        {..._args, 'model': 'nai-v5-full-limit'},
        {..._args, 'strength': double.nan},
        {..._args, 'cfg': 12.0},
        {..._args, 'steps': 51},
        {..._args, 'sampler': 'ddim'},
        {..._args, 'account': 'other'},
        {..._args, 'save_path': 'other.png'},
        {'factor': 2, 'image_path': 'https://example.invalid/a.png'},
        {'factor': 2, 'image_path': '../outside.png'},
        {
          'factor': 2,
          'resource_ref': {..._local, 'kind': 'onlineGalleryMedia'},
        },
      ]) {
        await expectLater(
          box.prepare('call', params, null),
          throwsA(isA<TiledUpscaleException>()),
        );
      }
      messages.add(UserMessage.text('new turn without images'));
      await expectLater(
        box.prepare('call', _args, null),
        throwsA(code('tiled_attachment_missing')),
      );
    },
  );

  test('only the active tool turn can supply a referenced image', () async {
    const args = {'attachment_index': 1, 'factor': 2, 'strength': 0.25};
    HarnessCustomMessage envelope(Map<String, dynamic> ref) =>
        HarnessCustomMessage(
          customType: agentPromptEnvelopeType,
          timestamp: 1,
          display: true,
          blockContent: const [
            UserTextContent('resource prefix'),
            UserTextContent('放大附件'),
          ],
          details: {
            'visibleContentOffset': 1,
            'references': [ref],
          },
        );
    for (final ref in [
      _local,
      {
        ..._local,
        'kind': 'generatedImage',
        'source': 'generation_history',
        'resourceId': 'generated-17',
      },
    ]) {
      final turn = [envelope(ref)];
      final result = await permissions.beforeToolCall(
        _call('ref', args, turn),
        null,
      );
      expect(result, isNull);
      expect(prompts.last.args['source'], contains(ref['source']));
      expect(prompts.last.args['strength'], 0.25);
      expect(box.revokePending(), isTrue);
    }
    final remote = envelope({
      ..._local,
      'kind': 'onlineGalleryMedia',
      'source': 'lfn',
    });
    final blocked = await permissions.beforeToolCall(
      _call('remote', args, [...messages, remote]),
      null,
    );
    expect(blocked?.reason, contains('tiled_resource_unavailable'));
    expect(prompts, hasLength(2));
  });

  test('a changed call, chat, or save destination invalidates approval', () async {
    for (final field in ['id', 'args', 'chat', 'gallery']) {
      final approval = await box.prepare('call', _args, null);
      expect(box.resolve(approval, true), isTrue);
      if (field == 'chat') chat = 'other';
      if (field == 'gallery') gallery = 'other';
      final result = await box.tool().execute(
        field == 'id' ? 'other' : 'call',
        field == 'args' ? {..._args, 'factor': 3} : _args,
      );
      expect(result.isError, isTrue, reason: field);
      expect((await box.tool().execute('call', _args)).isError, isTrue);
      if (field == 'chat') chat = 'chat';
      if (field == 'gallery') gallery = root.path;
    }
  });

  test(
    'autopilot auto-approves LFN and NAI tiled upscale below threshold and still asks at threshold or unknown settlement',
    () async {
      int? threshold = 50;
      late final AgentToolPermissionController autoController;
      autoController = AgentToolPermissionController(
        auditSink: MemoryAgentAuditSink(),
        estimateAnlas: (_, _) async => fail('Unexpected billing call'),
        describeFileTargets: (_, _) => const [],
        chargeConfirmThreshold: () => threshold,
        isMounted: () => true,
        tiledUpscaleToolbox: box,
        onApprovalChanged: (prompt) {
          if (prompt == null) return;
          prompts.add(prompt);
          autoController.resolveApproval(prompt.toolCallId, allow);
        },
      );
      addTearDown(autoController.dispose);
      autoController.configure(
        AgentToolRegistry(
          tools: [box.tool()],
          catalog: registry.catalog,
          policy: agentPermissionPolicy(
            safeMode: false,
            fullAccess: true,
            chargeApproval: AgentChargeApproval.confirmAtThreshold,
          ),
        ),
      );

      // LFN 3 AFF (< 50 threshold): auto-approved without showing approval card.
      backend = _FakeBackend(kind: TiledUpscaleBackendKind.lfn, lfnAff: 3.0);
      expect(await autoController.beforeToolCall(_call('auto-lfn'), null), isNull);
      expect(prompts, isEmpty);
      expect(
        autoController.takeDecision('auto-lfn'),
        AgentPermissionDecision.allow,
      );
      final lfnResult = await box.tool().execute('auto-lfn', _args);
      expect(lfnResult.isError, isFalse);

      // NAI 24 Anlas (< 50 threshold): auto-approved without prompt.
      backend = _FakeBackend(kind: TiledUpscaleBackendKind.nai, anlasCost: 24);
      expect(await autoController.beforeToolCall(_call('auto-nai'), null), isNull);
      expect(prompts, isEmpty);
      final naiResult = await box.tool().execute('auto-nai', _args);
      expect(naiResult.isError, isFalse);

      // NAI 50 Anlas (>= 50 threshold): asks user confirmation.
      backend = _FakeBackend(kind: TiledUpscaleBackendKind.nai, anlasCost: 50);
      allow = false;
      expect(
        (await autoController.beforeToolCall(_call('high-nai'), null))?.block,
        isTrue,
      );
      expect(prompts, hasLength(1));
      expect(prompts.single.estimatedAnlas, 50);

      // LFN 60 AFF (>= 50 threshold): asks user confirmation.
      backend = _FakeBackend(kind: TiledUpscaleBackendKind.lfn, lfnAff: 60.0);
      allow = true;
      expect(await autoController.beforeToolCall(_call('high-lfn'), null), isNull);
      expect(prompts, hasLength(2));
      expect(prompts.last.args['cost'], '60 AFF');
      expect((await box.tool().execute('high-lfn', _args)).isError, isFalse);

      // Unknown LFN settlement (automatic): asks even when threshold is off.
      threshold = null;
      backend = _FakeBackend(
        kind: TiledUpscaleBackendKind.lfn,
        lfnSettlement: LfnSettlement.automatic,
      );
      allow = false;
      expect(
        (await autoController.beforeToolCall(_call('unknown-lfn'), null))?.block,
        isTrue,
      );
      expect(prompts, hasLength(3));
    },
  );

  test(
    'configureFileAccess enables outside-workspace image_path only for full access',
    () async {
      final outsideDir = await Directory.systemTemp.createTemp('lfn-outside-');
      addTearDown(() async {
        if (await outsideDir.exists()) await outsideDir.delete(recursive: true);
      });
      final outsideFile = File('${outsideDir.path}/sample.png');
      await outsideFile.writeAsBytes(original);
      final outsideArgs = <String, dynamic>{
        'factor': 2,
        'image_path': outsideFile.path,
      };

      await expectLater(
        box.prepare('blocked-outside', outsideArgs, null),
        throwsA(code('tiled_source')),
      );

      box.configureFileAccess(
        workspaceDir: root.path,
        allowOutsideWorkspace: true,
      );
      final allowed = await box.prepare('allowed-outside', outsideArgs, null);
      expect(allowed.summary['factor'], 2);
      box.revokePending();
    },
  );
}
