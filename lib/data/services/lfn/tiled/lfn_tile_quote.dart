import 'dart:math' as math;

import '../lfn_session.dart';

/// Estimate, not a server reservation. Package credit and personal credit are
/// tracked independently. Package *free generations* never cover img2img.
final class LfnTileQuote {
  const LfnTileQuote({
    required this.requests,
    required this.packageAff,
    required this.personalAff,
    required this.anlas,
  });

  final int requests;
  final double packageAff, personalAff;
  final int anlas;
  double get totalAff => _round(packageAff + personalAff);

  bool sameCharge(LfnTileQuote other) =>
      requests == other.requests &&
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
  }) {
    if (charges.isEmpty ||
        !RegExp(
          r'^nai-(?:v(?:5|4\.5)-(?:full|curated|inpaint|curated-inpaint)(?:-medium|-limit)?|v4-(?:full|curated)|v3(?:-furry)?(?:-inpaint)?)$',
        ).hasMatch(model)) {
      throw const LfnException('tiled_pricing');
    }
    _checkBillingChannel(pricing, wallet);
    final credits = _map(wallet['aff']);
    if (credits['enabled'] != true || freeSamples < 0) {
      throw const LfnException('tiled_pricing');
    }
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
      // Never silently approve a switch to an independently priced upstream.
      if (personal > balance) {
        throw const LfnException('tiled_balance', status: 402);
      }
    }
    if (freeSamples > requests) throw const LfnException('tiled_pricing');
    return LfnTileQuote(
      requests: requests,
      packageAff: package,
      personalAff: personal,
      anlas: anlas,
    );
  }
}

/// Non-strict servers can switch from AFF to NewAPI even with sufficient
/// local funds (e.g. the AFF gateway is unavailable). Upstream balances are
/// not quotes. Check before inspecting AFF balances, waivers or fixed prices.
void _checkBillingChannel(Map pricing, Map wallet) {
  final capabilities = wallet['capabilities'];
  final channels = capabilities is Map ? capabilities['wallet'] : null;
  final auth = capabilities is Map ? capabilities['auth'] : null;
  final hasNewApi =
      wallet['newApi'] != null ||
      (channels is Map && channels['upstreamBalance'] == true) ||
      (auth is Map && auth['provider'] == 'newapi');
  if (!hasNewApi) return;
  final policy = pricing['policy'];
  final billing = wallet['dailyBilling'];
  final accountPolicy = billing is Map ? billing['policy'] : null;
  if (policy is! Map ||
      policy['strictApiBilling'] != true ||
      (accountPolicy is Map && accountPolicy['strictApiBilling'] == false)) {
    throw const LfnException('ambiguous_billing');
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

double _round(double value) =>
    ((value + 2.220446049250313e-16) * 10000).round() / 10000;

/// The server's public billing policy plus the signed-in account's counters.
final class _Rates {
  _Rates(Map pricing, Map billing, this.model)
    : policy = _map(pricing['policy']),
      cny = _number(pricing['cnyPerAff']) {
    if (cny == 0 || policy['enabled'] is! bool) {
      throw const LfnException('tiled_pricing');
    }
    final today = DateTime.fromMillisecondsSinceEpoch(
      _count(pricing['serverTime']),
      isUtc: true,
    ).add(const Duration(hours: 8));
    final day = today.toIso8601String().substring(0, 10);
    if (billing['day'] != day) throw const LfnException('tiled_pricing');
    final promo = policy['promotion'];
    if (promo is Map && promo['enabled'] == true) {
      final extra = promo['extraPeriod'];
      final monthly =
          today.day >
          DateTime.utc(today.year, today.month + 1, 0).day -
              _count(promo['days']);
      if (monthly ||
          (extra is Map &&
              extra['enabled'] == true &&
              day.compareTo(extra['startDay'] as String) >= 0 &&
              day.compareTo(extra['endDay'] as String) <= 0)) {
        promotion = promo;
      }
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
  bool get v45 => model.startsWith('nai-v4.5-');
  bool get daily => (v5 || v45) && policy['enabled'] == true;
  String get family => v5 ? 'v5' : 'v45';
  String get category => model.endsWith('-medium') ? 'v5Medium' : family;

  double price(int ordinal, bool small, int anlas) {
    if (fixed != null) return fixed!;
    final special = promotion == null ? null : _map(promotion![category]);
    final override = special?[small ? 'smallEnabled' : 'baseEnabled'] == true;
    final feeKey = '$category${small ? 'Limit' : ''}BaseAff';
    final base = !v5 && !v45
        ? 1.0
        : override
        ? _number(special![small ? 'smallAff' : 'baseAff'])
        : _number(policy[feeKey]);
    final unit = _number((promotion ?? policy)['${family}AnlasCny']);
    if (!daily) return _round(base + anlas * unit / cny);
    if (v45 && model.endsWith('-limit') && anlas == 0) {
      if (override) return base;
      final limit = _map(policy['v45LimitDaily']);
      return _number(
        limit[ordinal > _count(limit['afterImages'])
            ? 'afterBaseAff'
            : 'baseAff'],
      );
    }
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
