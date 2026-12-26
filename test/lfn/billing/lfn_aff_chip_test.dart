import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/models/character/character_prompt.dart' as ui;
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/character_prompt_provider.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_params_notifier.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_settings_notifiers.dart';
import 'package:lfn_launcher/presentation/providers/generation/image_workflow_controller.dart';
import 'package:lfn_launcher/presentation/providers/lfn_generation_billing.dart';
import 'package:lfn_launcher/presentation/screens/generation/widgets/generation_controls/generate_button.dart';
import 'package:lfn_launcher/presentation/widgets/anlas/anlas_balance_chip.dart';

import '../tiled/tile_fixtures.dart' show balance, pricing;

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  @override
  String get accountId => 'same-account';
  @override
  bool isCurrent = true;
  @override
  void checkCurrent() {
    if (!isCurrent) throw const LfnException('session_changed');
  }
}

class _Client extends Fake implements LfnClient {
  final wallet = balance();
  final rates = pricing();
  final requests = <String>[];
  final tokens = <CancelToken>[];
  bool pricingDown = false;
  Completer<void>? ratesGate, walletGate;

  @override
  Future<LfnJson> get(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    requests.add(path);
    if (cancelToken != null) tokens.add(cancelToken);
    // This callback can run while pumpAndSettle drives a session change.
    if (path == '/api/pricing') {
      return {
        'model': query!['model'],
        'modelPrice': .003,
        'groupRatio': 1,
        'modelPriceKnown': true,
        'quotaType': 1,
      };
    }
    expectSync(query, isNull);
    switch (path) {
      case '/api/models':
        return {
          'items': [
            for (final id in [
              ImageModels.animeDiffusionV5Full,
              'nai-v4.5-full',
            ])
              {'id': id, 'kind': '图像模型'},
          ],
        };
      case '/api/public/credit-pricing':
        await ratesGate?.future;
        if (pricingDown) throw const LfnException('http_error', status: 503);
        return rates;
      case '/api/wallet':
        await walletGate?.future;
        return wallet;
      default:
        throw StateError(path);
    }
  }
}

class _Fixture {
  _Session session = _Session();
  ImageParams params = const ImageParams(nSamples: 12, prompt: 'local draft');
  int samples = 1;
  ui.CharacterPromptConfig characters = const ui.CharacterPromptConfig();
  late final container = ProviderContainer(
    overrides: [
      lfnSessionProvider.overrideWith((ref) => session),
      generationParamsNotifierProvider.overrideWithBuild((_, _) => params),
      imagesPerRequestProvider.overrideWithBuild((_, _) => samples),
      characterPromptNotifierProvider.overrideWithBuild((_, _) => characters),
      imageWorkflowControllerProvider.overrideWithBuild(
        (_, _) => const ImageWorkflowState(),
      ),
    ],
  );

