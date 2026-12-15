import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/models/online_gallery/gallery_item.dart';
import 'lfn_gallery_image.dart';

/// Contents for the existing gallery frame. The action strip owns its own
/// space; no badge, menu or rounded corner is painted over the original.
class LfnGalleryCardContent extends StatelessWidget {
  const LfnGalleryCardContent({
    super.key,
    required this.item,
    required this.active,
    required this.decodeWidth,
    required this.favorite,
    required this.onFavorite,
    this.selection,
    this.onSelect,
  });
  final bool? selection;
  final VoidCallback? onSelect;
  final GalleryItem item;
  final bool active;
  final bool favorite;
  final int? decodeWidth;
  final VoidCallback? onFavorite;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final rank = item.rank;
    final data = item.rawSourceMetadata;
    final available = data['unavailable'] != true;
    final title = available
        ? item.title ?? item.author ?? item.sourceWorkId
        : l.lfnGalleryUnavailable;
    final label = [
      if (rank != null) '#$rank',
      if (data['score'] != null) '${l.onlineGallery_score} ${data['score']}',
      if (data['rewardRank'] != null)
        '${l.lfnGalleryAward} ${data['rewardRank']}',
      if (data['reward'] != null) '${l.lfnGalleryReward} ${data['reward']}',
      if (data['consolation'] == true) l.lfnGalleryConsolation,
      if (data['awardStatus'] != null) '${data['awardStatus']}',
      if (available && item.rating != null) item.rating!.toUpperCase(),
      title,
    ].join(' · ');
    final color = switch (rank) {
      1 => colors.primary,
      2 => colors.secondary,
      3 => colors.tertiary,
      _ => colors.onSurface,
    };
    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: Column(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
              child: SizedBox.expand(
                child: !available
                    ? Icon(
                        Icons.visibility_off_outlined,
                        semanticLabel: l.lfnGalleryUnavailable,
                      )
                    : active
                    ? LfnGalleryImage(item: item, decodeWidth: decodeWidth)
                    : const SizedBox.shrink(),
              ),
            ),
          ),
          SizedBox(
            height: 44,
            child: Row(
              children: [
                const SizedBox(width: 6),
                if (rank != null && rank <= 3)
                  Icon(Icons.emoji_events_outlined, size: 16, color: color),
                Expanded(
                  child: Tooltip(
                    message: label,
                    child: Text(
                      label,
                      semanticsLabel: label,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: color,
                      ),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ),
                if (selection != null)
                  SizedBox.square(
                    dimension: 44,
                    child: Checkbox(
                      value: selection,
                      onChanged: (_) => onSelect?.call(),
                    ),
                  )
                else if (available || favorite)
                  IconButton(
                    constraints: const BoxConstraints.tightFor(
                      width: 44,
                      height: 44,
                    ),
                    tooltip: favorite ? l.common_unfavorite : l.common_favorite,
                    onPressed: onFavorite,
                    icon: Icon(
                      favorite ? Icons.favorite : Icons.favorite_border,
                      size: 19,
                      color: favorite ? colors.primary : null,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
