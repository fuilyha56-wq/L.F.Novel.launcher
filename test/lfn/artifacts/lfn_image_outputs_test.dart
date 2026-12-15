import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/shortcuts/shortcut_config.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/providers/shortcuts_provider.dart';
import 'package:nai_launcher/presentation/widgets/common/image_detail/components/detail_image_page.dart';
import 'package:nai_launcher/presentation/widgets/common/image_detail/file_image_detail_data.dart';
import 'package:nai_launcher/presentation/widgets/common/image_detail/image_detail_data.dart';
import 'package:nai_launcher/presentation/widgets/common/image_detail/image_detail_viewer.dart';
import 'package:nai_launcher/presentation/widgets/common/image_output_actions.dart';
import 'package:nai_launcher/presentation/widgets/lfn/lfn_image_outputs.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'artifact_fixtures.dart';

class _Shortcuts extends ShortcutConfigNotifier {
  @override
  Future<ShortcutConfig> build() async => ShortcutConfig.createDefault();
}

Widget _app(Widget home, {double scale = 1}) => ProviderScope(
  overrides: [shortcutConfigNotifierProvider.overrideWith(_Shortcuts.new)],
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
      if (width == 840) {
        final l10n = AppLocalizations.of(
          tester.element(find.byType(ImageDetailViewer)),
        )!;
        await tester.tap(items[1]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text(l10n.lfnArtifactsNoDerivative), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(seconds: 1));
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('copy callbacks see only unmarked originals', (tester) async {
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
    source = signedPng('no-clipboard');
    actions.copy!();
    await tester.pump();
    expect(copies, 1);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });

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
