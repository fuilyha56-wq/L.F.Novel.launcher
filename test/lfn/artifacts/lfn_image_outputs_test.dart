import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/shortcuts/shortcut_config.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/share_image_settings_provider.dart';
import 'package:lfn_launcher/presentation/providers/shortcuts_provider.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_detail/components/detail_image_page.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_detail/file_image_detail_data.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_detail/image_detail_data.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_detail/image_detail_viewer.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_output_actions.dart';
import 'package:lfn_launcher/presentation/widgets/lfn/lfn_image_outputs.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_save_file_picker.dart';
import 'artifact_fixtures.dart';

class _Client extends Fake implements LfnClient {
  @override
  final origin = 'https://images.invalid';
  final sent = <Uint8List>[];
  final reply = Completer<({Uint8List bytes, String mimeType})>();

  @override
  Future<({Uint8List bytes, String mimeType})> postImage(
    String path, {
    required Uint8List data,
    required String mimeType,
    int maxBytes = 0,
    CancelToken? cancelToken,
  }) {
    sent.add(data);
    return reply.future;
  }
}

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  @override
  String get origin => client.origin;
  @override
  String get accountId => 'fixture';
  @override
  String get ownerId => '7';
  @override
  int get epoch => 1;
  @override
  bool get isCurrent => true;
  @override
  void checkCurrent() {}
}

class _ShareSettings extends ShareImageSettingsNotifier {
  _ShareSettings(this.strip);
  final bool strip;

  @override
  ShareImageSettings build() => ShareImageSettings(
    protectionMode: true,
    stripMetadataForCopyAndDrag: strip,
  );
}

class _Shortcuts extends ShortcutConfigNotifier {
  @override
  Future<ShortcutConfig> build() async => ShortcutConfig.createDefault();
}

Widget _app(
  Widget home, {
  double scale = 1,
  LfnSession? Function()? session,
  bool strip = true,
}) => ProviderScope(
  overrides: [
    shortcutConfigNotifierProvider.overrideWith(_Shortcuts.new),
    if (session != null) ...[
      lfnSessionProvider.overrideWith((_) => session()),
      shareImageSettingsProvider.overrideWith(() => _ShareSettings(strip)),
    ],
  ],
  child: MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('en'),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: true),
      child: child!,
    ),
    home: home,
  ),
);

class _OutputsHarness {
  final source = signedPng('original');
  final writes = <Uint8List>[];
  Completer<void>? conversion;
  bool Function()? clipboardCurrent;
  final picker = FakeSaveFilePicker();
  var active = _Session();
  late ProviderContainer container;
  late ImageOutputActions actions;

