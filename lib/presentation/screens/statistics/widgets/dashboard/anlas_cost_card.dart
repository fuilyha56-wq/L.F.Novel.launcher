import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../../core/utils/app_logger.dart';
import '../../../../../data/services/anlas_statistics_service.dart';
import '../../../../../data/services/lfn/lfn_session.dart';
import '../../../../../data/services/lfn_spend_statistics_service.dart';
import '../../../../adaptive/adaptive_presenter.dart';
import '../../../../adaptive/content_sized_adaptive_form.dart';
import '../../../../providers/lfn_generation_billing.dart';
import '../cards/chart_card.dart';
import '../common/stat_pair_layout.dart';

enum AnlasStatisticsPeriod { week, month, threeMonths, year, all, custom }

enum _CostStatisticsSource { lfn, anlas }

enum _LfnCurrencyView { aff, newApi }

/// 点数花费统计卡片 - 按日期统计Anlas消耗趋势
/// Anlas cost card - displays Anlas consumption trend by date
class AnlasCostCard extends ConsumerStatefulWidget {
  const AnlasCostCard({super.key});

  @override
  ConsumerState<AnlasCostCard> createState() => _AnlasCostCardState();
}

class _AnlasCostCardState extends ConsumerState<AnlasCostCard> {
  static const _periodPreferenceKey = 'anlas_statistics_period';
  static const _customDaysPreferenceKey = 'anlas_statistics_custom_days';
  static const _defaultCustomDays = 30;
  static const _maxCustomDays = 36500;

  AnlasStatisticsPeriod _selectedPeriod = AnlasStatisticsPeriod.month;
  int _customDays = _defaultCustomDays;
  _CostStatisticsSource? _manualSource;
  _LfnCurrencyView? _manualCurrency;

  @override
  void initState() {
    super.initState();
    unawaited(_loadPeriodPreference());
  }

