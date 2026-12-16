import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/private_data_guard.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../../core/lfn/lfn_model_migration.dart';
import '../../../core/utils/decoded_image_size.dart';
import '../../../data/models/gallery/nai_image_metadata.dart';
import '../../../data/models/online_gallery/gallery_item.dart';
import '../../../data/models/online_gallery/gallery_source.dart';
import '../../../data/models/precise_ref/precise_ref_library_entry.dart';
import '../../../data/models/vibe/vibe_library_entry.dart';
import '../../../data/models/vibe/vibe_reference.dart';
import '../../../data/services/metadata/metadata_parse_executor.dart';
import '../../../data/services/precise_ref_library_storage_service.dart';
import '../../../data/services/vibe_library_storage_service.dart';
import '../../screens/online_gallery/gallery_original_reader.dart';
import 'agent_resource_resolver.dart';
import 'defined_agent_tool.dart';
import 'generation_workspace_path_resolver.dart';
import 'online_gallery_resource_identity.dart';
import 'toolbox_json.dart';

/// Metadata is extracted from original bytes. Library settings and public
/// site records are separate facts, not evidence of embedded metadata.
final class ImageMetadataToolbox {
  ImageMetadataToolbox({
    required AgentResourceResolver resourceResolver,
    required GenerationWorkspacePathResolver pathResolver,
    required Uint8List? Function(int index) readAttachedImage,
    PreciseRefLibraryStorageService? preciseRefStorage,
    VibeLibraryStorageService? vibeStorage,
    Ref? ref,
  }) : _resolver = resourceResolver,
       _paths = pathResolver,
       _attachment = readAttachedImage,
       _precise = preciseRefStorage,
       _vibes = vibeStorage,
       _ref = ref;

  final AgentResourceResolver _resolver;
  final GenerationWorkspacePathResolver _paths;
  final Uint8List? Function(int index) _attachment;
  final PreciseRefLibraryStorageService? _precise;
  final VibeLibraryStorageService? _vibes;
  final Ref? _ref;
  static const _maxBytes = 40 * 1024 * 1024;
  static const _maxPixels = 40000000;

  List<AgentTool> tools() => [
    DefinedAgentTool(
      name: 'read_image_metadata',
      label: 'Read Image Metadata',
      description:
          'Read recorded image generation metadata, never infer it from pixels. '
          'Choose exactly one current-turn attachment_index (1-based), stable '
          'resource_ref, or permitted local path. Library settings and public '
          'site data are separate from embedded metadata. No raw image, '
          'encoding, credential, or path is returned.',
      parameters: toolboxObject(
        properties: {
          'attachment_index': {'type': 'integer', 'minimum': 1},
          'resource_ref': {'type': 'object'},
          'path': {'type': 'string', 'minLength': 1},
        },
      ),
      executeWithControl: (_, args, signal, _) => _execute(args, signal),
    ),
  ];

  Future<AgentToolResult> _execute(
    Map<String, dynamic> args,
    AbortSignal? signal,
  ) async {
    if (args.length != 1) return _invalidSource();
    final source = args.keys.single;
    final value = args[source];
    try {
      switch (source) {
        case 'attachment_index':
          if (value is! int || value < 1) return _invalidSource();
          final bytes = _attachment(value);
          if (bytes == null || bytes.isEmpty) {
            return agentToolError(
              'attachment_unavailable',
              'Image not found in the current user turn.',
            );
          }
          return await _parse(bytes, source, signal);
        case 'path':
          if (value is! String || value.trim().isEmpty) return _invalidSource();
          final String path;
          try {
            path = await _paths.resolveLocalImagePath(value.trim());
          } on Object {
            return agentToolError(
              'image_path_not_permitted',
              'Image path is not permitted.',
            );
          }
          final file = File(path);
          if (await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file) {
            return agentToolError('source_not_found', 'Image not found.');
          }
          if (await file.length() > _maxBytes) return _tooLarge();
          final buffer = BytesBuilder(copy: false);
          await for (final chunk in file.openRead()) {
            throwIfAborted(signal);
            if (buffer.length + chunk.length > _maxBytes) return _tooLarge();
            buffer.add(chunk);
          }
          return await _parse(buffer.takeBytes(), source, signal);
        case 'resource_ref':
          if (value is! Map) return _invalidSource();
          return await _resource(value, signal);
        default:
          return _invalidSource();
      }
    } on Object {
      throwIfAborted(signal);
      // Exception strings can contain complete filesystem or request data.
      return agentToolError('source_unreadable', 'Image could not be read.');
    }
  }

