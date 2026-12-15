import 'package:dio/dio.dart' show CancelToken;

import 'lfn_client.dart';

/// NewAPI quotes use the signed-in user's model group and USD, not AFF units.
Future<LfnJson?> loadLfnNewApiPrice(
  LfnSession session,
  String wireId, {
  required CancelToken cancelToken,
}) async {
  session.checkCurrent();
  try {
    final result = await session.client.get(
      '/api/pricing',
      query: {'model': wireId},
      cancelToken: cancelToken,
    );
    session.checkCurrent();
    return result['model'] == wireId ? result : null;
  } on LfnException catch (error) {
    session.checkCurrent();
    if (cancelToken.isCancelled ||
        error.status == 401 ||
        error.code == 'session_changed' ||
        error.code == 'cancelled') {
      rethrow;
    }
    // Pricing is optional. The account still settles through /images/operate.
    return null;
  }
}

double? _rate(Object? value) =>
    value is num && value.isFinite && value >= 0 ? value.toDouble() : null;

/// One /operate batch. Only uncached Vibes sent inline add usage tokens.
double? estimateLfnNewApiUsd(
  LfnJson? pricing, {
  required String model,
  required int samples,
  required int anlas,
  required bool small,
}) {
  if (pricing == null || samples < 1 || anlas < 0) return null;
  final hourly = pricing['hourlyImagePricing'];
  final v5 = model.startsWith('nai-v5-');
  final v4 = model.startsWith('nai-v4');
  final envelope = (v5 || v4) && samples == 1 && small && anlas == 0;
  final tokens = envelope
      ? (model.endsWith('-medium')
            ? 18
            : v5
            ? 25
            : 0)
      : anlas * 50;
  final double amount;
  if (hourly is Map) {
    final start = hourly['startHour'];
    final end = hourly['endHour'];
    if (start is! int || end is! int || start > 23 || end < 0 || start <= end) {
      return null;
    }
    final time = DateTime.tryParse('${pricing['asOf']}') ?? DateTime.now();
    final hour = time.toUtc().add(const Duration(hours: 8)).hour;
    final price = _rate(
      hourly[hour >= start || hour < end ? 'inWindowUsd' : 'outsideWindowUsd'],
    );
    if (price == null) return null;
    amount = price * samples;
  } else if (pricing['tiered'] == true) {
    if (envelope) return _rate(pricing['inEnvelopeUsd']);
    final tokenPrice = _rate(pricing['outOfEnvelopeBalancePerUsageToken']);
    final base = _rate(pricing['outOfEnvelopeBaseBalancePerImage'] ?? 0);
    if (tokenPrice == null || base == null) return null;
    amount = tokens * tokenPrice + (samples - (v4 && small ? 1 : 0)) * base;
  } else {
    final group = _rate(pricing['groupRatio']);
    if (group == null || pricing['billingMode'] == 'tiered_expr') return null;
    final fixed = pricing['quotaType'] == 1;
    final key = fixed ? 'modelPrice' : 'modelRatio';
    final price = _rate(pricing[key]);
    if (pricing['${key}Known'] != true || price == null) return null;
    amount = price * group * (fixed ? samples : tokens * 2e-6);
  }
  return amount.isFinite ? double.parse(amount.toStringAsFixed(8)) : null;
}
