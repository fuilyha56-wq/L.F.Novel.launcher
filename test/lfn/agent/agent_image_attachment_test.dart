import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/agent/agent_types.dart';
import 'package:nai_launcher/core/shortcuts/shortcut_config.dart';
import 'package:nai_launcher/data/services/auth_provider.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/agent_chat/providers/agent_chat_notifier.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_chat_panel_controller.dart';
import 'package:nai_launcher/presentation/agent_chat/widgets/agent_image_attachment.dart';
import 'package:nai_launcher/presentation/providers/shortcuts_provider.dart';
import 'package:nai_launcher/presentation/widgets/common/image_card_action_region.dart';
import 'package:nai_launcher/presentation/widgets/common/image_card_actions.dart';
import 'package:nai_launcher/presentation/widgets/common/image_detail/image_detail_data.dart';
import 'package:nai_launcher/presentation/widgets/common/image_detail/image_detail_viewer.dart';
import 'package:nai_launcher/presentation/widgets/common/selectable_image_card.dart';
import 'package:nai_launcher/presentation/widgets/lfn/lfn_image_outputs.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../artifacts/artifact_fixtures.dart';

class _Chat extends AgentChatNotifier {
  var sends = 0;

  @override
  AgentChatState build() => const AgentChatState(
    initialized: true,
    activeSessionId: 'A',
    composerText: 'draft',
  );

  void switchToB() =>
      state = state.copyWith(activeSessionId: 'B', composerText: 'other');

  @override
  Future<bool> sendContent(
    List<UserContent> content, {
    bool followUp = false,
    Future<void> Function()? onAccepted,
  }) async {
    sends++;
    return false;
  }
}

class _Auth extends AuthNotifier {
  @override
  AuthState build() =>
      const AuthState(accountId: 'first', status: AuthStatus.authenticated);
  void change() => state = state.copyWith(accountId: 'second');
}

class _Shortcuts extends ShortcutConfigNotifier {
  @override
  Future<ShortcutConfig> build() async => ShortcutConfig.createDefault();
}

Widget _app(ProviderContainer container, Widget home, {double scale = 1}) =>
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: child!,
        ),
        home: Scaffold(body: home),
      ),
    );

