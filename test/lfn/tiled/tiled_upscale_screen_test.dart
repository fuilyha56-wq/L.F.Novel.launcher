import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/platform/platform_capabilities.dart';
import 'package:nai_launcher/data/services/lfn/lfn_session.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/providers/lfn_models.dart';
import 'package:nai_launcher/presentation/screens/tiled_upscale/tiled_editor.dart';
import 'package:nai_launcher/presentation/screens/tiled_upscale/tiled_media.dart';
import 'package:nai_launcher/presentation/screens/tiled_upscale/tiled_upscale_screen.dart';

void main() {
  Widget launch({double scale = 1}) => ProviderScope(
    overrides: [
      lfnSessionProvider.overrideWith(
        (_) => throw StateError('Unexpected login dependency'),
      ),
      lfnModelsProvider.overrideWith(
        (_) async => throw StateError('Unexpected remote model fetch'),
      ),
    ],
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: const TiledUpscaleScreen(),
    ),
  );

  void configure(WidgetTester tester, Size size) {
    PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
      TargetPlatform.android,
    );
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size
      ..padding = const FakeViewPadding(left: 8, top: 24, right: 8, bottom: 16)
      ..viewInsets = const FakeViewPadding(bottom: 120);
    addTearDown(() {
      PlatformCapabilities.debugOverride = null;
      tester.view.reset();
    });
  }

  for (final scale in [1.0, 3.0]) {
    testWidgets(
      'offline draft remains reachable during resize and IME at ${scale}x',
      (tester) async {
        configure(tester, const Size(320, 540));
        await tester.pumpWidget(launch(scale: scale));
        await tester.pump();
        final editor = find.byType(TiledEditor);
        final draft = tester.widget<TiledEditor>(editor).draft;
        expect(draft.modelPath, isNull);
        expect(draft.strength, .35);
        expect(find.text('Tiled upscale & redraw'), findsOneWidget);
        expect(find.text('Start upscale'), findsOneWidget);
        expect(find.textContaining('No sign-in or upload'), findsNothing);
        expect(find.textContaining('bicubic interpolation'), findsNothing);
        draft.edit(() {
          draft.scale = 6;
          draft.strength = .72;
        });
        for (final width in [600.0, 840.0, 1180.0, 1600.0, 320.0]) {
          tester.view.physicalSize = Size(width, 480);
          await tester.pump();
          expect(tester.widget<TiledEditor>(editor).draft, same(draft));
          expect(
            tester
                .widget<TiledSourcePanel>(find.byType(TiledSourcePanel))
                .draft
                .scale,
            6,
          );
          expect(draft.strength, .72);
          final start = find.byKey(const Key('local-tile-start'));
          await tester.ensureVisible(start);
          await tester.pump();
          expect(tester.widget<FilledButton>(start).onPressed, isNull);
          expect(tester.takeException(), isNull);
        }
        draft.edit(() => draft.redraw = true);
        await tester.pump();
        expect(find.text('Choose SD 1.5 ONNX folder'), findsOneWidget);
        expect(find.text('Start redraw'), findsOneWidget);
        expect(find.textContaining('CLIP tokens'), findsNothing);
        expect(find.textContaining('substantial RAM'), findsNothing);
        await tester.ensureVisible(find.byKey(const Key('lfn-tile-seed')));
        await tester.pump();
        expect(tester.takeException(), isNull);
        draft.edit(() => draft.redraw = false);
        await tester.pump();
        expect(find.text('Start upscale'), findsOneWidget);
        expect(draft.strength, .72);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
