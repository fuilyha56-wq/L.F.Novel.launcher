import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';

import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../settings/widgets/settings_card.dart';
import 'creator_campaign_rules.dart';
import 'creator_controls.dart';
import 'creator_state.dart';

String _phase(AppLocalizations l, String phase) => switch (phase) {
  '进行中' => l.lfnCreatorRunning,
  '已暂停' => l.lfnCreatorPaused,
  '未开始' => l.lfnCreatorUpcoming,
  '已结束' => l.lfnCreatorEnded,
  '待结算' => l.lfnCreatorSettlement,
  '已结算' => l.lfnCreatorClosed,
  _ => l.lfnCreatorUnknown,
};

class CreatorEvents extends ConsumerWidget {
  const CreatorEvents(
    this.service,
    this.portfolio,
    this.page,
    this.change, {
    super.key,
  });
  final LfnCreatorService service;
  final CreatorPortfolio? portfolio;
  final int page;
  final ValueChanged<int> change;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = creatorCampaignsProvider((service, page));
    final l = context.l10n;
    return ref
        .watch(provider)
        .when(
          loading: () => const SliverToBoxAdapter(child: CreatorSpinner()),
          error: (error, _) => SliverToBoxAdapter(
            child: CreatorErrorView(
              error,
              retry: () => ref.invalidate(provider),
            ),
          ),
          data: (list) => SliverList.builder(
            itemCount: list.items.length + 1,
            itemBuilder: (context, index) {
              if (index == list.items.length) {
                if (list.items.isEmpty && list.page <= 1) {
                  return Text(l.lfnCreatorEmpty);
                }
                return CreatorPager(list.page, list.pageCount, change);
              }
              final event = list.items[index];
              return Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: SettingsCard(
                  title: event.name,
                  description: _phase(l, event.phase),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      CreatorCampaignRules(event),
                      TextButton(
                        onPressed: portfolio == null
                            ? null
                            : () => _open(context, event),
                        child: Text(l.lfnCreatorRank),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
  }

  Future<void> _open(BuildContext context, CreatorCampaign event) =>
      AdaptivePresenter.showForm<void>(
        context: context,
        title: event.name,
        headerScrollsWithContent: true,
        builder: (context, controller) => CreatorScopeGuard(
          service,
          controller,
          _EventDetail(service, portfolio!, event, controller),
        ),
      );
}

class _EventDetail extends StatefulWidget {
  const _EventDetail(this.service, this.portfolio, this.event, this.controller);
  final LfnCreatorService service;
  final CreatorPortfolio portfolio;
  final CreatorCampaign event;
  final ScrollController controller;
  @override
  State<_EventDetail> createState() => _EventDetailState();
}

class _EventDetailState extends State<_EventDetail> {
  int _page = 1;
  String? _period;
  late Future<CreatorStandings> _results = _load();
  Future<CreatorStandings> _load() => widget.service.standings(
    widget.event.id,
    widget.portfolio,
    _page,
    period: _period,
  );
  void _go(int page) {
    setState(() {
      _page = page;
      _results = _load();
    });
    if (widget.controller.hasClients) widget.controller.jumpTo(0);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<CreatorStandings>(
    future: _results,
    builder: (context, snapshot) => ContentSizedAdaptiveForm(
      scrollController: widget.controller,
      content: [
        if (snapshot.connectionState != ConnectionState.done)
          const CreatorSpinner()
        else if (snapshot.hasError)
          CreatorErrorView(snapshot.error, retry: () => _go(_page))
        else
          ..._content(context.l10n, snapshot.requireData),
      ],
    ),
  );
  List<Widget> _content(AppLocalizations l, CreatorStandings result) {
    final event = widget.event;
    final matches = widget.portfolio.byId.values.where(
      (work) => event.matches(work.source, work.rating, work.tags),
    );
    return [
      if (result.periods.isNotEmpty)
        CreatorTabs<String>(
          labels: {
            for (final end in result.periods)
              end: '${l.lfnCreatorEnds} ${creatorDate(end)}',
          },
          value: result.currentPeriod,
          onChanged: (end) {
            _period = end;
            _go(1);
          },
        ),
      if (result.legacy) Text(l.lfnCreatorLegacy),
      if (result.settled)
        Text(l.lfnCreatorClosed)
      else if (result.frozen)
        Text(l.lfnCreatorFrozen),
      if (result.results.items.isEmpty) Text(l.lfnCreatorNotRanked),
      for (final rank in result.results.items)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: SettingsCard(
            title: '${rank.board} · #${rank.rank} · ${rank.work.title}',
            description: statusText(l, rank.work.status),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!rank.versionConfirmed) Text(l.lfnCreatorUnconfirmed),
                if (rank.score != null)
                  Text('${l.lfnCreatorScore}: ${rank.score}'),
                if (rank.rewardRank != null)
                  Text('${l.lfnCreatorAward}: ${rank.rewardRank}'),
                if (rank.reward != null)
                  Text('${l.lfnCreatorExpected}: ${rank.reward} AFF'),
                if (rank.awardStatus.isNotEmpty)
                  Text(switch (rank.awardStatus) {
                    'granted' => l.lfnCreatorGranted,
                    'failed' => l.lfnCreatorGrantFailed,
                    'pending' => l.lfnCreatorGrantPending,
                    _ => l.lfnCreatorUnknown,
                  }),
              ],
            ),
          ),
        ),
      CreatorPager(_page, result.results.pageCount, (page) {
        _period = result.currentPeriod.isEmpty ? null : result.currentPeriod;
        _go(page);
      }),
      if (event.phase == '进行中' &&
          (result.periods.isEmpty ||
              result.periods.first == result.currentPeriod) &&
          matches.isNotEmpty)
        SettingsCard(
          title: l.lfnCreatorRequirements,
          description: l.lfnCreatorMatch,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final work in matches.take(10))
                Text('${statusText(l, work.status)} · ${work.title}'),
            ],
          ),
        ),
    ];
  }
}
