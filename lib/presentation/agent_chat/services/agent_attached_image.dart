import 'dart:typed_data';

import '../../../core/agent/agent_media_display_policy.dart';
import '../../../core/agent/harness/harness_messages.dart';
import '../../../core/agent/llm_types.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../../core/agent/resources/agent_chat_resource_reference_codec.dart';
import '../models/agent_chat_prompt_envelope.dart';

/// Uses the latest user turn, including restored prompt envelopes. Never falls
/// back to an older turn when the current one has no image at this index.
Uint8List? readAgentAttachedImage(List<Message> messages, int index) =>
    agentAttachedImageSource(messages, index)?.bytes;

ImageSource? agentAttachedImageSource(List<Message> messages, int index) {
  if (index < 1) return null;
  for (final message in messages.reversed) {
    final user = visibleUserMessage(message);
    if (user == null) continue;
    final images = user.content.whereType<UserImageContent>().toList();
    if (index > images.length) return null;
    return images[index - 1].image.source;
  }
  return null;
}

/// Tiled saves can also use a resource-only envelope. Never interpret text as
/// a reference, or skip a missing/unsupported slot to select a different image.
typedef TiledChatAttachment = ({
  ImageSource? inline,
  AgentChatResourceReference? reference,
  int? previousTimestamp,
});

TiledChatAttachment? tiledChatAttachment(List<Message> messages, int index) {
  if (index < 1) return null;
  var followUp = false;
  var interveningImage = false;
  for (final message in messages.reversed) {
    if (message is BranchSummaryMessage ||
        message is CompactionSummaryMessage) {
      return null;
    }
    if (message is ToolResultMessage && _hasImageResult(message)) {
      if (followUp) return null;
      interveningImage = true;
    }
    final user = visibleUserMessage(message);
    if (user == null) continue;
    final images = user.images;
    final details = asAgentPromptEnvelope(message)?.details;
    final references = details is Map ? details['references'] : null;
    final previousTimestamp = followUp ? user.timestamp : null;
    if (images.isNotEmpty) {
      if (index > images.length ||
          (followUp && (images.length != 1 || references != null))) {
        return null;
      }
      return (
        inline: images[index - 1].source,
        reference: null,
        previousTimestamp: previousTimestamp,
      );
    }
    if (references != null) {
      if (references is! List ||
          index > references.length ||
          (followUp && references.length != 1)) {
        return null;
      }
      final raw = references[index - 1];
      if (raw is! Map<String, dynamic>) return null;
      try {
        return (
          inline: null,
          reference: AgentChatResourceReferenceCodec.decodeJsonMap(raw),
          previousTimestamp: previousTimestamp,
        );
      } on FormatException {
        return null;
      }
    }
    // Only a clear text follow-up may refer back one user message. A new
    // task, a skill envelope or an intervening image is a hard boundary.
    if (followUp ||
        interveningImage ||
        message is! UserMessage ||
        !_followUp.hasMatch(user.text) ||
        _otherTarget.hasMatch(user.text)) {
      return null;
    }
    followUp = true;
  }
  return null;
}

// Do not infer an attachment from a scale or the word “upscale” alone.
final _followUp = RegExp(
  r'上一?[张張]|[刚剛]才的?[图圖]|[这這那][张張]|[这這]个附件|'
  r'前の画像|この画像|\b(?:this|that|previous|last|attached) (?:image|picture|attachment)\b|'
  r'\b(?:upscale|enlarge) (?:it|this|that)\b|\[image1\]',
  caseSensitive: false,
);

final _otherTarget = RegExp(
  r'另一|[别別]的|第\s*[二三四五六七八九十2-9]|[图圖]\s*[2-9]|'
  r'\[image(?!1\])|\b(?:another|different|second|other)\b|'
  r'://|\.(?:png|jpe?g|webp|gif)\b',
  caseSensitive: false,
);

bool _hasImageResult(ToolResultMessage message) {
  if (message.content.any((part) => part is ToolResultImageContent)) {
    return true;
  }
  if (!message.isError && agentToolDisplaysMedia(message.toolName)) return true;
  final details = message.details;
  return details is Map &&
      (details['resource_ref'] != null ||
          details['images'] != null ||
          details['files'] != null);
}
