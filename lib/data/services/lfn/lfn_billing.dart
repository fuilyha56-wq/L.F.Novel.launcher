import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/constants/api_constants.dart';
import '../../../core/network/request_builders/nai_image_request_builder.dart';
import '../../../core/network/request_builders/precise_reference_send_filter.dart';
import '../../../core/services/anlas_calculator.dart';
import '../../models/image/image_params.dart';
import 'auth/lfn_api_key_manager.dart';
import 'generation/lfn_generation.dart';
import 'generation/lfn_generation_input.dart';
import 'generation/lfn_vibe_encoding.dart';
import 'lfn_client.dart';
import 'lfn_new_api_pricing.dart';
import 'models/lfn_models.dart';
import 'tiled/lfn_tile_quote.dart';

/// This account's public rates and private counters. Never persist either as
/// an entitlement. The UI preview is advisory; dispatch obtains fresh snapshots.
final class LfnBilling {
  const LfnBilling(this.pricing, this.wallet, {this.isPricingPending = false});
  final LfnJson pricing;
  final LfnJson wallet;
  final bool isPricingPending;

  static Future<LfnBilling> load(
    LfnSession session, {
    CancelToken? cancelToken,
  }) async {
    final token = cancelToken ?? CancelToken();
    final result = await watchDisplay(session, cancelToken: token).firstWhere(
      (value) => !value.isPricingPending,
      orElse: () => throw const LfnException('cancelled'),
    );
    session.checkCurrent();
    return result;
  }

  static Stream<LfnBilling> watchDisplay(
    LfnSession session, {
    required CancelToken cancelToken,
  }) async* {
    if (cancelToken.isCancelled) return;
    session.checkCurrent();
    // Register the error handler immediately: the public endpoint can fail
    // before the wallet returns, or even after its consumer has been disposed.
    final pricing = _displayPricing(session, cancelToken);
    final LfnJson wallet;
    try {
      wallet = await session.client.get('/api/wallet', cancelToken: cancelToken);
    } on LfnException catch (error) {
      // Disposing the display subscription aborts both in-flight requests.
      // A cancellation without our token is still a real request error.
      if (cancelToken.isCancelled && error.code == 'cancelled') return;
      rethrow;
    }
    if (cancelToken.isCancelled) return;
    session.checkCurrent();
    yield LfnBilling(const {}, wallet, isPricingPending: true);
    final (rates, failure) = await pricing;
    if (cancelToken.isCancelled) return;
    session.checkCurrent();
    if (failure != null) {
      final (error, stack) = failure;
      if (error is! LfnException ||
          error.status == 401 ||
          error.code == 'session_changed' ||
          error.code == 'cancelled') {
        Error.throwWithStackTrace(error, stack);
      }
    }
    yield LfnBilling(rates, wallet);
  }

  static Future<(LfnJson, (Object, StackTrace)?)> _displayPricing(
    LfnSession session,
    CancelToken token,
  ) async {
    try {
      final rates = await session.client.get(
        '/api/public/credit-pricing',
        cancelToken: token,
      );
      return (rates, null);
    } catch (error, stack) {
      return (const <String, dynamic>{}, (error, stack));
    }
  }

  double? get newApiBalance {
    final account = wallet['newApi'];
    final amount = account is Map ? account['balance'] : null;
    return amount is num && amount.isFinite ? amount.toDouble() : null;
  }

  double? get newApiUsed {
    final account = wallet['newApi'];
    final amount = account is Map ? account['used'] : null;
    return amount is num && amount.isFinite && amount >= 0
        ? amount.toDouble()
        : null;
  }

  bool? get supportsApiKeys =>
      LfnApiKeyManager.parseSupportsApiKeysFromWallet(wallet);

  double? get personalBalance => _balance('balance');
  double? get packageBalance => _balance('packageBalance');
  double? get totalBalance {
    final total = _balance('totalBalance');
    if (total != null) return total;
    final personal = personalBalance;
    final package = packageBalance;
    if (personal == null || package == null) return null;
    final sum = personal + package;
    return sum.isFinite ? sum : null;
  }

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
  LfnTileQuote quote(ImageParams params, {String? wireId}) =>
      estimate(params, wireId: wireId).requireCoverage();

  Future<LfnTileQuote> liveQuote(
    LfnSession session,
    ImageParams params,
    String wireId,
    CancelToken cancellation,
  ) async {
    final initial = estimate(params, wireId: wireId);
    if (!initial.usesNewApi) return initial.requireCoverage();
    final price = await loadLfnNewApiPrice(
      session,
      wireId,
      cancelToken: cancellation,
    );
    return estimate(
      params,
      wireId: wireId,
      newApiPricing: price,
    ).requireCoverage();
  }