  Future<void> mount(WidgetTester tester, {bool strip = true}) {
    useFakeFilePicker(picker);
    return tester.pumpWidget(
      _app(
        Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context, listen: false);
            ref.watch(lfnSessionProvider);
            actions = LfnImageOutputs(
              context: context,
              ref: ref,
              media: context,
              isCurrent: () => true,
              fileName: 'picture.png',
              loadBytes: () async => source,
              writeClipboard: (bytes, {isCurrent}) async {
                clipboardCurrent = isCurrent;
                await conversion?.future;
                if (isCurrent?.call() != false) writes.add(bytes);
              },
            ).menu;
            return Scaffold(body: actions.button(context));
          },
        ),
        session: () => active,
        strip: strip,
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'bounded generated preview preserves the signed original and aspect ratio',
    () async {
      final source = signedPng('full-resolution');
      final detail = GeneratedImageDetailData(imageBytes: source);
      final image = detail.getImageProvider() as ResizeImage;
      expect((image.width, image.height), (4096, 4096));
      expect(image.policy, ResizeImagePolicy.fit);
      expect((image.imageProvider as MemoryImage).bytes, same(source));
      expect(await detail.getImageBytes(), same(source));
      final cached = FileImageDetailData(
        filePath: 'missing.png',
        cachedBytes: source,
      );
      final provider = cached.getImageProvider() as ResizeImage;
      expect((provider.imageProvider as MemoryImage).bytes, same(source));
      expect(cached.preserveOriginalBytesOnSave, isTrue);
      expect(await cached.getImageBytes(), same(source));
    },
  );

  for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
    testWidgets('real detail output order and full-image layout at $width', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(Size(width, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final detail = GeneratedImageDetailData(imageBytes: signedPng());
      await tester.pumpWidget(
        _app(
          ImageDetailViewer(
            images: [detail],
            initialIndex: 0,
            showMetadataPanel: false,
          ),
          scale: width == 320 ? 3 : 1,
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final page = tester.widget<DetailImagePage>(find.byType(DetailImagePage));
      expect(page.contentPadding.top, greaterThanOrEqualTo(64));
      final image = find.descendant(
        of: find.byType(DetailImagePage),
        matching: find.byType(Image),
      );
      expect(tester.widget<Image>(image).fit, BoxFit.contain);
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final items = [
        for (final key in [
          'image-copy',
          'image-save-clean',
          'image-publish-lfn',
        ])
          find.byKey(ValueKey(key)),
      ];
      for (final item in items) {
        expect(item, findsOneWidget);
      }
      expect(
        tester.getTopLeft(items[0]).dy,
        lessThan(tester.getTopLeft(items[1]).dy),
      );
      expect(
        tester.getTopLeft(items[1]).dy,
        lessThan(tester.getTopLeft(items[2]).dy),
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('copy callbacks accept marked and unmarked originals', (tester) async {
    late ImageOutputActions actions;
    var source = ordinaryPng();
    var copies = 0;
    await tester.pumpWidget(
      _app(
        Consumer(
          builder: (context, ref, _) {
            actions = LfnImageOutputs(
              context: context,
              ref: ref,
              media: context,
              isCurrent: () => true,
              loadBytes: () async => source,
              onCopy: () async {
                copies++;
              },
            ).menu;
            return Scaffold(body: actions.button(context));
          },
        ),
      ),
    );
    actions.copy!();
    await tester.pump();
    expect(copies, 1);
    source = signedPng('original');
    final before = Uint8List.fromList(source);
    actions.copy!();
    await tester.pump();
    expect(copies, 2);
    expect(source, orderedEquals(before));
    expect(tester.takeException(), isNull);
  });

  testWidgets('explicit clean uses the server format without a second prompt', (
    tester,
  ) async {
    final harness = _OutputsHarness();
    final before = Uint8List.fromList(harness.source);
    await harness.mount(tester);
    final client = harness.active.client;
    expect(client.sent, isEmpty);
    harness.actions.saveClean!();
    await tester.pump();
    expect(client.sent.single, orderedEquals(before));
    expect(harness.picker.saveRequests, isEmpty);
    client.reply.complete((bytes: jpeg(), mimeType: 'image/jpeg'));
    await tester.pump();
    final request = harness.picker.saveRequests.single;
    expect(request.fileName, 'picture.clean.jpg');
    expect(request.allowedExtensions, ['jpg']);
    expect(harness.source, orderedEquals(before));
    expect(tester.takeException(), isNull);
  });

  for (final strip in [false, true]) {
    testWidgets('copy only requests stripping when enabled: $strip', (
      tester,
    ) async {
      final harness = _OutputsHarness();
      final before = Uint8List.fromList(harness.source);
      final clean = signedPng('renewed');
      await harness.mount(tester, strip: strip);
      final client = harness.active.client;
      expect(client.sent, isEmpty);
      client.reply.complete((bytes: clean, mimeType: 'image/png'));
      harness.actions.copy!();
      await tester.pump();
      expect(client.sent, hasLength(strip ? 1 : 0));
      expect(harness.writes.single, orderedEquals(strip ? clean : before));
      expect(harness.source, orderedEquals(before));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('clipboard conversion checks the captured session before writing', (
    tester,
  ) async {
    final harness = _OutputsHarness();
    final conversion = harness.conversion = Completer<void>();
    await harness.mount(tester);
    harness.active.client.reply.complete((bytes: jpeg(), mimeType: 'image/jpeg'));
    harness.actions.copy!();
    await tester.pump();
    expect(harness.clipboardCurrent?.call(), isTrue);
    expect(harness.writes, isEmpty);
    harness.active = _Session();
    harness.container.invalidate(lfnSessionProvider);
    await tester.pump();
    expect(harness.clipboardCurrent?.call(), isFalse);
    conversion.complete();
    await tester.pump();
    expect(harness.writes, isEmpty);
    expect(harness.active.client.sent, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final copy in [false, true]) {
    testWidgets('switching sessions discards pending ${copy ? 'copy' : 'save'}', (
      tester,
    ) async {
      final harness = _OutputsHarness();
      final before = Uint8List.fromList(harness.source);
      await harness.mount(tester);
      final opened = harness.actions;
      final previous = harness.active;
      (copy ? opened.copy : opened.saveClean)!();
      await tester.pump();
      expect(previous.client.sent.single, orderedEquals(before));
      // Even if the previous client stays open and the account IDs are equal,
      // this menu belongs to a different sign-in and its result must be dropped.
      harness.active = _Session();
      harness.container.invalidate(lfnSessionProvider);
      await tester.pump();
      expect(harness.container.read(lfnSessionProvider), same(harness.active));
      previous.client.reply.complete((
        bytes: signedPng('new'),
        mimeType: 'image/png',
      ));
      await tester.pump();
      opened.saveClean!();
      await tester.pump();
      expect(previous.client.sent, hasLength(1));
      expect(harness.active.client.sent, isEmpty);
      expect(harness.picker.saveRequests, isEmpty);
      expect(harness.writes, isEmpty);
      expect(harness.source, orderedEquals(before));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'online actions never publish; stale duplicate actions never export',
    (tester) async {
      late ImageOutputActions actions;
      var current = true;
      var reads = 0;
      final bytes = Completer<Uint8List>();
      await tester.pumpWidget(
        _app(
          Consumer(
            builder: (context, ref, _) {
              actions = LfnImageOutputs.online(
                context: context,
                ref: ref,
                isCurrent: () => current,
                loadBytes: () {
                  reads++;
                  return bytes.future;
                },
              );
              return Scaffold(body: actions.button(context));
            },
          ),
        ),
      );
      expect(actions.publishLfn, isNull);
      actions.saveClean!();
      actions.copy!();
      expect(reads, 1);
      current = false;
      bytes.complete(signedPng('closed'));
      await tester.pump();
      actions.saveClean!();
      expect(reads, 1);
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    },
  );
}
