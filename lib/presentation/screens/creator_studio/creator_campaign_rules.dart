import 'package:flutter/material.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';

import 'creator_controls.dart';

class CreatorCampaignRules extends StatelessWidget {
  const CreatorCampaignRules(
    this.event, {
    super.key,
    this.matched = false,
    this.showName = false,
    this.onAddTags,
  });

  final CreatorCampaign event;
  final bool matched, showName;
  final VoidCallback? onAddTags;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final conditions = {
      l.lfnCreatorAllTags: event.requiredTags,
      l.lfnCreatorAnyTags: event.anyTags,
      l.lfnCreatorExclude: event.excludedTags,
      l.lfnCreatorRating: event.ratings.map((e) => ratingText(l, e)),
      l.editor_source: event.sources.map((e) => sourceText(l, e)),
    };
    final hasActionableTags =
        event.requiredTags.isNotEmpty || event.anyTags.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              if (showName)
                Text(event.name, style: Theme.of(context).textTheme.titleSmall),
              if (onAddTags != null && hasActionableTags)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 40),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: matched ? null : onAddTags,
                  child: Text(
                    matched
                        ? l.lfnCreatorEventMatched
                        : l.lfnCreatorAddEventTags,
                  ),
                ),
            ],
          ),
          if (event.endsAt.isNotEmpty)
            Text('${l.lfnCreatorEnds}: ${creatorDate(event.endsAt)}'),
          for (final condition in conditions.entries)
            if (condition.value.isNotEmpty)
              Text('${condition.key}: ${condition.value.join(', ')}'),
          if (matched)
            Text(
              l.lfnCreatorMatch,
              style: TextStyle(color: Theme.of(context).colorScheme.primary),
            ),
        ],
      ),
    );
  }
}
