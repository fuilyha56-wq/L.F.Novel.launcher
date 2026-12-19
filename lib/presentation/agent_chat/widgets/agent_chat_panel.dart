import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../adaptive/keyboard_viewport.dart';
import '../../prompt_assistant/providers/prompt_assistant_config_provider.dart';
import '../../prompt_assistant/providers/web_access_provider.dart';
import '../../agent_settings/providers/agent_settings_provider.dart';
import '../../providers/generation/image_generation_selectors.dart';
import '../../providers/image_generation_provider.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../widgets/common/ink_host.dart';
import '../providers/agent_chat_notifier.dart';
import '../providers/agent_chat_surface_registry.dart';
import 'agent_chat_composer.dart';
import 'agent_chat_header.dart';
import 'agent_chat_messages.dart';
import 'agent_chat_panel_controller.dart';
import 'agent_chat_panel_coordinator.dart';
import 'agent_chat_panel_view_data.dart';
import 'agent_chat_reading_preferences.dart';
import 'agent_image_attachment.dart';
import 'agent_resource_drop_region.dart';
import 'agent_chat_status.dart';
import 'agent_chat_question_card.dart';

final _agentChatViewportStoreProvider = Provider<AgentChatViewportStore>(
  (ref) => AgentChatViewportStore(),
);

/// Stable shell for the AI chat workspace.
///
/// Ephemeral editing, focus, scrolling, image and preview resources live in
/// [AgentChatPanelController]. Provider-facing operations live in
/// [AgentChatPanelCoordinator], while child widgets receive immutable data and
/// typed commands only.
class AgentChatPanel extends ConsumerStatefulWidget {
  const AgentChatPanel({
    super.key,
    this.onClose,
    this.onOpenSettings,
    this.fullScreen = false,
    this.headerWrapper,
    this.onPopOut,
    this.onDock,
    this.focusRequest,
    this.backgroundColor,
  });

  final VoidCallback? onClose;
  final VoidCallback? onOpenSettings;
  final bool fullScreen;
  final Widget Function(Widget child)? headerWrapper;
  final VoidCallback? onPopOut;
  final VoidCallback? onDock;

  /// Moves keyboard focus to the composer when the host asks for it, even if
  /// the request was issued before this panel mounted.
  final AgentChatFocusRequest? focusRequest;

  /// Canvas behind the stacked layout; defaults to the page surface.
  final Color? backgroundColor;

  @override
  ConsumerState<AgentChatPanel> createState() => _AgentChatPanelState();
}

class _AgentChatPanelState extends ConsumerState<AgentChatPanel> {
  late final AgentChatPanelController _controller;
  late final AgentChatPanelCoordinator _coordinator;
  AgentChatNotifier? _commandOwner;
  late AgentChatPanelCommands _commands;

