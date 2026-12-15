import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/auth_provider.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/image_card_action.dart';
import '../models/agent_chat_image_token_syntax.dart';
import '../providers/agent_chat_notifier.dart';
import '../services/agent_chat_inline_image_policy.dart';
import 'agent_chat_panel_controller.dart';

/// A provider rebuild is not a sign-in. Compare the legacy account ID and
/// the actual LFN session (a new instance for each login), not the wrapper.
/// Viewing an offline image must not initialize auth or start a chat.
final agentImageOwnerProvider = Provider<AgentImageOwner>((ref) {
  final hasAuth = ref.watch(authNotifierProvider.exists);
  final account = hasAuth
      ? ref.watch(authNotifierProvider.select((auth) => auth.accountId))
      : null;
  final session = hasAuth || ref.watch(lfnSessionProvider.exists)
      ? ref.watch(lfnSessionProvider)
      : null;
  return (accountId: account, session: session);
});

typedef AgentImageOwner = ({String? accountId, LfnSession? session});

extension AgentImageOwnerStatus on AgentImageOwner {
  bool get isCurrent => session?.isCurrent ?? true;
}

/// Shared by the dock, drawer and floating composer. Only the current draft
/// survives a presentation change. Image bytes never enter the draft store.
final agentImageDraftProvider =
    NotifierProvider<AgentImageDraft, List<PendingAgentChatImage>>(
      AgentImageDraft.new,
    );

class AgentImageDraft extends Notifier<List<PendingAgentChatImage>> {
  AgentImageOwner? _owner;
  String? _session;

  @override
  List<PendingAgentChatImage> build() {
    final owner = ref.watch(agentImageOwnerProvider);
    final session = ref.watch(
      agentChatNotifierProvider.select((chat) => chat.activeSessionId),
    );
    // A distinct snapshot also invalidates in-flight reads across A → B → A.
    final empty = List<PendingAgentChatImage>.unmodifiable(const []);
    if (_session == session && _owner != owner) {
      // Changing the owner invalidates the draft declaratively, including
      // while the panel is hidden. Only the old text tokens need a write.
      listenSelf((previous, next) {
        if (!identical(next, empty) || previous == null || previous.isEmpty) {
          return;
        }
        _clearTokens(previous.length, session, empty);
      });
    }
    _session = session;
    _owner = owner;
    return empty;
  }

  void _clearTokens(
    int count,
    String session,
    List<PendingAgentChatImage> empty,
  ) {
    final scope = ref;
    final text = scope.read(agentChatNotifierProvider).composerText;
    void clear() {
      if (!scope.mounted || !identical(state, empty)) return;
      final chat = scope.read(agentChatNotifierProvider);
      if (chat.activeSessionId != session ||
          chat.sessionTransitioning ||
          chat.composerText != text) {
        return;
      }
      var value = TextEditingValue(text: text);
      for (var number = count; number > 0; number--) {
        value = removeAgentChatImageToken(value, number);
      }
      scope
          .read(agentChatNotifierProvider.notifier)
          .setComposerText(value.text);
    }

    // A lazy read can rebuild the draft from within a widget's build method.
    final scheduler = SchedulerBinding.instance;
    if (scheduler.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      scheduler.addPostFrameCallback((_) => clear());
    } else {
      clear();
    }
  }

  void replace(List<PendingAgentChatImage> images) {
    state = images;
  }

  // The image was selected outside the composer. Append rather than replacing
  // its selection (which may be hidden, or even be the whole user's draft).
  void append(PendingAgentChatImage image) {
    final text = ref.read(agentChatNotifierProvider).composerText;
    final space = text.isNotEmpty && !RegExp(r'\s$').hasMatch(text) ? ' ' : '';
    state = List.unmodifiable([...state, image]);
    ref
        .read(agentChatNotifierProvider.notifier)
        .setComposerText('$text$space[image${state.length}] ');
  }
}

PendingAgentChatImage? admitAgentChatImage(
  BuildContext context, {
  required String name,
  required Uint8List bytes,
  required int budget,
}) {
  switch (AgentChatInlineImagePolicy.check(bytes)) {
    case AgentChatInlineImageRejected(:final reason):
      showAgentImageRejection(context, name, reason);
      return null;
    case AgentChatInlineImageAccepted(:final mimeType):
      if (bytes.length > budget) {
        AppToast.error(context, '$name: ${context.l10n.lfnAgentDraftLimit}');
        return null;
      }
      return PendingAgentChatImage(
        name: name,
        bytes: bytes,
        mimeType: mimeType,
      );
  }
}

void showAgentImageRejection(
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

/// Bind to the displayed original and its destination when building the menu.
/// This deliberately uses neither clipboard/share transforms nor the resource
/// reference carried by a drag (that reference may later become unavailable).
ImageCardAction agentImageAttachmentAction({
  required WidgetRef ref,
  required String fileName,
  required Future<Uint8List> Function() loadOriginal,
  required bool Function() isCurrent,
}) {
  final context = ref.context;
  final l10n = context.l10n;
  final owner = ref.watch(agentImageOwnerProvider);
  final destination = ref.watch(agentChatNotifierProvider.exists)
      ? ref.watch(agentChatNotifierProvider.select((s) => s.activeSessionId))
      : null;
  bool live() =>
      context.mounted &&
      isCurrent() &&
      owner.isCurrent &&
      owner == ref.read(agentImageOwnerProvider);

  Future<void> attach() async {
    if (!live()) return;
    try {
      if (destination == null && ref.read(agentChatNotifierProvider.exists)) {
        return;
      }
      final initial = ref.read(agentChatNotifierProvider);
      if (initial.sessionTransitioning ||
          (destination != null && initial.activeSessionId != destination)) {
        return;
      }
      if (!initial.initialized) {
        await ref.read(agentChatNotifierProvider.notifier).ensureInitialized();
        if (!live()) return;
      }
      final chat = ref.read(agentChatNotifierProvider);
      if (!chat.initialized ||
          chat.sessionTransitioning ||
          chat.activeSessionId.isEmpty ||
          (initial.activeSessionId.isNotEmpty &&
              initial.activeSessionId != chat.activeSessionId)) {
        return;
      }
      final draft = ref.read(agentImageDraftProvider);
      final bytes = await loadOriginal();
      if (!context.mounted || !live()) return;
      final current = ref.read(agentChatNotifierProvider);
      if (current.sessionTransitioning ||
          current.activeSessionId != chat.activeSessionId ||
          current.composerText != chat.composerText ||
          !identical(draft, ref.read(agentImageDraftProvider))) {
        return;
      }
      final used = draft.fold<int>(0, (n, image) => n + image.bytes.length);
      final image = admitAgentChatImage(
        context,
        name: p.basename(fileName),
        bytes: bytes,
        budget: AgentChatInlineImagePolicy.maxDraftBytes - used,
      );
      if (image == null) return;
      ref.read(agentImageDraftProvider.notifier).append(image);
      AppToast.success(context, l10n.agentChat_resourceAdded);
    } on Object {
      if (context.mounted && live()) {
        AppToast.error(context, l10n.agentChat_resourceUnavailable);
      }
    }
  }

  return ImageCardAction(
    id: ImageCardActionId.addToAgent,
    icon: Icons.smart_toy_outlined,
    label: l10n.lfnSendToAgent,
    invoke: attach,
  );
}