  LfnAffEstimate estimate(
    ImageParams params, {
    String? wireId,
    LfnJson? newApiPricing,
  }) {
    LfnGeneration.validateParameters(params);
    if (isPricingPending ||
        (pricing.isEmpty && !LfnTileQuote.allowsNewApi(pricing, wallet))) {
      throw const LfnException('tiled_pricing');
    }
    final request = params.requestModel;
    final model = lfnBillingModel(request);
    if (wireId != null && wireId != model && wireId != request) {
      throw const LfnException('model_unavailable');
    }
    final charges = sampleCharges(params, model);
    final allowance = wallet['packageFreeAllowance'];
    final remaining = allowance is Map ? allowance['remaining'] : null;
    final eligible =
        params.nSamples == 1 &&
        charges.first.small &&
        params.effectiveSteps <= 28 &&
        (model == 'nai-v4.5-full' || model == 'nai-v4.5-curated') &&
        params.action == ImageGenerationAction.generate &&
        !LfnGeneration.hasPaidExtras(params);
    if (eligible &&
        (remaining is! int || remaining < 0) &&
        !LfnTileQuote.allowsNewApi(pricing, wallet)) {
      throw const LfnException('tiled_pricing');
    }
    final free = eligible && remaining is int && remaining > 0;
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
    return LfnTileQuote.estimateCharges(
      pricing: resolved,
      wallet: wallet,
      model: model,
      charges: charges,
      vibeEncodings: AnlasCalculator.resolveVibeEncodingCost(params) ~/ 2,
      encodingPricing: pricing,
      newApiPricing: newApiPricing,
      freeSamples: free ? 1 : 0,
    );
  }

  /// Encoding is a standalone website operation, not a per-sample add-on.
  static List<({bool small, int anlas})> sampleCharges(
    ImageParams p,
    String model,
  ) {
    if (!ImageModels.supportedModels.contains(p.model) ||
        !isLfnBillingModel(model)) {
      throw const LfnException('model_unavailable');
    }
    if (p.nSamples < 1 ||
        p.nSamples > 8 ||
        p.width < 1 ||
        p.height < 1 ||
        p.effectiveSteps < 1) {
      throw const LfnException('unsupported_parameters');
    }
    final area = p.width * p.height;
    final pixels = model.startsWith('nai-v4-') ? area : math.max(65536, area);
    final medium = model.endsWith('-medium');
    final steps = medium ? 14 : p.effectiveSteps;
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
    final addons =
        AnlasCalculator.resolvePreciseReferenceExtraCost(p) +
        AnlasCalculator.resolveVibeReferenceExtraCost(p);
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

typedef LfnGenerationExecute =
    Future<List<Uint8List>> Function({
      required ImageParams frozenParams,
      required String expectedWireId,
      required bool encodeWithGeneration,
      required LfnJson wallet,
      required EncodeVibeFn encodeVibe,
    });

/// One approved batch, including any separately priced Vibe encodings.
/// Never retry a paid operation or fall back to another account.
Future<List<Uint8List>> submitLfnGeneration({
  required LfnSession session,
  required ImageParams params,
  required CancelToken cancellation,
  required LfnPaymentApproval approve,
  required bool Function() isCurrent,
  bool streamPreviewEnabled = true,
  LfnGenerationPreviewCallback? onPreview,
  void Function(int sampleIndex)? onFinalizing,
  void Function(Uint8List image, double info, String encoding)? onVibeEncoded,
  LfnGenerationExecute? execute,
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
      for (final ref in resolveSendablePreciseReferences(params))
        ref.copyWith(image: LfnGenerationInput.freezeReference(ref.image)),
    ],
    vibeReferencesV4: [
      if (AnlasCalculator.usesVibeReferences(params))
        for (final ref in params.enabledVibeReferencesV4)
          ref.copyWith(
            thumbnail: null,
            rawImageData:
                ref.rawImageData != null &&
                    (!params.capabilities.supportsEncodedVibeTransfer ||
                        ref.needsEncodingForModel(params.model))
                ? copy(ref.rawImageData!)
                : null,
          ),
    ],
  );
  final wireId = resolveLfnModel(params, await loadLfnModels(session));
  check();
  final preview = await LfnBilling.load(session, cancelToken: cancellation);
  final quote = await preview.liveQuote(session, params, wireId, cancellation);
  check();
  if (!await approve(session, wireId, params, quote)) {
    cancellation.cancel();
    throw const LfnException('cancelled');
  }
  check();
  await session.client.identity();
  check();
  final live = await LfnBilling.load(session, cancelToken: cancellation);
  check();
  final currentQuote = await live.liveQuote(
    session,
    params,
    wireId,
    cancellation,
  );
  check();
  if (!quote.sameCharge(currentQuote)) {
    throw const LfnException('quote_changed');
  }
  var remaining = quote.vibeEncodings;
  Future<String> encodeVibe(
    Uint8List image, {
    required String model,
    double informationExtracted = 1,
  }) async {
    check();
    if (model != params.model ||
        remaining-- <= 0 ||
        resolveLfnModel(params, await loadLfnModels(session)) != wireId) {
      throw const LfnException('model_unavailable');
    }
    check();
    final encoding = await LfnVibeEncoding.encode(
      session: session,
      wireId: wireId,
      image: image,
      informationExtracted: informationExtracted,
      check: check,
      cancellation: cancellation,
    );
    check();
    onVibeEncoded?.call(image, informationExtracted, encoding);
    return encoding;
  }

  final images = execute != null
      ? await execute(
          frozenParams: params,
          expectedWireId: wireId,
          encodeWithGeneration: quote.encodeWithGeneration,
          wallet: live.wallet,
          encodeVibe: encodeVibe,
        )
      : await LfnGeneration(session).generate(
          params,
          cancelToken: cancellation,
          expectedWireId: wireId,
          encodeWithGeneration: quote.encodeWithGeneration,
          streamPreviewEnabled: streamPreviewEnabled,
          wallet: live.wallet,
          onPreview: onPreview,
          onFinalizing: onFinalizing,
          encodeVibe: encodeVibe,
        );
  check();
  return images;
}
