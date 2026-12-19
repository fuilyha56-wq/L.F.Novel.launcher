import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/core/watermark/watermark_logo_service.dart';
import 'package:lfn_launcher/data/cloud_sync/cloud_sync.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_library.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_settings.dart';
import 'package:lfn_launcher/data/services/watermark/watermark_assets.dart';

void main() {
  late Directory temp;
  late Directory sourceDir;
  late Directory targetDir;
  late Uint8List logoBytes;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('watermark-sync-test-');
    sourceDir = Directory('${temp.path}/source')..createSync(recursive: true);
    targetDir = Directory('${temp.path}/target')..createSync(recursive: true);
    logoBytes = Uint8List.fromList(
      img.encodePng(img.Image(width: 16, height: 12)),
    );
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test(
    'round-trips WatermarkLibraryV2, deduplicated logo assets, and saveGeneratedCopy',
    () async {
      final sourceStorage = _MemoryStorage();
      final sourceAssets = WatermarkAssets(
        sourceStorage,
        const WatermarkLogoService(),
        baseDirectory: sourceDir,
      );

      final lease = sourceAssets.retain(const []);
      late final String logoId;
      try {
        logoId = await sourceAssets.importBytes(
          logoBytes,
          lease,
          expectedExtension: 'png',
        );
        const v1 = WatermarkSettings(
          enabled: true,
          logoStyle: WatermarkLogoStyle(enabled: true),
        );
        final migrated = WatermarkLibraryV2.migrate(v1, assetId: logoId);
        // Duplicate preset referencing the exact same logo asset to verify deduplication.
        final secondPreset = migrated.active.duplicate('Second');
        final library = migrated.save(secondPreset, apply: true);
        await sourceAssets.commit(library, expected: null);
      } finally {
        await lease.close();
      }
      await sourceStorage.setSetting(
        WatermarkLibraryV2.saveGeneratedCopyKey,
        true,
      );

      final sourceAdapter = WatermarkLibraryCloudSyncAdapter(
        sourceStorage,
        sourceAssets,
      );
      final records = await sourceAdapter.exportRecords().toList();

      final assetRecords = records.where((r) => r.kind == 'asset').toList();
      expect(assetRecords, hasLength(1));
      expect(assetRecords.single.id, 'asset:$logoId');
      expect(
        records.map((r) => r.kind),
        containsAll(['library', 'asset', 'preference']),
      );

      final targetStorage = _MemoryStorage();
      final targetAssets = WatermarkAssets(
        targetStorage,
        const WatermarkLogoService(),
        baseDirectory: targetDir,
      );
      final targetAdapter = WatermarkLibraryCloudSyncAdapter(
        targetStorage,
        targetAssets,
      );

      await targetAdapter.preflight(records);
      await targetAdapter.apply(records);

      expect(
        targetStorage.getSetting<bool>(WatermarkLibraryV2.saveGeneratedCopyKey),
        isTrue,
      );
      final restored = WatermarkLibraryV2.decode(
        targetStorage.getSetting<String>(WatermarkLibraryV2.key)!,
      );
      expect(restored.presets, hasLength(2));
      expect(restored.active.name, 'Second');
      expect(restored.assetIds, {logoId});
      expect(await targetAssets.exists(logoId), isTrue);
      expect(await targetAssets.read(logoId), orderedEquals(logoBytes));
    },
  );

  test(
    'older V1-only backups without watermark-library records preserve local V2',
    () async {
      final storage = _MemoryStorage();
      final assets = WatermarkAssets(
        storage,
        const WatermarkLogoService(),
        baseDirectory: targetDir,
      );
      final localLibrary = WatermarkLibraryV2.migrate(
        const WatermarkSettings(enabled: true),
      );
      await assets.commit(localLibrary, expected: null);
      await storage.setSetting(WatermarkLibraryV2.saveGeneratedCopyKey, true);

      // Simulate an older snapshot that only updates V1 settings.
      final settingsAdapter = SettingsCloudSyncAdapter(storage);
      await settingsAdapter.apply([
        PortableSyncRecord(
          adapterId: 'portable-settings',
          id: StorageKeys.watermarkConfigV1,
          kind: 'setting',
          data: {
            'key': StorageKeys.watermarkConfigV1,
            'value': const WatermarkSettings(enabled: false).encode(),
          },
        ),
      ]);
      await WatermarkLibraryCloudSyncAdapter(storage, assets).apply(const []);

      expect(storage.getSetting<String>(WatermarkLibraryV2.key), localLibrary.encode());
      expect(
        storage.getSetting<bool>(WatermarkLibraryV2.saveGeneratedCopyKey),
        isTrue,
      );
      expect(
        WatermarkSettings.decode(
          storage.getSetting<String>(StorageKeys.watermarkConfigV1),
        ).settings.enabled,
        isFalse,
      );
    },
  );

  test(
    'preflight rejects digest mismatch and invalid asset identities before mutation',
    () async {
      final storage = _MemoryStorage();
      final assets = WatermarkAssets(
        storage,
        const WatermarkLogoService(),
        baseDirectory: targetDir,
      );
      final adapter = WatermarkLibraryCloudSyncAdapter(storage, assets);
      final wrongId = '${List.filled(64, 'a').join()}.png';

      await expectLater(
        adapter.preflight([
          PortableSyncRecord(
            adapterId: adapter.id,
            id: 'asset:$wrongId',
            kind: 'asset',
            data: {'version': 1, 'assetId': wrongId},
            resource: PortableSyncResource(
              relativePath: 'watermark-assets/$wrongId',
              mediaType: 'image/png',
              length: logoBytes.length,
              openRead: () => Stream.value(logoBytes),
            ),
          ),
        ]),
        throwsA(isA<CloudSyncPreflightException>()),
      );

      expect(
        () => PortableSyncRecord(
          adapterId: adapter.id,
          id: 'asset:../escape.png',
          kind: 'asset',
          data: const {'version': 1, 'assetId': '../escape.png'},
        ),
        throwsFormatException,
      );

      await expectLater(
        adapter.preflight([
          PortableSyncRecord(
            adapterId: adapter.id,
            id: 'asset:not-a-sha256.png',
            kind: 'asset',
            data: const {'version': 1, 'assetId': 'not-a-sha256.png'},
          ),
        ]),
        throwsA(isA<CloudSyncPreflightException>()),
      );
      expect(storage.values, isEmpty);
    },
  );

  test('tombstones delete library, preference, and collect unused assets', () async {
    final storage = _MemoryStorage();
    final assets = WatermarkAssets(
      storage,
      const WatermarkLogoService(),
      baseDirectory: targetDir,
    );
    final lease = assets.retain(const []);
    late final String logoId;
    try {
      logoId = await assets.importBytes(
        logoBytes,
        lease,
        expectedExtension: 'png',
      );
      await assets.commit(
        WatermarkLibraryV2.migrate(const WatermarkSettings(), assetId: logoId),
        expected: null,
      );
    } finally {
      await lease.close();
    }
    await storage.setSetting(WatermarkLibraryV2.saveGeneratedCopyKey, true);
    expect(await assets.exists(logoId), isTrue);

    final adapter = WatermarkLibraryCloudSyncAdapter(storage, assets);
    final tombstones = [
      PortableSyncRecord(
        adapterId: adapter.id,
        id: 'library',
        kind: 'library',
        deleted: true,
      ),
      PortableSyncRecord(
        adapterId: adapter.id,
        id: 'save-generated-copy',
        kind: 'preference',
        deleted: true,
      ),
    ];
    await adapter.preflight(tombstones);
    await adapter.apply(tombstones);

    expect(storage.getSetting<Object?>(WatermarkLibraryV2.key), isNull);
    expect(
      storage.getSetting<Object?>(WatermarkLibraryV2.saveGeneratedCopyKey),
      isNull,
    );
    expect(await assets.exists(logoId), isFalse);
  });
}

class _MemoryStorage extends LocalStorageService {
  final values = <String, Object?>{};

  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (values[key] as T?) ?? defaultValue;

  @override
  Future<void> setSetting<T>(String key, T value) async {
    values[key] = value;
  }

  @override
  Future<void> deleteSetting(String key) async {
    values.remove(key);
  }
}
