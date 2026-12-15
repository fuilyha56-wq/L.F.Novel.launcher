import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken, Dio;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:nai_launcher/core/network/dio_client.dart';
import 'package:nai_launcher/data/datasources/remote/nai_image_enhancement_api_service.dart';
import 'package:nai_launcher/data/services/lfn/lfn_session.dart'
    show lfnSessionProvider;
import 'package:nai_launcher/presentation/providers/lfn_generation_billing.dart';
import 'package:nai_launcher/presentation/providers/lfn_vibe_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nai_launcher/core/enums/precise_ref_type.dart';
import 'package:nai_launcher/core/utils/decoded_image_size.dart';
import 'package:nai_launcher/data/models/vibe/vibe_reference.dart';
import 'package:nai_launcher/core/lfn/lfn_model_migration.dart';
import 'package:nai_launcher/core/constants/api_constants.dart';
import 'package:nai_launcher/data/models/image/image_params.dart';
import 'package:nai_launcher/data/services/lfn/lfn_billing.dart';
import 'package:nai_launcher/data/services/lfn/lfn_client.dart';

import 'package:nai_launcher/data/services/lfn/tiled/lfn_tile_quote.dart';
import 'package:nai_launcher/data/services/lfn/lfn_new_api_pricing.dart';

import '../artifacts/artifact_fixtures.dart';
import '../tiled/tile_fixtures.dart' show balance, code, pricing;

class _Client extends Fake implements LfnClient {
  @override
  final origin = 'https://billing.invalid';
  final wallet = balance();
  final prices = pricing();
  double? upstreamPrice = .125;
  int pricingReads = 0;
  final result = signedPng('billing');
  String id = 'nai-v5-full';
  int charges = 0, checks = 0, verifications = 0, reads = 0;
  bool timeout = false;
  bool failEncoding = false;
  final encodes = <LfnJson>[];
  final orders = <LfnJson>[];
  String? expectedImage;
  @override
  Future<({String ownerId, String name})> identity() async {
    checks++;
    return (ownerId: '8', name: 'Fixture');
  }

  @override
  Future<LfnJson> get(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    switch (path) {
      case '/api/public/credit-pricing':
        return prices;
      case '/api/pricing':
        expect(query, {'model': id});
        pricingReads++;
        if (upstreamPrice == null) {
          throw const LfnException('http_error', status: 503);
        }
        return {
          'model': id,
          'modelPrice': upstreamPrice,
          'modelPriceKnown': true,
          'groupRatio': 2,
          'quotaType': 1,
        };
      case '/api/wallet':
        reads++;
        return wallet;
      case '/api/models':
        return {
          'items': [
            {'id': id, 'kind': '图像模型'},
          ],
        };
      default:
        throw StateError(path);
    }
  }

  @override
  Future<Uint8List> postBytes(
    String path, {
    Object? data,
    CancelToken? cancelToken,
  }) async {
    if (path == '/api/images/references/encode') {
      encodes.add(data! as LfnJson);
      if (failEncoding) throw const LfnException('timeout');
      return Uint8List(1024)..[0] = encodes.length;
    }
    charges++;
    orders.add(data! as LfnJson);
    expect(path, '/api/images/operate');
    final body = orders.last;
    expect(body['model'], id);
    expect(body['image'], expectedImage);
    if (timeout) throw const LfnException('timeout');
    return utf8.encode(
      jsonEncode({'image': 'data:image/png;base64,${base64Encode(result)}'}),
    );
  }

  @override
  Future<LfnJson> post(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    expect(path, '/api/images/verify-watermark');
    expect(data, orderedEquals(result));
    verifications++;
    return {'valid': true, 'shaMatch': true};
  }
}

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  @override
  String get origin => client.origin;
  @override
  final accountId = 'local-8';
  @override
  final ownerId = '8';
  @override
  final epoch = 2;
  @override
  bool isCurrent = true;
  @override
  void checkCurrent() {
    if (!isCurrent) throw const LfnException('session_changed');
  }
}

