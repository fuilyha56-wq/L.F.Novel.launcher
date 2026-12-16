import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/agent/agent_media_display_policy.dart';
import 'package:lfn_launcher/core/agent/agent_types.dart';
import 'package:lfn_launcher/core/agent/audit/audit_sink.dart';
import 'package:lfn_launcher/core/agent/harness/harness_messages.dart';
import 'package:lfn_launcher/core/agent/permissions/permissions.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/data/services/tiled/local_tile_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/models/agent_chat_prompt_envelope.dart';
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

  test('reported attachment parameters are frozen before approval', () async {
    const args = {'factor': 2, 'attachment_index': 1, 'strength': 0.25};
    final approval = await box.prepare('reported', args, null);
    expect(approval.summary['source'], '#1');
    expect(approval.summary['factor'], 2);
    expect(approval.summary['strength'], 0.25);
    expect(approval.summary['input'], '16×16');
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

  test(
    'invalid or ambiguous images do not fall back to a cached image',
    () async {
      final old = await box.prepare('old', _args, null);
      expect(box.resolve(old, false), isFalse);
      final image = (messages.single as UserMessage).content.single;
      final followUp = UserMessage.text('请放大上一张图');
      final result = ToolResultMessage(
        toolCallId: 'other',
        toolName: 'display_images',
        content: const [],
      );
      for (final turn in <List<Message>>[
        [...messages, result, followUp],
        [...messages, followUp, result],
        [...messages, UserMessage.text('不要放大上一张图，改用另一张')],
        [...messages, UserMessage.text('放大第二张图')],
        [...messages, UserMessage.text('upscale a different image')],
        [
          UserMessage(content: [image, image]),
          followUp,
        ],
        [...messages, UserMessage.text('another task'), followUp],
        [followUp],
      ]) {
        final blocked = await permissions.beforeToolCall(
          _call('missing', _args, turn),
          null,
        );
        expect(blocked?.reason, contains('tiled_attachment_missing'));
        expect(blocked?.reason, contains('attach the intended image'));
      }
      await expectLater(
        box.prepare(
          'bounds',
          {..._args, 'attachment_index': 2},
          null,
          turnMessages: [
            UserMessage(content: [image, image]),
            ...messages,
          ],
        ),
        throwsA(code('tiled_attachment_missing')),
      );
      messages.add(
        UserMessage(
          content: const [
            UserImageContent(
              ImageContent(
                source: ImageSource.base64(
                  mimeType: 'image/png',
                  base64Data: '%%%',
                ),
              ),
            ),
          ],
        ),
      );
      final invalid = await permissions.beforeToolCall(_call('invalid'), null);
      expect(invalid?.reason, contains('decoded'));
      messages.removeLast();
      gallery = '';
      final noFolder = await permissions.beforeToolCall(
        _call('noFolder'),
        null,
      );
      expect(noFolder?.reason, contains('Configure the local gallery folder'));
      expect(prompts, isEmpty);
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
