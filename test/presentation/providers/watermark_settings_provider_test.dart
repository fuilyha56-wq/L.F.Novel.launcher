import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/core/watermark/watermark_logo_service.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_settings.dart';
import 'package:lfn_launcher/data/services/watermark/watermark_assets.dart';
import 'package:lfn_launcher/presentation/providers/watermark_settings_provider.dart';

void main() {
  late Directory directory;
  late LocalStorageService storage;
  late _TestWatermarkLogoService logoService;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('watermark-settings-');
    Hive.init(directory.path);
    await Hive.openBox<dynamic>(StorageKeys.settingsBox);
    storage = LocalStorageService();
  });

  setUp(() async {
    await Hive.box<dynamic>(StorageKeys.settingsBox).clear();
    logoService = _TestWatermarkLogoService();
  });

  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  ProviderContainer createContainer() {
    final container = ProviderContainer(
      overrides: [
        localStorageServiceProvider.overrideWithValue(storage),
        watermarkLogoServiceProvider.overrideWithValue(logoService),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('configuration and local logo path persist independently', () async {
    final container = createContainer();
    final notifier = container.read(watermarkSettingsProvider.notifier);

    await notifier.updateConfiguration(
      const WatermarkSettings(enabled: true, preserveMetadata: true),
    );
    await notifier.updateLocalLogoPath('C:/private/logo.png');

    final encoded = storage.getSetting<String>(StorageKeys.watermarkConfigV1)!;
    expect(encoded, isNot(contains('C:/private/logo.png')));
    expect(
      storage.getSetting<String>(StorageKeys.watermarkLogoPathV1),
      'C:/private/logo.png',
    );
    expect(
      container.read(watermarkSettingsProvider).configuration.enabled,
      isTrue,
    );

    await notifier.clearLocalLogoPath();
    expect(logoService.deletedPaths, ['C:/private/logo.png']);
    expect(container.read(watermarkSettingsProvider).localLogoPath, isNull);
    expect(storage.getSetting(StorageKeys.watermarkLogoPathV1), isNull);
  });

  test('failed logo deletion keeps the path available for retry', () async {
    final container = createContainer();
    final notifier = container.read(watermarkSettingsProvider.notifier);
    await notifier.updateLocalLogoPath('C:/private/logo.png');
    logoService.deleteError = const FileSystemException('locked');

    await expectLater(
      notifier.clearLocalLogoPath(),
      throwsA(isA<FileSystemException>()),
    );

    expect(
      container.read(watermarkSettingsProvider).localLogoPath,
      'C:/private/logo.png',
    );
    expect(
      storage.getSetting<String>(StorageKeys.watermarkLogoPathV1),
      'C:/private/logo.png',
    );
  });

  test('logo availability follows the stored path and logo style', () async {
    final logoFile = File('${directory.path}/logo.png')
      ..writeAsBytesSync(const [1, 2, 3]);
    final container = createContainer();
    final notifier = container.read(watermarkSettingsProvider.notifier);

    expect(
      await container.read(watermarkLocalLogoMissingProvider.future),
      isFalse,
      reason: 'a disabled logo style never reports a missing file',
    );

    await notifier.updateConfiguration(
      const WatermarkSettings(logoStyle: WatermarkLogoStyle(enabled: true)),
    );
    expect(
      await container.read(watermarkLocalLogoMissingProvider.future),
      isTrue,
    );

    await notifier.updateLocalLogoPath(logoFile.path);
    expect(
      await container.read(watermarkLocalLogoMissingProvider.future),
      isFalse,
    );

    logoFile.deleteSync();
    container.invalidate(watermarkLocalLogoMissingProvider);
    expect(
      await container.read(watermarkLocalLogoMissingProvider.future),
      isTrue,
    );

    await notifier.clearLocalLogoPath();
    expect(
      await container.read(watermarkLocalLogoMissingProvider.future),
      isTrue,
    );
  });

  test(
    'corrupted storage issue remains visible until an explicit save',
    () async {
      await storage.setSetting(StorageKeys.watermarkConfigV1, '{broken');
      final container = createContainer();

      expect(
        container.read(watermarkSettingsProvider).loadIssue,
        WatermarkSettingsLoadIssue.corrupted,
      );

      await container
          .read(watermarkSettingsProvider.notifier)
          .updateConfiguration(const WatermarkSettings(enabled: true));
      expect(
        storage.getSetting<String>(StorageKeys.watermarkConfigV1),
        '{broken',
      );

      await container.read(watermarkSettingsProvider.notifier).saveDefaults();

      final state = container.read(watermarkSettingsProvider);
      expect(state.loadIssue, isNull);
      expect(state.configuration.enabled, isFalse);
      expect(
        WatermarkSettings.decode(
          storage.getSetting<String>(StorageKeys.watermarkConfigV1),
        ).issue,
        isNull,
      );
    },
  );

  test(
    'saveActivePreset and activatePreset await startup migration and persist V2',
    () async {
      await storage.setSetting(
        StorageKeys.watermarkConfigV1,
        const WatermarkSettings(
          enabled: true,
          textStyle: WatermarkTextStyle(text: 'Legacy'),
        ).encode(),
      );
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWithValue(storage),
          watermarkLogoServiceProvider.overrideWithValue(logoService),
          watermarkAssetsProvider.overrideWithValue(
            WatermarkAssets.memory(storage, logoService),
          ),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(watermarkSettingsProvider.notifier);

      final opened = await notifier.openLibrary();
      final custom = opened.active
          .add(WatermarkLayerKind.text)
          .duplicate('Custom');
      final saved = await notifier.saveActivePreset(custom);
      expect(saved.active.name, 'Custom');
      expect(saved.active.layers, hasLength(3));
      expect(
        container.read(watermarkSettingsProvider).library?.active.name,
        'Custom',
      );

      final switched = await notifier.activatePreset(opened.active.id);
      expect(switched.active.id, opened.active.id);
      expect(
        container.read(watermarkSettingsProvider).library?.active.id,
        opened.active.id,
      );

      await notifier.saveStyle(
        const WatermarkSettings(
          textStyle: WatermarkTextStyle(text: 'Updated Style'),
          autoPlacement: true,
        ),
      );
      final afterSaveStyle = container.read(watermarkSettingsProvider).library!;
      expect(afterSaveStyle.active.autoPlacement, isTrue);
      expect(
        afterSaveStyle.active.layers.first.text?.text,
        'Updated Style',
      );
    },
  );
}

class _TestWatermarkLogoService extends WatermarkLogoService {
  final deletedPaths = <String>[];
  Object? deleteError;

  @override
  Future<void> deleteManaged(String path) async {
    final error = deleteError;
    if (error != null) throw error;
    deletedPaths.add(path);
  }
}