void main() {
  const params = ImageParams(prompt: 'flowers', seed: 8);
  late _Session session;
  late _Client client;
  late CancelToken token;
  late int approvals;
  setUp(() {
    session = _Session();
    client = session.client;
    token = CancelToken();
    approvals = 0;
  });
  tearDown(() => session.isCurrent = false);
  Future<List<Uint8List>> run({
    bool approve = true,
    void Function()? beforeApproval,
  }) => submitLfnGeneration(
    session: session,
    params: params,
    cancellation: token,
    isCurrent: () => session.isCurrent,
    approve: (active, model, draft, quote) async {
      approvals++;
      expect(active, same(session));
      expect(model, 'nai-v5-full');
      expect(draft, params);
      expect(quote.packageAff, 1.5);
      expect(quote.personalAff, .5);
      beforeApproval?.call();
      return approve;
    },
  );
  test(
    'one charge follows approval, identity and a second live price',
    () async {
      final images = await run();
      expect(images.single, orderedEquals(client.result));
      expect(
        [
          approvals,
          client.checks,
          client.reads,
          client.charges,
          client.verifications,
        ],
        [1, 1, 2, 1, 1],
      );
    },
  );
  test(
    'edits during confirmation cannot replace the quoted source image',
    () async {
      final source = signedPng('approved');
      final original = Uint8List.fromList(source);
      client.expectedImage = 'data:image/png;base64,${base64Encode(original)}';
      final purchase = submitLfnGeneration(
        session: session,
        params: params.copyWith(
          action: ImageGenerationAction.img2img,
          sourceImage: source,
        ),
        cancellation: token,
        isCurrent: () => session.isCurrent,
        approve: (_, _, draft, _) async {
          expect(draft.sourceImage, orderedEquals(original));
          expect(() => draft.sourceImage![0] = 0, throwsUnsupportedError);
          source.fillRange(0, source.length, 0);
          return true;
        },
      );
      source[0] = 0;
      await purchase;
      expect(client.charges, 1);
    },
  );
  test('an indeterminate purchase is never retried', () async {
    client.timeout = true;
    await expectLater(run(), throwsA(code('generation_outcome_unknown')));
    expect([approvals, client.charges, client.verifications], [1, 1, 0]);
  });
  test('decline or cancel does not bill', () async {
    await expectLater(run(approve: false), throwsA(code('cancelled')));
    expect(token.isCancelled, isTrue);
    await expectLater(run(), throwsA(code('cancelled')));
    expect([approvals, client.checks, client.charges], [1, 0, 0]);
  });
  test(
    'insufficient credit still estimates the entire request but stops before confirmation',
    () async {
      (client.wallet['aff'] as Map)['balance'] = 0;
      final billing = LfnBilling(client.prices, client.wallet);
      final one = billing.estimate(params);
      expect(one.insufficient, isTrue);
      expect(one.totalAff, 2);
      expect(one.packageAff, 1.5);
      expect(one.personalAff, .5);
      final two = billing.estimate(params.copyWith(nSamples: 2));
      // First sample 2; next daily tier: (3 + (0.005 + 30 * .02 * 2) / .005) * 2.
      expect(two.totalAff, 490);
      expect(two.insufficient, isTrue);
      expect(two.requireCoverage, throwsA(code('tiled_balance')));
      await expectLater(run(), throwsA(code('tiled_balance')));
      expect([approvals, client.charges], [0, 0]);
    },
  );
  test(
    'dual wallet keeps AFF when covered, including if NewAPI becomes available during approval',
    () async {
      client.prices['policy']['strictApiBilling'] = false;
      await run(
        beforeApproval: () => client.wallet['newApi'] = {'balance': 999},
      );
      expect([approvals, client.charges, client.pricingReads], [1, 1, 0]);
      final billing = LfnBilling(client.prices, client.wallet);
      expect(billing.newApiBalance, 999);
      expect(billing.quote(params).settlement, LfnSettlement.aff);
    },
  );
  for (final mode in [
    'low',
    'disabled',
    'no-aff',
    'unpriced',
    'changed',
    'switch',
    'vibe',
    'mixed',
  ]) {
    test('NewAPI billing $mode', () async {
      client.wallet['newApi'] = {'balance': 5};
      client.wallet['aff']['balance'] = mode == 'mixed' ? 6.5 : 0;
      client.prices['policy']['strictApiBilling'] = false;
      if (mode == 'disabled') client.wallet['aff']['enabled'] = false;
      if (mode == 'no-aff') {
        client.wallet.remove('aff');
        client.prices.clear();
        client.wallet.remove('dailyBilling');
      }
      if (mode == 'unpriced') client.upstreamPrice = null;
      final vibe = mode == 'vibe' || mode == 'mixed';
      if (vibe) client.id = 'nai-v4.5-full';
      final raw = ordinaryPng();
      final input = !vibe
          ? params
          : params.copyWith(
              model: ImageModels.animeDiffusionV45Full,
              vibeReferencesV4: [
                VibeReference(
                  displayName: 'test',
                  rawImageData: raw,
                  vibeEncoding: '',
                  infoExtracted: .4,
                ),
              ],
            );
      final future = submitLfnGeneration(
        session: session,
        params: input,
        cancellation: token,
        isCurrent: () => session.isCurrent,
        approve: (_, _, _, quote) async {
          approvals++;
          expect(quote.settlement, LfnSettlement.newApi);
          expect(quote.newApiUsd, mode == 'unpriced' ? null : .25);
          expect(quote.totalAff, mode == 'mixed' ? 8 : 0);
          expect(quote.encodeWithGeneration, mode == 'vibe');
          expect(
            formatLfnQuote(quote),
            mode == 'unpriced'
                ? 'NewAPI'
                : mode == 'mixed'
                ? r'8 AFF + NewAPI $0.25'
                : r'NewAPI $0.25',
          );
          if (mode == 'changed') client.upstreamPrice = .333;
          if (mode == 'switch') client.wallet['aff']['balance'] = 500;
          return true;
        },
      );
      if (mode == 'changed' || mode == 'switch') {
        await expectLater(future, throwsA(code('quote_changed')));
        expect(client.orders, isEmpty);
      } else {
        expect((await future).single, orderedEquals(client.result));
        expect(
          [
            approvals,
            client.checks,
            client.charges,
            client.verifications,
            client.pricingReads,
          ],
          [1, 1, 1, 1, 2],
        );
        expect(client.encodes, hasLength(mode == 'mixed' ? 1 : 0));
        if (mode == 'vibe') {
          expect(client.orders.single['reference_images'], [
            'data:image/png;base64,${base64Encode(raw)}',
          ]);
          expect(
            client.orders.single['reference_information_extracted_multiple'],
            [.4],
          );
        }
      }
    });
  }
  test('NewAPI tier, model and Beijing hourly rates', () {
    double? cost(
      LfnJson p, {
      String model = 'nai-v5-full',
      int samples = 1,
      int anlas = 0,
    }) => estimateLfnNewApiUsd(
      p,
      model: model,
      samples: samples,
      anlas: anlas,
      small: true,
    );
    final ratio = <String, dynamic>{
      'modelRatio': 2,
      'groupRatio': 1,
      'modelRatioKnown': true,
    };
    expect(cost(ratio), .0001);
    expect(cost(ratio, model: 'nai-v5-full-medium'), .000072);
    expect(
      cost(
        {
          'tiered': true,
          'outOfEnvelopeBalancePerUsageToken': .0001,
          'outOfEnvelopeBaseBalancePerImage': .2,
        },
        model: 'nai-v4.5-full',
        samples: 2,
        anlas: 10,
      ),
      .25,
    );
    expect(
      cost({
        'asOf': '2026-12-15T16:00:00Z',
        'hourlyImagePricing': {
          'startHour': 23,
          'endHour': 7,
          'inWindowUsd': .33,
          'outsideWindowUsd': .66,
        },
      }),
      .33,
    );
    expect(cost({'tiered': true, 'inEnvelopeUsd': .012}), .012);
    expect(cost({'billingMode': 'tiered_expr'}), isNull);
  });
  test(
    'original V4 uses the V4.5 daily tiers but never its package waiver',
    () {
      final billing = LfnBilling(client.prices, client.wallet);
      final v4 = params.copyWith(model: ImageModels.animeDiffusionV4Full);
      client.wallet['dailyBilling']['counts']['v45'] = 2;
      expect(billing.estimate(v4).totalAff, 4);
      expect(billing.quote(v4).totalAff, 4);
    },
  );
  test('V5 Curated infill prices the actual V4.5 Curated inpaint request', () {
    final input = ordinaryPng();
    final infill = params.copyWith(
      model: ImageModels.animeDiffusionV5Curated,
      action: ImageGenerationAction.infill,
      sourceImage: input,
      maskImage: input,
    );
    final billing = LfnBilling(client.prices, client.wallet);
    expect(
      billing.quote(infill, wireId: 'nai-v4.5-curated-inpaint').totalAff,
      1,
    );
    expect(
      billing
          .quote(infill, wireId: ImageModels.animeDiffusionV45CuratedInpainting)
          .totalAff,
      1,
    );
    expect(
      () => billing.quote(infill, wireId: 'nai-v5-curated'),
      throwsA(code('model_unavailable')),
    );
  });
  test('incomplete or invalid rates never become free or a guessed fee', () {
    final billing = LfnBilling(client.prices, client.wallet);
    client.wallet.remove('packageFreeAllowance');
    expect(
      () => billing.estimate(
        params.copyWith(model: ImageModels.animeDiffusionV45Full),
      ),
      throwsA(code('tiled_pricing')),
    );
    client.prices['policy'].remove('v5LimitBaseAff');
    expect(() => billing.estimate(params), throwsA(code('tiled_pricing')));
    expect(() => billing.quote(params), throwsA(code('tiled_pricing')));
    client.prices['fixedCosts'] = {'nai-v5-full': 0};
    expect(billing.estimate(params).totalAff, 0);
    client.prices['serverTime'] = 9000000000000000;
    expect(() => billing.estimate(params), throwsA(code('tiled_pricing')));
  });
  test(
    'wallet uses AFF total, never upstream or an invented missing package',
    () {
      final billing = LfnBilling(client.prices, client.wallet);
      client.wallet['newApi'] = {'balance': 500};
      expect(billing.totalBalance, 201.5);
      client.wallet['aff'].remove('packageBalance');
      expect(billing.totalBalance, isNull);
      client.wallet['aff']['totalBalance'] = 213.1234;
      expect(billing.totalBalance, 213.1234);
      expect(billing.packageBalance, isNull);
      expect(() => billing.estimate(params), throwsA(code('tiled_pricing')));
      client.wallet['aff']['enabled'] = false;
      expect(billing.totalBalance, isNull);
    },
  );
  for (final scenario in [
    'session_changed',
    'model_unavailable',
    'quote_changed',
    'cancelled',
  ]) {
    test('reject $scenario after confirmation without dispatch', () async {
      await expectLater(
        run(
          beforeApproval: () {
            switch (scenario) {
              case 'session_changed':
                session.isCurrent = false;
              case 'model_unavailable':
                client.id = ImageModels.animeDiffusionV5Full;
              case 'quote_changed':
                (client.wallet['aff'] as Map)['packageBalance'] = 0;
              case 'cancelled':
                token.cancel();
            }
          },
        ),
        throwsA(code(scenario)),
      );
      expect([approvals, client.charges], [1, 0]);
    });
  }
  test('only the first sample of one small request gets the base waiver', () {
    final charges = LfnBilling.sampleCharges(
      params.copyWith(nSamples: 3),
      'nai-v5-full',
    );
    expect(charges, [
      (small: true, anlas: 0),
      (small: false, anlas: 30),
      (small: false, anlas: 30),
    ]);
    final large = params.copyWith(width: 1536, height: 1024, nSamples: 2);
    expect(LfnBilling.sampleCharges(large, 'nai-v5-full'), [
      (small: false, anlas: 45),
      (small: false, anlas: 45),
    ]);
    expect(
      LfnBilling.sampleCharges(large, 'nai-v5-full-medium').first.anlas,
      26,
    );
  });
  test('package free slots are restricted to plain V4.5 single requests', () {
    final billing = LfnBilling(client.prices, client.wallet);
    final eligible = params.copyWith(model: ImageModels.animeDiffusionV45Full);
    expect(billing.quote(eligible).totalAff, 0);
    expect(
      billing
          .quote(params.copyWith(model: ImageModels.animeDiffusionV45Curated))
          .totalAff,
      0,
    );
    expect(billing.quote(params).totalAff, 2);
    expect(
      billing.quote(eligible.copyWith(steps: 29)).totalAff,
      greaterThan(0),
    );
  });
  test('excluded IDs never inherit standard prices, overrides or waivers', () {
    const wire = 'nai-v5-full-limit';
    final billing = LfnBilling(client.prices, client.wallet);
    client.prices['fixedCosts'] = {wire: 0, 'nai-v5-full': 9};
    final unavailable = throwsA(code('model_unavailable'));
    for (final id in [wire, 'nai-v5-LiMiTed-full', 'LIMIT-nai-v5-full']) {
      expect(() => billing.estimate(params, wireId: id), unavailable);
      expect(() => LfnBilling.sampleCharges(params, id), unavailable);
    }
    final retired = params.copyWith(
      model: '${ImageModels.animeDiffusionV45Full}-limit',
    );
    expect(() => billing.quote(retired), unavailable);
    expect(
      () => LfnBilling.sampleCharges(retired, 'nai-v4.5-full'),
      unavailable,
    );
    expect(
      () => billing.quote(
        params.copyWith(model: ImageModels.animeDiffusionV45Full),
        wireId: 'nai-v4.5-full-limit',
      ),
      unavailable,
    );
  });
  test('restored retired drafts cannot purchase the regular model', () async {
    final billing = LfnBilling(client.prices, client.wallet);
    for (final saved in [
      {...params.toJson(), 'lfnLimitTier': true},
      {...params.toJson(), 'model': '${params.model}-limit'},
    ]) {
      final restored = ImageParams.fromJson(visibleGenerationSnapshot(saved));
      expect(() => billing.quote(restored), throwsA(code('model_unavailable')));
      await expectLater(
        submitLfnGeneration(
          session: session,
          params: restored,
          cancellation: token,
          isCurrent: () => session.isCurrent,
          approve: (_, _, _, _) async {
            approvals++;
            return true;
          },
        ),
        throwsA(code('model_unavailable')),
      );
    }
    expect((client.reads, approvals, client.charges), (0, 0, 0));
  });
  test(
    'only an excluded model advertised stops before pricing and approval',
    () async {
      client.id = 'nai-v5-full-limit';
      await expectLater(run(), throwsA(code('model_unavailable')));
      expect((client.reads, approvals, client.charges), (0, 0, 0));
    },
  );
  test('fixed prices prefer the exact advertised wire variant', () {
    (client.prices['fixedCosts'] as LfnJson).addAll({
      'nai-v5-full': 9,
      params.model: 7,
    });
    final billing = LfnBilling(client.prices, client.wallet);
    expect(billing.quote(params, wireId: params.model).totalAff, 7);
    expect(billing.quote(params, wireId: 'nai-v5-full').totalAff, 9);
  });

  test(
    'three real 1280x1280 PNG inputs above the old combined cap reach one signed V5 POST',
    () async {
      final sources = List.generate(3, (i) {
        final canvas = img.Image(width: 1280, height: 1280, numChannels: 4);
        img.fill(canvas, color: img.ColorRgba8(60 + 60 * i, 20, 60, 255));
        return img.encodePng(canvas, level: 0);
      });
      expect(
        sources.fold<int>(0, (n, s) => n + s.length),
        greaterThan(25 * 1024 * 1024 * 3 ~/ 4),
      );
      final refs = [
        for (final (i, image) in sources.indexed)
          PreciseReference(
            image: image,
            type: PreciseRefType.values[i],
            strength: 0.25 + i,
          ),
      ];
      final images = await submitLfnGeneration(
        session: session,
        params: params.copyWith(preciseReferences: refs),
        cancellation: token,
        isCurrent: () => session.isCurrent,
        approve: (_, _, draft, quote) async {
          expect(quote.anlas, 15);
          expect(quote.vibeEncodings, 0);
          expect(draft.preciseReferences, hasLength(3));
          return true;
        },
      );
      final wire = client.orders.single;
      expect(wire['model'], 'nai-v5-full');
      expect(wire['operation'], 'precise-reference');
      expect(utf8.encode(jsonEncode(wire)).length, lessThan(25 * 1024 * 1024));
      final uploaded = wire['references'] as List;
      expect(uploaded, hasLength(3));
      for (final (i, ref) in uploaded.indexed) {
        final bytes = base64Decode(ref['reference_image'] as String);
        expect(DecodedImageSize.readHeader(bytes), (1024, 1024));
        expect(img.decodePng(bytes)!.getPixel(0, 0).r, 60 + 60 * i);
        expect(ref['strength'], 0.25 + i);
        expect(DecodedImageSize.readHeader(sources[i]), (1280, 1280));
      }
      expect(images.single, orderedEquals(client.result));
      expect(client.verifications, 1);
    },
  );
  for (final mode in ['approved', 'cancel', 'timeout']) {
    test('V4.5 paid encoding for three raw inputs: $mode', () async {
      client.id = 'nai-v4.5-full';
      client.failEncoding = mode == 'timeout';
      final p = params.copyWith(
        model: ImageModels.animeDiffusionV45Full,
        vibeReferencesV4: [
          for (var i = 0; i < 3; i++)
            VibeReference(
              displayName: 'raw-$i',
              rawImageData: ordinaryPng(),
              vibeEncoding: '',
              infoExtracted: .2 + i / 10,
            ),
        ],
      );
      final future = submitLfnGeneration(
        session: session,
        params: p,
        cancellation: token,
        isCurrent: () => session.isCurrent,
        approve: (_, _, draft, quote) async {
          approvals++;
          expect(client.encodes, isEmpty);
          expect(quote.vibeEncodings, 3);
          expect(quote.anlas, 6);
          expect(quote.totalAff, 25);
          return mode != 'cancel';
        },
      );
      if (mode == 'approved') {
        expect((await future).single, orderedEquals(client.result));
        final refs = client.orders.single['reference_images'] as List;
        expect(refs.map((s) => base64Decode(s as String).first), [1, 2, 3]);
        expect(
          client.encodes.map((e) => e['model']),
          List.filled(3, client.id),
        );
        expect(client.encodes.map((e) => e['information_extracted']), [
          .2,
          .2 + .1,
          .4,
        ]);
      } else {
        await expectLater(
          future,
          throwsA(
            code(mode == 'cancel' ? 'cancelled' : 'generation_outcome_unknown'),
          ),
        );
        expect(client.encodes, hasLength(mode == 'cancel' ? 0 : 1));
        expect(client.orders, isEmpty);
      }
      expect(approvals, 1);
    });
  }

  for (final outcome in ['approve', 'cancel', 'switched']) {
    test(
      'manual Vibe transport is account-scoped and never orders a generation: $outcome',
      () async {
        client.id = 'nai-v4.5-full';
        final container = ProviderContainer(
          overrides: [
            lfnSessionProvider.overrideWithValue(session),
            dioClientProvider.overrideWithValue(Dio()),
            naiImageEnhancementApiServiceProvider.overrideWith(
              LfnVibeTransport.new,
            ),
            lfnPaymentApprovalProvider.overrideWithValue((
              active,
              id,
              draft,
              quote,
            ) async {
              expect(active, same(session));
              expect(id, client.id);
              expect(quote.requests, 0);
              expect(quote.vibeEncodings, 1);
              expect(quote.totalAff, 8);
              expect(client.encodes, isEmpty);
              approvals++;
              if (outcome == 'switched') session.isCurrent = false;
              return outcome != 'cancel';
            }),
          ],
        );
        addTearDown(container.dispose);
        final input = ordinaryPng();
        final request = container
            .read(naiImageEnhancementApiServiceProvider)
            .encodeVibe(
              input,
              model: ImageModels.animeDiffusionV45Full,
              informationExtracted: 0.75,
            );
        if (outcome == 'approve') {
          expect(base64Decode(await request).first, 1);
          expect(client.encodes.single, {
            'model': client.id,
            'image': 'data:image/png;base64,${base64Encode(input)}',
            'information_extracted': 0.75,
          });
        } else {
          await expectLater(
            request,
            throwsA(
              code(outcome == 'switched' ? 'session_changed' : 'cancelled'),
            ),
          );
          expect(client.encodes, isEmpty);
        }
        expect(approvals, 1);
        expect(client.orders, isEmpty);
      },
    );
  }
}
