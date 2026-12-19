import 'dart:convert';

import 'watermark_preset.dart';
import 'watermark_settings.dart';

/// Multi-preset watermark library V2. Synced via WatermarkLibraryCloudSyncAdapter
/// alongside its content-addressed logo assets, separate from legacy V1 settings.
class WatermarkLibraryV2 {
  static const key = 'watermark_library_v2';
  static const saveGeneratedCopyKey = 'watermark_save_generated_copy';
  static const schemaVersion = 2;

  WatermarkLibraryV2({
    required this.revision,
    required this.activeId,
    required this.defaultId,
    required List<WatermarkPreset> presets,
  }) : presets = List.unmodifiable(presets) {
    final ids = presets.map((p) => p.id).toSet();
    if (revision < 0 ||
        !ids.contains(activeId) ||
        !ids.contains(defaultId) ||
        ids.length != presets.length ||
        presets.map((p) => p.name.toLowerCase()).toSet().length !=
            presets.length) {
      throw const FormatException('Invalid watermark library');
    }
  }
  final int revision;
  final String activeId;
  final String defaultId;
  final List<WatermarkPreset> presets;

  WatermarkPreset byId(String id) => presets.firstWhere((p) => p.id == id);
  WatermarkPreset get active => byId(activeId);
  WatermarkPreset get template => byId(defaultId);
  Set<String> get assetIds => {
    for (final p in presets)
      for (final l in p.layers)
        if (l.assetId case final id?) id,
  };
  bool acceptsName(String value, {String? exceptId}) {
    final name = value.trim().toLowerCase();
    return name.isNotEmpty &&
        !presets.any((p) => p.id != exceptId && p.name.toLowerCase() == name);
  }

  factory WatermarkLibraryV2.migrate(WatermarkSettings old, {String? assetId}) {
    final preset = WatermarkPreset.fromV1(old, assetId: assetId);
    return WatermarkLibraryV2(
      revision: 0,
      activeId: preset.id,
      defaultId: preset.id,
      presets: [preset],
    );
  }

  WatermarkLibraryV2 save(
    WatermarkPreset preset, {
    bool apply = false,
    bool setDefault = false,
  }) {
    final isNew = !presets.any((p) => p.id == preset.id);
    return WatermarkLibraryV2(
      revision: revision + 1,
      activeId: apply ? preset.id : activeId,
      defaultId: setDefault ? preset.id : defaultId,
      presets: [
        for (final p in presets)
          if (p.id == preset.id) preset else p,
        if (isNew) preset,
      ],
    );
  }

  WatermarkLibraryV2 remove(String id) {
    final remaining = presets.where((p) => p.id != id).toList();
    if (remaining.isEmpty) {
      return save(
        WatermarkPreset.fromV1(const WatermarkSettings()).copyWith(id: id),
      );
    }
    return WatermarkLibraryV2(
      revision: revision + 1,
      presets: remaining,
      activeId: id == activeId ? remaining.first.id : activeId,
      defaultId: id == defaultId ? remaining.first.id : defaultId,
    );
  }

  String encode() => jsonEncode({
    'schemaVersion': schemaVersion,
    'revision': revision,
    'activeId': activeId,
    'defaultId': defaultId,
    'presets': presets.map((p) => p.toJson()).toList(),
  });

  factory WatermarkLibraryV2.decode(String encoded) {
    try {
      final json = jsonDecode(encoded) as Map;
      if (json['schemaVersion'] != schemaVersion) throw const FormatException();
      return WatermarkLibraryV2(
        revision: json['revision'] as int,
        activeId: json['activeId'] as String,
        defaultId: json['defaultId'] as String,
        presets: (json['presets'] as List)
            .cast<Map>()
            .map(WatermarkPreset.fromJson)
            .toList(),
      );
    } on Object {
      throw const FormatException('Invalid watermark library');
    }
  }
}
