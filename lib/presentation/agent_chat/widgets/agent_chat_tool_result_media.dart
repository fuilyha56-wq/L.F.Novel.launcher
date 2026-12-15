import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../core/agent/agent_media_display_policy.dart';
import '../../../core/agent/agent_types.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../services/agent_resource_resolver.dart';
import 'agent_chat_resource_widgets.dart';
import 'agent_chat_tool_image_card.dart';
import 'agent_chat_tool_resource_preview.dart';
import 'agent_chat_tool_result_file_image.dart';
import 'agent_chat_tool_result_media_extractors.dart';

class ToolResultMediaPayload {
  const ToolResultMediaPayload({
    required this.files,
    required this.inlineImages,
    required this.unpairedInlineImages,
    required this.remoteImages,
    required this.resourceReferences,
    this.filesBySlot = const {},
    this.thumbnailsBySlot = const {},
  });

  final Map<int, String> filesBySlot;
  final Map<int, Uint8List> thumbnailsBySlot;
  final List<String> files;
  final List<Uint8List> inlineImages;
  final List<Uint8List> unpairedInlineImages;
  final List<String> remoteImages;
  final List<AgentChatResourceReference> resourceReferences;

  bool get isEmpty =>
      files.isEmpty &&
      unpairedInlineImages.isEmpty &&
      remoteImages.isEmpty &&
      resourceReferences.isEmpty;

  bool get isNotEmpty => !isEmpty;

  List<Widget> buildGalleryChildren({
    required String refKeyPrefix,
    required String inlineKeyPrefix,
    Future<ResolvedAgentResource?> Function(
      AgentChatResourceReference reference,
    )?
    resolveResource,
  }) {
    final seenPaths = <String>{};
    return [
      if (filesBySlot.isEmpty)
        for (final (index, path) in files.indexed)
          AgentChatToolResultFileImage(
            key: seenPaths.add(path) ? ValueKey(path) : ValueKey((index, path)),
            path: path,
          ),
      ...buildToolResultResourcePreviewWidgets(
        references: resourceReferences,
        filesBySlot: filesBySlot,
        thumbnailsBySlot: thumbnailsBySlot,
        inlineImages: inlineImages,
        keyPrefix: refKeyPrefix,
        resolveResource: resolveResource,
      ),
      for (var index = 0; index < unpairedInlineImages.length; index++)
        ToolResultInlineImage(
          key: ValueKey('$inlineKeyPrefix-$index'),
          bytes: unpairedInlineImages[index],
        ),
      for (final (index, url) in remoteImages.indexed)
        ToolResultNetworkImage(key: ValueKey('remote:$index:$url'), url: url),
    ];
  }
}

final _mediaPayloads = Expando<ToolResultMediaPayload>();

ToolResultMediaPayload extractToolResultMediaPayload(
  ToolResultMessage result,
) => _mediaPayloads[result] ??= _extractMedia(result);

ToolResultMediaPayload _extractMedia(ToolResultMessage result) {
  final files = extractToolResultImageFiles(result);
  final details = result.details;
  final references = extractToolResultResourceReferences(result);
  Map<int, T> slots<T>(String key, List<T> values) {
    final indices = details is Map ? details[key] : null;
    if (indices is! List || indices.length != values.length) return {};
    final indexed = <int, T>{};
    for (final (index, value) in values.indexed) {
      final slot = indices[index];
      if (slot is! int ||
          slot < 0 ||
          slot >= references.length ||
          indexed.containsKey(slot)) {
        return {};
      }
      indexed[slot] = value;
    }
    return indexed;
  }

  final filesBySlot = slots('savedSlots', files);
  // Old transcripts have no explicit slot information. Preserve file-first
  // rendering there rather than inventing a thumbnail/original pairing.
  final legacyFiles = files.isNotEmpty && filesBySlot.isEmpty;
  final resourceReferences = legacyFiles
      ? const <AgentChatResourceReference>[]
      : references;
  final inlineImages = legacyFiles
      ? const <Uint8List>[]
      : extractToolResultInlineImages(result);
  final indexed = details is Map && details['thumbnailSlots'] is List;
  final thumbnails = slots('thumbnailSlots', inlineImages);
  final unpairedInlineImages = inlineImages
      .skip(resourceReferences.length)
      .toList(growable: false);
  final remoteImages = legacyFiles
      ? const <String>[]
      : extractToolResultRemoteImages(result);
  return ToolResultMediaPayload(
    filesBySlot: filesBySlot,
    thumbnailsBySlot: thumbnails,
    files: files,
    inlineImages: indexed || inlineImages.length < references.length
        ? const []
        : inlineImages,
    unpairedInlineImages: unpairedInlineImages,
    remoteImages: remoteImages,
    resourceReferences: resourceReferences,
  );
}

class AgentChatToolResultMedia extends StatelessWidget {
  const AgentChatToolResultMedia({
    super.key,
    required this.result,
    this.resolveResource,
  });

  final ToolResultMessage result;
  final Future<ResolvedAgentResource?> Function(
    AgentChatResourceReference reference,
  )?
  resolveResource;

  @override
  Widget build(BuildContext context) {
    if (!agentToolDisplaysMedia(result.toolName)) {
      return const SizedBox.shrink();
    }
    final media = extractToolResultMediaPayload(result);
    if (media.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      key: ValueKey('agent-tool-media-${result.toolCallId}'),
      padding: const EdgeInsets.only(bottom: 12),
      child: AgentChatResourceGallery(
        children: media.buildGalleryChildren(
          refKeyPrefix: '${result.toolCallId}-media-ref',
          inlineKeyPrefix: '${result.toolCallId}-media-inline',
          resolveResource: resolveResource,
        ),
      ),
    );
  }
}