  Future<AgentToolResult> _resource(Object value, AbortSignal? signal) async {
    final AgentChatResourceReference reference;
    try {
      reference = _resolver.decode(value);
    } on FormatException {
      return agentToolError('invalid_resource_ref', 'Invalid image reference.');
    }
    final kind = reference.kind;
    if (kind == AgentChatResourceKind.fixedTag ||
        kind == AgentChatResourceKind.tagLibraryEntry) {
      return agentToolError('not_an_image', 'An original image is required.');
    }
    final online = OnlineGalleryResourceIdentity.fromReference(reference);
    if (kind == AgentChatResourceKind.onlineGalleryMedia && online == null) {
      // Portable references cannot carry an LFN account/policy epoch.
      return _unavailable();
    }
    await _resolver.validateImageResource(reference);
    throwIfAborted(signal);
    final resource = await _resolver.resolve(reference);
    if (resource == null || resource.reference.kind != kind) {
      return _unavailable();
    }
    throwIfAborted(signal);
    final extra = <String, dynamic>{'resource_kind': kind.name};
    var bytes = resource.bytes;
    if (online != null) {
      final item = resource.onlineGalleryItem;
      final detail = resource.onlineGalleryDetail;
      if (item == null ||
          detail == null ||
          !online.matches(item) ||
          !online.matches(detail.item) ||
          item.rawSourceMetadata['unavailable'] == true) {
        return _unavailable();
      }
      final id = online.mediaId ?? item.focusedMediaId;
      final media = id == null
          ? detail.media.firstOrNull
          : detail.media.where((m) => m.id == id).firstOrNull;
      if (media == null ||
          (item.focusedMediaId != null && item.focusedMediaId != media.id)) {
        return _unavailable();
      }
      extra['online_gallery'] = _onlineJson(item, detail, media);
      if (!GalleryOriginalReader.canResolve(item, media: media)) {
        return _withoutOriginal(extra);
      }
    } else if (kind == AgentChatResourceKind.vibeLibraryEntry) {
      final id = resource.vibeEntryId;
      if (id == null || id != reference.resourceId) return _unavailable();
      final storage = _vibes ?? _ref?.read(vibeLibraryStorageServiceProvider);
      final entry = await storage?.getEntry(id);
      if (entry == null || entry.id != id) return _unavailable();
      extra['vibe_library'] = _vibeJson(entry);
      // The shared display resolver can fall back to thumbnails. Never parse
      // those as the Vibe source or select a bundle child on the user's behalf.
      bytes = entry.rawImageData;
      if (entry.isBundle || bytes == null || bytes.isEmpty) {
        return _withoutOriginal(extra);
      }
    } else if (kind == AgentChatResourceKind.preciseRefLibraryEntry) {
      final id = resource.preciseReferenceEntryId;
      if (id == null || id != reference.resourceId) return _unavailable();
      final storage =
          _precise ?? _ref?.read(preciseRefLibraryStorageServiceProvider);
      if (storage != null) {
        final entries = await storage.getAllEntries();
        final entry = entries.where((e) => e.id == id).firstOrNull;
        if (entry == null) return _unavailable();
        extra['precise_reference'] = _preciseJson(entry);
      }
    }
    if (bytes == null || bytes.isEmpty) return _unavailable();
    return _parse(bytes, 'resource_ref', signal, extra: extra);
  }

