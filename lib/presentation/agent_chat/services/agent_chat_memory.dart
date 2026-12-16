import '../../../core/agent/agent_types.dart';
import '../../../core/agent/harness/compaction/compaction.dart';
import '../../../core/agent/harness/harness_messages.dart';
import 'memory_toolbox.dart';

const agentMemoryBaselineType = 'agentMemoryBaseline';

bool isAgentMemoryBaseline(AgentMessage message) =>
    message is HarnessCustomMessage &&
    message.customType == agentMemoryBaselineType;

/// Project only the model's copy. Keep the original session entries intact for
/// history, rewind and re-enabling memory in this session.
List<AgentMessage> projectAgentChatMemory(
  List<AgentMessage> messages, {
  required bool enabled,
}) {
  var includeBaseline = enabled;
  final projected = <AgentMessage>[];
  for (final message in messages) {
    if (isAgentMemoryBaseline(message)) {
      if (includeBaseline) projected.add(message);
      includeBaseline = false;
      continue;
    }
    if (!enabled) {
      if (message is ToolResultMessage &&
          MemoryToolbox.names.contains(message.toolName)) {
        continue;
      }
      if (message is AssistantMessage &&
          message.content.any(_isMemoryToolCall)) {
        // Preserve other calls in the same batch and their paired results.
        final remaining = message.copyWith(
          content: message.content.where((block) => !_isMemoryToolCall(block)).toList(),
        );
        if (isReplayableAssistantMessage(remaining)) projected.add(remaining);
        continue;
      }
    }
    projected.add(message);
  }
  return projected;
}

bool _isMemoryToolCall(AssistantContent block) =>
    block is ToolCallContent && MemoryToolbox.names.contains(block.name);

/// Summaries are replayed even with memory disabled. Never fold memory into
/// their text, nor persist another copy of the anchor in the retained tail.
CompactionPreparation prepareAgentChatMemoryCompaction(
  CompactionPreparation source,
) => CompactionPreparation(
  messagesToSummarize: projectAgentChatMemory(
    source.messagesToSummarize,
    enabled: false,
  ),
  turnPrefixMessages: projectAgentChatMemory(
    source.turnPrefixMessages,
    enabled: false,
  ),
  retainedTail: [
    for (final message in source.retainedTail)
      if (!isAgentMemoryBaseline(message)) message,
  ],
  isSplitTurn: source.isSplitTurn,
  tokensBefore: source.tokensBefore,
  previousSummary: source.previousSummary,
  fileOps: source.fileOps,
  settings: source.settings,
);
