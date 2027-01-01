import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:archive/archive.dart' show getCrc32;
import 'package:dio/dio.dart' show CancelToken, Dio;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/network/dio_client.dart';
import 'package:lfn_launcher/core/network/nai_api_endpoint_service.dart';
import 'package:lfn_launcher/core/services/android_foreground_task_service.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_generation_api_service.dart';
import 'package:lfn_launcher/data/models/character/character_prompt.dart' as ui;
import 'package:lfn_launcher/data/services/vibe_library_storage_service.dart';
import 'package:lfn_launcher/presentation/providers/character_prompt_provider.dart';
import 'package:lfn_launcher/presentation/providers/generation/batch_generation_notifier.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_params_notifier.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_settings_notifiers.dart';
import 'package:lfn_launcher/presentation/providers/generation/image_workflow_controller.dart';
import 'package:lfn_launcher/presentation/providers/generation/vibe_reference_service.dart';
import 'package:lfn_launcher/presentation/utils/asset_protection_guard.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_enhancement_api_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart'
    show lfnSessionProvider;
import 'package:lfn_launcher/presentation/providers/lfn_generation_billing.dart';
import 'package:lfn_launcher/presentation/providers/lfn_vibe_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/enums/precise_ref_type.dart';
import 'package:lfn_launcher/core/utils/decoded_image_size.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_reference.dart';
import 'package:lfn_launcher/core/lfn/lfn_model_migration.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/auth/lfn_api_key_manager.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_api_client.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_billing.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';

import 'package:lfn_launcher/data/services/lfn/tiled/lfn_tile_quote.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_new_api_pricing.dart';

import '../../helpers/memory_local_storage.dart';
import '../artifacts/artifact_fixtures.dart';
import '../tiled/tile_fixtures.dart' show balance, code, pricing;

Uint8List _resignBillingPng(Uint8List pngBytes, String proof) {
  final view = ByteData.sublistView(pngBytes);
  final out = BytesBuilder(copy: false)..add(Uint8List.sublistView(pngBytes, 0, 8));
  var offset = 8;
  var inserted = false;
  void writeCarrier() {
    final payload = latin1.encode('LFN-Watermark\x00$proof');
    final typeBytes = latin1.encode('tEXt');
    final len = ByteData(4)..setUint32(0, payload.length);
    final crcInput = Uint8List(4 + payload.length)
      ..setRange(0, 4, typeBytes)
      ..setRange(4, 4 + payload.length, payload);
    final crc = ByteData(4)..setUint32(0, getCrc32(crcInput));
    out
      ..add(len.buffer.asUint8List())
      ..add(typeBytes)
      ..add(payload)
      ..add(crc.buffer.asUint8List());
  }

  while (offset + 12 <= pngBytes.length) {
    final size = view.getUint32(offset);
    final type = latin1.decode(Uint8List.sublistView(pngBytes, offset + 4, offset + 8));
    final end = offset + 12 + size;
    if (end > pngBytes.length) break;
    if (type == 'tEXt') {
      final data = Uint8List.sublistView(pngBytes, offset + 8, offset + 8 + size);
      final sep = data.indexOf(0);
      if (sep > 0 && latin1.decode(data.sublist(0, sep)) == 'LFN-Watermark') {
        offset = end;
        continue;
      }
    }
    if (!inserted && type == 'IDAT') {
      writeCarrier();
      inserted = true;
    }
    out.add(Uint8List.sublistView(pngBytes, offset, end));
    offset = end;
  }
  return out.takeBytes();
}

class _Client extends Fake implements LfnClient {
  @override
  final origin = 'https://billing.invalid';
  final wallet = balance();
  final prices = pricing();
  double? upstreamPrice = .125;
  int pricingReads = 0;
  Uint8List result = signedPng('billing');
  String id = 'nai-v5-full';
  int charges = 0, checks = 0, verifications = 0, reads = 0;
  bool timeout = false;
  bool failEncoding = false;
  final encodes = <LfnJson>[];
  final orders = <LfnJson>[];
  final editorExports = <Uint8List>[];
  Uint8List? _lastSignedExport;
  String? expectedImage;
  bool checkExpectedImage = true;
  void Function()? onIdentity;
  Future<void> Function(int order)? onOrder;
  @override
  Future<({String ownerId, String name})> identity() async {
    checks++;
    onIdentity?.call();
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
    if (checkExpectedImage) {
      expect(body['image'], expectedImage);
    }
    if (timeout) throw const LfnException('timeout');
    await onOrder?.call(charges);
    return utf8.encode(
      jsonEncode({'image': 'data:image/png;base64,${base64Encode(result)}'}),
    );
  }