  Widget app({double scale = 1, double keyboard = 0}) =>
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              padding: const EdgeInsets.fromLTRB(10, 10, 10, 16),
              viewInsets: EdgeInsets.only(bottom: keyboard),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: SafeArea(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Center(child: AnlasBalanceChip(compact: true)),
                    GenerateButtonWithCost(
                      isGenerating: false,
                      showCancel: false,
                      cancelAllowed: false,
                      batchStatus: const (
                        isGenerating: false,
                        isPreparing: false,
                        currentImage: 0,
                        totalImages: 0,
                      ),
                      onGenerate: () {},
                      onCancel: () {},
                      onSkipCurrent: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}

void _test(String name, Future<void> Function(WidgetTester, _Fixture) run) {
  testWidgets(name, (tester) async {
    final fixture = _Fixture();
    try {
      await run(tester, fixture);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      fixture.container.dispose();
      await tester.pump();
    }
  });
}

Future<void> _settleDraft(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pump();
}

void main() {
  _test(
    'single request uses advertised wire price, debounces edits and respects character waiver',
    (tester, f) async {
      final client = f.session.client;
      client.rates['fixedCosts'] = {
        'nai-v5-full': 1,
        ImageModels.animeDiffusionV5Full: 3.1234,
      };
      await tester.pumpWidget(f.app());
      await _settleDraft(tester);
      expect(find.text('预估消耗: 3.1234 AFF'), findsOneWidget);
      expect(find.text('201.5 AFF'), findsOneWidget);
      for (final count in [2, 4, 3]) {
        f.samples = count;
        f.container.invalidate(imagesPerRequestProvider);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.text('预估消耗: …'), findsOneWidget);
      }
      await _settleDraft(tester);
      expect(find.text('预估消耗: 9.3702 AFF'), findsOneWidget);
      expect(f.container.read(lfnAffEstimateProvider).requireValue?.samples, 3);
      f.params = f.params.copyWith(model: ImageModels.animeDiffusionV45Full);
      f.samples = 1;
      f.container.invalidate(imagesPerRequestProvider);
      f.container.invalidate(generationParamsNotifierProvider);
      await _settleDraft(tester);
      expect(find.text('预估消耗: 0 AFF'), findsOneWidget);
      f.characters = const ui.CharacterPromptConfig(
        characters: [ui.CharacterPrompt(id: 'c', name: 'C', prompt: 'hat')],
      );
      f.container.invalidate(characterPromptNotifierProvider);
      await _settleDraft(tester);
      expect(find.text('预估消耗: 1 AFF'), findsOneWidget);
      f.params = f.params.copyWith(
        model: '${ImageModels.animeDiffusionV45Full}-LiMiT',
      );
      f.container.invalidate(generationParamsNotifierProvider);
      await _settleDraft(tester);
      expect(find.text('预估消耗: —'), findsOneWidget);
      expect(
        client.requests,
        unorderedEquals([
          '/api/models',
          '/api/public/credit-pricing',
          '/api/wallet',
        ]),
      );
    },
  );

  _test(
    'late same-account responses never replace a new login or its open details',
    (tester, f) async {
      final old = f.session.client;
      final prices = old.ratesGate = Completer<void>();
      final next = _Session();
      final wallet = next.client.walletGate = Completer<void>();
      next.client.wallet['aff']['balance'] = 19;
      next.client.rates['fixedCosts'] = {'nai-v5-full': 5};
      try {
        await tester.pumpWidget(f.app());
        await _settleDraft(tester);
        expect(find.text('201.5 AFF'), findsOneWidget);
        expect(find.text('预估消耗: …'), findsOneWidget);
        await tester.tap(find.text('201.5 AFF'));
        await tester.pumpAndSettle();
        expect(find.textContaining('个人余额: 200 AFF'), findsOneWidget);
        f.session = next;
        f.container.invalidate(lfnSessionProvider);
        await tester.pumpAndSettle();
        expect(old.tokens, isNotEmpty);
        expect(old.tokens.every((t) => t.isCancelled), isTrue);
        expect(find.textContaining('201.5 AFF'), findsNothing);
        expect(find.textContaining('个人余额: 200 AFF'), findsNothing);
        expect(find.textContaining('暂不可用'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.textContaining('暂不可用'), findsNothing);
        expect(f.container.read(lfnSessionProvider), same(next));
        expect(next.client.requests, contains('/api/wallet'));
        final pending = f.container.read(lfnDisplayBillingProvider);
        expect(pending.isLoading, isTrue, reason: pending.toString());
        expect(pending.hasValue, isFalse);
        final balanceLabel = find.byKey(const ValueKey('lfn-aff-balance'));
        expect(tester.widget<Text>(balanceLabel).data, '…');
        expect(find.text('预估消耗: …'), findsOneWidget);
        wallet.complete();
        await _settleDraft(tester);
        expect(find.text('20.5 AFF'), findsOneWidget);
        expect(find.text('预估消耗: 5 AFF'), findsOneWidget);
        prices.complete();
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(balanceLabel).data, '20.5 AFF');
        expect(find.text('预估消耗: 5 AFF'), findsOneWidget);
        expect(find.textContaining('201.5 AFF'), findsNothing);
      } finally {
        if (!prices.isCompleted) prices.complete();
        if (!wallet.isCompleted) wallet.complete();
      }
    },
  );

  _test('dual currency display and pricing refresh', (tester, f) async {
    final client = f.session.client..pricingDown = true;
    client.wallet['newApi'] = {'balance': 999};
    client.rates['policy']['strictApiBilling'] = false;
    await tester.pumpWidget(f.app());
    await _settleDraft(tester);
    expect(find.text('预估消耗: AFF / NewAPI'), findsOneWidget);
    await tester.tap(find.text(r'201.5 AFF · NewAPI $999'));
    await tester.pumpAndSettle();
    expect(find.textContaining(r'NewAPI: $999'), findsOneWidget);
    expect(find.textContaining('图包余额: 1.5 AFF'), findsOneWidget);
    client.pricingDown = false;
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pumpAndSettle();
    expect(find.textContaining('个人: 0.5 AFF'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('预估消耗: 2 AFF'), findsOneWidget);
    expect(client.requests.where((v) => v == '/api/wallet'), hasLength(2));
  });
  _test('NewAPI-only never presents zero AFF', (tester, f) async {
    final client = f.session.client;
    client.wallet.remove('aff');
    client.wallet['newApi'] = {'balance': 2.55};
    client.rates['policy']['strictApiBilling'] = false;
    await tester.pumpWidget(f.app());
    await _settleDraft(tester);
    await tester.pumpAndSettle();
    expect(find.text(r'NewAPI $2.55'), findsOneWidget);
    expect(find.text(r'预估消耗: NewAPI $0.003'), findsOneWidget);
    expect(find.textContaining('AFF'), findsNothing);
  });

  _test(
    'next server rate change invalidates the visible quote without editing',
    (tester, f) async {
      final rates = f.session.client.rates;
      rates['nextChangeAt'] = rates['serverTime'] + 1500;
      await tester.pumpWidget(f.app());
      await _settleDraft(tester);
      expect(find.text('预估消耗: 2 AFF'), findsOneWidget);
      rates['fixedCosts'] = {'nai-v5-full': 1.005};
      await tester.pump(const Duration(milliseconds: 1500));
      await _settleDraft(tester);
      expect(find.text('预估消耗: 1.005 AFF'), findsOneWidget);
    },
  );

  _test(
    'long balances and costs wrap intact at 3x, including short landscape with IME',
    (tester, f) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      f.session.client.wallet['aff']['balance'] = 123456789.0123;
      f.session.client.rates['fixedCosts'] = {'nai-v5-full': 9876543.2101};
      for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
        tester.view.physicalSize = Size(width, width == 600 ? 320 : 820);
        await tester.pumpWidget(
          f.app(scale: 3, keyboard: width == 600 ? 100 : 0),
        );
        await _settleDraft(tester);
        for (final label in ['123456790.5123 AFF', '预估消耗: 9876543.2101 AFF']) {
          final finder = find.text(label);
          expect(finder, findsOneWidget);
          final text = tester.widget<Text>(finder);
          expect(text.maxLines, isNull);
          expect(text.overflow, isNot(TextOverflow.ellipsis));
          await tester.ensureVisible(finder);
          await tester.pumpAndSettle();
          final bounds = tester.getRect(finder);
          expect(bounds.left, greaterThanOrEqualTo(0));
          expect(bounds.right, lessThanOrEqualTo(width));
          expect(finder.hitTestable(), findsOneWidget);
        }
        expect(tester.takeException(), isNull, reason: 'width=$width');
      }
    },
  );
}
