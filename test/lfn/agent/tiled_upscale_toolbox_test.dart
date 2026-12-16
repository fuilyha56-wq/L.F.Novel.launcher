import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/agent/agent_media_display_policy.dart';
import 'package:lfn_launcher/core/agent/agent_types.dart';
import 'package:lfn_launcher/core/agent/audit/audit_sink.dart';
import 'package:lfn_launcher/core/agent/permissions/permissions.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/data/services/tiled/local_tile_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/providers/agent_chat_state.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/agent_tool_permission_controller.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/agent_tool_registry_builder.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/generation_workspace_path_resolver.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/tiled_upscale_toolbox.dart';
import 'package:lfn_launcher/presentation/mcp/services/mcp_external_tool_registry_factory.dart';

Matcher code(String value) =>
    isA<LocalTileException>().having((e) => e.code, 'code', value);
const _name = TiledUpscaleToolbox.name;
const _args = <String, dynamic>{'factor': 2, 'attachment_index': 1};
const _local = {
  'version': 1,
  'kind': 'localGalleryImage',
  'source': 'local_gallery',
  'resourceId': '17',
};

BeforeToolCallContext _call([String id = 'call']) {
  final call = ToolCallContent(id: id, name: _name, arguments: _args);
  return BeforeToolCallContext(
    toolCall: call,
    args: _args,
    assistantMessage: AssistantMessage(
      content: [call],
      stopReason: StopReason.toolUse,
    ),
    context: const AgentContext(systemPrompt: '', messages: []),
  );
}

void main() {
  late Directory root;
  late TiledUpscaleToolbox box;
  late String chat, gallery;
  late List<Message> messages;
  late Uint8List original;
  late AgentToolRegistry registry;
  late AgentToolPermissionController permissions;
  late List<AgentToolApprovalRequest> prompts;
  late bool allow;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('lfn-agent-tile-');
    chat = 'chat';
    gallery = root.path;
    allow = true;
    prompts = [];
    original = img.encodePng(img.Image(width: 16, height: 16));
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
        chargeApproval: AgentChargeApproval.confirmAtThreshold,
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
    await root.delete(recursive: true);
  });

  test(
    'local PNG needs one save decision without a session or quote',
    () async {
      final tool = registry.tools.single;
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
      expect((await tool.execute('call', _args)).isError, isTrue);
      allow = false;
      expect((await permissions.beforeToolCall(_call(), null))?.block, isTrue);
      expect((await tool.execute('call', _args)).isError, isTrue);
      allow = true;
      expect(await permissions.beforeToolCall(_call(), null), isNull);
      expect(prompts, hasLength(2));
      final prompt = prompts.last;
      expect(prompt.bind(itemId: 'item').estimatedAnlas, isNull);
      expect(prompt.args['source'], '#1');
      expect(prompt.args['input'], '16×16');
      expect(prompt.args['output'], '32×32');
      expect(prompt.args['tiles'], 4);
      expect(prompt.args['strength'], .35);
      expect(prompt.args.containsKey('account'), isFalse);
      expect(prompt.args['sha256'], hasLength(64));
      final abort = AbortController();
      final pending = tool.execute('call', _args, abort.signal);
      abort.abort();
      expect((await pending).isError, isTrue);
      expect((await tool.execute('call', _args)).isError, isTrue);
    },
  );
  test(
    'a catalog change invalidates a pending confirmation or a pre-save gallery check',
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
      expect(await permissions.beforeToolCall(_call(), null), isNull);
      final executing = box.tool().execute('call', _args);
      permissions.configure(registry);
      expect((await executing).isError, isTrue);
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
    'reject remote sources, mixed selectors, unsupported parameters and older attachments',
    () async {
      for (final params in <Map<String, dynamic>>[
        {'factor': 2},
        {..._args, 'image_path': 'verified.png'},
        {..._args, 'factor': 7},
        {..._args, 'model': 'nai-v5-full'},
        {..._args, 'strength': double.nan},
        {..._args, 'cfg': double.nan},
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
          throwsA(isA<LocalTileException>()),
        );
      }
      messages.add(UserMessage.text('new turn without images'));
      await expectLater(
        box.prepare('call', _args, null),
        throwsA(code('tiled_source')),
      );
    },
  );

  test('a changed call, chat, save destination invalidates approval', () async {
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
    }
  });
}
