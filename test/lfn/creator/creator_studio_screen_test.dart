import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nai_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:nai_launcher/data/services/lfn/lfn_session.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/screens/creator_studio/creator_state.dart';
import 'package:nai_launcher/presentation/screens/creator_studio/creator_studio_screen.dart';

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
}