  @override
  void initState() {
    super.initState();
    final initialState = ref.read(agentChatNotifierProvider);
    _controller = AgentChatPanelController(
      viewportStore: ref.read(_agentChatViewportStoreProvider),
      initialSessionId: initialState.activeSessionId,
    )..addListener(_refresh);
    _controller.syncComposerText(initialState.composerText);
    _controller.inputController.addListener(_syncComposerDraft);
    _coordinator = AgentChatPanelCoordinator(
      ref: ref,
      controller: _controller,
      isMounted: () => mounted,
      isImageDraftCurrent: _isImageDraftCurrent,
    );
    widget.focusRequest?.addListener(_scheduleRequestedFocus);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        ref.read(agentChatNotifierProvider.notifier).ensureInitialized(),
      );
      _applyRequestedFocus();
    });
  }

  @override
  void didUpdateWidget(AgentChatPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusRequest != widget.focusRequest) {
      oldWidget.focusRequest?.removeListener(_scheduleRequestedFocus);
      widget.focusRequest?.addListener(_scheduleRequestedFocus);
      _scheduleRequestedFocus();
    }
  }

  AgentImageOwner? _owner;
  List<PendingAgentChatImage> _seenImages = const [];

  bool _isImageDraftCurrent() =>
      mounted &&
      (_seenImages.isEmpty || _owner?.isCurrent == true) &&
      _owner == ref.read(agentImageOwnerProvider) &&
      identical(_seenImages, ref.read(agentImageDraftProvider));

  void _refresh() {
    if (!mounted) return;
    final images = _controller.pendingImages;
    if (!identical(images, _seenImages) && _isImageDraftCurrent()) {
      final chat = ref.read(agentChatNotifierProvider);
      if (!chat.sessionTransitioning &&
          chat.activeSessionId == _controller.draftSessionId) {
        _seenImages = images;
        ref.read(agentImageDraftProvider.notifier).replace(images);
      }
    }
    setState(() {});
  }

  void _syncComposerDraft() {
    final live = ref.read(agentChatNotifierProvider);
    if (live.sessionTransitioning ||
        live.activeSessionId != _controller.draftSessionId ||
        !_isImageDraftCurrent()) {
      return;
    }
    ref
        .read(agentChatNotifierProvider.notifier)
        .setComposerText(_controller.inputController.text);
  }

  // Hosts request focus in the frame that reveals them; waiting for layout
  // lets focus land on a composer that is already visible.
  void _scheduleRequestedFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _applyRequestedFocus());
  }

  void _applyRequestedFocus() {
    if (!mounted || widget.focusRequest?.consume() != true) return;
    _controller.inputFocus.requestFocus();
  }

  @override
  void dispose() {
    widget.focusRequest?.removeListener(_scheduleRequestedFocus);
    _controller.removeListener(_refresh);
    _controller.inputController.removeListener(_syncComposerDraft);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(
      agentChatNotifierProvider.select((state) => state.composerText),
      (_, next) => _controller.syncComposerText(next),
    );
    final config = ref.watch(promptAssistantConfigProvider);
    final agentSettings = ref.watch(agentSettingsProvider);
    final webAccess = ref.watch(webAccessConfigProvider);
    final currentCanvasId = ref.watch(
      imageGenerationNotifierProvider.select(selectCurrentCanvasImageId),
    );
    final currentCanvasReference = currentCanvasId == null
        ? null
        : AgentChatResourceReference(
            kind: AgentChatResourceKind.generatedImage,
            source: 'generation_history',
            resourceId: currentCanvasId,
          );
    final owner = ref.watch(agentImageOwnerProvider);
    final ownerChanged = _owner != null && _owner != owner;
    _owner = owner;
    _seenImages = ref.watch(agentImageDraftProvider);
    ref.watch(
      agentChatNotifierProvider.select(_selectPanelStateWithoutComposerText),
    );
    final state = ref.read(agentChatNotifierProvider);
    _controller
      ..attachOverlayContext(context)
      ..observe(state)
      ..syncImageDraft(_seenImages, ownerChanged: ownerChanged)
      ..syncComposerText(state.composerText);
    _coordinator.currentCanvasReference = currentCanvasReference;
    final notifier = ref.watch(agentChatNotifierProvider.notifier);
    if (!identical(_commandOwner, notifier)) {
      _commandOwner = notifier;
      _commands = _coordinator.commands(context);
      _messageInputs = null;
    }
    final commands = _commands;

    return AgentChatReadingPreferences(
      config: agentSettings.settings.chat,
      desktop: switch (Theme.of(context).platform) {
        TargetPlatform.windows ||
        TargetPlatform.macOS ||
        TargetPlatform.linux => true,
        _ => false,
      },
      child: SafeArea(
        child: AgentResourceDropRegion(
          onDrop: commands.addPendingResource,
          onDropImages: commands.attachImageFiles,
          enabled: state.initialized && !state.sessionTransitioning,
          isCurrentSession: () {
            if (!mounted) return false;
            final live = ref.read(agentChatNotifierProvider);
            return !live.sessionTransitioning &&
                live.activeSessionId == state.activeSessionId;
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              final keyboardVisible = KeyboardVisibilityScope.of(context);
              final viewData = AgentChatPanelViewData(
                state: state,
                config: config,
                agentSettings: agentSettings,
                webAccess: webAccess,
                fullScreen: widget.fullScreen,
                compactHeight: constraints.maxHeight <= 520 || keyboardVisible,
                width: constraints.maxWidth,
                height: constraints.maxHeight,
                onClose: widget.onClose,
                onOpenSettings: widget.onOpenSettings,
                headerWrapper: widget.headerWrapper,
                onPopOut: widget.onPopOut,
                onDock: widget.onDock,
                currentCanvasReference: currentCanvasReference,
              );
              // Never switch element hierarchies on IME height changes: the
              // composer must keep focus and the transcript its scroll state.
              final mobile = widget.fullScreen || constraints.maxWidth < 600;
              final panel = _AgentChatLayout(
                viewData: viewData,
                commands: commands,
                controller: _controller,
                mobile: mobile,
                messages: _transcript(viewData),
              );
              if (!mobile) return panel;
              return ColoredBox(
                key: const ValueKey('agent-chat-mobile-viewport'),
                color:
                    widget.backgroundColor ??
                    Theme.of(context).colorScheme.surface,
                child: InkHost(child: panel),
              );
            },
          ),
        ),
      ),
    );
  }

  Record? _messageInputs;
  late AgentChatMessages _messages;

  // Reuse the widget (not its render size). The viewport still gets every
  // constraint change, but typing and IME frames need not regroup all turns.
  AgentChatMessages _transcript(AgentChatPanelViewData view) {
    final state = view.state;
    final setup = view.isEmpty && !state.routeReady;
    final inputs = (
      view.width,
      setup && view.compactHeight,
      setup ? view.onOpenSettings : null,
      state.activeSessionId,
      state.initialized,
      state.sessionContentLoading,
      state.routeReady,
      state.sessionTransitioning,
      state.status,
      state.compacting,
      state.messages,
      state.turns,
      state.streamingMessage,
      state.activities,
      state.queuedMessages.isEmpty,
      state.pendingResources.isEmpty,
      state.hasEarlierTurns,
      state.historyLoading,
      state.prependAnchorEntryId,
      _controller.showJumpToLatest,
      _controller.hoveredUserMessageIndex,
      _controller.focusedUserMessageIndex,
      _controller.editingUserMessageEntryId,
    );
    if (inputs != _messageInputs) {
      _messageInputs = inputs;
      _messages = AgentChatMessages(
        viewData: view,
        commands: _commands,
        controller: _controller,
      );
    }
    return _messages;
  }
}

