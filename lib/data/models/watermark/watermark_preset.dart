import 'package:uuid/uuid.dart';

import 'watermark_settings.dart';

/// Identity survives reordering and orientation changes. Style is a tagged
/// union: a text layer cannot carry an image path or a logo style.
class WatermarkLayer {
  WatermarkLayer({
    required this.id,
    required Map<WatermarkLayoutKind, WatermarkPlacement> placements,
    this.text,
    this.logo,
    this.assetId,
  }) : placements = Map.unmodifiable(placements) {
    if (id.isEmpty ||
        (text == null) == (logo == null) ||
        (text != null && assetId != null) ||
        placements.length != WatermarkLayoutKind.values.length) {
      throw const FormatException('Invalid watermark layer');
    }
  }

  final String id;
  final WatermarkTextStyle? text;
  final WatermarkLogoStyle? logo;
  final String? assetId;
  final Map<WatermarkLayoutKind, WatermarkPlacement> placements;
  WatermarkLayerKind get kind =>
      text == null ? WatermarkLayerKind.logo : WatermarkLayerKind.text;
  bool get enabled => text?.enabled ?? logo!.enabled;
  bool get visible => enabled && (text?.text.trim().isNotEmpty ?? true);
  bool get autoTone => text?.autoTone ?? logo!.autoTone;

  WatermarkLayer copyWith({
    String? id,
    WatermarkTextStyle? text,
    WatermarkLogoStyle? logo,
    String? assetId,
    Map<WatermarkLayoutKind, WatermarkPlacement>? placements,
  }) => WatermarkLayer(
    id: id ?? this.id,
    text: text ?? this.text,
    logo: logo ?? this.logo,
    assetId: assetId ?? this.assetId,
    placements: placements ?? this.placements,
  );

  WatermarkLayer toggle() => copyWith(
    text: text?.copyWith(enabled: !enabled),
    logo: logo?.copyWith(enabled: !enabled),
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'style': text?.toJson() ?? logo!.toJson(),
    if (assetId != null) 'assetId': assetId,
    'layouts': {
      for (final k in WatermarkLayoutKind.values)
        k.name: placements[k]!.toJson(),
    },
  };

  factory WatermarkLayer.fromJson(Map json) {
    final kind = WatermarkLayerKind.values.byName(json['kind'] as String);
    final style = json['style'] as Map;
    final layouts = json['layouts'] as Map;
    final asset = json['assetId'] as String?;
    if (asset != null && !assetPattern.hasMatch(asset)) {
      throw const FormatException('Invalid asset id');
    }
    return WatermarkLayer(
      id: json['id'] as String,
      assetId: asset,
      text: kind == WatermarkLayerKind.text
          ? WatermarkStyleCodec.text(style)
          : null,
      logo: kind == WatermarkLayerKind.logo
          ? WatermarkStyleCodec.logo(style)
          : null,
      placements: {
        for (final k in WatermarkLayoutKind.values)
          k: WatermarkStyleCodec.placement(layouts[k.name] as Map),
      },
    );
  }

  static final assetPattern = RegExp(r'^[a-f0-9]{64}\.(png|jpg|webp)$');
}

class WatermarkGroup {
  WatermarkGroup({
    required this.id,
    required this.anchorLayerId,
    required List<String> members,
    required this.composition,
  }) : members = List.unmodifiable(members) {
    if (id.isEmpty ||
        members.length < 2 ||
        !members.contains(anchorLayerId) ||
        composition.arrangement == WatermarkLayerArrangement.independent) {
      throw const FormatException('Invalid watermark group');
    }
  }
  final String id;
  final String anchorLayerId;
  final List<String> members;
  final WatermarkComposition composition;
  Map<String, Object> toJson() => {
    'id': id,
    'anchor': anchorLayerId,
    'members': members,
    'composition': composition.toJson(),
  };
  factory WatermarkGroup.fromJson(Map json) => WatermarkGroup(
    id: json['id'] as String,
    anchorLayerId: json['anchor'] as String,
    members: (json['members'] as List).cast<String>(),
    composition: WatermarkStyleCodec.composition(json['composition'] as Map),
  );
}

class WatermarkPreset {
  WatermarkPreset({
    required this.id,
    required String name,
    required List<WatermarkLayer> layers,
    List<WatermarkGroup> groups = const [],
    this.autoPlacement = false,
    this.rememberLayoutsByOrientation = false,
  }) : name = name.trim(),
       layers = List.unmodifiable(layers),
       groups = List.unmodifiable(groups) {
    final ids = layers.map((l) => l.id).toSet();
    final used = <String>{};
    if (id.isEmpty ||
        this.name.isEmpty ||
        layers.isEmpty ||
        ids.length != layers.length ||
        groups.map((g) => g.id).toSet().length != groups.length ||
        groups.any((g) => ids.contains(g.id)) ||
        groups.any(
          (g) => g.members.any((m) => !ids.contains(m) || !used.add(m)),
        )) {
      throw const FormatException(
        'Invalid watermark preset or duplicate membership',
      );
    }
  }

