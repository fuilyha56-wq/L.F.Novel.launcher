import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:nai_launcher/core/utils/localization_extension.dart';
import 'package:nai_launcher/data/services/lfn/creator/lfn_creator_service.dart';

import '../../adaptive/adaptive_layout.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/gallery/gallery_sidebar.dart';
import '../../widgets/settings/lfn_account_entry.dart';
import '../settings/widgets/settings_card.dart';
import 'creator_actions.dart';
import 'creator_analytics.dart';
import 'creator_controls.dart';
import 'creator_events.dart';
import 'creator_picker.dart';
import 'creator_state.dart';
import 'lfn_publish_sheet.dart';

class CreatorStudioScreen extends ConsumerWidget {
  const CreatorStudioScreen({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(creatorServiceProvider);
    final l = context.l10n;
    return Scaffold(
      body: SafeArea(
        child: AdaptiveContentBounds(
          maxWidth: 1240,
          child: service == null || !service.session.isCurrent
              ? Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: SettingsCard(
                      title: l.lfnCreatorTitle,
                      description: l.lfnCreatorLogin,
                      child: FilledButton(
                        onPressed: () => showLfnAccountEntry(context),
                        child: Text(l.auth_login),
                      ),
                    ),
                  ),
                )
              : _Studio(key: ObjectKey(service), service: service),
        ),
      ),
    );
  }
}

enum _Tab { mine, events, analytics }

class _Studio extends ConsumerStatefulWidget {
  const _Studio({super.key, required this.service});
  final LfnCreatorService service;
  @override
  ConsumerState<_Studio> createState() => _StudioState();
}

