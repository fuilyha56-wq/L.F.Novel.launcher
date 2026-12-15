import 'package:flutter/material.dart';
import 'package:nai_launcher/core/utils/localization_extension.dart';
import 'package:nai_launcher/data/services/lfn/creator/lfn_creator_service.dart';

import 'creator_controls.dart';

class CreatorCampaignRules extends StatelessWidget {
  const CreatorCampaignRules(
    this.event, {
    super.key,
    this.matched = false,
    this.showName = false,
  });
  final CreatorCampaign event;
  final bool matched, showName;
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
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (showName)
            Text(event.name, style: Theme.of(context).textTheme.titleSmall),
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
