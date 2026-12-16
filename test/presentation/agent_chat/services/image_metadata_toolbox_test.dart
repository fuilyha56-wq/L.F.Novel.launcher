import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/agent/agent_types.dart';
import 'package:lfn_launcher/core/agent/resources/agent_chat_resource_reference.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_item.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_library_entry.dart';
import 'package:lfn_launcher/data/services/metadata/unified_metadata_parser.dart';
import 'package:lfn_launcher/data/services/vibe_library_storage_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/agent_resource_resolver.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/generation_workspace_path_resolver.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/image_metadata_toolbox.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/online_gallery_resource_identity.dart';

import '../../../helpers/grayscale_png_fixture.dart';

Uint8List _image([Map<String, dynamic>? fields]) {
  final bytes = grayscalePng(width: 3, height: 2);
  if (fields == null) return bytes;
  return UnifiedMetadataParser.embedTextChunks(bytes, {
    'Software': 'NovelAI',
    'Comment': jsonEncode(fields),
  });
}

AgentTool _tool({
  _Resolver? resolver,
  Uint8List? Function(int)? attachment,
  VibeLibraryStorageService? vibes,
}) => ImageMetadataToolbox(
  resourceResolver: resolver ?? _Resolver(),
  pathResolver: _ForbiddenPath(),
  readAttachedImage: attachment ?? (_) => null,
  vibeStorage: vibes,
).tools().single;

void main() {
  test('strictly one source, attachment index is one-based', () async {
    final reads = <int>[];
    final tool = _tool(
      attachment: (index) {
        reads.add(index);
        return _image();
      },
    );
    expect(tool.name, 'read_image_metadata');
    for (final args in <Map<String, dynamic>>[
      {},
      {'attachment_index': 0},
      {'attachment_index': 1, 'path': 'x.png'},
      {'path': 123},
      {'resource_ref': null},
      {'path': 'x.png', 'resource_ref': {}},
    ]) {
      final result = await tool.execute('invalid', args);
      expect(result.isError, isTrue);
      expect(result.details['code'], 'invalid_source');
    }
    final result = await tool.execute('image', {'attachment_index': 2});
    expect(reads, [2]);
    expect(result.isError, isFalse);
    expect(result.details['has_metadata'], isFalse);
    expect(result.details['reason'], 'no_readable_metadata');
    expect(result.details['image_width'], 3);
    expect(result.details['image_height'], 2);
  });

  test(
    'permitted path resolver fails closed without leaking its error',
    () async {
      final result = await _tool().execute('file', {'path': '../private.png'});
      expect(result.details['code'], 'image_path_not_permitted');
      expect(jsonEncode(result.details), isNot(contains('private.png')));
    },
  );

  test(
    'reads a real PNG comment after validation, omits sensitive data',
    () async {
      final resolver = _Resolver();
      final opaque = 'A' * 512;
      resolver.bytes = _image({
        'prompt': 'red hat, forest',
        'uc': 'blur',
        'model': 'lfn-limit',
        'sampler': 'k_euler',
        'steps': 28,
        'scale': 5.5,
        'seed': 13,
        'noise_schedule': 'token=private-token',
        'version': opaque,
        'image': 'data:image/png;base64,$opaque',
        'path': '/home/private.png',
      });
      final result = await _tool(
        resolver: resolver,
      ).execute('ref', {'resource_ref': <String, dynamic>{}});
      expect(resolver.calls, ['validate', 'resolve']);
      expect(result.isError, isFalse);
      expect(result.details['has_metadata'], isTrue);
      expect(result.details['parser_source'], isNotEmpty);
      final metadata = result.details['metadata'] as Map;
      expect(metadata['prompt'], 'red hat, forest');
      expect(metadata['negative_prompt'], 'blur');
      expect(metadata['seed'], 13);
      expect(metadata['steps'], 28);
      expect(metadata['sampler'], 'k_euler');
      expect(metadata['scale'], 5.5);
      expect(metadata.containsKey('model'), isFalse);
      for (final value in ['lfn-limit', 'private', 'base64', opaque]) {
        expect(jsonEncode(result.details), isNot(contains(value)));
      }
    },
  );

  test(
    'invalid image and oversized canvas fail before decoding pixels',
    () async {
      final large = _image();
      ByteData.sublistView(large).setUint32(16, 20000);
      final tool = _tool(attachment: (i) => i == 1 ? large : Uint8List(4));
      final result = await tool.execute('size', {'attachment_index': 1});
      expect(result.isError, isTrue);
      final invalid = await tool.execute('invalid', {'attachment_index': 2});
      expect(invalid.details['code'], 'not_an_image');
    },
  );

  test(
    'an encoded Vibe never substitutes a metadata-bearing thumbnail',
    () async {
      final resolver = _Resolver()
        ..reference = AgentChatResourceReference(
          kind: AgentChatResourceKind.vibeLibraryEntry,
          source: 'vibe_library',
          resourceId: 'v1',
        )
        ..bytes = _image({'prompt': 'thumbnail only', 'steps': 20});
      final result = await _tool(
        resolver: resolver,
        vibes: _Vibes(),
      ).execute('vibe', {'resource_ref': <String, dynamic>{}});
      expect(result.details['has_metadata'], isFalse);
      expect(result.details['reason'], 'original_unavailable');
      expect(result.details['vibe_library']['strength'], 0.4);
      expect(jsonEncode(result.details), isNot(contains('thumbnail only')));
      expect(jsonEncode(result.details), isNot(contains('secret-encoding')));
    },
  );

  test(
    'portable LFN identities never reach the shared resource reader',
    () async {
      final resolver = _Resolver()
        ..reference = AgentChatResourceReference(
          kind: AgentChatResourceKind.onlineGalleryMedia,
          source: 'lfn',
          resourceId: '31',
        );
      final result = await _tool(
        resolver: resolver,
      ).execute('lfn', {'resource_ref': <String, dynamic>{}});
      expect(result.isError, isTrue);
      expect(resolver.calls, isEmpty);
    },
  );

  test(
    'AI TAG uses the selected page and only whitelisted public data',
    () async {
      const item = GalleryItem(
        id: 8,
        sourceId: GallerySourceId.aiTag,
        focusedMediaId: 'two',
      );
      final resolver = _Resolver()
        ..reference = const OnlineGalleryResourceIdentity(
          source: GallerySourceId.aiTag,
          workId: '8',
          mediaId: 'two',
        ).toReference()
        ..bytes = _image({'prompt': 'embedded', 'seed': 12})
        ..detail = const GalleryDetail(
          item: item,
          prompt: 'page one',
          media: [
            GalleryMedia(id: 'one', prompt: 'page one'),
            GalleryMedia(
              id: 'two',
              prompt: 'page two',
              downloadUrl: 'https://example.com/image.webp',
              metadata: {
                'aiTag': {
                  'seed': 87,
                  'extra': {'private': 'hidden'},
                },
              },
            ),
          ],
        );
      final result = await _tool(
        resolver: resolver,
      ).execute('online', {'resource_ref': <String, dynamic>{}});
      expect(result.details['metadata']['seed'], 12);
      final site = result.details['online_gallery'] as Map;
      expect(site['prompt'], 'page two');
      expect(site['generation_parameters']['seed'], 87);
      expect(jsonEncode(result.details), isNot(contains('page one')));
      expect(jsonEncode(result.details), isNot(contains('hidden')));
    },
  );
}

