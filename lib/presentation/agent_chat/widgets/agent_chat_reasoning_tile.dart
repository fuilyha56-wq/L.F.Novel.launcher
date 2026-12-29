import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../adaptive/interaction_policy.dart';
import 'agent_chat_reading_preferences.dart';

class AgentChatReasoningTile extends StatefulWidget {
  const AgentChatReasoningTile({
    super.key,
    required this.thinking,
    this.live = false,
  });

  final String thinking;
  final bool live;

  @override
  State<AgentChatReasoningTile> createState() => _AgentChatReasoningTileState();
}

class _AgentChatReasoningTileState extends State<AgentChatReasoningTile> {
  bool? _manualExpansion;
  bool? _appliedShowThinkingContent;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextShow =
        AgentChatExpansionPreferences.maybeOf(context)?.showThinkingContent ??
        true;
    if (_appliedShowThinkingContent != null &&
        _appliedShowThinkingContent != nextShow) {
      _manualExpansion = null;
    }
    _appliedShowThinkingContent = nextShow;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final preferences = AgentChatExpansionPreferences.maybeOf(context);
    final expanded =
        _manualExpansion ??
        (widget.live && (preferences?.showThinkingContent ?? true));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: expanded,
          child: InkWell(
            key: const ValueKey('agent-reasoning-toggle'),
            onTap: () {
              setState(() {
                _manualExpansion = !expanded;
              });
            },
            borderRadius: BorderRadius.circular(8),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: context.interactionPolicy.minimumControlExtent,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  children: [
                    Icon(
                      widget.live
                          ? Icons.hourglass_top_rounded
                          : Icons.psychology_alt_outlined,
                      size: 16,
                      color: widget.live
                          ? theme.colorScheme.primary
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        context.l10n.agentChat_reasoning,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Icon(
                      expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 0, 8, 8),
            child: SelectableText(
              widget.thinking,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                height: 1.5,
              ),
            ),
          ),
      ],
    );
  }
}
