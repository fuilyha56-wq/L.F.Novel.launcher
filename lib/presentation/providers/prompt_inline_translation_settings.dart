import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/storage_keys.dart';
import '../../core/storage/local_storage_service.dart';

/// 文本编辑器的行间译文，独立于补全候选汉化和中译英设置。
final promptInlineTranslationSettingsProvider =
    NotifierProvider<PromptInlineTranslationSettings, bool>(
      PromptInlineTranslationSettings.new,
    );

class PromptInlineTranslationSettings extends Notifier<bool> {
  @override
  bool build() =>
      ref
          .watch(localStorageServiceProvider)
          .getSetting<bool>(StorageKeys.promptInlineTranslation) ??
      false;

  Future<void> toggle() => set(!state);

  Future<void> set(bool value) {
    state = value;
    return ref
        .read(localStorageServiceProvider)
        .setSetting(StorageKeys.promptInlineTranslation, value);
  }
}
