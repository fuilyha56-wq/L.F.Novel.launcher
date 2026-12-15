import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../models/image/image_params.dart';
import 'generation/lfn_generation.dart';
import 'lfn_client.dart';
import 'models/lfn_models.dart';
import 'tiled/lfn_tile_quote.dart';

/// This account's public rates and private counters. Never persist either as
/// an entitlement. The UI preview is advisory; dispatch obtains fresh snapshots.
final class LfnBilling {
  const LfnBilling(this.pricing, this.wallet);
  final LfnJson pricing;
  final LfnJson wallet;

  static Future<LfnBilling> load(
    LfnSession session, {
    CancelToken? cancelToken,
  }) async {
    session.checkCurrent();
    final responses = await Future.wait([
      session.client.get(
        '/api/public/credit-pricing',
        cancelToken: cancelToken,
      ),
      session.client.get('/api/wallet', cancelToken: cancelToken),
    ]);
    session.checkCurrent();
    return LfnBilling(responses.first, responses.last);
  }

  double? get personalBalance => _balance('balance');
  double? get packageBalance => _balance('packageBalance');
  double? _balance(String key) {
    final aff = wallet['aff'];
    if (aff is! Map || aff['enabled'] != true) return null;
    final value = aff[key];
    return value is num && value.isFinite && value >= 0
        ? value.toDouble()
        : null;
  }

  /// nSamples here is the sample count of ONE concrete server request, not
  /// the number of independently seeded batches in the launcher's draft.
  LfnTileQuote quote(ImageParams params, {String? wireId}) {
    LfnGeneration.validateParameters(params);
    final model = lfnBillingModel(
      params.requestModel,
      limited: params.lfnLimitTier,
    );
    final charges = sampleCharges(params, model);
    final allowance = wallet['packageFreeAllowance'];
    final remaining = allowance is Map ? allowance['remaining'] : null;
    final free =
        remaining is int &&
        remaining > 0 &&
        params.nSamples == 1 &&
        charges.first.small &&
        params.steps <= 28 &&
        RegExp(r'^nai-v4\.5-(full|curated)(-limit)?$').hasMatch(model) &&
        params.action == ImageGenerationAction.generate &&
        params.sourceImage == null &&
        !params.hasCharacters &&
        !params.hasAnyVibeReferences &&
        !params.hasPreciseReferences &&
        !LfnGeneration.hasPaidExtras(params);
    final fixed = pricing['fixedCosts'];
    // Server checks an explicit wire price before its canonical fallback.
    final resolved =
        wireId != null &&
            wireId != model &&
            fixed is Map &&
            fixed[wireId] != null
        ? {
            ...pricing,
            'fixedCosts': {...fixed, model: fixed[wireId]},
          }
        : pricing;
    return LfnTileQuote.fromCharges(
      pricing: resolved,
      wallet: wallet,
      model: model,
      charges: charges,
      freeSamples: free ? 1 : 0,
    );
  }

  /// Mirrors billableNaiAnlasBySample. Encoded V4 inputs have already paid
  /// their encoding fee; the website adapter rejects raw, unpriced V4 inputs.
  static List<({bool small, int anlas})> sampleCharges(
    ImageParams p,
    String model,
  ) {
    if (p.nSamples < 1 ||
        p.nSamples > 8 ||
        p.width < 1 ||
        p.height < 1 ||
        p.steps < 1) {
      throw const LfnException('unsupported_parameters');
    }
    final pixels = math.max(65536, p.width * p.height);
    final medium = model.endsWith('-medium');
    final steps = medium ? 14 : p.steps;
    final small = pixels <= 1048576 && steps <= 28;
    final pricingSteps = medium ? 14 / 1.06521739 : steps;
    final base =
        (2.951823174884865e-6 * pixels +
                5.753298233447344e-7 * pixels * pricingSteps)
            .ceil();
    final strength = switch (p.action) {
      ImageGenerationAction.generate => 1.0,
      ImageGenerationAction.img2img => p.strength,
      ImageGenerationAction.infill => p.inpaintStrength,
    };
    final cost = math.max(
      2,
      (base * (model.startsWith('nai-v5-') ? 1.5 : 1.0) * strength).ceil(),
    );
    // The admission cap uses the upstream cost before retail rounding,
    // request waivers and reference add-ons (image-request.ts).
    final officialCost = medium
        ? math.max(
            2,
            ((2.951823174884865e-6 + 5.753298233447344e-7 * 23) *
                    pixels /
                    1.75 *
                    1.5 *
                    strength)
                .ceil(),
          )
        : cost;
    if (officialCost > 140) throw const LfnException('unsupported_parameters');
    final addons =
        5 * p.preciseReferenceCount +
        (model.startsWith('nai-v4')
            ? 2 * math.max<int>(0, p.enabledVibeReferencesV4.length - 4)
            : 0);
    return List.generate(
      p.nSamples,
      (i) => (
        small: small && i == 0,
        anlas: addons + (small && i == 0 ? 0 : cost),
      ),
      growable: false,
    );
  }
}

typedef LfnPaymentApproval =
    Future<bool> Function(
      LfnSession session,
      String wireId,
      ImageParams params,
      LfnTileQuote quote,
    );

/// There is exactly one billable call. Neither a timeout nor a partial result
/// can fall back to an alternate transport, new account or a second purchase.
Future<List<Uint8List>> submitLfnGeneration({
  required LfnSession session,
  required ImageParams params,
  required CancelToken cancellation,
  required LfnPaymentApproval approve,
  required bool Function() isCurrent,
}) async {
  void check() {
    if (cancellation.isCancelled) throw const LfnException('cancelled');
    if (!isCurrent()) throw const LfnException('session_changed');
    session.checkCurrent();
  }

  check();
  LfnGeneration.validateParameters(params);
  // Freezed wraps lists but the editor can still mutate their backing data.
  // Freeze only enabled inputs, before the first await, for both quotes and POST.
  Uint8List copy(Uint8List value) =>
      Uint8List.fromList(value).asUnmodifiableView();
  params = params.copyWith(
    sourceImage: params.sourceImage == null ? null : copy(params.sourceImage!),
    maskImage: params.maskImage == null ? null : copy(params.maskImage!),
    characters: List.unmodifiable(params.characters),
    preciseReferences: [
      for (final ref in params.enabledPreciseReferences)
        ref.copyWith(image: copy(ref.image)),
    ],
    vibeReferencesV4: [
      for (final ref in params.enabledVibeReferencesV4)
        ref.copyWith(
          thumbnail: null,
          rawImageData: params.isV3Model && ref.rawImageData != null
              ? copy(ref.rawImageData!)
              : null,
        ),
    ],
  );
  final model = resolveLfnModel(params, await loadLfnModels(session));
  check();
  final preview = await LfnBilling.load(session, cancelToken: cancellation);
  final quote = preview.quote(params, wireId: model);
  check();
  if (!await approve(session, model, params, quote)) {
    cancellation.cancel();
    throw const LfnException('cancelled');
  }
  check();
  await session.client.identity();
  check();
  final live = await LfnBilling.load(session, cancelToken: cancellation);
  check();
  if (!quote.sameCharge(live.quote(params, wireId: model))) {
    throw const LfnException('quote_changed');
  }
  final images = await LfnGeneration(
    session,
  ).generate(params, cancelToken: cancellation, expectedWireId: model);
  check();
  return images;
}
