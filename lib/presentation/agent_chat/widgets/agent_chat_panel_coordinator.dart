import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/resources/agent_chat_resource_reference_codec.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../../core/platform/image_file_picker.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../core/utils/token_count_format.dart';
import '../../../data/models/prompt_assistant/prompt_assistant_models.dart';
import 'package:nai_launcher/presentation/providers/layout_state_provider.dart';

import '../../agent_settings/providers/agent_settings_provider.dart';
import '../../agent_settings/widgets/agent_permission_mode_confirmation.dart';
import '../../utils/clipboard_image.dart';
import '../../utils/dropped_file_reader.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/themed_confirm_dialog.dart';
import '../../widgets/common/themed_input_dialog.dart';
import '../models/agent_chat_compaction_outcome.dart';
import '../models/agent_chat_prompt_envelope.dart';
import '../models/agent_chat_slash_command.dart';
import '../providers/agent_chat_notifier.dart';
import '../services/agent_chat_inline_image_policy.dart';
import '../services/agent_chat_session_controller.dart';
import 'agent_chat_panel_controller.dart';
import 'agent_chat_panel_view_data.dart';
import 'agent_chat_resource_widgets.dart';

/// Translates typed UI commands into notifier, session, model, permission and
/// attachment operations. Widgets never reach into Riverpod or panel State.
class AgentChatPanelCoordinator {
  AgentChatPanelCoordinator({
    required WidgetRef ref,
    required AgentChatPanelController controller,
    required bool Function() isMounted,
  }) : _ref = ref,
       _controller = controller,
       _isMounted = isMounted;

  final WidgetRef _ref;
  final AgentChatPanelController _controller;
  final bool Function() _isMounted;

  AgentChatResourceReference? _currentCanvasReference;
  bool _clipboardPasteInFlight = false;

  set currentCanvasReference(AgentChatResourceReference? reference) =>
      _currentCanvasReference = reference;

  /// 回调在触发时才取会话状态与画布引用，命令集因此可以建一次复用。
  AgentChatPanelCommands commands(BuildContext context) {
    return AgentChatPanelCommands(
      collapse: () => _ref
          .read(layoutStateNotifierProvider.notifier)
          .setRightPanelExpanded(false),
      loadEarlierHistory: () =>
          _ref.read(agentChatNotifierProvider.notifier).loadEarlierHistory(),
      newSession: () => _notifier.newSession(),
      selectSession: (sessionId) => _notifier.switchSession(sessionId),
      renameSession: (sessionId) => _renameSession(context, sessionId),
      deleteSession: (sessionId) => _deleteSession(context, sessionId),
      moreAction: (action) => _handleMoreAction(
        context,
        _ref.read(agentChatNotifierProvider),
        action,
      ),
      selectModel: (providerId, model) =>
          _notifier.selectChatModel(providerId, model),
      selectThinkingLevel: _notifier.setThinkingLevel,
      selectPermissionMode: (mode) => _selectPermissionMode(context, mode),
      setWebAccessEnabled: (enabled) => _ref
          .read(agentSettingsProvider.notifier)
          .setWebAccessEnabled(enabled),
      pickImages: () => _pickImages(context),
      pasteClipboardImage: () => _pasteClipboardImage(context),
      attachImageFiles: (files) => _attachImageFiles(context, files),
      attachCurrentCanvas: () =>
          _attachCurrentCanvas(context, _currentCanvasReference),
      openReferenceGallery: () => AgentChatResourcePicker.showReferenceGallery(
        context: context,
        ref: _ref,
        onSelected: _resourceSelection(),
      ),
      openResourceLibrary: () => AgentChatResourcePicker.showResourceLibrary(
        context: context,
        ref: _ref,
        onSelected: _resourceSelection(),
      ),
      resolveResourcePreview: _notifier.resolveResourcePreview,
      send: () => _send(context),
      sendFollowUp: () => _send(context, followUp: true),
      stop: _notifier.abort,
      dismissError: _notifier.dismissError,
      retryLastMessage: _retryLastMessage,
      resolveApproval: (request, approved) {
        if (!_isMounted()) return false;
        final state = _ref.read(agentChatNotifierProvider);
        if (state.sessionTransitioning ||
            !identical(state.approvalRequest, request)) {
          return false;
        }
        return _notifier.resolveToolApproval(request.toolCallId, approved);
      },
      useSuggestion: _controller.setSuggestion,
      copyUserMessage: (message) => _copyUserMessage(context, message),
      editUserMessage: (message, messageIndex) => _editUserMessage(
        _ref.read(agentChatNotifierProvider),
        message,
        messageIndex,
      ),
      cancelUserMessageEdit: _cancelUserMessageEdit,
      copyAssistantMessage: (message) =>
          _copyAssistantMessage(context, message),
      editQueuedMessage: _editQueuedMessage,
      removeQueuedMessage: (message) async {
        await _notifier.removeQueuedMessage(message);
      },
      clearQueuedMessages: _notifier.clearQueuedMessages,
      addPendingResource: _notifier.addPendingResource,
      removePendingResource: _notifier.removePendingResource,
    );
  }

