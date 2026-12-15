import 'package:flutter/material.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_model_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/data/models/prompt_assistant/prompt_assistant_models.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/agent_settings/providers/agent_settings_provider.dart';

const _a = ProviderConfig(id: 'a', name: 'One', baseUrl: 'https://one.example');
const _b = ProviderConfig(id: 'b', name: 'Two', baseUrl: 'https://two.example');
final _config = PromptAssistantConfigState.defaults().copyWith(
  providers: const [_a, _b],
  models: const [
    ModelConfig(
      providerId: 'a',
      name: 'shared',
      displayName: 'One chat',
      forTask: AssistantTaskType.chat,
    ),
    ModelConfig(
      providerId: 'a',
      name: 'shared',
      displayName: 'One translate',
      forTask: AssistantTaskType.translate,
    ),
    ModelConfig(
      providerId: 'a',
      name: 'default-model',
      displayName: 'Placeholder',
      forTask: AssistantTaskType.chat,
    ),
    ModelConfig(
      providerId: 'b',
      name: 'shared',
      displayName: 'Two chat',
      forTask: AssistantTaskType.chat,
    ),
    ModelConfig(
      providerId: 'b',
      name: 'unique',
      displayName: 'Two only',
      forTask: AssistantTaskType.chat,
    ),
  ],
);

void main() {
  for (final width in [320.0, 1024.0]) {
    testWidgets(
      'upstream picker distinguishes equal names on different services at $width',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 860));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final selected = <(String, String)>[];
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: AgentChatModelControl(
                config: _config,
                agentSettings: const AgentSettingsState(initialized: true),
                routeLabel: '',
                routeError: '',
                enabled: true,
                onSelected: (provider, model) async =>
                    selected.add((provider, model)),
              ),
            ),
          ),
        );
        await tester.tap(
          find.byKey(const ValueKey('agent-chat-model-selector')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Placeholder'), findsNothing);
        expect(find.text('One translate'), findsNothing);
        expect(find.text('One chat'), findsOneWidget);
        final second = find.text('Two chat');
        await tester.ensureVisible(second);
        await tester.tap(second);
        await tester.pumpAndSettle();
        expect(selected, [('b', 'shared')]);
      },
    );
  }
}
