import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';

import '../settings/widgets/settings_card.dart';
import '../statistics/widgets/cards/metric_card.dart';
import 'creator_controls.dart';
import 'creator_state.dart';

class CreatorMetrics extends StatelessWidget {
  const CreatorMetrics(this.data, {super.key, this.approvedOnly = false});
  final CreatorPortfolio data;
  final bool approvedOnly;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final count = approvedOnly
        ? data.filtered(CreatorStatus.approved).length
        : data.byId.length;
    final metrics = [
      (
        Icons.collections_outlined,
        approvedOnly ? l.lfnCreatorApproved : l.lfnCreatorCount,
        '$count',
      ),
      for (final metric in CreatorMetric.values)
        (
          switch (metric) {
            CreatorMetric.likes => Icons.favorite_border,
            CreatorMetric.uses => Icons.content_copy,
            CreatorMetric.downloads => Icons.download_outlined,
          },
          metricText(l, metric),
          data.total(metric, approvedOnly: approvedOnly)?.toString() ?? '—',
        ),
    ];
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return LayoutBuilder(
      builder: (context, box) {
        final columns = box.maxWidth >= 900 * scale
            ? 4
            : box.maxWidth >= 450 * scale
            ? 2
            : 1;
        final width = (box.maxWidth - (columns - 1) * 12) / columns;
        return Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final (icon, label, value) in metrics)
              SizedBox(
                width: width,
                child: MetricCard(
                  icon: icon,
                  label: label,
                  value: value,
                  compact: scale <= 1.2 && width >= 270,
                ),
              ),
          ],
        );
      },
    );
  }
}

class CreatorAnalytics extends ConsumerStatefulWidget {
  const CreatorAnalytics(this.service, this.portfolio, {super.key});
  final LfnCreatorService service;
  final CreatorPortfolio? portfolio;
  @override
  ConsumerState<CreatorAnalytics> createState() => _CreatorAnalyticsState();
}

class _CreatorAnalyticsState extends ConsumerState<CreatorAnalytics> {
  int _page = 1;
  bool _approved = false;
  CreatorMetric _sort = CreatorMetric.likes;

  @override
  Widget build(BuildContext context) {
    final service = widget.service;
    final l = context.l10n;
    final wallet = creatorWalletProvider(service);
    final ledger = creatorLedgerProvider(service);
    final usage = creatorUsageProvider((service, _page));
    final portfolio = widget.portfolio;
    final cards = [
      if (portfolio != null) _ranking(l, portfolio),
      SettingsCard(
        title: l.lfnCreatorAssets,
        child: ref
            .watch(wallet)
            .when(
              loading: () => const CreatorSpinner(),
              error: (error, _) =>
                  CreatorErrorView(error, retry: () => ref.invalidate(wallet)),
              data: (data) => _wallet(l, data),
            ),
      ),
      SettingsCard(
        title: l.lfnCreatorRewards,
        child: ref
            .watch(ledger)
            .when(
              loading: () => const CreatorSpinner(),
              error: (error, _) =>
                  CreatorErrorView(error, retry: () => ref.invalidate(ledger)),
              data: (data) => _rewards(l, data),
            ),
      ),
      SettingsCard(
        title: l.lfnCreatorUsage,
        child: ref
            .watch(usage)
            .when(
              loading: () => const CreatorSpinner(),
              error: (error, _) =>
                  CreatorErrorView(error, retry: () => ref.invalidate(usage)),
              data: (data) => _usage(l, data),
            ),
      ),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final two = box.maxWidth >= MediaQuery.textScalerOf(context).scale(920);
        final width = two ? (box.maxWidth - 16) / 2 : box.maxWidth;
        return Wrap(
          spacing: 16,
          runSpacing: 16,
          children: [
            for (final card in cards) SizedBox(width: width, child: card),
          ],
        );
      },
    );
  }

  Widget _ranking(AppLocalizations l, CreatorPortfolio data) {
    final top = data.top(_sort, approvedOnly: _approved);
    return SettingsCard(
      title: l.lfnCreatorTop,
      description: l.lfnCreatorUnavailable,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 16,
            runSpacing: 8,
            children: [
              for (final status in CreatorStatus.values)
                if (status != CreatorStatus.unknown ||
                    data.filtered(status).isNotEmpty)
                  Text(
                    '${statusText(l, status)}: ${data.filtered(status).length}',
                  ),
            ],
          ),
          CreatorTabs<bool>(
            labels: {false: l.onlineGallery_all, true: l.lfnCreatorApproved},
            value: _approved,
            onChanged: (value) => setState(() => _approved = value),
          ),
          if (_approved) CreatorMetrics(data, approvedOnly: true),
          CreatorTabs<CreatorMetric>(
            labels: {for (final m in CreatorMetric.values) m: metricText(l, m)},
            value: _sort,
            onChanged: (value) => setState(() => _sort = value),
          ),
          if (top.isEmpty) Text(l.lfnCreatorUnknown),
          for (final (index, work) in top.indexed)
            _line('#${index + 1} · ${work.title}', '${_sort.of(work)}'),
        ],
      ),
    );
  }

  Widget _line(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      spacing: 12,
      children: [
        Text(label),
        Text(value, style: Theme.of(context).textTheme.titleSmall),
      ],
    ),
  );

  Widget _wallet(AppLocalizations l, CreatorWallet data) {
    String aff(num? n) => n == null ? l.lfnCreatorUnknown : '$n AFF';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _line(l.lfnCreatorBalance, aff(data.balance)),
        _line(l.lfnCreatorPackage, aff(data.package)),
        _line(l.lfnCreatorTotal, aff(data.total)),
        if (data.affPerPackage != null && data.packagePrice != null)
          _line(
            l.lfnCreatorPackageRate,
            '${data.affPerPackage} AFF · ${data.packagePrice} USD',
          ),
        if (data.group.isNotEmpty) Text(data.group),
        _line(
          l.lfnCreatorNewApi,
          '${data.upstream ?? '—'} / ${data.used ?? '—'}',
        ),
      ],
    );
  }

  Widget _rewards(AppLocalizations l, CreatorLedger data) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        data.total == null ? l.lfnCreatorUnknown : '${data.total} AFF',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      Text(l.lfnCreatorRecent),
      if (data.rewards.isEmpty) Text(l.lfnCreatorEmpty),
      for (final row in data.rewards)
        _line(
          '${creatorDate(row.date)} · ${row.description}',
          '${row.amount} AFF',
        ),
    ],
  );
  Widget _usage(AppLocalizations l, CreatorUsage data) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (data.limited) Text(l.lfnCreatorLimited),
      if (data.rows.isEmpty) Text(l.lfnCreatorEmpty),
      for (final row in data.rows)
        _line(
          [
            if (row.date != null)
              creatorDate(
                DateTime.fromMillisecondsSinceEpoch(
                  (row.date! * 1000).round(),
                ).toIso8601String(),
              ),
            if (row.model.isNotEmpty) row.model,
            if (row.payment.isNotEmpty) row.payment,
            if (row.status.isNotEmpty) row.status,
          ].join(' · '),
          row.charged == null ? '—' : '${row.charged} AFF',
        ),
      CreatorPager(
        data.page,
        null,
        (page) => setState(() => _page = page),
        hasMore: data.hasMore && data.page < 1000,
      ),
    ],
  );
}