  AgentChatNotifier get _notifier =>
      _ref.read(agentChatNotifierProvider.notifier);

  // A provider change can precede the panel's next build (or a hidden panel
  // may not rebuild). Both the displayed draft and the live session must match.
  bool _currentSession(String session) {
    if (!_isMounted() || session != _controller.draftSessionId) return false;
    final current = _ref.read(agentChatNotifierProvider);
    return !current.sessionTransitioning && current.activeSessionId == session;
  }

  Future<void> Function(AgentChatResourceReference) _resourceSelection() {
    final session = _controller.draftSessionId;
    final revision = _controller.draftRevision;
    return (reference) async {
      if (_currentSession(session) && revision == _controller.draftRevision) {
        await _notifier.addPendingResource(reference);
      }
    };
  }

  Object? _sending;

  Future<void> _send(BuildContext context, {bool followUp = false}) async {
    if (_sending != null) return;
    final ticket = _sending = Object();
    void release() {
      if (identical(_sending, ticket)) _sending = null;
    }

    try {
      await _dispatch(context, followUp, release);
    } finally {
      release();
    }
  }

  Future<void> _dispatch(
    BuildContext context,
    bool followUp,
    VoidCallback release,
  ) async {
    // 菜单被 Esc 关掉后直接回车的兜底：整条输入就是一个会话命令时执行它，
    // 而不是把 `/new` 当普通消息发出去。
    final session = _controller.draftSessionId;
    if (!_currentSession(session)) return;
    final sessionAction = _controller.pendingImages.isEmpty
        ? resolveSessionCommand(_controller.inputController.text.trim())
        : null;
    if (sessionAction != null) {
      await _notifier.clearComposerText();
      if (!_currentSession(session) ||
          !context.mounted ||
          _ref.read(agentChatNotifierProvider).composerText.isNotEmpty) {
        return;
      }
      await _handleMoreAction(
        context,
        _ref.read(agentChatNotifierProvider),
        sessionAction,
      );
      return;
    }
    final state = _ref.read(agentChatNotifierProvider);
    final revision = _controller.draftRevision;
    final text = _controller.inputController.text.trim();
    final images = _controller.pendingImages;
    bool sameDraft() =>
        _isMounted() &&
        context.mounted &&
        _controller.draftRevision == revision &&
        _ref.read(agentChatNotifierProvider).activeSessionId ==
            state.activeSessionId;
    bool canDispatch() =>
        sameDraft() &&
        listEquals(
          state.pendingResources,
          _ref.read(agentChatNotifierProvider).pendingResources,
        ) &&
        !_ref.read(agentChatNotifierProvider).sessionTransitioning;
    final canSend = await _notifier.validatePendingResourcesForSend();
    if (!context.mounted || !canDispatch()) return;
    if (!canSend) {
      AppToast.error(context, context.l10n.agentChat_resourceUnavailable);
      return;
    }
    final List<UserContent> content;
    try {
      content = images.isEmpty
          ? _controller.buildInlineUserContent(text, images)
          : await _controller.prepareInlineUserContent(
              text,
              images,
              isCurrent: canDispatch,
            );
    } on Object {
      if (context.mounted && sameDraft()) {
        AppToast.error(context, context.l10n.lfnAgentPrepareFailed);
      }
      return;
    }
    if (!context.mounted || !canDispatch()) return;
    if (content.isEmpty) {
      if (context.mounted) {
        AppToast.info(context, context.l10n.agentChat_sendEmptyHint);
      }
      return;
    }
    final entryId = _controller.editingUserMessageEntryId;
    AgentChatRewindCheckpoint? checkpoint;
    if (entryId != null && entryId == _notifier.lastVisibleUserEntry?.id) {
      if (await _notifier.prepareEditedSend() && canDispatch()) {
        checkpoint = await _notifier.beginEditedMessageRewind(entryId);
      }
      if (!_isMounted()) return;
      if (checkpoint == null && entryId == _notifier.lastVisibleUserEntry?.id) {
        return;
      }
    }
    if (!canDispatch()) {
      if (checkpoint != null &&
          _isMounted() &&
          _ref.read(agentChatNotifierProvider).activeSessionId ==
              state.activeSessionId) {
        await _notifier.restoreEditedMessageRewind(checkpoint);
      }
      return;
    }
    if (checkpoint == null) _controller.finishEditingUserMessage();
    _controller.followLatest();
    var accepted = false;
    final sent = await _notifier.sendContent(
      content,
      followUp: followUp,
      onAccepted: () async {
        accepted = true;
        release(); // Permit another queued prompt before this run finishes.
        if (!sameDraft()) return;
        _controller.finishEditingUserMessage();
        _controller.takePendingImages();
        _controller.inputFocus.requestFocus();
        await _notifier.clearComposerText();
      },
    );
    if (!_isMounted() ||
        _ref.read(agentChatNotifierProvider).activeSessionId !=
            state.activeSessionId) {
      return;
    }
    if (!accepted && !sent && checkpoint != null) {
      await _notifier.restoreEditedMessageRewind(checkpoint);
      if (sameDraft()) _controller.restoreDraft(text, images);
    }
  }

