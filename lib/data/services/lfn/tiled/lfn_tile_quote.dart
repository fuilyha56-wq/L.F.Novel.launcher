import 'dart:math' as math;

import '../lfn_new_api_pricing.dart';
import '../lfn_session.dart';
import '../models/lfn_models.dart';

enum LfnSettlement { aff, newApi, automatic }

final class LfnAffEstimate {
  const LfnAffEstimate._(this.charge, this.insufficient);

  final LfnTileQuote charge;
  final bool insufficient;
  double get totalAff => charge.totalAff;
  double get packageAff => charge.packageAff;
  double get personalAff => charge.personalAff;
  int get samples => charge.requests;
  bool get usesNewApi => charge.settlement == LfnSettlement.newApi;

  LfnTileQuote requireCoverage() {
    if (insufficient) throw const LfnException('tiled_balance', status: 402);
    return charge;
  }
}

/// Estimate, not a server reservation. Package credit and personal credit are
/// tracked independently. Package *free generations* never cover img2img.
final class LfnTileQuote {
  const LfnTileQuote({
    required this.requests,
    required this.packageAff,
    required this.personalAff,
    required this.anlas,
    this.vibeEncodings = 0,
    this.settlement = LfnSettlement.aff,
    this.encodeWithGeneration = false,
    this.newApiUsd,
  });

  final LfnSettlement settlement;
  final bool encodeWithGeneration;
  final double? newApiUsd;
  final int requests;
  final int vibeEncodings;
  final double packageAff, personalAff;
  final int anlas;
  double get totalAff => _round(packageAff + personalAff);

  bool sameCharge(LfnTileQuote other) =>
      settlement == other.settlement &&
      encodeWithGeneration == other.encodeWithGeneration &&
      newApiUsd == other.newApiUsd &&
      requests == other.requests &&
      vibeEncodings == other.vibeEncodings &&
      packageAff == other.packageAff &&
      personalAff == other.personalAff &&
      anlas == other.anlas;

  factory LfnTileQuote.calculate({
    required Map<String, dynamic> pricing,
    required Map<String, dynamic> wallet,
    required Map<String, dynamic> parameters,
    required int requests,
  }) {
    final steps = parameters['steps'] as int;
    final model = parameters['model'] as String;
    final small = steps <= 28;
    const pixels = 1024 * 1024;
    final base =
        (2.951823174884865e-6 * pixels + 5.753298233447344e-7 * pixels * steps)
            .ceil();
    final multiplier = model.startsWith('nai-v5-') ? 1.5 : 1.0;
    final anlas = small
        ? 0
        : math.max(
            2,
            (base * multiplier * _number(parameters['strength'])).ceil(),
          );
    return LfnTileQuote.fromCharges(
      pricing: pricing,
      wallet: wallet,
      model: model,
      separateRequests: true,
      charges: Iterable.generate(requests, (_) => (small: small, anlas: anlas)),
    );
  }

  /// Shared with ordinary generation. Each charge describes one output image.
  /// Free package samples occupy the first slots and skip the daily counters.
  factory LfnTileQuote.fromCharges({
    required Map<String, dynamic> pricing,
    required Map<String, dynamic> wallet,
    required String model,
    required Iterable<({bool small, int anlas})> charges,
    int freeSamples = 0,
    bool separateRequests = false,
  }) => estimateCharges(
    pricing: pricing,
    wallet: wallet,
    model: model,
    charges: charges,
    freeSamples: freeSamples,
    separateRequests: separateRequests,
  ).requireCoverage();

