import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';

import '../../../../core/utils/prompt_regex_replacer.dart';
import '../../../../data/models/prompt_assistant/prompt_assistant_models.dart';
import '../../../../presentation/utils/text_selection_utils.dart';
import '../../../prompt_assistant/providers/prompt_assistant_history_provider.dart';
import '../../../prompt_assistant/providers/prompt_assistant_state_provider.dart';
import '../../../prompt_assistant/services/prompt_assistant_service.dart';
import '../../../providers/fixed_tags_provider.dart';
import '../../../providers/prompt_regex_rules_provider.dart';
import '../../common/app_toast.dart';
import '../prompt_blur_formatting.dart';
import 'unified_prompt_config.dart';

bool promptHasComposingText(TextEditingValue value) =>
    value.composing.isValid && !value.composing.isCollapsed;

/// 启动快捷键助手。返回的取消函数只持有本次请求和原会话，不再读取组件的 ref。
VoidCallback? runUnifiedPromptAssistantAction({
  required BuildContext context,
  required WidgetRef ref,
  required bool Function() isCurrentOperation,
  required VoidCallback onFinished,
  required TextEditingController effectiveController,
  required String sessionId,
  required bool tagMode,
  required AssistantTaskType taskType,
}) {
  if (!isCurrentOperation()) return null;
  final l10n = context.l10n;
  final beforeText = effectiveController.text;
  final text = ref.read(fixedTagsNotifierProvider).stripFromPrompt(beforeText).trim();
  if (text.isEmpty) {
    AppToast.warning(context, l10n.promptAssistant_needPrompt);
    return null;
  }

  final history = ref.read(promptAssistantHistoryProvider.notifier);
  final stateNotifier = ref.read(promptAssistantStateProvider.notifier);
  final service = ref.read(promptAssistantServiceProvider);
  final label = taskType == AssistantTaskType.llm
      ? l10n.promptAssistant_optimizeProcessing
      : l10n.promptAssistant_translateProcessing;
  final buffer = StringBuffer();
  var active = true;
  stateNotifier.startProcessing(sessionId, label);

  bool ownsRequest() {
    if (!stateNotifier.isMounted) return false;
    final state = stateNotifier.getState(sessionId);
    return state.processing && state.action == label;
  }

  bool canWrite() =>
      context.mounted &&
      isCurrentOperation() &&
      effectiveController.text == beforeText &&
      !promptHasComposingText(effectiveController.value);

  void fail(Object error) {
    if (!active) return;
    active = false;
    onFinished();
    if (!ownsRequest()) return;
    if (!canWrite()) {
      stateNotifier.finishProcessing(sessionId);
      return;
    }
    stateNotifier.setError(sessionId, error.toString());
    AppToast.error(context, l10n.promptAssistant_requestFailed(error));
  }

  void finish() {
    if (!active) return;
    active = false;
    onFinished();
    if (!ownsRequest()) return;
    stateNotifier.finishProcessing(sessionId);
    if (!canWrite()) return;
    final afterText = buffer.toString();
    if (afterText.trim().isEmpty || afterText == beforeText) return;
    effectiveController.value = TextEditingValue(
      text: afterText,
      selection: TextSelection.collapsed(offset: afterText.length),
    );
    if (!context.mounted || effectiveController.text != afterText) return;
    history.push(sessionId, beforeText);
    history.recordExternalChange(sessionId, before: beforeText, after: afterText);
    history.push(sessionId, afterText);
  }

  try {
    final stream = taskType == AssistantTaskType.llm
        ? service.optimizePrompt(text, sessionId: sessionId)
        : tagMode
        ? service.translateTagLabels(text, sessionId: sessionId)
        : service.translatePrompt(text, sessionId: sessionId);
    final sub = stream.listen(
      (chunk) {
        if (active && !chunk.done) buffer.write(chunk.delta);
      },
      onError: fail,
      onDone: finish,
      cancelOnError: true,
    );
    return () {
      if (!active) return;
      active = false;
      unawaited(sub.cancel());
      if (!ownsRequest()) return;
      final abandoned = stateNotifier.getState(sessionId);
      unawaited(service.cancelCurrentTask(sessionId: sessionId));
      // 切换控制器和卸载可能发生在 build 中；也不要结束随后启动的新请求。
      scheduleMicrotask(() {
        if (stateNotifier.isMounted &&
            identical(stateNotifier.getState(sessionId), abandoned)) {
          stateNotifier.finishProcessing(sessionId);
        }
      });
    };
  } catch (error) {
    fail(error);
    return null;
  }
}

/// 失焦时执行正则替换与提示词自动格式化。
void formatUnifiedPromptOnBlur({
  required BuildContext context,
  required WidgetRef ref,
  required bool Function() isMounted,
  required UnifiedPromptConfig config,
  required TextEditingController effectiveController,
}) {
  if (!config.enableRegexReplace &&
      !PromptBlurFormatting.enabled(
        sdSyntaxAutoConvert: config.enableSdSyntaxAutoConvert,
        autoFormat: config.enableAutoFormat,
        separateNumericWeightClosing: config.separateNumericWeightClosing,
      )) {
    return;
  }

  final originalValue = effectiveController.value;
  var text = originalValue.text;
  if (text.isEmpty) return;

  var changed = false;
  final messages = <String>[];

  // 正则替换（最先执行，规则匹配的是用户原样输入的文本）
  if (config.enableRegexReplace) {
    final rules = ref.read(promptRegexRulesProvider);
    final result = PromptRegexReplacer.apply(text, rules);
    if (result.changed) {
      text = result.text;
      changed = true;
      messages.add(
        context.l10n.prompt_regexReplaceApplied(result.appliedRules.length),
      );
    }
    if (isMounted() && result.invalidRules.isNotEmpty) {
      AppToast.warning(
        context,
        context.l10n.prompt_regexInvalidRules(
          result.invalidRules.map((rule) => rule.displayLabel).join(', '),
        ),
      );
    }
  }

  final formatted = PromptBlurFormatting.apply(
    text,
    context.l10n,
    sdSyntaxAutoConvert: config.enableSdSyntaxAutoConvert,
    autoFormat: config.enableAutoFormat,
    separateNumericWeightClosing: config.separateNumericWeightClosing,
    replaceUnderscores: config.replaceUnderscores,
  );
  if (formatted.text != text) {
    text = formatted.text;
    changed = true;
    messages.addAll(formatted.messages);
  }

  if (changed) {
    final selection = TextSelectionUtils.preserveLineAndColumnSelection(
      oldText: originalValue.text,
      newText: text,
      selection: originalValue.selection,
    );
    effectiveController.value = originalValue.copyWith(
      text: text,
      selection: selection,
      composing: TextRange.empty,
    );
    if (isMounted() && messages.isNotEmpty) {
      AppToast.info(context, messages.join(' + '));
    }
  }
}