class _AgentChatLayout extends StatelessWidget {
  const _AgentChatLayout({
    required this.viewData,
    required this.commands,
    required this.controller,
    required this.mobile,
    required this.messages,
  });

  final AgentChatPanelViewData viewData;
  final AgentChatPanelCommands commands;
  final AgentChatPanelController controller;
  final bool mobile;
  final Widget messages;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      AgentChatHeader(viewData: viewData, commands: commands),
      Expanded(child: LayoutBuilder(builder: _body)),
    ],
  );

  Widget _body(BuildContext context, BoxConstraints constraints) {
    final state = viewData.state;
    final hasStatus =
        state.retryStatus != null ||
        state.error.isNotEmpty ||
        state.compacting ||
        state.approvalRequest != null;
    final statusFraction = viewData.compactHeight
        ? 0.24
        : mobile
        ? 0.38
        : 0.42;
    final statusHeight = (constraints.maxHeight * statusFraction).clamp(
      0.0,
      mobile ? 280.0 : 360.0,
    );
    final composerHeight = constraints.maxHeight * 0.82;
    return Column(
      children: [
        Expanded(child: messages),
        _AgentChatStatusViewport(
          key: mobile
              ? const ValueKey('agent-chat-mobile-status-viewport')
              : null,
          maxHeight: statusHeight,
          viewData: viewData,
          commands: commands,
        ),
        if (state.questionRequest case final request?)
          Expanded(
            flex: 2,
            child: Align(
              alignment: Alignment.bottomCenter,
              child: AgentChatQuestionCard(request: request),
            ),
          )
        else if (state.routeReady)
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: hasStatus
                  ? composerHeight.clamp(
                      0.0,
                      constraints.maxHeight - statusHeight,
                    )
                  : composerHeight,
            ),
            child: AgentChatComposer(
              viewData: viewData,
              commands: commands,
              controller: controller,
            ),
          ),
      ],
    );
  }
}

class _AgentChatStatusViewport extends StatelessWidget {
  const _AgentChatStatusViewport({
    super.key,
    required this.maxHeight,
    required this.viewData,
    required this.commands,
  });

  final double maxHeight;
  final AgentChatPanelViewData viewData;
  final AgentChatPanelCommands commands;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: maxHeight),
    child: SingleChildScrollView(
      primary: false,
      child: AgentChatStatus(viewData: viewData, commands: commands),
    ),
  );
}

/// Watches every [AgentChatState] field except [AgentChatState.composerText],
/// which is synchronized imperatively via `ref.listen` so typing never rebuilds
/// the panel shell, header, transcript, or composer chrome.
Object _selectPanelStateWithoutComposerText(AgentChatState state) => (
  (
    state.initialized,
    state.status,
    state.messages,
    state.streamingMessage,
    state.activities,
    state.queuedMessages,
    state.workPhase,
    state.sessions,
    state.activeSessionId,
    state.skills,
    state.routeLabel,
  ),
  (
    state.routeReady,
    state.routeError,
    state.error,
    state.errorRetryAttempts,
    state.retryStatus,
    state.compacting,
    state.sessionTransitioning,
    state.sessionContentLoading,
    state.approvalRequest,
    state.questionRequest,
    state.totalUsage,
  ),
  (
    state.lastRequestUsage,
    state.contextUsage,
    state.thinkingLevel,
    state.availableThinkingLevels,
    state.pendingResources,
    state.unavailableResourceKeys,
    state.turns,
    state.hasEarlierTurns,
    state.historyLoading,
    state.historyCursor,
    state.prependAnchorEntryId,
  ),
);