  Future<AgentToolResult> _parse(
    Uint8List bytes,
    String source,
    AbortSignal? signal, {
    Map<String, dynamic> extra = const {},
  }) async {
    throwIfAborted(signal);
    if (bytes.length > _maxBytes) return _tooLarge();
    final size = DecodedImageSize.readDeclaredSize(bytes);
    if (size == null || size.$1 <= 0 || size.$2 <= 0) {
      return agentToolError('not_an_image', 'Invalid or unsupported image.');
    }
    if (size.$1 > 16384 || size.$2 > 16384 || size.$1 * size.$2 > _maxPixels) {
      return _tooLarge();
    }
    // The shared executor calls UnifiedMetadataParser.parseFromImage and
    // moves stealth pixel decoding off the UI isolate when necessary.
    final parsed = await const MetadataParseExecutor().parseBytes(bytes);
    throwIfAborted(signal);
    final metadata = parsed.success ? parsed.metadata : null;
    final fields = metadata == null
        ? <String, dynamic>{}
        : _metadataJson(metadata);
    final safe = _safeMap(fields);
    return agentToolJsonResult({
      'ok': true,
      'source': source,
      'image_width': size.$1,
      'image_height': size.$2,
      'has_metadata': safe.isNotEmpty,
      'parser_source': parsed.sourceFormat,
      if (safe.isNotEmpty) 'metadata': safe,
      if (safe.isEmpty) 'reason': 'no_readable_metadata',
      ..._safeMap(extra),
    });
  }

  AgentToolResult _withoutOriginal(Map<String, dynamic> extra) =>
      agentToolJsonResult({
        'ok': true,
        'source': 'resource_ref',
        'has_metadata': false,
        'parser_source': null,
        'reason': 'original_unavailable',
        ..._safeMap(extra),
      });

  AgentToolResult _invalidSource() => agentToolError(
    'invalid_source',
    'Provide exactly one of attachment_index, resource_ref, or path.',
  );

  AgentToolResult _unavailable() =>
      agentToolError('resource_unavailable', 'Image resource is unavailable.');

  AgentToolResult _tooLarge() =>
      agentToolError('image_too_large', 'Image exceeds the inspection limit.');
}

Map<String, dynamic> _metadataJson(NaiImageMetadata m) {
  final characters = math.max(
    m.characterInfos.length,
    math.max(m.characterPrompts.length, m.characterNegativePrompts.length),
  );
  final preciseCount = [
    m.preciseReferenceImages.length,
    m.preciseReferenceTypes.length,
    m.preciseReferenceStrengths.length,
    m.preciseReferenceFidelities.length,
  ].reduce(math.max);
  final model = m.sourceModel ?? m.model;
  return {
    'prompt': m.prompt,
    'negative_prompt': m.negativePrompt,
    if (m.originalPrompt != m.prompt) 'original_prompt': m.originalPrompt,
    if (!isRetiredLfnModel(m.source ?? '') &&
        !isRetiredLfnModel(m.model ?? '') &&
        (m.sourceModel != null || model != m.sourceDefaultModel))
      'model': model,
    'seed': m.seed,
    'steps': m.steps,
    'sampler': m.sampler,
    'scale': m.scale,
    'cfg_rescale': m.cfgRescale,
    'noise_schedule': m.noiseSchedule,
    'width': m.width,
    'height': m.height,
    'smea': m.smea,
    'smea_dyn': m.smeaDyn,
    'variety_plus': m.varietyPlus,
    'quality_toggle': m.qualityToggle,
    'quality_tier': m.qualityTier,
    'uc_preset': m.ucPreset,
    'transparent_background': m.transparentBackground,
    if (m.isImg2Img) 'img2img': true,
    'strength': m.strength,
    'noise': m.noise,
    'software': m.software,
    'version': m.version,
    'fixed_prefix': m.fixedPrefixTags,
    'fixed_suffix': m.fixedSuffixTags,
    'fixed_negative_prefix': m.fixedNegativePrefixTags,
    'fixed_negative_suffix': m.fixedNegativeSuffixTags,
    'character_use_coords': m.characterUseCoords,
    'character_prompts': [
      for (var i = 0; i < characters && i < 64; i++) _characterJson(m, i),
    ],
    'vibes': [
      for (final vibe in m.vibeReferences.take(64)) _vibeReferenceJson(vibe),
    ],
    if (preciseCount > 0)
      'precise_reference': {
        'count': preciseCount,
        'types': m.preciseReferenceTypes,
        'strengths': m.preciseReferenceStrengths,
        'fidelities': m.preciseReferenceFidelities,
      },
  };
}

Map<String, dynamic> _characterJson(NaiImageMetadata m, int i) {
  final info = m.characterInfos.elementAtOrNull(i);
  return {
    'prompt': info?.prompt ?? m.characterPrompts.elementAtOrNull(i),
    'negative_prompt':
        info?.negativePrompt ?? m.characterNegativePrompts.elementAtOrNull(i),
    'position': info?.position,
    'position_x': info?.centerX,
    'position_y': info?.centerY,
  };
}