  final String id;
  final String name;
  final bool autoPlacement;
  final bool rememberLayoutsByOrientation;
  final List<WatermarkLayer> layers;
  final List<WatermarkGroup> groups;
  bool get usesSourceAnalysis =>
      autoPlacement || layers.any((l) => l.visible && l.autoTone);
  Iterable<WatermarkLayer> get visibleLogos =>
      layers.where((l) => l.visible && l.logo != null);
  WatermarkLayer layer(String id) => layers.firstWhere((l) => l.id == id);
  WatermarkGroup? groupFor(String id) =>
      groups.where((g) => g.members.contains(id)).firstOrNull;
  WatermarkLayoutKind direction(WatermarkLayoutKind kind) =>
      rememberLayoutsByOrientation ? kind : WatermarkLayoutKind.universal;

  factory WatermarkPreset.fromV1(
    WatermarkSettings settings, {
    String? assetId,
  }) {
    final layouts = {
      WatermarkLayoutKind.universal: settings.universalLayout,
      WatermarkLayoutKind.portrait: settings.portraitLayout,
      WatermarkLayoutKind.square: settings.squareLayout,
      WatermarkLayoutKind.landscape: settings.landscapeLayout,
    };
    return WatermarkPreset(
      id: 'v1',
      name: 'Default',
      autoPlacement: settings.autoPlacement,
      rememberLayoutsByOrientation: settings.rememberLayoutsByOrientation,
      layers: [
        WatermarkLayer(
          id: 'text',
          text: settings.textStyle,
          placements: layouts.map((k, v) => MapEntry(k, v.textPlacement)),
        ),
        WatermarkLayer(
          id: 'logo',
          logo: settings.logoStyle,
          assetId: assetId,
          placements: layouts.map((k, v) => MapEntry(k, v.logoPlacement)),
        ),
      ],
      groups: [
        if (settings.composition.arrangement !=
            WatermarkLayerArrangement.independent)
          WatermarkGroup(
            id: 'pair',
            anchorLayerId: 'text',
            members: const ['text', 'logo'],
            composition: settings.composition,
          ),
      ],
    );
  }

  /// A view for legacy controls only. Never serialize this to the V1 key.
  WatermarkSettings project(
    WatermarkSettings globals, {
    WatermarkLayer? selected,
  }) {
    final text = selected?.text != null
        ? selected
        : layers.where((l) => l.text != null).firstOrNull;
    final logo = selected?.logo != null
        ? selected
        : layers.where((l) => l.logo != null).firstOrNull;
    WatermarkLayout layout(WatermarkLayoutKind kind) => WatermarkLayout(
      textPlacement:
          text?.placements[kind] ?? WatermarkSettings.defaultTextPlacement,
      logoPlacement:
          logo?.placements[kind] ?? WatermarkSettings.defaultLogoPlacement,
    );
    return globals.copyWith(
      autoPlacement: autoPlacement,
      rememberLayoutsByOrientation: rememberLayoutsByOrientation,
      textStyle: text?.text ?? const WatermarkTextStyle(enabled: false),
      logoStyle: logo?.logo ?? const WatermarkLogoStyle(),
      composition:
          groupFor((selected ?? text ?? logo!).id)?.composition ??
          const WatermarkComposition(),
      universalLayout: layout(WatermarkLayoutKind.universal),
      portraitLayout: layout(WatermarkLayoutKind.portrait),
      squareLayout: layout(WatermarkLayoutKind.square),
      landscapeLayout: layout(WatermarkLayoutKind.landscape),
    );
  }

  WatermarkPreset copyWith({
    String? id,
    String? name,
    List<WatermarkLayer>? layers,
    List<WatermarkGroup>? groups,
    bool? autoPlacement,
    bool? rememberLayoutsByOrientation,
  }) => WatermarkPreset(
    id: id ?? this.id,
    name: name ?? this.name,
    layers: layers ?? this.layers,
    groups: groups ?? this.groups,
    autoPlacement: autoPlacement ?? this.autoPlacement,
    rememberLayoutsByOrientation:
        rememberLayoutsByOrientation ?? this.rememberLayoutsByOrientation,
  );

