import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/utils/app_logger.dart';
import 'lfn/lfn_client.dart';

/// Fixed-point precision matching `LfnTileQuote._round` (4 decimals for AFF)
/// and `formatLfnUsd` (8 decimals for NewAPI USD).
const int kLfnAffUnitScale = 10000;
const int kLfnUsdUnitScale = 100000000;

/// Stable, opaque per-account storage key that never leaks origin or owner ID.
String lfnSpendAccountKey(String origin, String ownerId) => sha256
    .convert(utf8.encode('$origin|$ownerId'))
    .toString()
    .substring(0, 16);

String lfnSpendAccountKeyForSession(LfnSession session) =>
    lfnSpendAccountKey(session.origin, session.ownerId);

int lfnAffToUnits(double value) {
  if (!value.isFinite || value <= 0) return 0;
  return (value * kLfnAffUnitScale).round();
}

int lfnUsdToUnits(double value) {
  if (!value.isFinite || value <= 0) return 0;
  return (value * kLfnUsdUnitScale).round();
}

/// 每日 LFN 消费统计（支持 AFF 图包/个人余额与 NewAPI USD）。
class DailyLfnSpendStat {
  final DateTime date;
  final int packageAffUnits;
  final int personalAffUnits;
  final int newApiUsdUnits;

  const DailyLfnSpendStat({
    required this.date,
    this.packageAffUnits = 0,
    this.personalAffUnits = 0,
    this.newApiUsdUnits = 0,
  });

  int get totalAffUnits => packageAffUnits + personalAffUnits;
  double get packageAff => packageAffUnits / kLfnAffUnitScale;
  double get personalAff => personalAffUnits / kLfnAffUnitScale;
  double get totalAff => totalAffUnits / kLfnAffUnitScale;
  double get newApiUsd => newApiUsdUnits / kLfnUsdUnitScale;
  bool get hasAnySpend => totalAffUnits > 0 || newApiUsdUnits > 0;

  DailyLfnSpendStat add({
    int packageAffUnits = 0,
    int personalAffUnits = 0,
    int newApiUsdUnits = 0,
  }) => DailyLfnSpendStat(
    date: date,
    packageAffUnits: this.packageAffUnits + packageAffUnits,
    personalAffUnits: this.personalAffUnits + personalAffUnits,
    newApiUsdUnits: this.newApiUsdUnits + newApiUsdUnits,
  );

  Map<String, dynamic> toJson() => {
    'date': date.toIso8601String(),
    'packageAffUnits': packageAffUnits,
    'personalAffUnits': personalAffUnits,
    'newApiUsdUnits': newApiUsdUnits,
  };

  factory DailyLfnSpendStat.fromJson(Map<String, dynamic> json) =>
      DailyLfnSpendStat(
        date: DateTime.parse(json['date'] as String),
        packageAffUnits: (json['packageAffUnits'] as num?)?.toInt() ?? 0,
        personalAffUnits: (json['personalAffUnits'] as num?)?.toInt() ?? 0,
        newApiUsdUnits: (json['newApiUsdUnits'] as num?)?.toInt() ?? 0,
      );
}

/// 指定统计周期内的 LFN 消费汇总。
class LfnSpendPeriodStats {
  final DateTime requestedStartDate;
  final DateTime startDate;
  final DateTime endDate;
  final List<DailyLfnSpendStat> dailyStats;
  final int totalPackageAffUnits;
  final int totalPersonalAffUnits;
  final int totalNewApiUsdUnits;

  const LfnSpendPeriodStats({
    required this.requestedStartDate,
    required this.startDate,
    required this.endDate,
    required this.dailyStats,
    required this.totalPackageAffUnits,
    required this.totalPersonalAffUnits,
    required this.totalNewApiUsdUnits,
  });

  int get coveredDays => dailyStats.length;
  int get totalAffUnits => totalPackageAffUnits + totalPersonalAffUnits;
  double get totalPackageAff => totalPackageAffUnits / kLfnAffUnitScale;
  double get totalPersonalAff => totalPersonalAffUnits / kLfnAffUnitScale;
  double get totalAff => totalAffUnits / kLfnAffUnitScale;
  double get totalNewApiUsd => totalNewApiUsdUnits / kLfnUsdUnitScale;
  double get averageDailyAff =>
      coveredDays == 0 ? 0 : totalAff / coveredDays;
  double get averageDailyNewApiUsd =>
      coveredDays == 0 ? 0 : totalNewApiUsd / coveredDays;
  bool get hasPartialCoverage => startDate.isAfter(requestedStartDate);
  bool get hasAffSpend => totalAffUnits > 0;
  bool get hasNewApiSpend => totalNewApiUsdUnits > 0;
  bool get hasAnySpend => hasAffSpend || hasNewApiSpend;
}

