import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/agent/agent_types.dart';
import 'package:nai_launcher/presentation/agent_chat/providers/agent_chat_state.dart';
import 'package:nai_launcher/presentation/agent_chat/services/agent_chat_image_codec.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_panel_controller.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_tool_result_media.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_visible_image.dart';
import 'package:nai_launcher/presentation/prompt_assistant/models/agent_protocol.dart'
    show inlineImagesOf;

PendingAgentChatImage _image(int seed) => PendingAgentChatImage(
  bytes: Uint8List.fromList([seed, seed + 1, seed + 2]),
  name: '$seed.png',
  mimeType: 'image/png',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'batch attachment replaces the selection once and shifts IME composition atomically',
    () {
      final panel = AgentChatPanelController();
      addTearDown(panel.dispose);
      final input = panel.inputController;
      input.value = const TextEditingValue(
        text: 'x中文',
        selection: TextSelection(baseOffset: 1, extentOffset: 0),
        composing: TextRange(start: 1, end: 3),
      );
      final changes = <(int, String)>[];
      input.addListener(() => changes.add((input.imageCount, input.text)));
      final revision = panel.draftRevision;
      panel.addPendingImages([
        _image(1),
        _image(2),
      ], capturedRevision: revision);
      const tokens = '[image1] [image2] ';
      expect(changes, [(2, '$tokens中文')]);
      expect(input.selection.extentOffset, tokens.length);
      expect(input.value.composing.textInside(input.text), '中文');
      expect(panel.pendingImageBytes, 6);
      final snapshot = panel.pendingImages;
      expect(panel.pendingImages, same(snapshot));
      panel.addPendingImages([_image(3)], capturedRevision: revision);
      expect(changes, hasLength(1));
      panel.removePendingImage(0);
      expect(input.text, '[image1] 中文');
      expect(snapshot, hasLength(2));
      expect(panel.pendingImages.single.bytes.first, 2);
    },
  );

  test(
    'async preparation preserves repeated slots and preserves the original image bytes',
    () async {
      final panel = AgentChatPanelController();
      addTearDown(panel.dispose);
      final images = [_image(1), _image(2), _image(3)];
      final content = await panel.prepareInlineUserContent(
        '[image2] then [image1] [image2] [image9]',
        images,
        isCurrent: () => true,
      );
      final blocks = content.whereType<UserImageContent>().toList();
      expect(blocks.map((block) => block.image.source.bytes!.first), [
        2,
        1,
        2,
        3,
      ]);
      expect(blocks[0], same(blocks[2]));
      expect(content.whereType<UserTextContent>().last.text, ' [image9]');
      final original = blocks.first.image.source;
      expect(panel.messageImages.lookup(original), same(images[1].bytes));
      final wire = inlineImagesOf(UserMessage(content: content));
      expect(wire.first.bytes, orderedEquals(original.bytes!));
      expect(wire[2].bytes, orderedEquals(wire.first.bytes));
      expect(wire.first.mimeType, 'image/png');
      expect(
        await panel.prepareInlineUserContent(
          'stale',
          images,
          isCurrent: () => false,
        ),
        isEmpty,
      );
    },
  );

  test(
    'switching chats drops images and invalidates a delayed picker completion',
    () {
      final panel = AgentChatPanelController(initialSessionId: 'a');
      addTearDown(panel.dispose);
      panel.addPendingImage(_image(1));
      final revision = panel.draftRevision;
      panel.observe(const AgentChatState(activeSessionId: 'b'));
      panel.addPendingImages([_image(2)], capturedRevision: revision);
      expect(panel.pendingImages, isEmpty);
      expect(panel.inputController.imageCount, 0);
    },
  );

  test(
    'cache uses bounded LRU and stale isolate results never repopulate a cleared session',
    () async {
      final cache = AgentChatImageCache(byteLimit: 6);
      ImageSource source(Uint8List bytes) => ImageSource.base64(
        mimeType: 'image/png',
        base64Data: base64Encode(bytes),
      );
      final first = source(_image(1).bytes);
      final second = source(_image(2).bytes);
      final third = source(_image(3).bytes);
      await cache.resolve(first);
      await cache.resolve(second);
      expect(cache.lookup(first), isNotNull);
      await cache.resolve(third);
      expect(cache.lookup(first), isNotNull);
      expect(cache.lookup(second), isNull);
      expect(cache.lookup(third), isNotNull);
      const invalid = ImageSource.base64(
        mimeType: 'image/png',
        base64Data: '%%%',
      );
      expect(await cache.resolve(invalid), isNull);
      expect(
        inlineImagesOf(
          UserMessage(
            content: const [UserImageContent(ImageContent(source: invalid))],
          ),
        ),
        isEmpty,
      );
      final bytes = Uint8List(65536);
      final encoded = await encodeChatImages([
        bytes,
        bytes,
      ], isCurrent: () => true);
      expect(encoded, hasLength(1));
      final large = source(bytes);
      final history = AgentChatImageCache();
      final pending = history.resolve(large);
      expect(history.resolve(large), same(pending));
      history.clear();
      expect(await pending, isNull);
      expect(history.lookup(large), isNull);
      expect((await history.resolve(large))?.length, bytes.length);
    },
  );

  test(
    'mixed outputs retain duplicate references and pair partial thumbnails by explicit slot',
    () {
      final ref = {
        'resource_ref': {
          'version': 1,
          'kind': 'generatedImage',
          'source': 'generation_history',
          'resourceId': 'same',
        },
      };
      final report = {
        'images': [ref, ref, ref],
      };
      final result = ToolResultMessage(
        toolName: 'generate_image',
        toolCallId: 'tiles',
        content: [
          ToolResultTextContent(jsonEncode(report)),
          const ToolResultImageContent(
            ImageContent(
              source: ImageSource.base64(
                mimeType: 'image/png',
                base64Data: 'AAEC',
              ),
            ),
          ),
        ],
        details: {
          ...report,
          'files': ['out.png'],
          'savedSlots': [1],
          'thumbnailSlots': [2],
        },
      );
      final media = extractToolResultMediaPayload(result);
      expect(extractToolResultMediaPayload(result), same(media));
      expect(media.resourceReferences.map((item) => item.resourceId), [
        'same',
        'same',
        'same',
      ]);
      expect(media.filesBySlot, {1: 'out.png'});
      expect(media.thumbnailsBySlot.keys, [2]);
      expect(media.thumbnailsBySlot[2], [0, 1, 2]);
      expect(media.inlineImages, isEmpty);
      expect(media.unpairedInlineImages, isEmpty);
      final children = media.buildGalleryChildren(
        refKeyPrefix: 'ref',
        inlineKeyPrefix: 'inline',
      );
      expect(children, hasLength(3));
      expect(children[1].key, const ValueKey('out.png'));
      expect(children.map((widget) => widget.key).toSet(), hasLength(3));
    },
  );

  test('legacy paths remain addressable without duplicate widget keys', () {
    const payload = ToolResultMediaPayload(
      files: ['a.png', 'b.png', 'a.png'],
      inlineImages: [],
      unpairedInlineImages: [],
      remoteImages: [],
      resourceReferences: [],
    );
    final children = payload.buildGalleryChildren(
      refKeyPrefix: 'ref',
      inlineKeyPrefix: 'inline',
    );
    expect(children.first.key, const ValueKey('a.png'));
    expect(children[1].key, const ValueKey('b.png'));
    expect(children.map((widget) => widget.key).toSet(), hasLength(3));
  });

  testWidgets(
    'retained offscreen thumbnails do not eagerly resolve originals',
    (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      var releases = 0;
      const ready = ValueKey('resolved');
      await tester.pumpWidget(
        MaterialApp(
          home: SingleChildScrollView(
            controller: scroll,
            child: Column(
              children: [
                const SizedBox(height: 2400),
                AgentChatVisibleImage(
                  placeholder: const SizedBox.square(dimension: 140),
                  onHidden: () => releases++,
                  builder: (_) =>
                      const SizedBox.square(key: ready, dimension: 140),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(ready), findsNothing);
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.byKey(ready), findsOneWidget);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.byKey(ready), findsNothing);
      expect(releases, 1);
    },
  );
}