  WatermarkPreset duplicate(String name) {
    final ids = {for (final l in layers) l.id: const Uuid().v4()};
    return copyWith(
      id: const Uuid().v4(),
      name: name,
      layers: [for (final l in layers) l.copyWith(id: ids[l.id])],
      groups: [
        for (final g in groups)
          WatermarkGroup(
            id: const Uuid().v4(),
            anchorLayerId: ids[g.anchorLayerId]!,
            members: [for (final m in g.members) ids[m]!],
            composition: g.composition,
          ),
      ],
    );
  }

  WatermarkPreset replace(WatermarkLayer changed) => copyWith(
    layers: [
      for (final l in layers)
        if (l.id == changed.id) changed else l,
    ],
  );

  WatermarkPreset place(
    String id,
    WatermarkLayoutKind kind,
    WatermarkPlacement value,
  ) {
    final l = layer(id);
    return replace(
      l.copyWith(placements: {...l.placements, direction(kind): value}),
    );
  }

  /// Always order by the actual direction, retaining list order on ties.
  List<WatermarkLayer> ordered(WatermarkLayoutKind kind) {
    final positions = {for (final (i, l) in layers.indexed) l.id: i};
    int z(WatermarkLayer l) => l.placements[direction(kind)]!.zIndex;
    return [...layers]..sort((a, b) {
      final result = z(a).compareTo(z(b));
      return result != 0
          ? result
          : positions[a.id]!.compareTo(positions[b.id]!);
    });
  }

  WatermarkPreset move(WatermarkLayoutKind kind, int from, int to) {
    final order = ordered(kind);
    order.insert(to, order.removeAt(from));
    final z = {for (final (i, l) in order.indexed) l.id: i};
    final k = direction(kind);
    return copyWith(
      layers: [
        for (final l in layers)
          l.copyWith(
            placements: {
              ...l.placements,
              k: l.placements[k]!.copyWith(zIndex: z[l.id]),
            },
          ),
      ],
    );
  }

  WatermarkPreset add(WatermarkLayerKind kind, {WatermarkLayer? source}) {
    final text = kind == WatermarkLayerKind.text;
    final fallback = text
        ? WatermarkSettings.defaultTextPlacement
        : WatermarkSettings.defaultLogoPlacement;
    final next = WatermarkLayer(
      id: const Uuid().v4(),
      text: text ? source?.text ?? const WatermarkTextStyle() : null,
      logo: text
          ? null
          : source?.logo ?? const WatermarkLogoStyle(enabled: true),
      assetId: source?.assetId,
      placements: {
        for (final k in WatermarkLayoutKind.values)
          k: (source?.placements[k] ?? fallback).copyWith(
            zIndex:
                layers
                    .map((l) => l.placements[k]!.zIndex)
                    .reduce((a, b) => a > b ? a : b) +
                1,
          ),
      },
    );
    return copyWith(layers: [...layers, next]);
  }

  WatermarkPreset remove(String id) {
    final group = groupFor(id);
    final remaining =
        group?.members.where((m) => m != id).toList() ?? <String>[];
    return copyWith(
      layers: layers.where((l) => l.id != id).toList(),
      groups: [
        ...groups.where((g) => g != group),
        if (group != null && remaining.length > 1)
          WatermarkGroup(
            id: group.id,
            members: remaining,
            composition: group.composition,
            anchorLayerId: group.anchorLayerId == id
                ? remaining.first
                : group.anchorLayerId,
          ),
      ],
    );
  }

  WatermarkPreset group(
    String anchor,
    List<String> members,
    WatermarkComposition composition,
  ) {
    final previous = groupFor(anchor);
    return copyWith(
      groups: [
        ...groups.where((g) => g != previous),
        if (composition.arrangement != WatermarkLayerArrangement.independent)
          WatermarkGroup(
            id: previous?.id ?? const Uuid().v4(),
            members: members,
            anchorLayerId: anchor,
            composition: composition,
          ),
      ],
    );
  }

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'autoPlacement': autoPlacement,
    'rememberLayoutsByOrientation': rememberLayoutsByOrientation,
    'layers': layers.map((l) => l.toJson()).toList(),
    'groups': groups.map((g) => g.toJson()).toList(),
  };
  factory WatermarkPreset.fromJson(Map json) => WatermarkPreset(
    id: json['id'] as String,
    name: json['name'] as String,
    autoPlacement: json['autoPlacement'] as bool,
    rememberLayoutsByOrientation: json['rememberLayoutsByOrientation'] as bool,
    layers: (json['layers'] as List)
        .cast<Map>()
        .map(WatermarkLayer.fromJson)
        .toList(),
    groups: (json['groups'] as List)
        .cast<Map>()
        .map(WatermarkGroup.fromJson)
        .toList(),
  );
}