class _AccountLedger {
  _AccountLedger({required this.coverageStartDate});

  DateTime coverageStartDate;
  final Map<String, DailyLfnSpendStat> dailyStats = {};
}

/// LFN 消费统计服务 - 按账号本地持久化 AFF 与 NewAPI 消费记录。
class LfnSpendStatisticsService {
  static const String _accountsIndexKey = 'lfn_spend_known_accounts_v1';
  static const String _statsPrefix = 'lfn_spend_daily_stats_v1_';
  static const String _coveragePrefix = 'lfn_spend_coverage_start_v1_';

  LfnSpendStatisticsService._(this._prefs, this._ledgers);

  final SharedPreferences _prefs;
  final Map<String, _AccountLedger> _ledgers;

  static Future<LfnSpendStatisticsService> load({
    SharedPreferences? prefs,
  }) async {
    final store = prefs ?? await SharedPreferences.getInstance();
    final known = store.getStringList(_accountsIndexKey) ?? const <String>[];
    final ledgers = <String, _AccountLedger>{};
    for (final accountKey in known) {
      if (accountKey.isEmpty) continue;
      ledgers[accountKey] = _readLedger(store, accountKey);
    }
    return LfnSpendStatisticsService._(store, ledgers);
  }

  static _AccountLedger _readLedger(
    SharedPreferences prefs,
    String accountKey,
  ) {
    final daily = <String, DailyLfnSpendStat>{};
    try {
      final raw = prefs.getString('$_statsPrefix$accountKey');
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw) as List<dynamic>;
        for (final item in decoded) {
          final stat = DailyLfnSpendStat.fromJson(item as Map<String, dynamic>);
          daily[_dateToKey(stat.date)] = stat;
        }
      }
    } catch (error) {
      AppLogger.e(
        'Failed to load LFN spend stats for $accountKey: $error',
        'LfnSpendStats',
      );
    }

    final storedCoverage = prefs.getString('$_coveragePrefix$accountKey');
    final parsedCoverage = storedCoverage == null
        ? null
        : DateTime.tryParse(storedCoverage);
    final earliestStatDate = daily.keys.isEmpty
        ? null
        : _keyToDate(daily.keys.reduce((a, b) => a.compareTo(b) < 0 ? a : b));

    var coverageStart = _dateOnly(
      parsedCoverage ?? earliestStatDate ?? DateTime.now(),
    );
    if (earliestStatDate != null && earliestStatDate.isBefore(coverageStart)) {
      coverageStart = earliestStatDate;
    }

    final ledger = _AccountLedger(coverageStartDate: coverageStart);
    ledger.dailyStats.addAll(daily);
    return ledger;
  }

  Future<bool> recordSpend({
    required String accountKey,
    double packageAff = 0,
    double personalAff = 0,
    double newApiUsd = 0,
    DateTime? date,
  }) async {
    final pkgUnits = lfnAffToUnits(packageAff);
    final perUnits = lfnAffToUnits(personalAff);
    final usdUnits = lfnUsdToUnits(newApiUsd);
    if (pkgUnits <= 0 && perUnits <= 0 && usdUnits <= 0) return false;

    final targetDate = _dateOnly(date ?? DateTime.now());
    final ledger = _ledgers.putIfAbsent(
      accountKey,
      () => _AccountLedger(coverageStartDate: targetDate),
    );
    if (targetDate.isBefore(ledger.coverageStartDate)) {
      ledger.coverageStartDate = targetDate;
    }

    final dayKey = _dateToKey(targetDate);
    final existing =
        ledger.dailyStats[dayKey] ?? DailyLfnSpendStat(date: targetDate);
    ledger.dailyStats[dayKey] = existing.add(
      packageAffUnits: pkgUnits,
      personalAffUnits: perUnits,
      newApiUsdUnits: usdUnits,
    );

    await _saveLedger(accountKey, ledger);
    AppLogger.d(
      'Recorded LFN spend on $dayKey: '
      'pkg=$packageAff, personal=$personalAff, newApiUsd=$newApiUsd',
      'LfnSpendStats',
    );
    return true;
  }

  Future<void> _saveLedger(String accountKey, _AccountLedger ledger) async {
    try {
      final known = _ledgers.keys.toList()..sort();
      final entries = ledger.dailyStats.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final serialized = jsonEncode(
        entries.map((entry) => entry.value.toJson()).toList(),
      );
      await Future.wait([
        _prefs.setStringList(_accountsIndexKey, known),
        _prefs.setString('$_statsPrefix$accountKey', serialized),
        _prefs.setString(
          '$_coveragePrefix$accountKey',
          ledger.coverageStartDate.toIso8601String(),
        ),
      ]);
    } catch (error) {
      AppLogger.e(
        'Failed to save LFN spend stats for $accountKey: $error',
        'LfnSpendStats',
      );
    }
  }

  bool hasDataFor(String accountKey) =>
      _ledgers[accountKey]?.dailyStats.values.any((s) => s.hasAnySpend) ??
      false;

  bool get hasAnyData => _ledgers.values.any(
    (ledger) => ledger.dailyStats.values.any((s) => s.hasAnySpend),
  );

  LfnSpendPeriodStats getPeriodStats({
    required String? accountKey,
    int? days,
    DateTime? endDate,
  }) {
    if (days != null && days <= 0) {
      throw ArgumentError.value(days, 'days', 'must be greater than zero');
    }

    final end = _dateOnly(endDate ?? DateTime.now());
    final Map<String, DailyLfnSpendStat> combined;
    final DateTime coverageStart;

    if (accountKey != null) {
      final ledger = _ledgers[accountKey];
      combined = ledger?.dailyStats ?? const {};
      coverageStart = ledger?.coverageStartDate ?? end;
    } else {
      combined = {};
      DateTime? earliest;
      for (final ledger in _ledgers.values) {
        if (earliest == null || ledger.coverageStartDate.isBefore(earliest)) {
          earliest = ledger.coverageStartDate;
        }
        for (final entry in ledger.dailyStats.entries) {
          final current = combined[entry.key];
          combined[entry.key] = current == null
              ? entry.value
              : current.add(
                  packageAffUnits: entry.value.packageAffUnits,
                  personalAffUnits: entry.value.personalAffUnits,
                  newApiUsdUnits: entry.value.newApiUsdUnits,
                );
        }
      }
      coverageStart = earliest ?? end;
    }

    final requestedStart = days == null
        ? coverageStart
        : DateTime(end.year, end.month, end.day - days + 1);
    var start = requestedStart.isBefore(coverageStart)
        ? coverageStart
        : requestedStart;
    if (start.isAfter(end)) {
      start = end;
    }

    final result = <DailyLfnSpendStat>[];
    var totalPkg = 0;
    var totalPer = 0;
    var totalUsd = 0;
    final coveredDays = _calendarDayCount(start, end);
    for (var i = 0; i < coveredDays; i++) {
      final date = DateTime(start.year, start.month, start.day + i);
      final stat =
          combined[_dateToKey(date)] ?? DailyLfnSpendStat(date: date);
      totalPkg += stat.packageAffUnits;
      totalPer += stat.personalAffUnits;
      totalUsd += stat.newApiUsdUnits;
      result.add(stat);
    }

    return LfnSpendPeriodStats(
      requestedStartDate: requestedStart,
      startDate: start,
      endDate: end,
      dailyStats: List.unmodifiable(result),
      totalPackageAffUnits: totalPkg,
      totalPersonalAffUnits: totalPer,
      totalNewApiUsdUnits: totalUsd,
    );
  }

  static String _dateToKey(DateTime date) =>
      '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

  static DateTime _keyToDate(String key) {
    final parts = key.split('-');
    return DateTime(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
    );
  }

  static DateTime _dateOnly(DateTime date) =>
      DateTime(date.year, date.month, date.day);

  static int _calendarDayCount(DateTime start, DateTime end) {
    final utcStart = DateTime.utc(start.year, start.month, start.day);
    final utcEnd = DateTime.utc(end.year, end.month, end.day);
    return utcEnd.difference(utcStart).inDays + 1;
  }
}

class LfnSpendStatisticsNotifier
    extends AsyncNotifier<LfnSpendStatisticsService> {
  @override
  Future<LfnSpendStatisticsService> build() => LfnSpendStatisticsService.load();

  Future<void> recordSpend({
    required String accountKey,
    double packageAff = 0,
    double personalAff = 0,
    double newApiUsd = 0,
    DateTime? date,
  }) async {
    final service = await future;
    final recorded = await service.recordSpend(
      accountKey: accountKey,
      packageAff: packageAff,
      personalAff: personalAff,
      newApiUsd: newApiUsd,
      date: date,
    );
    if (recorded && ref.mounted) {
      ref.invalidateSelf();
    }
  }
}

final lfnSpendStatisticsServiceProvider =
    AsyncNotifierProvider<
      LfnSpendStatisticsNotifier,
      LfnSpendStatisticsService
    >(LfnSpendStatisticsNotifier.new);
