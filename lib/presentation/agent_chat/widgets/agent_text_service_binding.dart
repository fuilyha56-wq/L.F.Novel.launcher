import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/models/agent/agent_settings.dart';
import '../../../data/models/prompt_assistant/prompt_assistant_models.dart';
import '../../agent_settings/providers/agent_settings_provider.dart';
import '../../prompt_assistant/models/assistant_model_capability.dart';
import '../../prompt_assistant/providers/prompt_assistant_config_provider.dart';
import '../../screens/settings/widgets/assistant_task_labels.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/searchable_model_picker.dart';
import '../services/bound_text_models.dart';

/// Only rendered on an individual service's management page. No chat or
/// prompt picker can select a model belonging to a different service.
class AgentTextServiceBinding extends ConsumerWidget {
  const AgentTextServiceBinding({super.key, required this.provider});

  final ProviderConfig provider;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!provider.enabled) return const SizedBox.shrink();
    final config = ref.watch(promptAssistantConfigProvider);
    final l10n = context.l10n;
    if (!config.models.any(
      (item) => item.providerId == provider.id && !item.isPlaceholder,
    )) {
      return const SizedBox.shrink();
    }
    return ExpansionTile(
      key: ValueKey('agent-bind-service-${provider.id}'),
      leading: const Icon(Icons.link_rounded),
      title: Text(l10n.lfnAgentBindTasks),
      subtitle: Text(l10n.lfnAgentBindHelp),
      children: [
        for (final task in AssistantTaskType.values)
          Consumer(
            builder: (context, ref, _) {
              final chat = task == AssistantTaskType.chat;
              final settings = chat ? ref.watch(agentSettingsProvider) : null;
              final selected =
                  settings?.settings.chat.modelReference ??
                  AgentModelReference(
                    providerId: config.routing.providerIdFor(task),
                    model: config.routing.modelFor(task),
                  );
              final catalog = BoundTextModels.forTask(
                config,
                task,
                agentProviderId: provider.id,
              );
              final isBound = catalog.accepts(
                selected.providerId,
                selected.model,
              );
              return ListTile(
                key: ValueKey('agent-bind-task-${task.name}'),
                enabled:
                    catalog.models.isNotEmpty &&
                    (settings?.initialized ?? true),
                title: Text(task.localizedLabel(l10n)),
                subtitle: isBound ? Text(selected.model) : null,
                trailing: Icon(
                  isBound ? Icons.check_circle_outline : Icons.link_rounded,
                ),
                onTap: () async {
                  final value = await showSearchableModelPicker<String>(
                    context: context,
                    title:
                        '${task.localizedLabel(l10n)} · ${l10n.lfnAgentBindModel}',
                    searchLabel: l10n.agentChat_searchModels,
                    searchHint: l10n.lfnAgentModelSearch,
                    clearSearchTooltip: l10n.agentChat_clearModelSearch,
                    emptyMessage: l10n.agentChat_noModelResults,
                    selectedId: isBound ? selected.model : null,
                    keyPrefix: 'agent-bind-${task.name}',
                    options: [
                      for (final model in catalog.models)
                        ModelPickerOption<String>(
                          id: model.name,
                          modelId: model.name,
                          value: model.name,
                          title: AssistantModelCatalog.displayLabel(
                            provider: provider,
                            model: model,
                          ),
                          searchTerms: [model.name],
                          tooltip: model.name,
                        ),
                    ],
                  );
                  if (value == null || !context.mounted) return;
                  final latest = ref.read(promptAssistantConfigProvider);
                  final current = chat
                      ? ref
                            .read(agentSettingsProvider)
                            .settings
                            .chat
                            .modelReference
                      : AgentModelReference(
                          providerId: latest.routing.providerIdFor(task),
                          model: latest.routing.modelFor(task),
                        );
                  if (current != selected ||
                      !BoundTextModels.forTask(
                        latest,
                        task,
                        agentProviderId: provider.id,
                      ).accepts(provider.id, value)) {
                    AppToast.error(context, l10n.lfnAgentBindFailed);
                    return;
                  }
                  try {
                    if (chat) {
                      await ref
                          .read(agentSettingsProvider.notifier)
                          .setModelReference(
                            AgentModelReference(
                              providerId: provider.id,
                              model: value,
                            ),
                          );
                    } else {
                      await ref
                          .read(promptAssistantConfigProvider.notifier)
                          .setRouting(
                            latest.routing.copyWithTask(
                              taskType: task,
                              providerId: provider.id,
                              model: value,
                            ),
                          );
                    }
                    if (context.mounted) {
                      AppToast.success(context, l10n.lfnAgentBindDone);
                    }
                  } on Object {
                    if (context.mounted) {
                      AppToast.error(context, l10n.lfnAgentBindFailed);
                    }
                  }
                },
              );
            },
          ),
      ],
    );
  }
}