  Future<void> _pickImages(BuildContext context) async {
    final session = _controller.draftSessionId;
    final revision = _controller.draftRevision;
    final focus = FocusManager.instance.primaryFocus;
    final result = await pickImageFiles(allowMultiple: true);
    if (result == null || !_isMounted() || !context.mounted) return;
    final files = <DroppedFileData>[];
    var budget =
        AgentChatInlineImagePolicy.maxDraftBytes -
        _controller.pendingImageBytes;
    for (final file in result.files) {
      if (!_currentSession(session) ||
          !context.mounted ||
          revision != _controller.draftRevision) {
        return;
      }
      if (file.size > AgentChatInlineImagePolicy.maxBytes) {
        _showImageRejection(
          context,
          file.name,
          AgentChatInlineImageRejection.tooLarge,
        );
        continue;
      }
      if (file.size > budget) {
        AppToast.error(
          context,
          '${file.name}: ${context.l10n.lfnAgentDraftLimit}',
        );
        continue;
      }
      Uint8List? bytes;
      try {
        bytes = await _readImageBytes(file, budget);
      } on FileSystemException {
        bytes = null;
      }
      if (!_currentSession(session) ||
          !context.mounted ||
          revision != _controller.draftRevision) {
        return;
      }
      if (bytes == null) {
        AppToast.error(
          context,
          '${file.name}: ${context.l10n.agentChat_resourceUnavailable}',
        );
        continue;
      }
      if (bytes.length > budget) {
        AppToast.error(
          context,
          '${file.name}: ${context.l10n.lfnAgentDraftLimit}',
        );
        continue;
      }
      if (AgentChatInlineImagePolicy.check(bytes)
          case AgentChatInlineImageRejected(:final reason)) {
        _showImageRejection(context, file.name, reason);
        continue;
      }
      budget -= bytes.length;
      files.add(DroppedFileData(fileName: file.name, bytes: bytes));
    }
    if (!context.mounted) return;
    _admitImages(
      context,
      files,
      revision: revision,
      requestFocus:
          focus == FocusManager.instance.primaryFocus ||
          FocusManager.instance.primaryFocus == null,
    );
  }

  /// 剪贴板没有可附加的图片时返回 false，由输入框继续执行文本粘贴。
  Future<bool> _pasteClipboardImage(BuildContext context) async {
    if (_clipboardPasteInFlight ||
        !_currentSession(_controller.draftSessionId)) {
      return true;
    }
    _clipboardPasteInFlight = true;
    final session = _controller.draftSessionId;
    final revision = _controller.draftRevision;
    final focus = FocusManager.instance.primaryFocus;
    try {
      final file = await _ref.read(clipboardFileReaderProvider)(
        logTag: 'AgentChatPaste',
        priority: ClipboardContentPriority.text,
      );
      // Swallow a stale paste even for text; falling back would paste into
      // the new conversation's focused editor.
      if (!_currentSession(session) ||
          !context.mounted ||
          revision != _controller.draftRevision) {
        return true;
      }
      if (file == null) return false;
      _admitImages(
        context,
        [file],
        revision: revision,
        requestFocus: focus == FocusManager.instance.primaryFocus,
      );
      return true;
    } finally {
      _clipboardPasteInFlight = false;
    }
  }

