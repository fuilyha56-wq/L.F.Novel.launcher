import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/agent/agent_types.dart';
import 'package:lfn_launcher/core/agent/resources/agent_chat_resource_reference.dart';
import 'package:lfn_launcher/core/agent/resources/agent_chat_resource_reference_codec.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/utils/vibe_library_path_helper.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_library_entry.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_reference.dart';
import 'package:lfn_launcher/data/services/precise_ref_library_storage_service.dart';
import 'package:lfn_launcher/data/services/vibe_library_storage_service.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/agent_resource_resolver.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/library_image_toolbox.dart';
import 'package:lfn_launcher/presentation/providers/precise_ref_library_provider.dart';
import 'package:lfn_launcher/presentation/providers/vibe_library_provider.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

final _refProvider = Provider<Ref>((ref) => ref);

Uint8List _png(int w, int h) => img.encodePng(img.Image(width: w, height: h));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late Directory workspace;
  late PreciseRefLibraryStorageService refs;
  late VibeLibraryStorageService vibes;
  late ProviderContainer container;
  late List<AgentTool> tools;
  late String session;
  final original = _png(6, 4);
  final replacement = _png(3, 7);

  setUp(() async {
    session = 'first';
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('library_image_toolbox_');
    workspace = await Directory(p.join(temp.path, 'workspace')).create();
    Hive.init(p.join(temp.path, 'hive'));
    await Hive.openBox(StorageKeys.settingsBox);
    await VibeLibraryPathHelper.instance.setPath(p.join(temp.path, 'vibes'));
    refs = PreciseRefLibraryStorageService(
      overrideDirectory: p.join(temp.path, 'references'),
    );
    vibes = VibeLibraryStorageService();
    container = ProviderContainer(
      overrides: [
        preciseRefLibraryStorageServiceProvider.overrideWithValue(refs),
        vibeLibraryStorageServiceProvider.overrideWithValue(vibes),
      ],
    );
    final ref = container.read(_refProvider);
    tools = LibraryImageToolbox(
      ref,
      resourceResolver: AgentResourceResolver(ref),
      workspaceDir: workspace.path,
      activeSessionId: () => session,
      isMounted: () => true,
      readAttachedImage: (index) async {
        if (index == 2) session = 'next';
        return replacement;
      },
    ).tools();
  });

  tearDown(() async {
    container.dispose();
    await refs.close();
    await vibes.close();
    await VibeLibraryPathHelper.instance.resetToDefault();
    await Hive.close();
    await temp.delete(recursive: true);
  });

  Future<AgentToolResult> run(
    String name,
    String id, [
    Map<String, dynamic> options = const {},
  ]) => tools.singleWhere((tool) => tool.name == name).execute('call', {
    'entry_id': id,
    ...options,
  });

  Future<VibeLibraryEntry> saveVibe() => vibes.saveEntry(
    VibeLibraryEntry.fromVibeReference(
      name: 'Test Vibe',
      vibeData: VibeReference(
        displayName: 'Test Vibe',
        vibeEncoding: base64Encode([1, 2, 3, 4]),
        thumbnail: original,
        rawImageData: original,
        strength: 0.42,
        infoExtracted: 0.65,
      ),
      categoryId: 'abc',
      tags: const ['a', 'b'],
      thumbnail: original,
      isFavorite: true,
    ),
  );

  test(
    'precise read is private; attachment replaces bytes, not metadata',
    () async {
      final ref = await refs.importFromBytes(
        original,
        name: 'ref',
        strength: 0.7,
      );
      final read = await run('read_precise_reference_image', ref.id);
      expect(read.content.whereType<ToolResultImageContent>(), hasLength(1));
      expect(read.details['width'], 6);
      expect(read.details['height'], 4);
      expect(read.details['user_visible'], isFalse);
      expect(read.details.toString(), isNot(contains(temp.path)));
      final write = await run('replace_precise_reference_image', ref.id, {
        'attachment_index': 1,
      });
      expect(write.details['ok'], isTrue);
      expect(await refs.readImageBytes(ref.id), replacement);
      expect(await refs.getDisplayThumbnail(ref.id), replacement);
      expect(
        container.read(preciseRefLibraryNotifierProvider).entries.single,
        ref,
      );
    },
  );

  test(
    'workspace path and in-place crop, rotation, proportional resize',
    () async {
      final ref = await refs.importFromBytes(original, name: 'ref');
      await File(p.join(workspace.path, 'input.png')).writeAsBytes(replacement);
      final path = await run('replace_precise_reference_image', ref.id, {
        'image_path': 'input.png',
      });
      expect(path.details['ok'], isTrue);
      final change = await run('replace_precise_reference_image', ref.id, {
        'crop': {'x': 1, 'y': 1, 'width': 2, 'height': 4},
        'rotate_degrees': 90,
        'width': 8,
      });
      expect(change.details['width'], 8);
      expect(change.details['height'], 4);
      final image = img.decodePng((await refs.readImageBytes(ref.id))!)!;
      expect((image.width, image.height), (8, 4));
    },
  );

  test(
    'invalid sources, bad crop and a stale session leave originals intact',
    () async {
      final ref = await refs.importFromBytes(original, name: 'ref');
      await File(p.join(temp.path, 'outside.png')).writeAsBytes(replacement);
      for (final args in <Map<String, dynamic>>[
        {},
        {'attachment_index': 1, 'image_path': 'input.png'},
        {'image_path': '../outside.png'},
        {
          'crop': {'x': 6, 'y': 0, 'width': 1, 'height': 1},
        },
        {'attachment_index': 2},
      ]) {
        final result = await run(
          'replace_precise_reference_image',
          ref.id,
          args,
        );
        expect(result.isError, isTrue);
        expect(result.details.toString(), isNot(contains(temp.path)));
        expect(await refs.readImageBytes(ref.id), original);
      }

      // Full access allows outside-workspace image_path replacement.
      final fullAccessTools = LibraryImageToolbox(
        container.read(_refProvider),
        resourceResolver: AgentResourceResolver(container.read(_refProvider)),
        workspaceDir: workspace.path,
        allowOutsideWorkspace: true,
        activeSessionId: () => 'first',
        isMounted: () => true,
        readAttachedImage: (_) async => replacement,
      ).tools();
      final outsideResult = await fullAccessTools
          .singleWhere((tool) => tool.name == 'replace_precise_reference_image')
          .execute('call-outside', {
            'entry_id': ref.id,
            'image_path': p.join(temp.path, 'outside.png'),
          });
      expect(outsideResult.isError, isFalse);
      expect(await refs.readImageBytes(ref.id), replacement);
    },
  );

  test(
    'Vibe resource replacement clears disk encodings and updates matching',
    () async {
      final vibe = await saveVibe();
      final ref = await refs.importFromBytes(replacement, name: 'ref');
      final read = await run('read_vibe_library_image', vibe.id);
      expect(read.details['encoded'], isTrue);
      expect(read.content.whereType<ToolResultImageContent>(), hasLength(1));
      expect(read.details.toString(), isNot(contains(vibe.vibeEncoding)));
      expect(read.details.toString(), isNot(contains(temp.path)));
      final result = await run('replace_vibe_library_image', vibe.id, {
        'resource_ref': AgentChatResourceReferenceCodec.encodeJsonMap(
          AgentChatResourceReference(
            kind: AgentChatResourceKind.preciseRefLibraryEntry,
            source: 'precise_reference_library',
            resourceId: ref.id,
            display: {'name': ref.name},
          ),
        ),
      });
      expect(result.details['encoded'], isFalse);
      final stored = (await vibes.getEntry(vibe.id))!;
      expect(stored.rawImageData, replacement);
      expect(stored.vibeEncoding, isEmpty);
      expect(stored.sourceType, VibeSourceType.rawImage);
      expect(stored.isFavorite, isTrue);
      expect(stored.tags, vibe.tags);
      expect(stored.categoryId, vibe.categoryId);
      expect(stored.strength, vibe.strength);
      expect(stored.infoExtracted, vibe.infoExtracted);
      final json = jsonDecode(await File(vibe.filePath!).readAsString()) as Map;
      expect(json['encodings'], isEmpty);
      expect(json['image'], base64Encode(replacement));
      expect(await vibes.getDisplayThumbnail(vibe.id), replacement);
      expect(await vibes.findMatchingEntry(vibe.toVibeReference()), isNull);
      expect(
        (await vibes.findMatchingEntry(stored.toVibeReference()))?.id,
        vibe.id,
      );
      expect(
        container.read(vibeLibraryNotifierProvider).entries.single.id,
        vibe.id,
      );
    },
  );

  test(
    'session loss during Vibe commit restores the exact previous file',
    () async {
      final vibe = await saveVibe();
      final file = File(vibe.filePath!);
      final before = await file.readAsBytes();
      await expectLater(
        vibes.replaceRawImage(
          vibe.id,
          replacement,
          ensureCurrent: () {
            if (file.existsSync() &&
                file.readAsStringSync().contains(base64Encode(replacement))) {
              throw StateError('stale');
            }
          },
        ),
        throwsStateError,
      );
      expect(await file.readAsBytes(), before);
      expect((await vibes.getEntry(vibe.id))?.vibeEncoding, vibe.vibeEncoding);
    },
  );
}
