import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/storage_keys.dart';
import '../../core/storage/local_storage_service.dart';
import '../../core/watermark/watermark_logo_service.dart';
import '../../core/watermark/watermark_render_service.dart';
import '../../data/models/watermark/watermark_library.dart';
import '../../data/models/watermark/watermark_preset.dart';
import '../../data/models/watermark/watermark_settings.dart';
import '../../data/services/watermark/watermark_assets.dart';

class WatermarkSettingsState {
  const WatermarkSettingsState({
    required this.configuration,
    this.localLogoPath,
    this.loadIssue,
    this.library,
    this.assets,
    this.saveGeneratedCopy = false,
  });

  /// Opt-in preference for saving a watermarked copy alongside generated images.
  static const generatedCopyKey = WatermarkLibraryV2.saveGeneratedCopyKey;
  final bool saveGeneratedCopy;

  final WatermarkSettings configuration;
  final String? localLogoPath;
  final WatermarkSettingsLoadIssue? loadIssue;
  final WatermarkLibraryV2? library;
  final WatermarkAssets? assets;

  /// Captured immutable settings, independent of the copy/drag privacy policy.
  Future<WatermarkRenderResult> renderCopy(
    Uint8List bytes, {
    required String fileName,
    required bool preserveMetadata,
    bool stripHandledByShare = false,
    Future<Uint8List> Function(Uint8List)? stripImage,
    Future<Uint8List> Function(Uint8List)? signExport,
  }) async {
    if (loadIssue != null) {
      throw const WatermarkRenderException(
        'Review the saved watermark settings first.',
      );
    }
    final active = library?.active;
    final lease = assets?.retain(library?.assetIds ?? const <String>{});
    try {
      final legacyLogo = active == null && configuration.logoStyle.enabled
          ? await (assets?.logos ?? const WatermarkLogoService()).readValidated(
              localLogoPath ?? '',
            )
          : null;
      final snapshot = active == null
          ? const <String, Uint8List>{}
          : await assets!.snapshot(active);
      return await WatermarkRenderService.render(
        WatermarkRenderRequest(
          sourceBytes: bytes,
          sourceFileName: fileName,
          settings: configuration,
          preset: active,
          assets: snapshot,
          logoBytes: legacyLogo,
          preserveMetadata: preserveMetadata,
          stripHandledByShare: stripHandledByShare,
          stripImage: stripImage,
          signExport: signExport,
        ),
      );
    } finally {
      await lease?.close();
    }
  }
}

final watermarkLogoServiceProvider = Provider<WatermarkLogoService>(
  (ref) => const WatermarkLogoService(),
);
final watermarkAssetsProvider = Provider<WatermarkAssets>(
  (ref) => WatermarkAssets(
    ref.watch(localStorageServiceProvider),
    ref.watch(watermarkLogoServiceProvider),
  ),
);

final watermarkLocalLogoMissingProvider = FutureProvider<bool>((ref) async {
  final state = ref.watch(watermarkSettingsProvider);
  final library = state.library;
  try {
    if (library != null) {
      for (final logo in library.active.visibleLogos) {
        final id = logo.assetId;
        if (id == null || !await state.assets!.exists(id)) return true;
      }
      return false;
    }
    if (!state.configuration.logoStyle.enabled) return false;
    final path = state.localLogoPath;
    return path == null || path.isEmpty || !await File(path).exists();
  } on FileSystemException {
    return true;
  }
});

final watermarkSettingsProvider =
    NotifierProvider<WatermarkSettingsNotifier, WatermarkSettingsState>(
      WatermarkSettingsNotifier.new,
    );

class WatermarkSettingsNotifier extends Notifier<WatermarkSettingsState> {
  late LocalStorageService _storage;
  late WatermarkAssets _assets;
  Future<void>? _opening;
  int _generation = 0;

  @override
  WatermarkSettingsState build() {
    _storage = ref.watch(localStorageServiceProvider);
    _assets = ref.watch(watermarkAssetsProvider);
    final generation = ++_generation;
    _opening = null;
    final initial = _read();
    // Avoid any disk mutation for users who never set up watermarks. Existing
    // portable V1 values are migrated exactly once, not on every cloud restore.
    if (initial.library == null &&
        initial.loadIssue == null &&
        (_storage.getSetting<Object?>(StorageKeys.watermarkConfigV1) != null ||
            initial.localLogoPath != null)) {
      _opening = Future.microtask(() => _migrate(generation));
    }
    return initial;
  }

