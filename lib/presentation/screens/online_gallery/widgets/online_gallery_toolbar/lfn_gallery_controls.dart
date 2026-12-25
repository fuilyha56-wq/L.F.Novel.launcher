import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/models/online_gallery/lfn_gallery.dart';
import '../../../../providers/online_gallery_provider.dart';
import '../../../../themes/core/layered_surface_style.dart';
import '../../../../themes/theme_extension.dart';
import '../../../../widgets/common/lfn_select.dart';

export 'lfn_rating_control.dart' show LfnRatingControl;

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
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final controlHeight = LfnSelect.controlHeightFor(context);
    final controls = <Widget>[
      TextButton.icon(
        key: const ValueKey('lfn-board-toggle'),
        style: TextButton.styleFrom(
          minimumSize: Size(44, controlHeight),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          backgroundColor: activity != null
              ? colors.primaryContainer
              : controlSurfaceColor(colors),
          foregroundColor: activity != null
              ? colors.onPrimaryContainer
              : colors.onSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(theme.appTheme.controlRadius),
          ),
        ),
        icon: Icon(
          activity == null ? Icons.emoji_events_outlined : Icons.arrow_back,
          size: 18,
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
          'campaign',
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
            'period',
            l.lfnGalleryPeriod,
            activity.period,
            activity.periods,
            (v) => service.open(period: v),
          ),
        if (activity.boards.isNotEmpty)
          _choice(
            'board',
            l.lfnGalleryStandings,
            activity.boardId,
            activity.boards,
            (v) => service.open(boardId: v),
          ),
        if (state.lfnActivityChanged)
          TextButton(
            onPressed: state.isLoading
                ? null
                : () {
                    saveScroll();
                    service.open();
                  },
            child: Text(l.lfnGalleryUpdated),
          ),
      ],
    ];
    return wrap
        ? Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16,
            children: controls,
          )
        : Row(mainAxisSize: MainAxisSize.min, spacing: 8, children: controls);
  }

  Widget _choice(
    String id,
    String label,
    String value,
    Map<String, String> options,
    ValueChanged<String> change, {
    Set<String> disabled = const {},
  }) {
    final text = '$label · ${options[value] ?? value}';
    final select = LfnSelect<String>(
      key: ValueKey('lfn-activity-$id'),
      selected: value,
      options: options,
      disabled: disabled,
      selectedLabel: wrap ? null : text,
      expandLabel: wrap,
      tooltip: text,
      onChanged: state.isLoading
          ? null
          : (next) {
              saveScroll();
              change(next);
            },
    );
    if (!wrap) return select;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [Text(label), select],
    );
  }
}

class LfnActivityHeader extends StatelessWidget {
  const LfnActivityHeader({super.key, required this.activity});
  final LfnActivity activity;

  // The grid also uses this exact one-line extent for anchors and page jumps.
  static double height(BuildContext context) {
    final style = Theme.of(context).textTheme.titleSmall;
    final size = MediaQuery.textScalerOf(context).scale(style?.fontSize ?? 14);
    return (size * (style?.height ?? 1.5)).ceilToDouble() + 16;
  }

  @override
  Widget build(BuildContext context) {
    final cutoff = activity.cutoff.trim();
    final summary = [
      activity.campaign.name,
      if (cutoff.isNotEmpty) '${context.l10n.lfnGalleryEnds} $cutoff',
    ].join('   ·   ');
    final theme = Theme.of(context);
    return SizedBox(
      height: height(context),
      child: Material(
        color: sectionSurfaceColor(theme.colorScheme),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Center(
            child: Text(
              summary,
              maxLines: 1,
              style: theme.textTheme.titleSmall,
            ),
          ),
        ),
      ),
    );
  }
}