  static LfnAffEstimate estimateCharges({
    required Map<String, dynamic> pricing,
    required Map<String, dynamic> wallet,
    required String model,
    required Iterable<({bool small, int anlas})> charges,
    int freeSamples = 0,
    bool separateRequests = false,
    int vibeEncodings = 0,
    LfnJson? encodingPricing,
    LfnJson? newApiPricing,
  }) {
    if ((charges.isEmpty && vibeEncodings == 0) || !isLfnBillingModel(model)) {
      throw const LfnException('tiled_pricing');
    }
    if (freeSamples < 0 || freeSamples > charges.length || vibeEncodings < 0) {
      throw const LfnException('tiled_pricing');
    }
    final upstream = charges.isNotEmpty && allowsNewApi(pricing, wallet);
    final aff = wallet['aff'];
    final hasAff = aff is Map && aff['enabled'] == true;
    LfnAffEstimate upstreamQuote({
      double package = 0,
      double personal = 0,
      bool automatic = false,
      bool inline = true,
    }) {
      final units = charges.fold<int>(
        0,
        (total, item) => total + _count(item.anlas),
      );
      return LfnAffEstimate._(
        LfnTileQuote(
          requests: charges.length,
          vibeEncodings: vibeEncodings,
          packageAff: package,
          personalAff: personal,
          anlas: units + 2 * vibeEncodings,
          encodeWithGeneration: inline && vibeEncodings > 0,
          settlement: automatic
              ? LfnSettlement.automatic
              : LfnSettlement.newApi,
          newApiUsd: automatic
              ? null
              : estimateLfnNewApiUsd(
                  newApiPricing,
                  model: model,
                  samples: charges.length,
                  anlas: units + (inline ? 2 * vibeEncodings : 0),
                  small: charges.first.small,
                ),
        ),
        false,
      );
    }

    if (!hasAff) {
      if (upstream) return upstreamQuote();
      throw const LfnException('tiled_pricing');
    }
    // The server selects one wallet per /operate call. An unavailable local
    // quote is not a zero-priced order and does not disable a dual wallet.
    try {
      final credits = _map(aff);
      final billing = _map(wallet['dailyBilling']);
      final rates = _Rates(pricing, billing, model);
      final balance = _number(credits['balance']);
      final packageBalance = _number(credits['packageBalance']);
      var remaining = _count(credits['packageRateLimitRemaining']);
      var package = 0.0;
      var personal = 0.0;
      var requests = 0;
      var anlas = 0;
      if (freeSamples > 0 &&
          freeSamples >
              _count(_map(wallet['packageFreeAllowance'])['remaining'])) {
        throw const LfnException('tiled_pricing');
      }
      // Studio settles encoding calls first, without the daily generation fee.
      if (vibeEncodings > 0) {
        final amount = _Rates(
          encodingPricing ?? pricing,
          billing,
          model,
        ).encodingPrice();
        for (var i = 0; i < vibeEncodings; i++) {
          final draw = remaining > 0
              ? _round(math.min(amount, packageBalance - package))
              : 0.0;
          if (draw > 0) remaining--;
          package = _round(package + draw);
          personal = _round(personal + amount - draw);
          anlas += 2;
        }
      }
      final preparedPackage = package;
      final preparedPersonal = personal;
      for (final charge in charges) {
        requests++;
        if (requests <= freeSamples) continue;
        anlas += _count(charge.anlas);
        final amount = rates.price(
          rates.startCount + requests - freeSamples,
          charge.small,
          charge.anlas,
        );
        final draw = remaining > 0
            ? _round(math.min(amount, packageBalance - package))
            : 0.0;
        if (draw > 0 || !separateRequests) remaining--;
        package = _round(package + draw);
        personal = _round(personal + amount - draw);
      }
      if (personal > balance && upstream) {
        // If even the separate preparation does not fit, send the original
        // inputs in the single buffered generation request instead.
        if (preparedPersonal > balance) return upstreamQuote();
        return upstreamQuote(
          package: preparedPackage,
          personal: preparedPersonal,
          inline: false,
        );
      }
      _round(package + personal);
      return LfnAffEstimate._(
        LfnTileQuote(
          requests: requests,
          vibeEncodings: vibeEncodings,
          packageAff: package,
          personalAff: personal,
          anlas: anlas,
        ),
        personal > balance,
      );
    } on LfnException catch (e) {
      if (!upstream || e.code != 'tiled_pricing') rethrow;
      return upstreamQuote(automatic: true);
    }
  }

  static bool allowsNewApi(Map pricing, Map wallet) {
    final capabilities = wallet['capabilities'];
    final channels = capabilities is Map ? capabilities['wallet'] : null;
    final auth = capabilities is Map ? capabilities['auth'] : null;
    if (channels is Map && channels['upstreamBalance'] == false) return false;
    final hasNewApi =
        wallet['newApi'] is Map ||
        (channels is Map && channels['upstreamBalance'] == true) ||
        (auth is Map && auth['provider'] == 'newapi');
    if (!hasNewApi) return false;
    final policy = pricing['policy'];
    final billing = wallet['dailyBilling'];
    final accountPolicy = billing is Map ? billing['policy'] : null;
    final strict = policy is Map ? policy['strictApiBilling'] : null;
    return (strict ??
            (accountPolicy is Map
                ? accountPolicy['strictApiBilling']
                : null)) !=
        true;
  }
}

Map _map(Object? value) {
  if (value is Map) return value;
  throw const LfnException('tiled_pricing');
}