  WatermarkSettingsState _read() {
    final raw = _storage.getSetting<Object?>(WatermarkLibraryV2.key);
    final encoded = _storage.getSetting<Object?>(StorageKeys.watermarkConfigV1);
    final decoded = WatermarkSettings.decode(
      encoded is String ? encoded : null,
    );
    final path = _storage.getSetting<Object?>(StorageKeys.watermarkLogoPathV1);
    var issue = encoded == null || encoded is String
        ? decoded.issue
        : WatermarkSettingsLoadIssue.corrupted;
    WatermarkLibraryV2? library;
    if (raw != null) {
      try {
        if (raw is! String) throw const FormatException();
        library = WatermarkLibraryV2.decode(raw);
      } on FormatException {
        issue = WatermarkSettingsLoadIssue.corrupted;
      }
    }
    return WatermarkSettingsState(
      configuration:
          library?.active.project(decoded.settings) ?? decoded.settings,
      localLogoPath: path is String && path.isNotEmpty ? path : null,
      loadIssue: issue,
      library: library,
      assets: _assets,
      saveGeneratedCopy:
          _storage.getSetting<Object?>(
            WatermarkSettingsState.generatedCopyKey,
          ) ==
          true,
    );
  }

  Future<void> setSaveGeneratedCopy(bool value) async {
    if (_opening case final opening?) await opening;
    if (!ref.mounted || state.loadIssue != null) return;
    final generation = _generation;
    await _storage.setSetting(WatermarkSettingsState.generatedCopyKey, value);
    if (ref.mounted && generation == _generation) state = _read();
  }

  Future<void> _migrate(int generation) async {
    if (!ref.mounted || generation != _generation) return;
    final previous = state;
    final lease = _assets.retain(const []);
    try {
      String? asset;
      if (previous.localLogoPath case final path?) {
        try {
          asset = await _assets.importLogo(path, lease);
        } on WatermarkLogoException {
          // Preserve even a disabled or broken slot for later rebinding.
        } on FileSystemException {
          if (await File(path).exists()) rethrow;
        }
      }
      if (!ref.mounted || generation != _generation || state != previous) {
        return;
      }
      await _assets.commit(
        WatermarkLibraryV2.migrate(previous.configuration, assetId: asset),
        expected: null,
      );
      if (ref.mounted && generation == _generation) state = _read();
    } on Object {
      if (!ref.mounted || generation != _generation) return;
      final current = _read();
      state = current.library != null
          ? current
          : WatermarkSettingsState(
              configuration: previous.configuration,
              localLogoPath: previous.localLogoPath,
              loadIssue: WatermarkSettingsLoadIssue.migrated,
              assets: _assets,
            );
    } finally {
      await lease.close();
    }
  }

  Future<WatermarkLibraryV2> openLibrary() async {
    if (_opening case final opening?) await opening;
    if (!ref.mounted || state.loadIssue != null) {
      throw StateError('Review watermark settings first');
    }
    if (state.library == null &&
        (state.localLogoPath != null ||
            _storage.getSetting<Object?>(StorageKeys.watermarkConfigV1) !=
                null)) {
      await _migrate(_generation);
    }
    if (!ref.mounted || state.loadIssue != null) {
      throw StateError('Watermark migration failed');
    }
    return state.library ?? WatermarkLibraryV2.migrate(state.configuration);
  }

  Future<void> saveLibrary(WatermarkLibraryV2 value) async {
    if (_opening case final opening?) await opening;
    if (!ref.mounted) return;
    final generation = _generation;
    final previous = state.library;
    if (state.loadIssue != null ||
        value.revision != (previous?.revision ?? 0) + 1) {
      throw StateError('Stale watermark draft');
    }
    await _assets.commit(value, expected: previous?.encode());
    if (ref.mounted && generation == _generation) state = _read();
  }

  /// 保存并激活指定水印预设；先等待可能进行中的 V1 迁移，避免与初始化竞态。
  Future<WatermarkLibraryV2> saveActivePreset(WatermarkPreset preset) async {
    final current = await openLibrary();
    final next = current.save(preset, apply: true);
    await saveLibrary(next);
    return state.library ?? next;
  }