  @override
  Future<({Uint8List bytes, String mimeType})> postImageWithHeaders(
    String path, {
    required Uint8List data,
    required String mimeType,
    Map<String, String>? headers,
    int maxBytes = 128 * 1024 * 1024,
    CancelToken? cancelToken,
  }) async {
    expect(path, '/api/images/editor-export');
    expect(mimeType, 'image/png');
    expect(headers?['X-LFN-Export-Source'], 'editor');
    editorExports.add(data);
    final signed = _resignBillingPng(data, 'billing-editor-export');
    _lastSignedExport = signed;
    return (bytes: signed, mimeType: 'image/png');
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
    expect(data, orderedEquals(_lastSignedExport ?? result));
    verifications++;
    return {'valid': true, 'shaMatch': true};
  }
}

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  @override
  LfnApiClient? get apiClient => null;
  @override
  LfnApiKeyManager? get apiKeyManager => null;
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

class _NoFallback extends Fake implements NAIImageGenerationApiService {}

class _Library extends Fake implements VibeLibraryStorageService {}

class _Foreground extends AndroidForegroundTaskService {
  @override
  Future<Future<void> Function()> tryAcquire({String? context}) async =>
      () async {};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  group('generation protection', () {
    final large = params.copyWith(width: 1536, height: 1024); // 45 Anlas

    ProviderContainer setup({
      int threshold = 45,
      bool protect = true,
      bool warn = true,
      HighAnlasCostWarning? onWarning,
    }) {
      final storage = MemoryLocalStorage()
        ..values.addAll({
          StorageKeys.protectionMode: protect,
          StorageKeys.protectionWarnHighAnlasCost: warn,
          StorageKeys.protectionHighAnlasCostThreshold: threshold,
        });
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWithValue(storage),
          androidForegroundTaskServiceProvider.overrideWithValue(_Foreground()),
          naiImageGenerationApiServiceProvider.overrideWithValue(_NoFallback()),
          lfnSessionProvider.overrideWithValue(session),
          lfnHighAnlasWarningProvider.overrideWithValue((
            estimate,
            limit,
          ) async {
            approvals++;
            expect(limit, threshold);
            expect(estimate.knownCost, estimate.confirmationCost);
            return onWarning == null || await onWarning(estimate, limit);
          }),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    for (final (threshold, protect, warn, prompts) in [
      (46, true, true, 0),
      (45, true, true, 1),
      (44, true, true, 1),
      (1, true, false, 0),
      (1, false, true, 0),
    ]) {
      test(
        '45 Anlas: limit=$threshold protection=$protect warning=$warn',
        () async {
          final container = setup(
            threshold: threshold,
            protect: protect,
            warn: warn,
          );
          final request = container.read(
            Provider((ref) => bindLfnGeneration(ref, session)),
          );
          await request(large, token);
          expect(
            (approvals, client.reads, client.checks, client.charges),
            (prompts, 2, 1, 1),
          );
        },
      );
    }

    for (final reason in ['cancelled', 'quote_changed', 'session_changed']) {
      test('$reason stops before the first order', () async {
        final container = setup(
          onWarning: (_, _) async {
            if (reason == 'session_changed') session.isCurrent = false;
            if (reason == 'quote_changed') {
              client.wallet['aff']['packageBalance'] = 0;
            }
            return reason != 'cancelled';
          },
        );
        final request = container.read(
          Provider((ref) => bindLfnGeneration(ref, session)),
        );
        await expectLater(request(large, token), throwsA(code(reason)));
        expect((approvals, client.charges), (1, 0));
        expect(token.isCancelled, reason == 'cancelled');
      });
    }

    for (final accept in [false, true]) {
      test('parallel batch shares one 90 Anlas decision: $accept', () async {
        final decision = Completer<bool>();
        final container = setup(
          threshold: 90,
          onWarning: (estimate, _) {
            expect(estimate.confirmationCost, 90);
            return decision.future;
          },
        );
        final notifier = container.read(
          batchGenerationNotifierProvider.notifier,
        );
        final run = notifier.generateBatch(large, count: 2, concurrency: 2);
        await pumpEventQueue();
        expect((approvals, client.reads, client.charges), (1, 2, 0));
        decision.complete(accept);
        await run;
        expect(approvals, 1);
        expect(client.charges, accept ? 2 : 0);
        expect(
          notifier.state.status,
          accept
              ? BatchGenerationStatus.completed
              : BatchGenerationStatus.cancelled,
        );
      });
    }

    test(
      'ordinary rejection leaves other items runnable; retry prices only failures',
      () async {
        final container = setup(threshold: 90);
        final notifier = container.read(
          batchGenerationNotifierProvider.notifier,
        );
        client.onOrder = (order) async {
          if (order == 1) throw const LfnException('http_error', status: 400);
        };
        await notifier.generateBatch(large, count: 2);
        expect(
          (approvals, client.charges, notifier.state.failedCount),
          (1, 2, 1),
        );
        expect(notifier.state.completedCount, 1);
        await notifier.retryFailed(large);
        expect(
          (approvals, client.charges, notifier.state.completedCount),
          (1, 3, 2),
        );
      },
    );

    test(
      'warnings off does not disable live price checks or batch stops',
      () async {
        final container = setup(warn: false);
        final notifier = container.read(
          batchGenerationNotifierProvider.notifier,
        );
        client.onIdentity = () => client.wallet['aff']['packageBalance'] = 0;
        await notifier.generateBatch(large, count: 2);
        expect((approvals, client.reads, client.charges), (0, 2, 0));
        expect(notifier.state.items.first.error, contains('quote_changed'));
        expect(notifier.state.items.last.isCancelled, isTrue);
      },
    );
  });

  test(
    'saving library parameters still reviews an implicit encoding',
    () async {
      client.id = 'nai-v4.5-full';
      final container = ProviderContainer(
        overrides: [
          lfnSessionProvider.overrideWithValue(session),
          dioClientProvider.overrideWithValue(Dio()),
          naiImageEnhancementApiServiceProvider.overrideWith(
            LfnVibeTransport.new,
          ),
          lfnLibraryEncodingApprovalProvider.overrideWithValue((
            active,
            wire,
            _,
            quote,
          ) async {
            approvals++;
            expect(active, same(session));
            expect(wire, client.id);
            expect(quote.requests, 0);
            expect(quote.totalAff, 8);
            return false;
          }),
        ],
      );
      addTearDown(container.dispose);
      final service = VibeReferenceService(
        libraryStorage: _Library(),
        enhancementApi: container.read(naiImageEnhancementApiServiceProvider),
        endpoints: NaiApiEndpointService(),
        foreground: AndroidForegroundTaskService(supported: false),
        requestEncodingAuthentication: () => true,
        preparePostBillingRefresh: () {},
        schedulePostBillingRefresh: () {},
      );
      final saved = await service.prepareForLibrarySave(
        VibeReference(
          displayName: 'library',
          vibeEncoding: '',
          rawImageData: ordinaryPng(),
        ),
        model: ImageModels.animeDiffusionV45Full,
        strength: 0.5,
        informationExtracted: 0.75,
      );
      expect(saved, isNull);
      expect((approvals, client.checks, client.encodes.length), (1, 0, 0));
    },
  );

  for (final outcome in ['encode', 'changed', 'switched']) {
    test(
      'manual Vibe rechecks price and account without a second dialog: $outcome',
      () async {
        client.id = 'nai-v4.5-full';
        client.onIdentity = () {
          if (outcome == 'switched') session.isCurrent = false;
          if (outcome == 'changed') client.prices['fixedCosts'][client.id] = 9;
        };
        final container = ProviderContainer(
          overrides: [
            lfnSessionProvider.overrideWithValue(session),
            dioClientProvider.overrideWithValue(Dio()),
            naiImageEnhancementApiServiceProvider.overrideWith(
              LfnVibeTransport.new,
            ),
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
        if (outcome == 'encode') {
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
              code(outcome == 'switched' ? 'session_changed' : 'quote_changed'),
            ),
          );
          expect(client.encodes, isEmpty);
        }
        expect(client.checks, 1);
        expect(client.reads, outcome == 'switched' ? 1 : 2);
        expect(client.orders, isEmpty);
      },
    );
  }

  test(
    'lfnAffEstimateProvider quotes focused geometry without focused_crop error',
    () async {
      client.id = 'nai-v5-inpaint';
      final sourceCanvas = img.Image(width: 2048, height: 2048, numChannels: 4);
      img.fill(sourceCanvas, color: img.ColorRgba8(20, 40, 80, 255));
      final source = Uint8List.fromList(img.encodePng(sourceCanvas, level: 1));
      final maskCanvas = img.Image(width: 2048, height: 2048, numChannels: 4);
      img.fill(maskCanvas, color: img.ColorRgba8(0, 0, 0, 255));
      img.fillRect(
        maskCanvas,
        x1: 960,
        y1: 960,
        x2: 1087,
        y2: 1087,
        color: img.ColorRgba8(255, 255, 255, 255),
      );
      final mask = Uint8List.fromList(img.encodePng(maskCanvas, level: 1));
      final focusedParams = params.copyWith(
        action: ImageGenerationAction.infill,
        width: 2048,
        height: 2048,
        sourceImage: source,
        maskImage: mask,
      );
      final container = ProviderContainer(
        overrides: [
          lfnSessionProvider.overrideWithValue(session),
          generationParamsNotifierProvider.overrideWithBuild(
            (_, _) => focusedParams,
          ),
          imagesPerRequestProvider.overrideWithBuild((_, _) => 1),
          characterPromptNotifierProvider.overrideWithBuild(
            (_, _) => const ui.CharacterPromptConfig(),
          ),
          imageWorkflowControllerProvider.overrideWithBuild(
            (_, _) => const ImageWorkflowState(
              mode: ImageWorkflowMode.inpaint,
              focusedInpaintEnabled: true,
              focusedSelectionRect: Rect.fromLTWH(960, 960, 128, 128),
              minimumContextMegaPixels: 64.0,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final settled = Completer<AsyncValue<LfnAffEstimate?>>();
      final sub = container.listen(lfnAffEstimateProvider, (_, next) {
        if (!next.isLoading && !settled.isCompleted) {
          settled.complete(next);
        }
      }, fireImmediately: true);
      addTearDown(sub.close);

      final state = await settled.future.timeout(const Duration(seconds: 15));
      expect(state.hasError, isFalse, reason: '${state.error}');
      final estimate = state.requireValue!;
      // Cropped focused request fits within 1024x1024 (small), costing 0 Anlas
      // vs 2048x2048 which is > 3.14 MP and far costlier.
      expect(estimate.charge.anlas, 0);
      expect(estimate.totalAff, 2);
    },
  );

  test(
    'bindLfnGeneration quotes cropped focused geometry for >3.14MP source and returns composited full-size signed image',
    () async {
      client.id = 'nai-v5-inpaint';
      client.checkExpectedImage = false;
      final sourceCanvas = img.Image(width: 2048, height: 2048, numChannels: 4);
      img.fill(sourceCanvas, color: img.ColorRgba8(30, 190, 50, 255));
      final source = Uint8List.fromList(img.encodePng(sourceCanvas, level: 1));
      final maskCanvas = img.Image(width: 2048, height: 2048, numChannels: 4);
      img.fill(maskCanvas, color: img.ColorRgba8(0, 0, 0, 255));
      img.fillRect(
        maskCanvas,
        x1: 960,
        y1: 960,
        x2: 1087,
        y2: 1087,
        color: img.ColorRgba8(255, 255, 255, 255),
      );
      final mask = Uint8List.fromList(img.encodePng(maskCanvas, level: 1));
      final serverPatch = img.Image(width: 1024, height: 1024, numChannels: 4);
      img.fill(serverPatch, color: img.ColorRgba8(240, 30, 120, 255));
      client.result = _resignBillingPng(
        Uint8List.fromList(img.encodePng(serverPatch, level: 1)),
        'focused-patch',
      );

      final storage = MemoryLocalStorage()
        ..values.addAll({
          StorageKeys.protectionMode: true,
          StorageKeys.protectionWarnHighAnlasCost: true,
          StorageKeys.protectionHighAnlasCostThreshold: 10,
        });
      var warnings = 0;
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWithValue(storage),
          lfnSessionProvider.overrideWithValue(session),
          lfnHighAnlasWarningProvider.overrideWithValue((_, _) async {
            warnings++;
            return true;
          }),
        ],
      );
      addTearDown(container.dispose);

      final request = container.read(
        Provider((ref) => bindLfnGeneration(ref, session)),
      );
      final images = await request(
        params.copyWith(
          action: ImageGenerationAction.infill,
          width: 2048,
          height: 2048,
          sourceImage: source,
          maskImage: mask,
        ),
        token,
        focusedInpaintEnabled: true,
        minimumContextMegaPixels: 64.0,
      );

      // Quoted at <= 1MP cropped size (0 Anlas < threshold 10), so no warning!
      expect(warnings, 0);
      expect(client.orders, hasLength(1));
      final reqWidth = client.orders.single['width'] as int;
      final reqHeight = client.orders.single['height'] as int;
      expect(reqWidth * reqHeight, lessThanOrEqualTo(1048576));
      expect(client.editorExports, hasLength(1));
      expect(client.verifications, 1);

      final decoded = img.decodePng(images.single)!;
      expect((decoded.width, decoded.height), (2048, 2048));
      final corner = decoded.getPixel(16, 16);
      expect((corner.r, corner.g, corner.b), (30, 190, 50));
      final center = decoded.getPixel(1024, 1024);
      expect((center.r, center.g, center.b), (240, 30, 120));
    },
  );
}
