import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/watermark/watermark_logo_service.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_library.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_preset.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_settings.dart';
import 'package:lfn_launcher/data/services/watermark/watermark_assets.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/watermark_assets_draft.dart';

import '../../../helpers/derivative_editor_fixture.dart';
import '../../../helpers/memory_local_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MemoryLocalStorage storage;
  late _LogoFiles files;
  late WatermarkAssets assets;
  late Uint8List pngA;
  late Uint8List pngB;

  setUp(() {
    storage = MemoryLocalStorage();
    pngA = derivativeSourcePng(width: 24, height: 16);
    pngB = derivativeSourcePng(width: 32, height: 24);
    files = _LogoFiles({'first.png': pngA, 'second.png': pngB});
    assets = WatermarkAssets.memory(storage, files);
  });

  WatermarkAssetsDraft createDraft() => WatermarkAssetsDraft(
    assets: assets,
    decode: (bytes, {requireStatic = false}) async => derivativePreviewImage(),
  );

  test('an unsaved pick is collected on dispose unless committed to library', () async {
    final draft = createDraft();
    expect(draft.hasUnsavedPick, isFalse);

    files.next = 'first.png';
    final firstId = await draft.pickAndImport('Choose');
    expect(firstId, WatermarkAssets.identify(pngA));
    expect(draft.hasUnsavedPick, isTrue);
    expect(draft.isAvailable(firstId), isTrue);
    expect(await assets.exists(firstId!), isTrue);

    draft.dispose();
    await pumpEventQueue();
    expect(await assets.exists(firstId), isFalse);
  });

  test('saving the library keeps imported logos and clears unsaved flag', () async {
    final draft = createDraft();
    files.next = 'first.png';
    final id = (await draft.pickAndImport('Choose'))!;

    var changes = 0;
    draft.addListener(() => changes++);
    final library = WatermarkLibraryV2.migrate(
      const WatermarkSettings(logoStyle: WatermarkLogoStyle(enabled: true)),
      assetId: id,
    );
    await assets.commit(library, expected: null);
    draft.markLibrarySaved(library);

    expect(draft.hasUnsavedPick, isFalse);
    expect(changes, 1);

    draft.dispose();
    await pumpEventQueue();
    expect(await assets.exists(id), isTrue);
  });

  test('syncNeeded loads saved V2 logos and creates immutable snapshots', () async {
    final lease = assets.retain(const []);
    final id = await assets.importLogo('first.png', lease);
    final preset = WatermarkPreset.fromV1(
      const WatermarkSettings(logoStyle: WatermarkLogoStyle(enabled: true)),
      assetId: id,
    );
    await assets.commit(
      WatermarkLibraryV2(
        revision: 0,
        activeId: preset.id,
        defaultId: preset.id,
        presets: [preset],
      ),
      expected: null,
    );
    await lease.close();

    final draft = createDraft();
    draft.syncNeeded([id]);
    await pumpEventQueue();

    expect(draft.isAvailable(id), isTrue);
    final snapshot = draft.snapshotLoaded(preset);
    expect(snapshot[id], orderedEquals(pngA));
    draft.dispose();
  });

  test('cancelling or failing to pick leaves existing assets untouched', () async {
    final draft = createDraft();
    expect(await draft.pickAndImport('Choose'), isNull);

    files.next = 'broken.png';
    await expectLater(
      draft.pickAndImport('Choose'),
      throwsA(isA<WatermarkLogoException>()),
    );
    expect(draft.hasUnsavedPick, isFalse);
    draft.dispose();
  });

  test('a missing asset id stays unavailable without throwing', () async {
    final draft = createDraft();
    final missingId = WatermarkAssets.identify(pngB);
    draft.syncNeeded([missingId]);
    await pumpEventQueue();

    expect(draft.isAvailable(missingId), isFalse);
    draft.dispose();
  });

  test('closing the editor while importing drops the unreferenced asset', () async {
    final draft = createDraft();
    files.next = 'first.png';
    final gate = files.gate = Completer<void>();
    final picking = draft.pickAndImport('Choose');
    await pumpEventQueue();
    draft.dispose();
    gate.complete();
    expect(await picking, isNull);
    await pumpEventQueue();
    expect(await assets.exists(WatermarkAssets.identify(pngA)), isFalse);
  });
}

class _LogoFiles extends WatermarkLogoService {
  _LogoFiles(this.files);

  final Map<String, Uint8List> files;
  String? next;
  Completer<void>? gate;

  @override
  Future<String?> pickSource({String? dialogTitle}) async {
    final path = next;
    next = null;
    return path;
  }

  @override
  Future<Uint8List> readValidated(String path) async {
    await gate?.future;
    final bytes = files[path];
    if (bytes == null) throw const WatermarkLogoException('missing');
    return bytes;
  }
}