  Future<void> _loadPeriodPreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final storedPeriod = prefs.getString(_periodPreferenceKey);
      final period = AnlasStatisticsPeriod.values
          .where((value) => value.name == storedPeriod)
          .firstOrNull;
      final storedCustomDays = prefs.getInt(_customDaysPreferenceKey);
      if (!mounted) return;
      setState(() {
        if (period != null) _selectedPeriod = period;
        if (storedCustomDays != null &&
            storedCustomDays > 0 &&
            storedCustomDays <= _maxCustomDays) {
          _customDays = storedCustomDays;
        }
      });
    } catch (error) {
      AppLogger.w(
        'Failed to load Anlas statistics period: $error',
        'AnlasStats',
      );
    }
  }

  Future<void> _selectPeriod(AnlasStatisticsPeriod period) async {
    var nextCustomDays = _customDays;
    if (period == AnlasStatisticsPeriod.custom) {
      final selectedDays = await AdaptivePresenter.showForm<int>(
        context: context,
        title: AppLocalizations.of(context)!.statistics_customPeriodTitle,
        dialogWidth: 420,
        headerScrollsWithContent: true,
        builder: (context, scrollController) => _CustomDaysForm(
          initialDays: _customDays,
          maxDays: _maxCustomDays,
          scrollController: scrollController,
        ),
      );
      if (selectedDays == null || !mounted) return;
      nextCustomDays = selectedDays;
    }

    setState(() {
      _selectedPeriod = period;
      _customDays = nextCustomDays;
    });

    try {
      final prefs = await SharedPreferences.getInstance();
      await Future.wait([
        prefs.setString(_periodPreferenceKey, period.name),
        prefs.setInt(_customDaysPreferenceKey, nextCustomDays),
      ]);
    } catch (error) {
      AppLogger.w(
        'Failed to save Anlas statistics period: $error',
        'AnlasStats',
      );
    }
  }

  int? get _selectedDays => switch (_selectedPeriod) {
    AnlasStatisticsPeriod.week => 7,
    AnlasStatisticsPeriod.month => 30,
    AnlasStatisticsPeriod.threeMonths => 90,
    AnlasStatisticsPeriod.year => 365,
    AnlasStatisticsPeriod.all => null,
    AnlasStatisticsPeriod.custom => _customDays,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final isDark = theme.brightness == Brightness.dark;

    final lfnSession = ref.watch(lfnSessionProvider);
    final activeLfnSession =
        lfnSession != null && lfnSession.isCurrent ? lfnSession : null;
    final anlasStats = ref.watch(anlasStatisticsServiceProvider);
    final lfnSpendStats = ref.watch(lfnSpendStatisticsServiceProvider);

    final anlasHasData = anlasStats.asData?.value.hasData ?? false;
    final lfnAccountKey = activeLfnSession == null
        ? null
        : lfnSpendAccountKeyForSession(activeLfnSession);
    final lfnService = lfnSpendStats.asData?.value;
    final lfnHasData = lfnAccountKey != null
        ? (lfnService?.hasDataFor(lfnAccountKey) ?? false)
        : (lfnService?.hasAnyData ?? false);

    final defaultSource =
        (activeLfnSession != null || (!anlasHasData && lfnHasData))
        ? _CostStatisticsSource.lfn
        : _CostStatisticsSource.anlas;
    final showSourceToggle =
        (activeLfnSession != null || lfnHasData) && anlasHasData;
    final effectiveSource = showSourceToggle
        ? (_manualSource ?? defaultSource)
        : defaultSource;

    if (effectiveSource == _CostStatisticsSource.lfn) {
      return _buildLfnSpendCard(
        context: context,
        theme: theme,
        colorScheme: colorScheme,
        l10n: l10n,
        isDark: isDark,
        lfnSpendStats: lfnSpendStats,
        accountKey: lfnAccountKey,
        showSourceToggle: showSourceToggle,
      );
    }

    return anlasStats.when(
      data: (service) {
        final periodStats = service.getPeriodStats(days: _selectedDays);
        final trailing = _buildHeaderTrailing(
          context,
          l10n,
          accentColor: Colors.amber,
          activeSource: _CostStatisticsSource.anlas,
          showSourceToggle: showSourceToggle,
        );

        if (!service.hasData) {
          return ChartCard(
            title: l10n.statistics_anlasCost,
            titleIcon: Icons.paid_outlined,
            accentColor: Colors.amber,
            trailing: trailing,
            child: _buildEmptyState(context, l10n.statistics_noAnlasData),
          );
        }

        return ChartCard(
          title: l10n.statistics_anlasCost,
          titleIcon: Icons.paid_outlined,
          accentColor: Colors.amber,
          trailing: trailing,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              StatPairLayout(
                first: _StatBox(
                  label: l10n.statistics_totalAnlasCost,
                  value: _formatAnlas(periodStats.totalCost),
                  valueKey: const ValueKey('anlas-period-total'),
                  isDark: isDark,
                  colorScheme: colorScheme,
                  textTheme: theme.textTheme,
                  accentColor: Colors.amber,
                ),
                second: _StatBox(
                  label: l10n.statistics_avgDailyCost,
                  value: _formatAnlas(periodStats.averageDailyCost),
                  valueKey: const ValueKey('anlas-period-average'),
                  isDark: isDark,
                  colorScheme: colorScheme,
                  textTheme: theme.textTheme,
                  accentColor: Colors.amber,
                ),
              ),
              const SizedBox(height: 10),
              _buildPeriodSummary(
                context,
                l10n,
                startDate: periodStats.startDate,
                endDate: periodStats.endDate,
                coveredDays: periodStats.coveredDays,
              ),
              if (periodStats.hasPartialCoverage) ...[
                const SizedBox(height: 8),
                _buildPartialCoverageNotice(
                  context,
                  l10n,
                  startDate: periodStats.startDate,
                  coveredDays: periodStats.coveredDays,
                ),
              ],
              const SizedBox(height: 16),
              SizedBox(
                height: 120,
                child: periodStats.totalCost == 0
                    ? Center(
                        child: Text(
                          l10n.statistics_noAnlasInPeriod,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      )
                    : _buildTrendChart(
                        context,
                        periodStats.dailyStats
                            .map((s) => (date: s.date, value: s.cost.toDouble()))
                            .toList(growable: false),
                        colorScheme,
                        isDark,
                        accentColor: Colors.amber,
                        formatTooltipValue: (value) =>
                            _formatAnlas(value.round()),
                      ),
              ),
            ],
          ),
        );
      },
      loading: () => ChartCard(
        title: l10n.statistics_anlasCost,
        titleIcon: Icons.paid_outlined,
        accentColor: Colors.amber,
        child: const Center(
          child: Padding(
            padding: EdgeInsets.all(32),
            child: CircularProgressIndicator(),
          ),
        ),
      ),
      error: (error, stack) => ChartCard(
        title: l10n.statistics_anlasCost,
        titleIcon: Icons.paid_outlined,
        accentColor: Colors.amber,
        child: _buildEmptyState(context, l10n.statistics_noAnlasData),
      ),
    );
  }

  Widget _buildLfnSpendCard({
    required BuildContext context,
    required ThemeData theme,
    required ColorScheme colorScheme,
    required AppLocalizations l10n,
    required bool isDark,
    required AsyncValue<LfnSpendStatisticsService> lfnSpendStats,
    required String? accountKey,
    required bool showSourceToggle,
  }) {
    final accentColor = colorScheme.primary;
    final trailing = _buildHeaderTrailing(
      context,
      l10n,
      accentColor: accentColor,
      activeSource: _CostStatisticsSource.lfn,
      showSourceToggle: showSourceToggle,
    );

    return lfnSpendStats.when(
      data: (service) {
        final hasData = accountKey != null
            ? service.hasDataFor(accountKey)
            : service.hasAnyData;
        if (!hasData) {
          return ChartCard(
            title: l10n.statistics_lfnSpend,
            titleIcon: Icons.account_balance_wallet_outlined,
            accentColor: accentColor,
            trailing: trailing,
            child: _buildEmptyState(context, l10n.statistics_noLfnSpendData),
          );
        }

        final periodStats = service.getPeriodStats(
          accountKey: accountKey,
          days: _selectedDays,
        );
        final hasBothCurrencies =
            periodStats.hasAffSpend && periodStats.hasNewApiSpend;
        final currency = hasBothCurrencies
            ? (_manualCurrency ?? _LfnCurrencyView.aff)
            : (periodStats.hasNewApiSpend && !periodStats.hasAffSpend
                  ? _LfnCurrencyView.newApi
                  : _LfnCurrencyView.aff);
        final showNewApi = currency == _LfnCurrencyView.newApi;

        final totalText = showNewApi
            ? formatLfnUsd(periodStats.totalNewApiUsd)
            : formatLfnAff(periodStats.totalAff);
        final avgText = showNewApi
            ? formatLfnUsd(periodStats.averageDailyNewApiUsd)
            : formatLfnAff(periodStats.averageDailyAff);

        final breakdownParts = <String>[
          if (!showNewApi && periodStats.totalPackageAffUnits > 0)
            '${l10n.lfnPayPackage} ${formatLfnAff(periodStats.totalPackageAff)}',
          if (!showNewApi && periodStats.totalPersonalAffUnits > 0)
            '${l10n.lfnPayPersonal} ${formatLfnAff(periodStats.totalPersonalAff)}',
          if (!showNewApi && periodStats.hasNewApiSpend)
            'NewAPI ${formatLfnUsd(periodStats.totalNewApiUsd)}',
          if (showNewApi && periodStats.hasAffSpend)
            'AFF ${formatLfnAff(periodStats.totalAff)}',
        ];

        final points = periodStats.dailyStats
            .map(
              (s) => (
                date: s.date,
                value: showNewApi ? s.newApiUsd : s.totalAff,
              ),
            )
            .toList(growable: false);

        return ChartCard(
          title: l10n.statistics_lfnSpend,
          titleIcon: Icons.account_balance_wallet_outlined,
          accentColor: accentColor,
          trailing: trailing,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (hasBothCurrencies) ...[
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      key: const ValueKey('lfn-spend-currency-aff'),
                      label: const Text('AFF'),
                      selected: !showNewApi,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) =>
                          setState(() => _manualCurrency = _LfnCurrencyView.aff),
                    ),
                    ChoiceChip(
                      key: const ValueKey('lfn-spend-currency-newapi'),
                      label: const Text('NewAPI'),
                      selected: showNewApi,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(
                        () => _manualCurrency = _LfnCurrencyView.newApi,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],
              StatPairLayout(
                first: _StatBox(
                  label: l10n.statistics_totalAnlasCost,
                  value: totalText,
                  valueKey: const ValueKey('lfn-spend-period-total'),
                  isDark: isDark,
                  colorScheme: colorScheme,
                  textTheme: theme.textTheme,
                  accentColor: accentColor,
                ),
                second: _StatBox(
                  label: l10n.statistics_avgDailyCost,
                  value: avgText,
                  valueKey: const ValueKey('lfn-spend-period-average'),
                  isDark: isDark,
                  colorScheme: colorScheme,
                  textTheme: theme.textTheme,
                  accentColor: accentColor,
                ),
              ),
              if (breakdownParts.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  breakdownParts.join(' · '),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              const SizedBox(height: 10),
              _buildPeriodSummary(
                context,
                l10n,
                startDate: periodStats.startDate,
                endDate: periodStats.endDate,
                coveredDays: periodStats.coveredDays,
              ),
              if (periodStats.hasPartialCoverage) ...[
                const SizedBox(height: 8),
                _buildPartialCoverageNotice(
                  context,
                  l10n,
                  startDate: periodStats.startDate,
                  coveredDays: periodStats.coveredDays,
                ),
              ],
              const SizedBox(height: 16),
              SizedBox(
                height: 120,
                child: !periodStats.hasAnySpend
                    ? Center(
                        child: Text(
                          l10n.statistics_noLfnSpendInPeriod,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      )
                    : _buildTrendChart(
                        context,
                        points,
                        colorScheme,
                        isDark,
                        accentColor: accentColor,
                        formatTooltipValue: (value) => showNewApi
                            ? formatLfnUsd(value)
                            : formatLfnAff(value),
                      ),
              ),
            ],
          ),
        );
      },
      loading: () => ChartCard(
        title: l10n.statistics_lfnSpend,
        titleIcon: Icons.account_balance_wallet_outlined,
        accentColor: accentColor,
        child: const Center(
          child: Padding(
            padding: EdgeInsets.all(32),
            child: CircularProgressIndicator(),
          ),
        ),
      ),
      error: (error, stack) => ChartCard(
        title: l10n.statistics_lfnSpend,
        titleIcon: Icons.account_balance_wallet_outlined,
        accentColor: accentColor,
        child: _buildEmptyState(context, l10n.statistics_noLfnSpendData),
      ),
    );
  }

  Widget _buildHeaderTrailing(
    BuildContext context,
    AppLocalizations l10n, {
    required Color accentColor,
    required _CostStatisticsSource activeSource,
    required bool showSourceToggle,
  }) {
    final selector = _buildPeriodSelector(
      context,
      l10n,
      accentColor: accentColor,
    );
    if (!showSourceToggle) return selector;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _buildSourceSwitcher(context, l10n, activeSource),
        selector,
      ],
    );
  }

  Widget _buildSourceSwitcher(
    BuildContext context,
    AppLocalizations l10n,
    _CostStatisticsSource activeSource,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final nextSource = activeSource == _CostStatisticsSource.lfn
        ? _CostStatisticsSource.anlas
        : _CostStatisticsSource.lfn;
    return InkWell(
      key: const ValueKey('spend-source-toggle'),
      borderRadius: BorderRadius.circular(6),
      onTap: () => setState(() => _manualSource = nextSource),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.swap_horiz_rounded, size: 15, color: colorScheme.primary),
            const SizedBox(width: 4),
            Text(
              nextSource == _CostStatisticsSource.lfn
                  ? l10n.statistics_sourceLfn
                  : l10n.statistics_sourceAnlas,
              style: Theme.of(
                context,
              ).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPeriodSelector(
    BuildContext context,
    AppLocalizations l10n, {
    required Color accentColor,
  }) {
    return PopupMenuButton<AnlasStatisticsPeriod>(
      key: const ValueKey('anlas-period-selector'),
      tooltip: l10n.statistics_periodSelectorTooltip,
      onSelected: (period) => unawaited(_selectPeriod(period)),
      itemBuilder: (context) => AnlasStatisticsPeriod.values.map((period) {
        return CheckedPopupMenuItem<AnlasStatisticsPeriod>(
          key: ValueKey('anlas-period-${period.name}'),
          value: period,
          checked: period == _selectedPeriod,
          child: Text(_menuPeriodLabel(l10n, period)),
        );
      }).toList(),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: accentColor.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: accentColor.withValues(alpha: 0.25)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                _selectedPeriodLabel(l10n),
                style: Theme.of(
                  context,
                ).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.arrow_drop_down_rounded, size: 18),
          ],
        ),
      ),
    );
  }

  String _selectedPeriodLabel(AppLocalizations l10n) {
    if (_selectedPeriod == AnlasStatisticsPeriod.custom) {
      return l10n.statistics_periodDays(_customDays);
    }
    return _menuPeriodLabel(l10n, _selectedPeriod);
  }

  String _menuPeriodLabel(AppLocalizations l10n, AnlasStatisticsPeriod period) {
    return switch (period) {
      AnlasStatisticsPeriod.week => l10n.statistics_periodWeek,
      AnlasStatisticsPeriod.month => l10n.statistics_periodMonth,
      AnlasStatisticsPeriod.threeMonths => l10n.statistics_periodThreeMonths,
      AnlasStatisticsPeriod.year => l10n.statistics_periodYear,
      AnlasStatisticsPeriod.all => l10n.statistics_periodAll,
      AnlasStatisticsPeriod.custom => l10n.statistics_periodCustom,
    };
  }

  Widget _buildPeriodSummary(
    BuildContext context,
    AppLocalizations l10n, {
    required DateTime startDate,
    required DateTime endDate,
    required int coveredDays,
  }) {
    final materialL10n = MaterialLocalizations.of(context);
    final start = materialL10n.formatShortDate(startDate);
    final end = materialL10n.formatShortDate(endDate);
    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        Icon(
          Icons.date_range_outlined,
          size: 15,
          color: colorScheme.onSurfaceVariant,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            l10n.statistics_periodSummary(start, end, coveredDays),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPartialCoverageNotice(
    BuildContext context,
    AppLocalizations l10n, {
    required DateTime startDate,
    required int coveredDays,
  }) {
    final theme = Theme.of(context);
    final coverageStart = MaterialLocalizations.of(
      context,
    ).formatShortDate(startDate);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.info_outline_rounded,
            size: 15,
            color: theme.colorScheme.onSecondaryContainer,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              l10n.statistics_partialCoverage(coverageStart, coveredDays),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context, String message) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.savings_outlined,
              size: 40,
              color: colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
            ),
            const SizedBox(height: 12),
            Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTrendChart(
    BuildContext context,
    List<({DateTime date, double value})> dailyStats,
    ColorScheme colorScheme,
    bool isDark, {
    required Color accentColor,
    required String Function(double value) formatTooltipValue,
  }) {
    if (dailyStats.isEmpty) return const SizedBox.shrink();

    final materialL10n = MaterialLocalizations.of(context);

    final spots = dailyStats.asMap().entries.map((e) {
      return FlSpot(e.key.toDouble(), e.value.value);
    }).toList();

    final maxValue = dailyStats
        .map((e) => e.value)
        .reduce((a, b) => a > b ? a : b);
    final minValue = dailyStats
        .map((e) => e.value)
        .reduce((a, b) => a < b ? a : b);
    final range = maxValue - minValue;
    final padding = range > 0
        ? range * 0.15
        : (maxValue > 0 ? maxValue * 0.15 : 1.0);
    final horizontalInterval = maxValue > 0 ? (maxValue / 3) : 1.0;

    return LineChart(
      LineChartData(
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: horizontalInterval,
          getDrawingHorizontalLine: (value) => FlLine(
            color: colorScheme.outlineVariant.withValues(alpha: 0.3),
            strokeWidth: 1,
          ),
        ),
        titlesData: const FlTitlesData(
          bottomTitles: AxisTitles(sideTitles: SideTitles(showTitles: false)),
          leftTitles: AxisTitles(sideTitles: SideTitles(showTitles: false)),
          topTitles: AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles: AxisTitles(sideTitles: SideTitles(showTitles: false)),
        ),
        borderData: FlBorderData(show: false),
        lineTouchData: LineTouchData(
          touchTooltipData: LineTouchTooltipData(
            getTooltipColor: (_) => colorScheme.surfaceContainerHighest,
            getTooltipItems: (touchedSpots) {
              return touchedSpots.map((spot) {
                final stat = dailyStats[spot.spotIndex];
                return LineTooltipItem(
                  '${materialL10n.formatShortDate(stat.date)}\n${formatTooltipValue(stat.value)}',
                  TextStyle(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                  ),
                );
              }).toList();
            },
          ),
        ),
        minY: (minValue - padding).clamp(0.0, double.infinity),
        maxY: maxValue + padding,
        lineBarsData: [
          LineChartBarData(
            spots: spots,
            isCurved: dailyStats.length <= 90,
            curveSmoothness: 0.3,
            color: accentColor,
            barWidth: 3,
            isStrokeCapRound: true,
            dotData: FlDotData(
              show: dailyStats.length <= 31,
              getDotPainter: (spot, percent, barData, index) =>
                  FlDotCirclePainter(
                    radius: 4,
                    color: accentColor,
                    strokeWidth: 2,
                    strokeColor: isDark ? colorScheme.surface : Colors.white,
                  ),
            ),
            belowBarData: BarAreaData(
              show: true,
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  accentColor.withValues(alpha: 0.3),
                  accentColor.withValues(alpha: 0.05),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _formatAnlas(int value) {
    if (value >= 10000) {
      return '${(value / 1000).toStringAsFixed(1)}k';
    }
    return value.toString();
  }
}

class _StatBox extends StatelessWidget {
  final String label;
  final String value;
  final bool isDark;
  final ColorScheme colorScheme;
  final TextTheme textTheme;
  final Color accentColor;
  final Key? valueKey;

  const _StatBox({
    required this.label,
    required this.value,
    required this.isDark,
    required this.colorScheme,
    required this.textTheme,
    required this.accentColor,
    this.valueKey,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: accentColor.withValues(alpha: isDark ? 0.1 : 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: accentColor.withValues(alpha: 0.2),
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            key: valueKey,
            style: textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.bold,
              color: accentColor == Colors.amber
                  ? Colors.amber.shade700
                  : accentColor,
              letterSpacing: -0.3,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _CustomDaysForm extends StatefulWidget {
  final int initialDays;
  final int maxDays;
  final ScrollController scrollController;

  const _CustomDaysForm({
    required this.initialDays,
    required this.maxDays,
    required this.scrollController,
  });

  @override
  State<_CustomDaysForm> createState() => _CustomDaysFormState();
}

class _CustomDaysFormState extends State<_CustomDaysForm> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialDays.toString());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    Navigator.of(context).pop(int.parse(_controller.text));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final materialL10n = MaterialLocalizations.of(context);
    return ContentSizedAdaptiveForm(
      scrollController: widget.scrollController,
      padding: const EdgeInsets.all(20),
      content: [
        Form(
          key: _formKey,
          child: TextFormField(
            key: const ValueKey('anlas-custom-days-field'),
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            textInputAction: TextInputAction.done,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: l10n.statistics_customDaysHint,
              suffixText: l10n.statistics_daysUnit,
            ),
            validator: (value) {
              final days = int.tryParse(value ?? '');
              if (days == null || days <= 0 || days > widget.maxDays) {
                return l10n.statistics_customDaysError(widget.maxDays);
              }
              return null;
            },
            onFieldSubmitted: (_) => _submit(),
          ),
        ),
        const SizedBox(height: 20),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(materialL10n.cancelButtonLabel),
            ),
            const SizedBox(width: 8),
            FilledButton(
              key: const ValueKey('anlas-custom-days-apply'),
              onPressed: _submit,
              child: Text(materialL10n.okButtonLabel),
            ),
          ],
        ),
      ],
    );
  }
}