double _number(Object? value) {
  if (value is num && value.isFinite && value >= 0) return value.toDouble();
  throw const LfnException('tiled_pricing');
}

int _count(Object? value) {
  if (value is int && value >= 0) return value;
  throw const LfnException('tiled_pricing');
}

double _round(double value) {
  final scaled = (value + 2.220446049250313e-16) * 10000;
  if (!scaled.isFinite || scaled.abs() > 9007199254740991) {
    throw const LfnException('tiled_pricing');
  }
  return scaled.round() / 10000;
}

/// The server's public billing policy plus the signed-in account's counters.
final class _Rates {
  _Rates(Map pricing, Map billing, this.model)
    : policy = _map(pricing['policy']),
      cny = _number(pricing['cnyPerAff']) {
    if (cny == 0 || policy['enabled'] is! bool) {
      throw const LfnException('tiled_pricing');
    }
    final now = _count(pricing['serverTime']);
    if (now > 253402271999999) throw const LfnException('tiled_pricing');
    final today = DateTime.fromMillisecondsSinceEpoch(
      now,
      isUtc: true,
    ).add(const Duration(hours: 8));
    final day = today.toIso8601String().substring(0, 10);
    if (billing['day'] != day) throw const LfnException('tiled_pricing');
    final promo = policy['promotion'];
    if (promo != null && _map(promo)['enabled'] is! bool) {
      throw const LfnException('tiled_pricing');
    }
    if (promo is Map && promo['enabled'] == true) {
      final days = _count(promo['days']);
      if (days < 1 || days > 31) throw const LfnException('tiled_pricing');
      final monthly =
          today.day > DateTime.utc(today.year, today.month + 1, 0).day - days;
      final extra = promo['extraPeriod'];
      if (extra is Map && extra['enabled'] == true) {
        final start = extra['startDay'];
        final end = extra['endDay'];
        if (start is! String || end is! String || start.compareTo(end) > 0) {
          throw const LfnException('tiled_pricing');
        }
        if (day.compareTo(start) >= 0 && day.compareTo(end) <= 0) {
          promotion = promo;
        }
      }
      if (monthly) promotion = promo;
    }
    if (promotion == null) {
      final configured = _map(pricing['fixedCosts'])[model];
      if (configured != null) fixed = _round(_number(configured));
    }
    if (daily) startCount = _count(_map(billing['counts'])[family]);
  }

  final String model;
  final Map policy;
  final double cny;
  Map? promotion;
  int startCount = 0;
  double? fixed;
  bool get v5 => model.startsWith('nai-v5-');
  // dailyImageFamily groups the original V4 and V4.5 under one counter.
  bool get v45 => model.startsWith('nai-v4.5-') || model.startsWith('nai-v4-');
  bool get daily => (v5 || v45) && policy['enabled'] == true;
  String get family => v5 ? 'v5' : 'v45';
  String get category => model.endsWith('-medium') ? 'v5Medium' : family;

  double encodingPrice() =>
      fixed ?? _round(2 * _number((promotion ?? policy)['v45AnlasCny']) / cny);

  double price(int ordinal, bool small, int anlas) {
    if (fixed != null) return fixed!;
    final special = promotion == null ? null : _map(promotion![category]);
    final override = special?[small ? 'smallEnabled' : 'baseEnabled'] == true;
    // The server's *LimitBaseAff fields price small outputs of standard models.
    final feeKey = '$category${small ? 'Limit' : ''}BaseAff';
    final base = !v5 && !v45
        ? 1.0
        : override
        ? _number(special![small ? 'smallAff' : 'baseAff'])
        : _number(policy[feeKey]);
    final unit = _number((promotion ?? policy)['${family}AnlasCny']);
    if (!daily) return _round(base + anlas * unit / cny);
    final tiers = policy[family];
    if (tiers is! List || tiers.isEmpty) {
      throw const LfnException('tiled_pricing');
    }
    final first = _map(tiers.first);
    var tier = first;
    for (final item in tiers.reversed) {
      final candidate = _map(item);
      if (ordinal > _count(candidate['afterImages'])) {
        tier = candidate;
        break;
      }
    }
    final extra = math.max(
      0.0,
      _number(tier['baseCny']) - _number(first['baseCny']),
    );
    final multiplier = _number(tier['totalMultiplier']);
    if (promotion != null) {
      return _round(
        (override ? base : (base + extra / cny) * multiplier) +
            anlas * unit / cny,
      );
    }
    return _round(
      (base + (extra + anlas * unit * _number(tier['anlasMultiplier'])) / cny) *
          multiplier,
    );
  }
}