class _Resolver extends Fake implements AgentResourceResolver {
  final calls = <String>[];
  AgentChatResourceReference reference = AgentChatResourceReference(
    kind: AgentChatResourceKind.generatedImage,
    source: 'generation',
    resourceId: 'image',
  );
  Uint8List? bytes;
  GalleryDetail? detail;

  @override
  AgentChatResourceReference decode(dynamic value) => reference;

  @override
  Future<void> validateImageResource(AgentChatResourceReference value) async {
    calls.add('validate');
  }

  @override
  Future<ResolvedAgentResource?> resolve(
    AgentChatResourceReference value,
  ) async {
    calls.add('resolve');
    return ResolvedAgentResource(
      reference: value,
      label: '/home/private.png',
      bytes: bytes,
      filePath: '/home/private.png',
      onlineGalleryDetail: detail,
      onlineGalleryItem: detail?.item,
      vibeEntryId: value.kind == AgentChatResourceKind.vibeLibraryEntry
          ? value.resourceId
          : null,
    );
  }
}

class _ForbiddenPath extends Fake implements GenerationWorkspacePathResolver {
  @override
  Future<String> resolveLocalImagePath(String rawPath) async =>
      throw StateError('/home/private.png');
}

class _Vibes extends Fake implements VibeLibraryStorageService {
  @override
  Future<VibeLibraryEntry?> getEntry(String id) async =>
      VibeLibraryEntry.create(
        name: 'Vibe',
        vibeDisplayName: 'Vibe',
        vibeEncoding: 'secret-encoding',
        strength: 0.4,
      ).copyWith(id: id);
}