class _StudioState extends ConsumerState<_Studio> {
  _Tab _tab = _Tab.mine;
  int _page = 1;
  CreatorStatus? _filter;
  bool _picking = false;
  final _controllers = {
    for (final tab in _Tab.values)
      tab: ScrollController(keepScrollOffset: false),
  };
  final _positions = <_Tab, double>{};
  LfnCreatorService get service => widget.service;
  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _pick({bool history = false}) async {
    if (_picking) return;
    final captured = service;
    setState(() => _picking = true);
    try {
      final record = history
          ? await pickCreatorHistory(context, captured)
          : null;
      final image = history ? null : await pickCreatorImage(captured);
      if (!mounted ||
          !captured.session.isCurrent ||
          (image == null && record == null)) {
        return;
      }
      await openCreatorSubmission(
        context,
        captured,
        image: image,
        history: record,
      );
    } catch (error) {
      if (mounted && captured.session.isCurrent) {
        AppToast.error(context, creatorError(context.l10n, error));
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  void _switch(_Tab next) {
    if (next == _tab) return;
    final old = _controllers[_tab]!;
    if (old.hasClients) _positions[_tab] = old.offset;
    setState(() => _tab = next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || next != _tab) return;
      final target = _controllers[next]!;
      if (target.hasClients) {
        final extent = target.position.maxScrollExtent;
        target.jumpTo((_positions[next] ?? 0).clamp(0, extent).toDouble());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final mine = ref.watch(creatorMineProvider(service));
    final portfolio = mine.asData?.value;
    final padding = MediaQuery.sizeOf(context).width < 600 ? 12.0 : 20.0;
    return CustomScrollView(
      controller: _controllers[_tab],
      key: ValueKey(_tab),
      slivers: [
        SliverToBoxAdapter(child: _header(portfolio)),
        SliverPadding(
          padding: EdgeInsets.all(padding),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (mine.isLoading) const CreatorSpinner(),
                if (mine.hasError)
                  CreatorErrorView(
                    mine.error,
                    retry: () => ref.invalidate(creatorMineProvider(service)),
                  ),
                if (portfolio != null) CreatorMetrics(portfolio),
                const SizedBox(height: 16),
                CreatorTabs<_Tab>(
                  labels: {
                    _Tab.mine: l.lfnCreatorMine,
                    _Tab.events: l.lfnCreatorEvents,
                    _Tab.analytics: l.lfnCreatorAnalytics,
                  },
                  value: _tab,
                  onChanged: _switch,
                ),
                if (_tab == _Tab.mine)
                  CreatorTabs<int>(
                    labels: {
                      -1: l.onlineGallery_all,
                      for (final status in CreatorStatus.values)
                        if (status != CreatorStatus.unknown)
                          status.index: statusText(l, status),
                    },
                    value: _filter?.index ?? -1,
                    onChanged: (i) => setState(
                      () => _filter = i < 0 ? null : CreatorStatus.values[i],
                    ),
                  ),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(padding, 0, padding, 24),
          sliver: switch (_tab) {
            _Tab.mine => _works(portfolio),
            _Tab.events => CreatorEvents(
              service,
              portfolio,
              _page,
              (p) => setState(() => _page = p),
            ),
            _Tab.analytics => SliverToBoxAdapter(
              child: CreatorAnalytics(service, portfolio),
            ),
          },
        ),
      ],
    );
  }

  Widget _header(CreatorPortfolio? portfolio) {
    final session = service.session;
    final l = context.l10n;
    return GalleryCollectionToolbarSurface(
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l.lfnCreatorTitle,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              Text('${session.displayName} · ${session.origin}'),
              if (portfolio != null)
                Text(
                  '${l.lfnCreatorRefresh}: ${creatorDate(portfolio.fetchedAt.toIso8601String())}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: l.common_refresh,
                onPressed: () => refreshStudio(ref, service),
                icon: const Icon(Icons.refresh),
              ),
              TextButton(
                onPressed: _picking ? null : () => _pick(history: true),
                child: Text(l.lfnCreatorHistory),
              ),
              FilledButton(
                onPressed: _picking ? null : () => _pick(),
                child: Text(l.detail_publishLfn),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _works(CreatorPortfolio? data) {
    if (data == null) return const SliverToBoxAdapter();
    final works = data.filtered(_filter);
    if (works.isEmpty) {
      return SliverToBoxAdapter(child: Text(context.l10n.lfnCreatorEmpty));
    }
    return SliverLayoutBuilder(
      builder: (context, box) {
        final columns =
            box.crossAxisExtent >= MediaQuery.textScalerOf(context).scale(900)
            ? 2
            : 1;
        return SliverList.builder(
          itemCount: (works.length / columns).ceil(),
          itemBuilder: (context, index) {
            final start = index * columns;
            return Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < columns; i++) ...[
                    if (i > 0) const SizedBox(width: 16),
                    Expanded(
                      child: start + i < works.length
                          ? _WorkCard(service, works[start + i], data.fetchedAt)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _WorkCard extends StatelessWidget {
  const _WorkCard(this.service, this.work, this.revision);
  final LfnCreatorService service;
  final CreatorWork work;
  final DateTime revision;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SettingsCard(
      title: work.title,
      description:
          '${statusText(l, work.status)} · ${creatorDate(work.submittedAt)}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CreatorPreview(
            service,
            path: work.thumbnail,
            revision: revision,
            height: 168,
          ),
          const SizedBox(height: 12),
          Text(
            [
              work.author,
              sourceText(l, work.source),
              ratingText(l, work.rating),
              modeText(l, work.mode),
              if (work.lock) l.lfnCreatorLock,
              if (work.upscaled) l.lfnCreatorUpscaled,
            ].where((s) => s.isNotEmpty).join(' · '),
          ),
          if (work.tags.isNotEmpty) Text(work.tags.join(', ')),
          if (work.reviewNote.isNotEmpty)
            Text('${l.lfnCreatorNote}: ${work.reviewNote}'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 16,
            runSpacing: 8,
            children: [
              for (final m in CreatorMetric.values)
                Text('${metricText(l, m)}: ${m.of(work) ?? '—'}'),
            ],
          ),
          if (!work.stripped)
            Text(
              l.lfnCreatorPreserve,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            children: [
              if (work.canEdit)
                TextButton(
                  onPressed: () =>
                      showCreatorAction(context, service, work, edit: true),
                  child: Text(l.lfnCreatorEdit),
                ),
              if (work.action != null)
                TextButton(
                  onPressed: () => showCreatorAction(context, service, work),
                  child: Text(
                    work.action == CreatorAction.withdraw
                        ? l.lfnCreatorWithdraw
                        : l.lfnCreatorResubmit,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