Map<String, dynamic> _onlineJson(
  GalleryItem item,
  GalleryDetail detail,
  GalleryMedia media,
) {
  final site = item.sourceId;
  final params = media.generationParametersFor(site);
  final nested = params['aiTag'];
  final fields = <String, dynamic>{
    ...params,
    if (nested is Map<String, dynamic>) ...nested,
  };
  final codex = site == GallerySourceId.quickTagCloud;
  final characters = codex ? detail.characterPrompts : media.characterPrompts;
  return {
    'source': site.key,
    'work_id': item.sourceWorkId,
    'media_id': media.id,
    'title': item.title,
    'author': item.author,
    'rating': item.rating,
    'tags': item.tags,
    if (media.width > 0) 'width': media.width,
    if (media.height > 0) 'height': media.height,
    // AI TAG work-level prompts belong to page one, not every page.
    'prompt': media.prompt ?? (codex ? detail.prompt : null),
    'negative_prompt':
        media.negativePrompt ?? (codex ? detail.negativePrompt : null),
    'character_prompts': [
      for (final c in characters.take(64))
        {
          'label': c.label,
          'prompt': c.prompt,
          'negative_prompt': c.negativePrompt,
          'position_x': c.positionX,
          'position_y': c.positionY,
        },
    ],
    'generation_parameters': {
      for (final key in const [
        'software',
        'model',
        'sampler',
        'scheduler',
        'steps',
        'seed',
        'scale',
        'cfgScale',
        'cfgRescale',
        'width',
        'height',
        'smea',
        'smeaDyn',
        'denoise',
      ])
        if (fields[key] is String || fields[key] is num || fields[key] is bool)
          key: fields[key],
    },
    if (site == GallerySourceId.characterAssets)
      for (final key in const ['game', 'category', 'variant'])
        if (item.rawSourceMetadata[key] is String)
          key: item.rawSourceMetadata[key],
  };
}

Map<String, dynamic> _vibeJson(VibeLibraryEntry entry) => {
  'name': entry.displayName,
  'source_type': entry.sourceType.name,
  'strength': entry.strength,
  'information_extracted': entry.infoExtracted,
  'encoding_model': entry.encodingModel,
  'has_encoding': entry.vibeEncoding.isNotEmpty,
  'tags': entry.tags,
  if (entry.isBundle) 'bundle_count': entry.bundledVibeCount,
};

Map<String, dynamic> _preciseJson(PreciseRefLibraryEntry entry) => {
  'name': entry.name,
  'type': entry.type.name,
  'strength': entry.strength,
  'fidelity': entry.fidelity,
  'prefer_same_outfit': entry.preferSameOutfit,
};

Map<String, dynamic> _vibeReferenceJson(VibeReference vibe) => {
  'name': vibe.displayName,
  'strength': vibe.strength,
  'information_extracted': vibe.infoExtracted,
  'encoding_model': vibe.encodingModel,
  'has_encoding': vibe.vibeEncoding.isNotEmpty,
};

// Only applied to the explicitly projected fields above, never to raw JSON.
final _opaqueText = RegExp(
  r'(?:data:|file:|https?://|[A-Za-z0-9+/_=-]{128,}|(?:^|[\s,])(?:[.]{0,2}/|[^\s,]+[\\/])[^\s,]+)',
  caseSensitive: false,
);

Map<String, dynamic> _safeMap(Map<String, dynamic> fields) => {
  for (final entry in fields.entries)
    if (_safeValue(entry.value, entry.key) case final value?) entry.key: value,
};

Object? _safeValue(Object? value, String key) {
  if (value is bool || value is num && value.isFinite) return value;
  if (value is String) {
    if (value.trim().isEmpty ||
        value.length > 32768 ||
        _opaqueText.hasMatch(value) ||
        PrivateDataGuard.detect(value) != null ||
        ((key == 'model' || key == 'encoding_model' || key == 'software') &&
            isRetiredLfnModel(value))) {
      return null;
    }
    return value;
  }
  if (value is List) {
    final values = [
      for (final entry in value.take(256))
        if (_safeValue(entry, key) case final field?) field,
    ];
    return values.isEmpty ? null : values;
  }
  if (value is Map<String, dynamic>) {
    final map = _safeMap(value);
    return map.isEmpty ? null : map;
  }
  return null;
}