  Future<void> _attachImageFiles(
    BuildContext context,
    List<DroppedFileData> files,
  ) async {
    if (!_currentSession(_controller.draftSessionId) || !context.mounted) {
      return;
    }
    _admitImages(context, files);
  }

  void _admitImages(
    BuildContext context,
    Iterable<DroppedFileData> files, {
    int? revision,
    bool requestFocus = true,
  }) {
    if (revision != null && revision != _controller.draftRevision) return;
    final admitted = <PendingAgentChatImage>[];
    var budget =
        AgentChatInlineImagePolicy.maxDraftBytes -
        _controller.pendingImageBytes;
    for (final file in files) {
      switch (AgentChatInlineImagePolicy.check(file.bytes)) {
        case AgentChatInlineImageAccepted(:final mimeType):
          if (file.bytes.length > budget) {
            AppToast.error(
              context,
              '${file.fileName}: ${context.l10n.lfnAgentDraftLimit}',
            );
            continue;
          }
          budget -= file.bytes.length;
          admitted.add(
            PendingAgentChatImage(
              name: file.fileName,
              bytes: file.bytes,
              mimeType: mimeType,
            ),
          );
        case AgentChatInlineImageRejected(:final reason):
          _showImageRejection(context, file.fileName, reason);
      }
    }
    if (admitted.isEmpty) return;
    _controller.addPendingImages(admitted, capturedRevision: revision);
    if (requestFocus) _controller.inputFocus.requestFocus();
  }

  void _showImageRejection(
    BuildContext context,
    String fileName,
    AgentChatInlineImageRejection reason,
  ) {
    final l10n = context.l10n;
    AppToast.error(context, switch (reason) {
      AgentChatInlineImageRejection.tooLarge => l10n.agentChat_imageTooLarge(
        fileName,
        AgentChatInlineImagePolicy.maxMegabytes,
      ),
      AgentChatInlineImageRejection.unsupportedFormat =>
        l10n.agentChat_unsupportedImageFormat(fileName),
    });
  }

  Future<void> _attachCurrentCanvas(
    BuildContext context,
    AgentChatResourceReference? reference,
  ) async {
    if (reference == null) return;
    final session = _controller.draftSessionId;
    final revision = _controller.draftRevision;
    bool current() =>
        _currentSession(session) &&
        _controller.draftRevision == revision &&
        _currentCanvasReference == reference;
    if (!current()) return;
    final unavailableMessage = context.l10n.agentChat_resourceUnavailable;
    final canvasLabel = context.l10n.agentChat_currentCanvas;
    try {
      if (!await _notifier
          .resolveResourcePreview(reference)
          .then((value) => value?.bytes?.isNotEmpty == true)) {
        throw StateError(unavailableMessage);
      }
      if (!current()) return;
      await _notifier.addPendingResource(
        AgentChatResourceReference(
          kind: reference.kind,
          source: reference.source,
          resourceId: reference.resourceId,
          display: {'name': canvasLabel},
        ),
      );
      if (current()) _controller.inputFocus.requestFocus();
    } on Object catch (error) {
      if (current() && context.mounted) {
        AppToast.error(
          context,
          context.l10n.agentChat_addResourceFailed('$error'),
        );
      }
    }
  }

  Future<void> _copyUserMessage(
    BuildContext context,
    UserMessage message,
  ) async {
    await Clipboard.setData(
      ClipboardData(text: _editableTextForUserMessage(message)),
    );
    if (_isMounted() && context.mounted) {
      AppToast.info(context, context.l10n.common_copied);
    }
  }

