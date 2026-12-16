import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import 'package:lfn_launcher/core/autocomplete/autocomplete_settings.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_settings_notifiers.dart'
    show
        protectPromptSegmentsOnTranslateSettingsProvider,
        zhToEnLocalTranslationSettingsProvider;
import 'package:lfn_launcher/presentation/providers/prompt_inline_translation_settings.dart';
import 'package:lfn_launcher/presentation/screens/generation/widgets/prompt_input_controller.dart';
import 'package:lfn_launcher/presentation/screens/generation/widgets/prompt_input_models.dart';
import 'package:lfn_launcher/presentation/screens/generation/widgets/prompt_input_toolbar.dart';

void main() {
  late Box<dynamic> settings;
  late ProviderContainer container;

  setUp(() async {
    // 使用内存后端，让菜单走真实的 LocalStorageService 读写路径。
    settings = await Hive.openBox<dynamic>(
      StorageKeys.settingsBox,
      bytes: Uint8List(0),
    );
    addTearDown(settings.close);
    container = ProviderContainer();
    addTearDown(container.dispose);
  });

  Future<AppLocalizations> pumpToolbar(WidgetTester tester) async {
    final controller = PromptInputController(prompt: '', negativePrompt: '');
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: PromptInputBottomActions(
              controller: controller,
              commands: _noopCommands,
            ),
          ),
        ),
      ),
    );
    return AppLocalizations.of(
      tester.element(find.byType(PromptInputBottomActions)),
    )!;
  }

  Future<void> toggleSetting(
    WidgetTester tester,
    String title, {
    required bool checked,
  }) async {
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    final label = find.text(title);
    await tester.ensureVisible(label);
    await tester.pumpAndSettle();
    final item = find.ancestor(
      of: label,
      matching: find.byType(PopupMenuItem<String>),
    );
    expect(
      find.descendant(
        of: item,
        matching: find.byIcon(
          checked ? Icons.check_box : Icons.check_box_outline_blank,
        ),
      ),
      findsOneWidget,
    );
    await tester.tap(label);
    await tester.pumpAndSettle();
  }

  testWidgets('settings menu toggles the shared underscore preference', (
    tester,
  ) async {
    final l10n = await pumpToolbar(tester);
    await toggleSetting(tester, l10n.prompt_replaceUnderscores, checked: false);
    expect(container.read(replaceUnderscoresPreferenceProvider), isTrue);
    expect(settings.get(StorageKeys.autocompleteReplaceUnderscores), isTrue);

    await toggleSetting(tester, l10n.prompt_replaceUnderscores, checked: true);
    expect(container.read(replaceUnderscoresPreferenceProvider), isFalse);
    expect(settings.get(StorageKeys.autocompleteReplaceUnderscores), isFalse);
  });

  const localKey = StorageKeys.zhToEnLocalTranslation;
  const protectKey = StorageKeys.protectPromptSegmentsOnTranslate;
  final localProvider = zhToEnLocalTranslationSettingsProvider;
  final protectProvider = protectPromptSegmentsOnTranslateSettingsProvider;

  test('missing translation settings default to off without writing keys', () {
    final storage = container.read(localStorageServiceProvider);
    expect(storage.getZhToEnLocalTranslation(), isFalse);
    expect(storage.getProtectPromptSegmentsOnTranslate(), isFalse);
    expect(container.read(localProvider), isFalse);
    expect(container.read(protectProvider), isFalse);
    expect(container.read(promptInlineTranslationSettingsProvider), isFalse);
    expect(settings.containsKey(StorageKeys.promptInlineTranslation), isFalse);
    expect(settings.containsKey(localKey), isFalse);
    expect(settings.containsKey(protectKey), isFalse);
  });

  testWidgets(
    'inline translations are independent of completion and zh-to-en',
    (tester) async {
      const key = StorageKeys.promptInlineTranslation;
      final provider = promptInlineTranslationSettingsProvider;
      await settings.put(StorageKeys.autocompleteShowTranslations, false);
      final l10n = await pumpToolbar(tester);

      await toggleSetting(
        tester,
        l10n.prompt_inlineTranslation,
        checked: false,
      );
      expect(container.read(provider), isTrue);
      expect(settings.get(key), isTrue);
      expect(
        container.read(autocompleteSettingsProvider).showTranslations,
        isFalse,
      );
      expect(container.read(localProvider), isFalse);

      final restored = ProviderContainer();
      addTearDown(restored.dispose);
      expect(restored.read(provider), isTrue);

      await toggleSetting(tester, l10n.prompt_inlineTranslation, checked: true);
      expect(container.read(provider), isFalse);
      expect(settings.get(key), isFalse);
      expect(settings.get(StorageKeys.autocompleteShowTranslations), isFalse);
      expect(settings.containsKey(localKey), isFalse);
    },
  );

  testWidgets('settings menu persists the translation switches independently', (
    tester,
  ) async {
    final l10n = await pumpToolbar(tester);
    final local = l10n.prompt_zhToEnLocalTranslation;
    final protect = l10n.prompt_protectPromptSegmentsOnTranslate;

    await toggleSetting(tester, local, checked: false);
    expect(container.read(localProvider), isTrue);
    expect(settings.get(localKey), isTrue);
    expect(settings.containsKey(protectKey), isFalse);

    final restored = ProviderContainer();
    addTearDown(restored.dispose);
    expect(restored.read(localProvider), isTrue);
    expect(restored.read(protectProvider), isFalse);

    await toggleSetting(tester, protect, checked: false);
    expect(container.read(protectProvider), isTrue);
    expect(settings.get(protectKey), isTrue);

    await toggleSetting(tester, local, checked: true);
    expect(container.read(localProvider), isFalse);
    expect(settings.get(localKey), isFalse);
    expect(settings.get(protectKey), isTrue);

    // 与云同步刷新相同，失效后从存储重新读取两个不同的值。
    restored.invalidate(localProvider);
    restored.invalidate(protectProvider);
    expect(restored.read(localProvider), isFalse);
    expect(restored.read(protectProvider), isTrue);

    await toggleSetting(tester, protect, checked: true);
    expect(container.read(protectProvider), isFalse);
    expect(settings.get(protectKey), isFalse);
    expect(settings.get(localKey), isFalse);
  });
}

final _noopCommands = PromptInputCommands(
  setNegativeMode: (_) {},
  updatePrompt: (_) {},
  updateNegativePrompt: (_) {},
  importComfyuiPrompt: (_, _, _) {},
  clearPrompt: () {},
  clearNegativePrompt: () {},
  generateRandomPrompt: () async {},
  openAssistantSettings: () {},
  showMobileCharacterManager: () async {},
  toggleMaximize: () {},
);
