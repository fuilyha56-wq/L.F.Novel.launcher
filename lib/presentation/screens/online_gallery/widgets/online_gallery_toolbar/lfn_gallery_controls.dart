import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/models/online_gallery/lfn_gallery.dart';
import '../../../../providers/online_gallery_dependencies.dart';
import '../../../../providers/online_gallery_provider.dart';

class LfnRatingControl extends ConsumerWidget {
  const LfnRatingControl({super.key, required this.compact});
  final bool compact;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    ref.watch(onlineGalleryNotifierProvider.select((s) => s.lfnScope));
    final policy = ref.watch(lfnGalleryAccessProvider).policy;
    final enabled = LfnGalleryPolicy.levels
        .where(policy.allows)
        .map((v) => v == 'general' ? 'G' : v.toUpperCase())
        .join('/');
    return PopupMenuButton<String>(
      key: const ValueKey('online-gallery-rating-filter'),
      tooltip: '${l.lfnGalleryRating}: $enabled · ${l.lfnGalleryPolicy}',
      onSelected: ref
          .read(onlineGalleryNotifierProvider.notifier)
          .toggleLfnRating,
      itemBuilder: (_) => [
        PopupMenuItem<String>(enabled: false, child: Text(l.lfnGalleryPolicy)),
        for (final key in LfnGalleryPolicy.levels)
          CheckedPopupMenuItem(
            value: key,
            checked: policy.allows(key),
            enabled: policy.available(key),
            child: Text(key == 'general' ? 'G' : key.toUpperCase()),
          ),
      ],
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: 44,
          minHeight: 44,
          maxWidth: compact ? 88 : 148,
        ),
        child: Center(
          child: Text(enabled, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ),
    );
  }
}

class LfnActivityControls extends ConsumerWidget {
  const LfnActivityControls({
    super.key,
    required this.state,
    required this.wrap,
    required this.saveScroll,
  });
  final OnlineGalleryState state;
  final bool wrap;
  final VoidCallback saveScroll;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final activity = state.activeLfnActivity;
    final service = ref
        .read(onlineGalleryNotifierProvider.notifier)
        .lfnActivities;
    final controls = <Widget>[
      TextButton.icon(
        key: const ValueKey('lfn-board-toggle'),
        style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
        icon: Icon(
          activity == null ? Icons.emoji_events_outlined : Icons.arrow_back,
        ),
        label: Text(activity == null ? l.lfnGalleryBoard : l.lfnGalleryBrowse),
        onPressed: state.isLoading
            ? null
            : () {
                saveScroll();
                if (activity == null) {
                  service.open();
                } else {
                  service.close();
                }
              },
      ),
      if (activity != null) ...[
        _choice(
          l.lfnGalleryEvent,
          activity.campaign.id,
          {for (final c in activity.campaigns) c.id: '${c.name} · ${c.phase}'},
          (v) => service.open(campaignId: v),
          disabled: {
            for (final c in activity.campaigns)
              if (!c.active) c.id,
          },
        ),
        if (activity.periods.isNotEmpty)
          _choice(
            l.lfnGalleryPeriod,
            activity.period,
            activity.periods,
            (v) => service.open(period: v),
          ),
        if (activity.boards.isNotEmpty)
          _choice(
            l.lfnGalleryStandings,
            activity.boardId,
            activity.boards,
            (v) => service.open(boardId: v),
          ),
        if (state.lfnActivityChanged)
          TextButton(
            onPressed: () {
              saveScroll();
              service.open();
            },
            child: Text(l.lfnGalleryUpdated),
          ),
      ],
    ];
    return wrap
        ? Wrap(spacing: 8, runSpacing: 8, children: controls)
        : Row(mainAxisSize: MainAxisSize.min, children: controls);
  }

  Widget _choice(
    String label,
    String value,
    Map<String, String> options,
    ValueChanged<String> change, {
    Set<String> disabled = const {},
  }) {
    final text = '$label · ${options[value] ?? value}';
    return PopupMenuButton<String>(
      tooltip: text,
      enabled: !state.isLoading,
      initialValue: value,
      itemBuilder: (_) => [
        for (final e in options.entries)
          PopupMenuItem(
            value: e.key,
            enabled: !disabled.contains(e.key),
            child: Text(e.value),
          ),
      ],
      onSelected: (v) {
        if (v != value) {
          saveScroll();
          change(v);
        }
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44, maxWidth: 200),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            const Icon(Icons.arrow_drop_down),
          ],
        ),
      ),
    );
  }
}

class LfnActivityHeader extends StatelessWidget {
  const LfnActivityHeader({super.key, required this.activity});
  final LfnActivity activity;
  static double height(BuildContext context) =>
      math.max(76.0, MediaQuery.textScalerOf(context).scale(16) * 3.5 + 24);

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final a = activity;
    final metric = switch (a.legacyMetric) {
      'uses' => l.lfnGalleryUses,
      'downloads' => l.lfnGalleryDownloads,
      _ => l.lfnGalleryLikes,
    };
    final summary = [
      a.campaign.name,
      if (a.cutoff.isNotEmpty) '${l.lfnGalleryEnds} ${a.cutoff}',
      if (a.frozen.isNotEmpty) '${l.lfnGalleryFrozen} ${a.frozen}',
      if (a.settled.isNotEmpty) '${l.lfnGallerySettled} ${a.settled}',
    ].join('   ·   ');
    final rules = [
      if (a.legacyMetric.isNotEmpty)
        '${l.lfnGalleryLegacy} · $metric ≥ ${a.minimumScore}'
      else ...[
        l.lfnGalleryRules,
        for (final e in a.scoring.entries)
          '${e.key == "likes" ? l.lfnGalleryLikes : l.lfnGalleryUses} × ${e.value}',
        '${l.onlineGallery_score} ≥ ${a.minimumScore}',
      ],
      if (a.rewards.isNotEmpty)
        '${l.lfnGalleryReward} · ${a.rewards.join(" / ")}',
    ].join('   ');
    final theme = Theme.of(context);
    return SizedBox(
      height: height(context),
      child: Material(
        color: theme.colorScheme.surfaceContainerLow,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(summary, style: theme.textTheme.titleSmall),
              Text(rules, style: theme.textTheme.bodySmall),
            ],
          ),
        ),
      ),
    );
  }
}