  Future<void> _editUserMessage(
    AgentChatState state,
    Message sourceMessage,
    int messageIndex,
  ) async {
    final lastUserIndex = state.messages.lastIndexWhere(isVisualUserMessage);
    final safe =
        state.status != AgentChatRunStatus.running &&
        !state.sessionTransitioning &&
        state.queuedMessages.isEmpty &&
        state.pendingResources.isEmpty &&
        messageIndex == lastUserIndex;
    if (!safe) return;
    final entry = _notifier.lastVisibleUserEntry;
    if (entry == null || !identical(entry.message, sourceMessage)) return;
    final UserMessage message;
    final references = <AgentChatResourceReference>[];
    final envelope = asAgentPromptEnvelope(sourceMessage);
    if (sourceMessage is UserMessage) {
      message = sourceMessage;
    } else if (envelope != null) {
      message = visibleUserMessage(sourceMessage)!;
      final details = envelope.details;
      final encoded = details is Map ? details['references'] : null;
      if (encoded is List) {
        for (final value in encoded) {
          if (value is Map) {
            references.add(
              AgentChatResourceReferenceCodec.decodeJsonMap(
                Map<String, dynamic>.from(value),
              ),
            );
          }
        }
      }
    } else {
      return;
    }
    final revision = _controller.draftRevision;
    bool current() {
      if (!_isMounted() || revision != _controller.draftRevision) return false;
      final latest = _ref.read(agentChatNotifierProvider);
      return latest.activeSessionId == state.activeSessionId &&
          !latest.sessionTransitioning &&
          latest.status != AgentChatRunStatus.running &&
          latest.queuedMessages.isEmpty &&
          _notifier.lastVisibleUserEntry?.id == entry.id;
    }

    final draft = await _draftForUserMessage(message);
    if (draft == null ||
        !current() ||
        _ref.read(agentChatNotifierProvider).pendingResources.isNotEmpty) {
      return;
    }
    for (final reference in references) {
      await _notifier.addPendingResource(reference);
      if (!current()) return;
    }
    await _notifier.validatePendingResourcesForSend();
    if (!current()) return;
    _controller.beginEditingUserMessage(entry.id, draft.text, draft.images);
    _controller.inputFocus.requestFocus();
  }

  void _cancelUserMessageEdit() {
    if (!_currentSession(_controller.draftSessionId)) return;
    _controller.cancelEditingUserMessage();
    unawaited(_notifier.clearPendingResources());
  }

  Future<void> _editQueuedMessage(AgentQueuedMessage queued) async {
    // A missing attachment or a superseded decode must not discard a queued turn.
    final userMessage = visibleUserMessage(queued.message);
    if (userMessage == null) return;
    final revision = _controller.draftRevision;
    final session = _controller.draftSessionId;
    bool current() =>
        _currentSession(session) && revision == _controller.draftRevision;
    if (!current()) return;
    final draft = await _draftForUserMessage(userMessage);
    if (draft == null || !current()) return;
    final removed = await _notifier.removeQueuedMessage(queued);
    if (removed == null || !current()) return;
    final envelope = asAgentPromptEnvelope(removed);
    if (envelope != null) {
      final details = envelope.details;
      final references = details is Map ? details['references'] : null;
      if (references is List) {
        for (final value in references) {
          if (!current()) return;
          if (value is Map) {
            await _notifier.addPendingResource(
              AgentChatResourceReferenceCodec.decodeJsonMap(
                Map<String, dynamic>.from(value),
              ),
            );
          }
        }
      }
    }
    if (!current()) return;
    _controller.restoreDraft(draft.text, draft.images);
    _controller.inputFocus.requestFocus();
  }

  Future<void> _copyAssistantMessage(
    BuildContext context,
    AssistantMessage message,
  ) async {
    await Clipboard.setData(ClipboardData(text: message.text));
    if (_isMounted() && context.mounted) {
      AppToast.info(context, context.l10n.common_copied);
    }
  }

  Future<void> _retryLastMessage() async {
    if (!_currentSession(_controller.draftSessionId)) return;
    _controller.followLatest();
    await _notifier.retryLastMessage();
  }

  Future<_AgentChatMessageDraft?> _draftForUserMessage(
    UserMessage message,
  ) async {
    final revision = _controller.draftRevision;
    final images = <PendingAgentChatImage>[];
    for (final block in message.content) {
      if (block is! UserImageContent) continue;
      final source = block.image.source;
      final bytes = await _controller.messageImages.resolve(source);
      if (!_isMounted() || revision != _controller.draftRevision) return null;
      final mimeType = source.mimeType;
      if (bytes == null || mimeType == null || mimeType.isEmpty) return null;
      final imageNumber = images.length + 1;
      final extension = switch (mimeType) {
        'image/jpeg' => 'jpg',
        'image/svg+xml' => 'svg',
        _ => mimeType.split('/').last,
      };
      images.add(
        PendingAgentChatImage(
          name: 'image$imageNumber.$extension',
          bytes: bytes,
          mimeType: mimeType,
        ),
      );
    }
    return _AgentChatMessageDraft(
      text: _editableTextForUserMessage(message),
      images: images,
    );
  }

