import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/screens/creator_studio/creator_disclosure.dart';
import 'package:lfn_launcher/presentation/screens/creator_studio/creator_state.dart';
import 'package:lfn_launcher/presentation/screens/creator_studio/creator_studio_screen.dart';

class _Session extends Mock implements LfnSession {}

class _Service extends Mock implements LfnCreatorService {}

Widget _app(LfnCreatorService? service, {double scale = 1}) => ProviderScope(
  key: ObjectKey(service),
  overrides: [creatorServiceProvider.overrideWithValue(service)],
  child: MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(scale)),
      child: child!,
    ),
    home: const CreatorStudioScreen(),
  ),
);

void main() {
  testWidgets(
    'non-LFN entry renders without reading private endpoints at 320px and large text',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 280));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_app(null, scale: 3));
      await tester.pumpAndSettle();
      expect(find.text('LFN Creator Studio'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'studio adapts without refetching, exposes no hidden thumbnail and drops private rows on sign-out',
    (tester) async {
      final service = _Service();
      final session = _Session();
      when(() => session.displayName).thenReturn('current account');
      when(() => session.origin).thenReturn('https://example.invalid');
      when(() => session.isCurrent).thenReturn(true);
      when(() => service.session).thenReturn(session);
      when(() => service.mine()).thenAnswer(
        (_) async => CreatorPortfolio([
          CreatorWork.fromJson({
            'id': 'a',
            'title': 'Private fixture',
            'status': 'pending',
            'imageUrl': '',
            'thumbnailUrl': '',
          }),
        ]),
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(1180, 960));
      await tester.pumpWidget(_app(service));
      await tester.pumpAndSettle();
      expect(find.text('Private fixture'), findsOneWidget);
      expect(find.text('Preview hidden by gallery settings'), findsOneWidget);
      for (final width in [320.0, 600.0, 840.0, 1600.0]) {
        await tester.binding.setSurfaceSize(Size(width, 650));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      verify(() => service.mine()).called(1);
      await tester.pumpWidget(_app(null));
      await tester.pumpAndSettle();
      expect(find.text('Private fixture'), findsNothing);
      expect(find.textContaining('current account'), findsNothing);
    },
  );

  testWidgets(
    'disclosure editor offers all 4 modes, pre-fills partial prompts, toggles chips and validates subsets',
    (tester) async {
      final prompts = CreatorPrompts(
        (prompt: 'sky, rain, clouds', negative: 'blurry'),
        const [(prompt: 'coat', negative: 'hat')],
      );
      var disclosure = const CreatorDisclosure(mode: CreatorMode.full);

      Widget buildEditor({double scale = 1}) => MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: CreatorDisclosureEditor(
                value: disclosure,
                prompts: prompts,
                changed: (next) => setState(() => disclosure = next),
              ),
            ),
          ),
        ),
      );

      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(1180, 900));
      await tester.pumpWidget(buildEditor());
      await tester.pumpAndSettle();

      expect(find.text('All parameters'), findsOneWidget);
      expect(find.text('Selected text'), findsOneWidget);
      expect(find.text('Hidden'), findsOneWidget);
      expect(find.text('No source data'), findsOneWidget);
      expect(find.text('Require a like to see parameters'), findsOneWidget);

      await tester.tap(find.text('Selected text'));
      await tester.pumpAndSettle();
      expect(disclosure.mode, CreatorMode.partial);
      expect(disclosure.partialPrompt, 'sky, rain, clouds');

      // Tap chip to remove 'rain' cleanly.
      await tester.tap(find.widgetWithText(FilterChip, 'rain'));
      await tester.pumpAndSettle();
      expect(disclosure.partialPrompt, 'sky, clouds');

      // Narrow 320px + 3x text layout stays overflow-free.
      await tester.binding.setSurfaceSize(const Size(320, 900));
      await tester.pumpWidget(buildEditor(scale: 3));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}
