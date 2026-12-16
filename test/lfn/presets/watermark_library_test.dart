import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/core/watermark/watermark_logo_service.dart';
import 'package:lfn_launcher/data/cloud_sync/app_cloud_sync_adapters.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_library.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_preset.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_settings.dart';
import 'package:lfn_launcher/data/services/watermark/watermark_assets.dart';
import 'package:lfn_launcher/presentation/providers/copy_drag_watermark_provider.dart';
import 'package:lfn_launcher/presentation/providers/share_image_settings_provider.dart';
import 'package:lfn_launcher/presentation/providers/watermark_settings_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const v1 = WatermarkSettings(
    enabled: true,
    preserveMetadata: true,
    autoPlacement: true,
    rememberLayoutsByOrientation: true,
    logoStyle: WatermarkLogoStyle(enabled: true, autoTone: true),
    textStyle: WatermarkTextStyle(text: 'Artist', autoTone: true),
    composition: WatermarkComposition(
      arrangement: WatermarkLayerArrangement.vertical,
      gapRatio: 0.04,
    ),
    landscapeLayout: WatermarkLayout(
      textPlacement: WatermarkSettings.defaultLogoPlacement,
      logoPlacement: WatermarkSettings.defaultTextPlacement,
    ),
  );
  late Directory root;
  late LocalStorageService storage;
  late WatermarkAssets assets;
  late ProviderContainer container;
  setUpAll(() async {
    final temp = await Directory('tool/.tmp').create(recursive: true);
    root = await temp.createTemp('lfn-preset-');
    Hive.init(root.path);
    await Hive.openBox<dynamic>(StorageKeys.settingsBox, bytes: Uint8List(0));
    storage = LocalStorageService();
  });
  setUp(() async {
    await Hive.box<dynamic>(StorageKeys.settingsBox).clear();
    assets = WatermarkAssets(
      storage,
      const WatermarkLogoService(),
      baseDirectory: root,
    );
    container = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        watermarkAssetsProvider.overrideWithValue(assets),
      ],
    );
  });
  tearDown(() => container.dispose());
  tearDownAll(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('migration is lossless and a clone remaps every group and layer', () {
    final library = WatermarkLibraryV2.migrate(v1);
    final saved = WatermarkLibraryV2.decode(library.encode());
    expect(saved.active.project(v1).toJson(), v1.toJson());
    final clone = saved.active.duplicate('  B  ');
    expect(clone.name, 'B');
    expect(clone.id, isNot(saved.active.id));
    expect(clone.groups.single.id, isNot(saved.active.groups.single.id));
    expect(clone.groups.single.anchorLayerId, clone.layers.first.id);
    expect(clone.groups.single.members, clone.layers.map((l) => l.id));
    for (final (i, l) in clone.layers.indexed) {
      expect(l.id, isNot(saved.active.layers[i].id));
      expect(l.placements, saved.active.layers[i].placements);
    }
    final updated = saved.save(clone, setDefault: true);
    expect(updated.activeId, saved.activeId);
    expect(updated.defaultId, clone.id);
    expect(updated.acceptsName(' b '), isFalse);
    expect(updated.acceptsName(' '), isFalse);
    expect(() => updated.save(clone.duplicate(' b ')), throwsFormatException);
    final remaining = updated.remove(saved.activeId);
    expect(remaining.activeId, clone.id);
    final reset = remaining.remove(clone.id);
    expect(reset.activeId, reset.defaultId);
    expect(reset.active.layers, hasLength(2));
  });

  test(
    'invalid groups, untrusted paths and malformed layouts are rejected',
    () {
      final library = WatermarkLibraryV2.migrate(v1);
      final original = library.active;
      expect(
        () => original.group('text', ['text', 'text'], v1.composition),
        throwsFormatException,
      );
      expect(
        () => original.group('text', ['text', 'pair'], v1.composition),
        throwsFormatException,
      );
      expect(
        () => original.copyWith(
          groups: [
            ...original.groups,
            WatermarkGroup(
              id: 'again',
              anchorLayerId: 'logo',
              members: const ['logo', 'text'],
              composition: v1.composition,
            ),
          ],
        ),
        throwsFormatException,
      );
      final json = jsonDecode(library.encode());
      json['presets'][0]['layers'][1]['assetId'] = '../logo.png';
      expect(
        () => WatermarkLibraryV2.decode(jsonEncode(json)),
        throwsFormatException,
      );
      json['presets'][0]['layers'][1].remove('assetId');
      json['presets'][0]['layers'][1]['layouts']['portrait']['sizeRatio'] = -1;
      expect(
        () => WatermarkLibraryV2.decode(jsonEncode(json)),
        throwsFormatException,
      );
    },
  );

  test(
    'V1 is preserved, cloud restore never flattens V2, active variants change cache',
    () async {
      await storage.setSetting(StorageKeys.watermarkConfigV1, v1.encode());
      final notifier = container.read(watermarkSettingsProvider.notifier);
      final first = await notifier.openLibrary();
      expect(first.active.name, 'Default');
      expect(first.active.project(v1).toJson(), v1.toJson());
      expect(
        await container.read(watermarkLocalLogoMissingProvider.future),
        isTrue,
      );
      expect(storage.getSetting(WatermarkLibraryV2.key), first.encode());
      expect(portableSettingKeys, contains(StorageKeys.watermarkConfigV1));
      expect(portableSettingKeys, isNot(contains(WatermarkLibraryV2.key)));
      expect(
        portableSettingKeys,
        isNot(contains(StorageKeys.watermarkLogoPathV1)),
      );
      await container
          .read(shareImageSettingsProvider.notifier)
          .setWatermarkForCopyAndDrag(true);
      final key = container.read(copyDragWatermarkProvider)!.cacheKey;
      final copy = first.active
          .add(WatermarkLayerKind.text)
          .duplicate('Second');
      final next = first.save(copy, apply: true);
      await notifier.saveLibrary(next);
      expect(container.read(copyDragWatermarkProvider)!.cacheKey, isNot(key));
      expect(storage.getSetting(StorageKeys.watermarkConfigV1), v1.encode());
      await storage.setSetting(
        StorageKeys.watermarkConfigV1,
        const WatermarkSettings().encode(),
      );
      container.invalidate(watermarkSettingsProvider);
      final restored = container.read(watermarkSettingsProvider);
      expect(restored.library!.encode(), next.encode());
      expect(restored.configuration.enabled, isFalse);
      expect(restored.configuration.rememberLayoutsByOrientation, isTrue);
      expect(restored.library!.active.layers, hasLength(3));
      await expectLater(
        container.read(watermarkSettingsProvider.notifier).saveLibrary(next),
        throwsStateError,
      );
    },
  );

  test(
    'generated copies require local opt-in independent of sharing or cloud settings',
    () async {
      expect(
        container.read(watermarkSettingsProvider).saveGeneratedCopy,
        isFalse,
      );
      expect(
        portableSettingKeys,
        isNot(contains(WatermarkSettingsState.generatedCopyKey)),
      );
      await container
          .read(watermarkSettingsProvider.notifier)
          .setSaveGeneratedCopy(true);
      container.invalidate(watermarkSettingsProvider);
      expect(
        container.read(watermarkSettingsProvider).saveGeneratedCopy,
        isTrue,
      );
      expect(container.read(copyDragWatermarkProvider), isNull);
      expect(
        storage.getSetting<Object?>(StorageKeys.watermarkConfigV1),
        isNull,
      );
    },
  );

  test(
    'corrupt V2 keeps raw data and blocks export until explicit repair',
    () async {
      await storage.setSetting(WatermarkLibraryV2.key, 'broken');
      final notifier = container.read(watermarkSettingsProvider.notifier);
      await expectLater(notifier.openLibrary(), throwsStateError);
      expect(storage.getSetting(WatermarkLibraryV2.key), 'broken');
      await notifier.saveDefaults();
      expect(
        storage.getSetting('${WatermarkLibraryV2.key}_recovery'),
        'broken',
      );
      expect(container.read(watermarkSettingsProvider).loadIssue, isNull);
    },
  );

  test(
    'migration copies once and retains assets through disabled layers and pending exports',
    () async {
      final source = File('${root.path}/original.png');
      final bytes = img.encodePng(img.Image(width: 12, height: 8));
      await source.writeAsBytes(bytes);
      await storage.setSetting(StorageKeys.watermarkLogoPathV1, source.path);
      await storage.setSetting(StorageKeys.watermarkConfigV1, v1.encode());
      final notifier = container.read(watermarkSettingsProvider.notifier);
      final first = await notifier.openLibrary();
      final id = first.assetIds.single;
      expect(first.encode(), isNot(contains(source.path)));
      expect(await assets.read(id), orderedEquals(bytes));
      final lease = assets.retain([id]);
      expect(await assets.importLogo(source.path, lease), id);
      final clone = first.active.duplicate('Second');
      final hidden = clone.replace(clone.visibleLogos.single.toggle());
      final second = first.save(hidden);
      await notifier.saveLibrary(second);
      final remaining = second.remove(first.activeId);
      await notifier.saveLibrary(remaining);
      await lease.close();
      expect(await assets.exists(id), isTrue);
      final export = assets.retain([id]);
      await notifier.saveLibrary(remaining.remove(hidden.id));
      expect(await assets.exists(id), isTrue);
      await export.close();
      expect(await assets.exists(id), isFalse);
      expect(await source.readAsBytes(), orderedEquals(bytes));
      expect(storage.getSetting(StorageKeys.watermarkLogoPathV1), source.path);
    },
  );
}