Future<void> _flushToasts(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(seconds: 1));
  expect(tester.takeException(), isNull);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late _Chat chat;
  late _Auth auth;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    chat = _Chat();
    auth = _Auth();
    container = ProviderContainer(
      overrides: [
        authNotifierProvider.overrideWith(() => auth),
        agentChatNotifierProvider.overrideWith(() => chat),
        shortcutConfigNotifierProvider.overrideWith(_Shortcuts.new),
      ],
    );
    addTearDown(container.dispose);
  });

  testWidgets(
    'preview replaces only the menu reference, carries full original into a later composer',
    (tester) async {
      final bytes = signedPng('proof-preserved');
      var references = 0;
      await tester.pumpWidget(
        _app(
          container,
          ImageCardActionScope(
            onAddToAgent: () {
              references++;
            },
            child: SelectableImageCard(
              imageBytes: bytes,
              imageIdentity: 'generated',
              sourceFilePath: 'not-the-original.png',
              agentAttachmentName: 'generated.png',
              enableSelection: false,
              shareWarmupEnabled: false,
            ),
          ),
        ),
      );
      expect(container.read(agentChatNotifierProvider.exists), isFalse);
      expect(container.read(authNotifierProvider.exists), isFalse);
      final region = tester.widget<ImageCardActionRegion>(
        find.byType(ImageCardActionRegion),
      );
      final action = region.actions.singleWhere(
        (a) => a.id == ImageCardActionId.addToAgent,
      );
      expect(action.label, '发送到智能体');
      await action.invoke();
      await _flushToasts(tester);
      expect(references, 0);
      expect(chat.sends, 0);
      final state = container.read(agentChatNotifierProvider);
      expect(state.pendingResources, isEmpty);
      expect(state.composerText, 'draft [image1] ');
      final panel = AgentChatPanelController(initialSessionId: 'A');
      addTearDown(panel.dispose);
      panel
        ..syncImageDraft(
          container.read(agentImageDraftProvider),
          ownerChanged: false,
        )
        ..syncComposerText(state.composerText);
      expect(panel.pendingImages.single.bytes, same(bytes));
      expect(panel.pendingImages.single.mimeType, 'image/png');
      expect(panel.inputController.imageCount, 1);
      panel.removePendingImage(0);
      expect(panel.inputController.imageCount, 0);
      expect(panel.inputController.text.trim(), 'draft');
    },
  );

  for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
    testWidgets(
      'detail overflow at $width appends without sending or replacing attachments',
      (tester) async {
        await tester.binding.setSurfaceSize(
          Size(width, width == 840 ? 360 : 760),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final first = ordinaryPng();
        final second = signedPng();
        container
            .read(agentImageDraftProvider.notifier)
            .append(
              PendingAgentChatImage(
                name: 'first.png',
                bytes: first,
                mimeType: 'image/png',
              ),
            );
        await tester.pumpWidget(
          _app(
            container,
            ImageDetailViewer(
              images: [GeneratedImageDetailData(imageBytes: second)],
              showMetadataPanel: false,
            ),
            scale: width == 320 ? 3 : 1,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        final entry = find.byKey(const ValueKey('image-send-to-agent'));
        expect(entry, findsOneWidget);
        await tester.ensureVisible(entry);
        await tester.pump();
        await tester.tap(entry);
        await _flushToasts(tester);
        final images = container.read(agentImageDraftProvider);
        expect(images, hasLength(2));
        expect(images.first.bytes, same(first));
        expect(images.last.bytes, same(second));
        final state = container.read(agentChatNotifierProvider);
        expect(state.composerText, 'draft [image1] [image2] ');
        expect(state.messages, isEmpty);
        expect(state.pendingResources, isEmpty);
        expect(chat.sends, 0);
      },
    );
  }

  for (final active in [true, false]) {
    testWidgets(
      'online original enters only a current draft (active: $active)',
      (tester) async {
        final pending = Completer<Uint8List>();
        final bytes = signedPng('gallery-original');
        var current = true;
        var reads = 0;
        late VoidCallback attach;
        await tester.pumpWidget(
          _app(
            container,
            Consumer(
              builder: (context, ref, _) {
                final actions = LfnImageOutputs.online(
                  context: context,
                  ref: ref,
                  isCurrent: () => current,
                  loadBytes: () {
                    reads++;
                    return pending.future;
                  },
                );
                attach = actions.sendToAgent!;
                return actions.button(context);
              },
            ),
          ),
        );
        expect(container.read(agentChatNotifierProvider.exists), isFalse);
        await tester.tap(find.byKey(const ValueKey('image-output-menu')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('image-publish-lfn')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('image-send-to-agent')));
        attach();
        expect(reads, 1);
        current = active;
        pending.complete(bytes);
        await _flushToasts(tester);
        final images = container.read(agentImageDraftProvider);
        if (active) {
          expect(images.single.bytes, same(bytes));
          expect(images.single.mimeType, 'image/png');
        } else {
          expect(images, isEmpty);
        }
        expect(
          container.read(agentChatNotifierProvider).composerText,
          active ? 'draft [image1] ' : 'draft',
        );
        expect(chat.sends, 0);
      },
    );
  }

  test('hidden draft drops bytes and tokens even without a mounted panel', () {
    container.read(authNotifierProvider);
    final subscription = container.listen(agentImageDraftProvider, (_, _) {});
    container
        .read(agentImageDraftProvider.notifier)
        .append(
          PendingAgentChatImage(
            name: 'a.png',
            bytes: signedPng(),
            mimeType: 'image/png',
          ),
        );
    subscription.close();
    auth.change();
    expect(container.read(agentImageDraftProvider), isEmpty);
    expect(
      container.read(agentChatNotifierProvider).composerText.trim(),
      'draft',
    );
    expect(chat.sends, 0);
  });

  testWidgets(
    'lazy owner refresh keeps the same login, then clears only on switch',
    (tester) async {
      container.read(authNotifierProvider);
      final image = PendingAgentChatImage(
        name: 'old.png',
        bytes: signedPng(),
        mimeType: 'image/png',
      );
      container.read(agentImageDraftProvider.notifier).append(image);
      final original = container.read(agentImageDraftProvider);
      container.invalidate(agentImageOwnerProvider);
      Widget surface() => _app(
        container,
        Consumer(
          builder: (_, ref, _) {
            final images = ref.watch(agentImageDraftProvider);
            return Text('images: ${images.length}');
          },
        ),
      );
      await tester.pumpWidget(surface());
      expect(tester.takeException(), isNull);
      expect(find.text('images: 1'), findsOneWidget);
      expect(container.read(agentImageDraftProvider), same(original));
      expect(
        container.read(agentChatNotifierProvider).composerText,
        'draft [image1] ',
      );

      await tester.pumpWidget(const SizedBox());
      auth.change();
      await tester.pumpWidget(surface());
      expect(find.text('images: 0'), findsOneWidget);
      expect(
        container.read(agentChatNotifierProvider).composerText.trim(),
        'draft',
      );
      expect(tester.takeException(), isNull);
      expect(chat.sends, 0);
    },
  );

  testWidgets(
    'draft admission rejects an unsupported source or exhausted budget',
    (tester) async {
      await tester.pumpWidget(_app(container, const SizedBox()));
      final context = tester.element(find.byType(Scaffold));
      final bytes = ordinaryPng();
      expect(
        admitAgentChatImage(
          context,
          name: 'invalid.png',
          bytes: Uint8List(8),
          budget: 1024,
        ),
        isNull,
      );
      await _flushToasts(tester);
      expect(
        admitAgentChatImage(
          tester.element(find.byType(Scaffold)),
          name: 'full.png',
          bytes: bytes,
          budget: bytes.length - 1,
        ),
        isNull,
      );
      await _flushToasts(tester);
      expect(container.read(agentChatNotifierProvider.exists), isFalse);
      expect(chat.sends, 0);
    },
  );

  for (final change in ['account', 'session', 'media', 'composer']) {
    testWidgets('late image is discarded after changing $change', (
      tester,
    ) async {
      container.read(authNotifierProvider);
      final first = PendingAgentChatImage(
        name: 'a.png',
        bytes: ordinaryPng(),
        mimeType: 'image/png',
      );
      container.read(agentImageDraftProvider.notifier).append(first);
      final result = Completer<Uint8List>();
      var current = true;
      late ImageCardAction action;
      await tester.pumpWidget(
        _app(
          container,
          Consumer(
            builder: (_, ref, _) {
              action = agentImageAttachmentAction(
                ref: ref,
                fileName: 'delayed.png',
                loadOriginal: () => result.future,
                isCurrent: () => current,
              );
              return const SizedBox();
            },
          ),
        ),
      );
      final pending = Future<void>.sync(action.invoke);
      switch (change) {
        case 'account':
          auth.change();
        case 'session':
          chat.switchToB();
        case 'media':
          current = false;
        case 'composer':
          chat.setComposerText('new draft');
      }
      result.complete(signedPng());
      await pending;
      await tester.pump();
      final images = container.read(agentImageDraftProvider);
      final text = container.read(agentChatNotifierProvider).composerText;
      if (change == 'account' || change == 'session') {
        expect(images, isEmpty);
        expect(text.trim(), change == 'account' ? 'draft' : 'other');
      } else {
        expect(images.single, same(first));
        expect(text, change == 'composer' ? 'new draft' : 'draft [image1] ');
      }
      expect(chat.sends, 0);
      expect(tester.takeException(), isNull);
    });
  }
}
