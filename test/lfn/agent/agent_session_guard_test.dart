import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/agent/agent_types.dart';
import 'package:nai_launcher/core/agent/resources/agent_chat_resource_reference.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/agent_chat/providers/agent_chat_notifier.dart';
import 'package:nai_launcher/presentation/agent_chat/services/agent_resource_resolver.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_panel_controller.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_panel_coordinator.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_panel_view_data.dart';
import 'package:nai_launcher/presentation/utils/clipboard_image.dart';
import 'package:nai_launcher/presentation/utils/dropped_file_reader.dart';

class _Chat extends AgentChatNotifier {
  final preview = Completer<ResolvedAgentResource?>();
  final initialized = Completer<void>();
  int additions = 0, approvals = 0, validations = 0;

  @override
  AgentChatState build() =>
      const AgentChatState(initialized: true, activeSessionId: 'A');

  void changeSession() => state = state.copyWith(activeSessionId: 'B');
  void request(AgentToolApprovalRequest request) =>
      state = state.copyWith(approvalRequest: request);
  void attach(AgentChatResourceReference reference) =>
      state = state.copyWith(pendingResources: [reference]);

  @override
  Future<void> ensureInitialized() => initialized.future;

  @override
  Future<ResolvedAgentResource?> resolveResourcePreview(
    AgentChatResourceReference reference,
  ) => preview.future;

  @override
  Future<void> addPendingResource(AgentChatResourceReference reference) async {
    additions++;
  }

  @override
  bool resolveToolApproval(String toolCallId, bool approved) {
    approvals++;
    return true;
  }

  @override
  Future<bool> validatePendingResourcesForSend() async {
    validations++;
    return false;
  }
}

final _image = AgentChatResourceReference(
  kind: AgentChatResourceKind.generatedImage,
  source: 'generation_history',
  resourceId: 'image-A',
);

void main() {
  for (final changeSession in [true, false]) {
    test(
      'dispatch rejects a changed ${changeSession ? 'session' : 'resource draft'} during initialization',
      () async {
        final chat = _Chat();
        final container = ProviderContainer(
          overrides: [agentChatNotifierProvider.overrideWith(() => chat)],
        );
        addTearDown(container.dispose);
        final sent = container
            .read(agentChatNotifierProvider.notifier)
            .sendContent(const [UserTextContent('draft A')]);
        if (changeSession) {
          chat.changeSession();
        } else {
          chat.attach(_image);
        }
        chat.initialized.complete();
        expect(await sent, isFalse);
        expect(chat.validations, 0);
      },
    );
  }

  testWidgets(
    'delayed image, text fallback and approval callbacks require the live session and request',
    (tester) async {
      final chat = _Chat();
      final panel = AgentChatPanelController(initialSessionId: 'A');
      addTearDown(panel.dispose);
      final paste = Completer<DroppedFileData?>();
      late AgentChatPanelCommands commands;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            agentChatNotifierProvider.overrideWith(() => chat),
            clipboardFileReaderProvider.overrideWithValue(
              ({
                required String logTag,
                ClipboardContentPriority priority =
                    ClipboardContentPriority.text,
                bool allowVibeFiles = false,
              }) => paste.future,
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Consumer(
              builder: (context, ref, _) {
                final coordinator = AgentChatPanelCoordinator(
                  ref: ref,
                  controller: panel,
                  isMounted: () => context.mounted,
                )..currentCanvasReference = _image;
                commands = coordinator.commands(context);
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      const oldRequest = AgentToolApprovalRequest(
        toolCallId: 'reused',
        toolName: 'tiled_upscale',
        args: {},
      );
      final newRequest = oldRequest.bind(turnId: 'new');
      chat.request(newRequest);
      expect(commands.resolveApproval(oldRequest, true), isFalse);
      expect(commands.resolveApproval(newRequest, false), isTrue);
      expect(chat.approvals, 1);

      final canvas = commands.attachCurrentCanvas();
      final clipboard = commands.pasteClipboardImage();
      // Intentionally skip panel.observe: a hidden panel may miss the next frame.
      chat.changeSession();
      chat.preview.complete(
        ResolvedAgentResource(
          reference: _image,
          label: 'A',
          bytes: Uint8List(1),
        ),
      );
      paste.complete(null);
      await canvas;
      expect(await clipboard, isTrue);
      expect(chat.additions, 0);
      panel.inputController.text = 'old draft';
      await commands.send();
      expect(chat.validations, 0);
      expect(tester.takeException(), isNull);
    },
  );
}
