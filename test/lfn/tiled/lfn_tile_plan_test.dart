import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/data/services/lfn/tiled/lfn_tile_quote.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_exception.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_plan.dart';

import 'tile_fixtures.dart';

void main() {
  test('seam-free plan accounts for 1024 tile edge and minimum 128px overlap', () {
    final normal = TiledUpscalePlan.create(
      sourceWidth: 832,
      sourceHeight: 1216,
      scale: 2,
    );
    expect((normal.outputWidth, normal.outputHeight), (1664, 2432));
    expect((normal.columns, normal.rows, normal.tileCount), (2, 3, 6));

    final twoK = TiledUpscalePlan.create(
      sourceWidth: 1024,
      sourceHeight: 1024,
      scale: 2,
    );
    expect((twoK.columns, twoK.rows, twoK.tileCount), (3, 3, 9));
    expect(twoK.xSegments[1].overlapBefore, greaterThanOrEqualTo(128));

    final large = TiledUpscalePlan.create(
      sourceWidth: 832,
      sourceHeight: 1216,
      scale: 6,
    );
    expect((large.outputWidth, large.outputHeight), (4992, 7296));
    expect(large.tileCount, large.columns * large.rows);

    expect(
      () => TiledUpscalePlan.create(sourceWidth: 1, sourceHeight: 0, scale: 2),
      throwsA(
        isA<TiledUpscaleException>().having(
          (e) => e.code,
          'code',
          TiledUpscaleException.invalidSource,
        ),
      ),
    );
    expect(
      () => TiledUpscalePlan.create(
        sourceWidth: 128,
        sourceHeight: 128,
        scale: 7,
      ),
      throwsA(
        isA<TiledUpscaleException>().having(
          (e) => e.code,
          'code',
          TiledUpscaleException.invalidParameters,
        ),
      ),
    );
  });

  group('pricing', () {
    LfnTileQuote quote({
      LfnJson? wallet,
      LfnJson? prices,
      int steps = 28,
      int count = 3,
    }) => LfnTileQuote.calculate(
      pricing: prices ?? pricing(),
      wallet: wallet ?? balance(),
      parameters: {'steps': steps, 'model': 'nai-v5-full', 'strength': .1},
      requests: count,
    );

    test('both V4 inpaint IDs use the standard V4.5 small-image rate', () {
      for (final id in ['nai-v4-inpaint', 'nai-v4-curated-inpaint']) {
        final estimate = LfnTileQuote.fromCharges(
          pricing: pricing(),
          wallet: balance(),
          model: id,
          charges: const [(small: true, anlas: 0)],
        );
        expect(estimate.totalAff, 1);
      }
    });

    test('retired IDs cannot get a quote even with an explicit zero price', () {
      for (final id in [
        'nai-v5-full-limit',
        'nai-v4.5-curated-limit',
        'nai-v4.5-inpaint-limit',
        'nai-v5-LiMiT-full',
      ]) {
        expect(
          () => LfnTileQuote.fromCharges(
            pricing: pricing()..['fixedCosts'] = {id: 0},
            wallet: balance(),
            model: id,
            charges: const [(small: true, anlas: 0)],
          ),
          throwsA(code('tiled_pricing')),
        );
      }
    });

    test(
      'medium still uses its small-image rate for standard 14-step tiles',
      () {
        final prices = pricing();
        prices['policy']['v5MediumLimitBaseAff'] = .75;
        final estimate = LfnTileQuote.calculate(
          pricing: prices,
          wallet: balance(),
          parameters: {
            'model': 'nai-v5-full-medium',
            'steps': 14,
            'strength': .1,
          },
          requests: 1,
        );
        expect((estimate.totalAff, estimate.anlas), (.75, 0));
      },
    );

    test(
      'charges each tile independently across a tier, splitting only eligible package credit',
      () {
        final estimate = quote();
        // First image at 2 AFF. Next two: (2 + .005 / .005) * 2.
        expect(estimate.requests, 3);
        expect(estimate.totalAff, 14);
        expect(estimate.packageAff, 1.5);
        expect(estimate.personalAff, 12.5);
        expect(estimate.anlas, 0);
        expect(quote().sameCharge(estimate), isTrue);
        expect(quote(steps: 29, count: 1).anlas, 4);
        expect(quote(steps: 29, count: 1).totalAff, 19);
      },
    );

    test(
      'uses Beijing server day, explicit zero prices, fixed prices and promotion overrides',
      () {
        final fixed = pricing()..['fixedCosts'] = {'nai-v5-full': .75};
        expect(quote(prices: fixed).totalAff, 2.25);
        fixed['policy']['promotion'] = {
          'enabled': true,
          'days': 1,
          'v5AnlasCny': .005,
          'v5': {
            'smallEnabled': true,
            'smallAff': 0,
            'baseEnabled': true,
            'baseAff': 2,
          },
        };
        expect(quote(prices: fixed).totalAff, 0);
        expect(quote(prices: fixed, steps: 29).totalAff, 18);
        final stale = balance();
        stale['dailyBilling']['day'] = '2026-01-30';
        expect(() => quote(wallet: stale), throwsA(code('tiled_pricing')));
      },
    );

    test(
      'shared main-generation free prefix does not advance paid daily usage',
      () {
        final estimate = LfnTileQuote.fromCharges(
          pricing: pricing(),
          wallet: balance(),
          model: 'nai-v4.5-full',
          charges: List.filled(3, (small: true, anlas: 0)),
          freeSamples: 1,
        );
        expect(estimate.requests, 3);
        expect(estimate.totalAff, 5);
        expect(estimate.packageAff, 1);
        expect(estimate.personalAff, 4);
      },
    );

    test(
      'dual wallets preserve free samples and use NewAPI only when needed',
      () {
        final prices = pricing();
        prices['policy']['strictApiBilling'] = false;
        for (final wallet in [
          balance()..['newApi'] = {'balance': 10},
          balance()
            ..['capabilities'] = {
              'wallet': {'upstreamBalance': true},
            },
          balance()
            ..['capabilities'] = {
              'auth': {'provider': 'newapi'},
            },
        ]) {
          expect(quote(prices: prices, wallet: wallet).totalAff, 14);
          wallet['aff']['balance'] = 0;
          expect(
            quote(prices: prices, wallet: wallet).settlement,
            LfnSettlement.newApi,
          );
          final free = LfnTileQuote.fromCharges(
            pricing: prices,
            wallet: wallet,
            model: 'nai-v4.5-full',
            charges: const [(small: true, anlas: 0)],
            freeSamples: 1,
          );
          expect(free.settlement, LfnSettlement.aff);
          expect(free.totalAff, 0);
          wallet['aff']['enabled'] = false;
          expect(
            quote(prices: prices, wallet: wallet).settlement,
            LfnSettlement.newApi,
          );
        }
      },
    );

    test(
      'missing prices, upstream-only wallet or insufficient funds never look free',
      () {
        final credits = balance();
        credits['aff']['enabled'] = false;
        credits['newApi'] = {'balance': 100};
        expect(() => quote(wallet: credits), throwsA(code('tiled_pricing')));
        credits['aff']['enabled'] = true;
        credits['aff']['balance'] = 0;
        expect(() => quote(wallet: credits), throwsA(code('tiled_balance')));
        expect(() => quote(prices: {}), throwsA(code('tiled_pricing')));
        expect(
          () => LfnTileQuote.fromCharges(
            pricing: pricing(),
            wallet: balance(),
            model: 'nai-v5-full',
            charges: [],
          ),
          throwsA(code('tiled_pricing')),
        );
      },
    );
  });
}
