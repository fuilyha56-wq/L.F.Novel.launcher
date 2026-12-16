import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/agent/agent_profile_service.dart';
import 'package:lfn_launcher/data/models/agent/agent_settings.dart';
import 'package:lfn_launcher/data/models/prompt_assistant/prompt_assistant_models.dart';

void main() {
  const service = AgentProfileService();
  const settings = AgentSettings(
    chat: AgentChatConfig(
      modelReference: AgentModelReference(
        providerId: 'provider-a',
        model: 'model-a',
      ),
      customSystemPrompt: 'Be concise.',
      systemPromptMode: AgentSystemPromptMode.override,
    ),
    skillEnabledOverrides: {'demo': false, 'global-demo': true},
  );

  test('LFN exports use the new ID and can still import upstream profiles', () {
    final profile = service.exportProfile(settings);
    expect(jsonDecode(profile)['format'], 'lfn-agent-profile');
    expect(
      () => service.previewImport(
        raw: profile.replaceFirst('lfn-agent-profile', 'aaalice-agent-profile'),
        current: settings,
      ),
      returnsNormally,
    );
  });

  test('profile export contains portable preferences', () {
    final text = service.exportProfile(settings);

    expect(text, contains('provider-a'));
    expect(text, contains('model-a'));
    expect(text, contains('demo'));
    expect(text, contains('Be concise.'));
    expect(text, contains('"systemPromptMode": "override"'));
    expect(text, isNot(contains('apiKey')));
    expect(text, isNot(contains('chatHistory')));
  });

  test('profiles round-trip only the memory preference and report it once', () {
    for (final enabled in [true, false]) {
      final source = settings.copyWith(
        chat: settings.chat.copyWith(memoryEnabled: enabled),
      );
      final raw = service.exportProfile(source);
      final exported = jsonDecode(raw)['settings']['chat'] as Map;
      expect(exported['memoryEnabled'], enabled);
      expect(exported, isNot(contains('memories')));
      final preview = service.previewImport(
        raw: raw,
        current: settings.copyWith(
          chat: settings.chat.copyWith(memoryEnabled: !enabled),
        ),
      );
      expect(preview.settings.chat.memoryEnabled, enabled);
      expect(preview.changes, ['memory']);
      expect(service.previewImport(raw: raw, current: source).changes, isEmpty);
    }
  });

  test('old profiles and profiles without memory never opt in', () {
    final enabled = settings.copyWith(
      chat: settings.chat.copyWith(memoryEnabled: true),
    );
    for (final version in [6, AgentSettings.currentSchemaVersion]) {
      final payload = settings.toJson()..['schemaVersion'] = version;
      (payload['chat'] as Map<String, dynamic>).remove('memoryEnabled');
      final preview = service.previewImport(
        raw: jsonEncode({
          'format': 'aaalice-agent-profile',
          'schemaVersion': AgentProfileService.schemaVersion,
          'settings': payload,
        }),
        current: enabled,
      );
      expect(preview.settings.chat.memoryEnabled, isFalse);
      expect(preview.changes, ['memory']);
    }
  });

  test('autopilot never travels inside a profile', () {
    final autopilot = settings.copyWith(
      chat: settings.chat.copyWith(
        permissionMode: AgentPermissionMode.autopilot,
      ),
    );

    final exported = service.exportProfile(autopilot);
    expect(exported, contains('"permissionMode": "fullAccess"'));
    expect(exported, isNot(contains('autopilot')));

    final handEdited = jsonEncode({
      'format': 'lfn-agent-profile',
      'schemaVersion': AgentProfileService.schemaVersion,
      'settings': autopilot.toJson(),
    });
    final preview = service.previewImport(raw: handEdited, current: settings);
    expect(
      preview.settings.chat.permissionMode,
      AgentPermissionMode.fullAccess,
    );
    expect(preview.changes, contains('permissionMode'));
  });

  test('refuses to export secrets or absolute paths embedded in prompts', () {
    for (final prompt in [
      'token=secret',
      'C:/private/path',
      '/root/private/config.json',
      '/srv/app/secrets',
      '/usr/local/bin/tool',
      '/workspace/project/private.json',
      r'\\server\share\private.json',
      '//server/share/private.json',
      'file:///home/alice/private.json',
      'file://server/share/private.json',
      'password=hunter2',
      'use Bearer sk-secret-value',
      'use pst-1234567890abcdef',
      'use sk-1234567890abcdefghijklmnop',
      'use ghp_1234567890abcdefghijklmnop',
      'use eyJabcdefghijk.abcdefghijk.abcdefghijk',
    ]) {
      expect(
        () => service.exportProfile(
          settings.copyWith(
            chat: settings.chat.copyWith(customSystemPrompt: prompt),
          ),
        ),
        throwsFormatException,
      );
    }
  });

  test('does not reject ordinary URLs, commands, or token-like prose', () {
    for (final prompt in [
      'See https://example.com/docs/path.',
      'Run /help and then choose image/edit.',
      'The token budget is 2000.',
      'Use sketch-style rendering.',
      'Reference assets/skills/demo.md.',
    ]) {
      expect(
        () => service.exportProfile(
          settings.copyWith(
            chat: settings.chat.copyWith(customSystemPrompt: prompt),
          ),
        ),
        returnsNormally,
      );
    }
  });

  test('refuses to import private data embedded in a profile', () {
    final payload = {
      'format': 'lfn-agent-profile',
      'schemaVersion': 1,
      'settings': settings
          .copyWith(
            chat: settings.chat.copyWith(customSystemPrompt: 'token=secret'),
          )
          .toJson(),
    };

    expect(
      () => service.previewImport(
        raw: jsonEncode(payload),
        current: const AgentSettings(),
      ),
      throwsFormatException,
    );
  });

  test('preview preserves unresolved model and skill preferences', () {
    final raw = service.exportProfile(settings);
    final preview = service.previewImport(
      raw: raw,
      current: const AgentSettings(),
      availableModelReferences: const {},
      availableSkillIds: const {},
    );

    expect(preview.warnings, contains('unmatchedModel:provider-a/model-a'));
    expect(preview.warnings, contains('unmatchedSkill:demo'));
    expect(preview.warnings, contains('unmatchedSkill:global-demo'));
    expect(preview.settings.skillEnabledOverrides, {
      'demo': false,
      'global-demo': true,
    });
    expect(
      preview.settings.chat.systemPromptMode,
      AgentSystemPromptMode.override,
    );
    expect(preview.changes, contains('systemPromptMode'));
  });

  test('export and import round-trip every portable setting', () {
    final preview = service.previewImport(
      raw: service.exportProfile(settings),
      current: const AgentSettings(),
      availableModelReferences: const {'provider-a/model-a'},
      availableSkillIds: const {'demo', 'global-demo'},
    );
    final roundTripped = service.previewImport(
      raw: service.exportProfile(preview.settings),
      current: const AgentSettings(),
      availableModelReferences: const {'provider-a/model-a'},
      availableSkillIds: const {'demo', 'global-demo'},
    );

    expect(roundTripped.settings.toJson(), settings.toJson());
    expect(roundTripped.warnings, isEmpty);
  });

  test('rejects unknown profile fields and unsupported schema', () {
    for (final payload in [
      {
        'format': 'lfn-agent-profile',
        'schemaVersion': 1,
        'settings': <String, Object?>{},
        'extra': true,
      },
      {
        'format': 'lfn-agent-profile',
        'schemaVersion': 99,
        'settings': <String, Object?>{},
      },
    ]) {
      expect(
        () => service.previewImport(
          raw: const JsonEncoder().convert(payload),
          current: const AgentSettings(),
          availableModelReferences: const {},
          availableSkillIds: const {},
        ),
        throwsFormatException,
      );
    }
  });
}