  String _editableTextForUserMessage(UserMessage message) {
    final buffer = StringBuffer();
    var imageNumber = 0;
    for (final block in message.content) {
      if (block is UserTextContent) {
        buffer.write(block.text);
      } else if (block is UserImageContent) {
        imageNumber++;
        final current = buffer.toString();
        if (current.isNotEmpty && !RegExp(r'\s$').hasMatch(current)) {
          buffer.write(' ');
        }
        buffer.write('[image$imageNumber]');
      }
    }
    return buffer.toString();
  }

  Future<Uint8List?> _readImageBytes(PlatformFile file, int budget) async {
    if (file.bytes != null) return file.bytes;
    final path = file.path;
    if (path == null || path.isEmpty) return null;
    final handle = await File(path).open();
    try {
      final length = await handle.length();
      if (length < 1 ||
          length > budget ||
          length > AgentChatInlineImagePolicy.maxBytes) {
        return null;
      }
      final bytes = await handle.read(length);
      return bytes.length == length ? bytes : null;
    } finally {
      await handle.close();
    }
  }

  Future<void> _selectPermissionMode(
    BuildContext context,
    AgentPermissionMode mode,
  ) async {
    final confirmed = await confirmAgentPermissionModeChange(
      context: context,
      ref: _ref,
      from: _ref.read(agentSettingsProvider).settings.chat.permissionMode,
      to: mode,
    );
    if (!confirmed || !_isMounted()) return;
    await _notifier.setPermissionMode(mode);
  }

  Future<void> _renameSession(BuildContext context, String sessionId) async {
    final l10n = context.l10n;
    final summary = _ref
        .read(agentChatNotifierProvider)
        .sessions
        .where((session) => session.id == sessionId)
        .firstOrNull;
    final name = await ThemedInputDialog.show(
      context: context,
      title: l10n.common_rename,
      labelText: l10n.agentChat_renameHint,
      initialValue: summary == null || summary.name.isEmpty
          ? null
          : summary.name,
    );
    if (name == null || !_isMounted()) return;
    await _notifier.renameSession(sessionId, name);
  }

  Future<void> _deleteSession(BuildContext context, String sessionId) async {
    final l10n = context.l10n;
    final summary = _ref
        .read(agentChatNotifierProvider)
        .sessions
        .where((session) => session.id == sessionId)
        .firstOrNull;
    final confirmed = await ThemedConfirmDialog.showDelete(
      context: context,
      itemName: summary == null || summary.name.isEmpty
          ? l10n.agentChat_untitled
          : summary.name,
    );
    if (!confirmed || !_isMounted()) return;
    await _notifier.deleteSession(sessionId);
  }

  Future<void> _handleMoreAction(
    BuildContext context,
    AgentChatState state,
    AgentChatMoreAction action,
  ) async {
    switch (action) {
      case AgentChatMoreAction.newSession:
        await _notifier.newSession();
      case AgentChatMoreAction.rename:
        await _renameSession(context, state.activeSessionId);
      case AgentChatMoreAction.compact:
        final outcome = await _notifier.compactNow();
        if (!_isMounted() || !context.mounted) return;
        _reportCompaction(context, outcome);
      case AgentChatMoreAction.delete:
        await _deleteSession(context, state.activeSessionId);
    }
  }

  /// 压缩不改变可见记录，没有提示用户就无从判断这次点击是否生效。
  void _reportCompaction(
    BuildContext context,
    AgentChatCompactionOutcome outcome,
  ) {
    final l10n = context.l10n;
    switch (outcome) {
      case AgentChatCompactionDone(:final tokensBefore, :final tokensAfter):
        AppToast.info(
          context,
          l10n.agentChat_compactDone(
            formatTokenCount(tokensBefore),
            formatTokenCount(tokensAfter),
          ),
        );
      case AgentChatCompactionSkipped(:final reason):
        AppToast.info(context, switch (reason) {
          AgentChatCompactionSkipReason.busy => l10n.agentChat_compactBusy,
          AgentChatCompactionSkipReason.unavailable =>
            l10n.agentChat_compactUnavailable,
          AgentChatCompactionSkipReason.nothingToCompact =>
            l10n.agentChat_compactNotNeeded,
        });
      case AgentChatCompactionFailed(:final message):
        AppToast.error(context, l10n.agentChat_compactFailed(message));
      case AgentChatCompactionCancelled():
        break;
    }
  }
}

class _AgentChatMessageDraft {
  const _AgentChatMessageDraft({required this.text, required this.images});

  final String text;
  final List<PendingAgentChatImage> images;
}