  /// 切换并持久化当前激活的水印预设。
  Future<WatermarkLibraryV2> activatePreset(String presetId) async {
    final current = await openLibrary();
    if (!current.presets.any((preset) => preset.id == presetId)) {
      throw StateError('Unknown watermark preset: $presetId');
    }
    if (current.activeId == presetId && state.library != null) {
      return current;
    }
    final next = current.save(current.byId(presetId), apply: true);
    await saveLibrary(next);
    return state.library ?? next;
  }

  /// 只存水印样式；编辑器打开后启用或元数据开关可能已经改过，不能用旧值盖回去。
  Future<void> saveStyle(WatermarkSettings style) async {
    if (_opening case final opening?) await opening;
    if (!ref.mounted || state.loadIssue != null) return;
    if (state.library case final library?) {
      final active = library.active;
      final existingLogo = active.layers
          .where((layer) => layer.logo != null)
          .firstOrNull;
      final updated = WatermarkPreset.fromV1(
        style,
        assetId: existingLogo?.assetId,
      ).copyWith(id: active.id, name: active.name);
      await saveActivePreset(updated);
      return;
    }
    await _persistConfiguration(
      style.copyWith(
        enabled: state.configuration.enabled,
        preserveMetadata: state.configuration.preserveMetadata,
      ),
    );
  }

  /// Old global switches retain their portable V1 representation. Do not
  /// flatten a layered preset or copy paths into the cloud whitelist.
  Future<void> updateConfiguration(WatermarkSettings configuration) async {
    if (_opening case final opening?) await opening;
    if (!ref.mounted || state.loadIssue != null) return;
    await _persistConfiguration(configuration);
  }

  Future<void> saveDefaults([WatermarkSettings? configuration]) async {
    if (_opening case final opening?) await opening;
    if (!ref.mounted) return;
    final raw = _storage.getSetting<Object?>(WatermarkLibraryV2.key);
    if (state.loadIssue != null) {
      final original = _storage.getSetting<Object?>(
        StorageKeys.watermarkConfigV1,
      );
      if (original != null) {
        await _storage.setSetting('watermark_config_v1_recovery', original);
      }
      if (!ref.mounted) return;
      if (raw != null && state.library == null) {
        await _assets.commit(
          WatermarkLibraryV2.migrate(state.configuration),
          expected: raw,
          repair: true,
        );
        if (!ref.mounted) return;
        state = _read();
      }
    }
    await _persistConfiguration(configuration ?? state.configuration);
  }

  Future<void> _persistConfiguration(WatermarkSettings value) async {
    final previous = state.library;
    final generation = _generation;
    final legacy = _storage.getSetting<Object?>(StorageKeys.watermarkConfigV1);
    final globals = WatermarkSettings.decode(
      legacy is String ? legacy : null,
    ).settings;
    final normalized = previous == null
        ? WatermarkSettings.decode(value.encode()).settings
        : globals.copyWith(
            enabled: value.enabled,
            preserveMetadata: value.preserveMetadata,
          );
    if (legacy != normalized.encode()) {
      await _storage.setSetting(
        StorageKeys.watermarkConfigV1,
        normalized.encode(),
      );
    }
    if (!ref.mounted || generation != _generation) return;
    if (previous != null &&
        previous.active.rememberLayoutsByOrientation !=
            value.rememberLayoutsByOrientation) {
      await saveLibrary(
        previous.save(
          previous.active.copyWith(
            rememberLayoutsByOrientation: value.rememberLayoutsByOrientation,
          ),
        ),
      );
    } else {
      state = _read();
    }
  }

  // Legacy callers only. V2 imports a separate immutable copy and never uses
  // this pointer for editing, replacing, or collecting assets.
  Future<void> updateLocalLogoPath(String path) async {
    if (path.isEmpty) return clearLocalLogoPath();
    await _storage.setSetting(StorageKeys.watermarkLogoPathV1, path);
    if (ref.mounted) state = _read();
  }

  Future<void> clearLocalLogoPath() async {
    final path = state.localLogoPath;
    if (path != null && state.library == null) {
      await _assets.logos.deleteManaged(path);
    }
    await _storage.deleteSetting(StorageKeys.watermarkLogoPathV1);
    if (ref.mounted) state = _read();
  }
}
