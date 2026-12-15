import '../../../data/models/agent/agent_settings.dart';
import '../../../data/models/prompt_assistant/prompt_assistant_models.dart';

/// Model selection never changes an existing service binding. A stale or
/// disabled binding is deliberately not replaced by a different provider.
final class BoundTextModels {
  const BoundTextModels._(this.provider, this.models);

  final ProviderConfig? provider;
  final List<ModelConfig> models;

  bool accepts(String providerId, String model) =>
      provider?.id == providerId && models.any((item) => item.name == model);

  /// A catalog may offer choices for a sole service, but sending (including
  /// image interrogation) always needs an explicit, still valid selection.
  static ProviderConfig? selectedChatProvider(
    PromptAssistantConfigState config,
    AgentModelReference selected,
  ) {
    if (!selected.isConfigured) return null;
    final catalog = BoundTextModels.chat(config, selected);
    return catalog.accepts(selected.providerId, selected.model.trim())
        ? catalog.provider
        : null;
  }

  factory BoundTextModels.chat(
    PromptAssistantConfigState config,
    AgentModelReference selected,
  ) => BoundTextModels.forTask(
    config,
    AssistantTaskType.chat,
    agentProviderId: selected.providerId,
  );

  factory BoundTextModels.forTask(
    PromptAssistantConfigState config,
    AssistantTaskType task, {
    String agentProviderId = '',
  }) {
    final route = config.routing;
    final bound = [
      agentProviderId,
      route.providerIdFor(task),
      if (task == AssistantTaskType.chat) route.llmProviderId,
    ].where((id) => id.isNotEmpty).firstOrNull;
    final enabled = config.providers.where(
      (provider) =>
          provider.enabled &&
          provider.id.isNotEmpty &&
          (bound == null || provider.id == bound),
    );
    const empty = BoundTextModels._(null, []);
    BoundTextModels? catalog;
    for (final provider in enabled) {
      final models = config
          .modelsForProviderTask(providerId: provider.id, taskType: task)
          .where(
            (model) => !model.isPlaceholder && model.name.trim().isNotEmpty,
          )
          .toList(growable: false);
      if (models.isEmpty) continue;
      if (catalog != null) return empty;
      catalog = BoundTextModels._(provider, models);
    }
    return catalog ?? empty;
  }
}
