import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/services/date_formatting_service.dart';
import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/datasources/remote/danbooru_api_service.dart';
import '../../../../../data/datasources/remote/online_gallery/quick_tag_cloud_gallery_query.dart';
import '../../../../providers/online_gallery_active_filters.dart';
import '../../../../providers/online_gallery_provider.dart';

/// Describes the applied query, not draft text or global account settings.
class OnlineGalleryFilterSummary extends ConsumerWidget {
  const OnlineGalleryFilterSummary({
    super.key,
    required this.gallery,
    required this.wrap,
    required this.saveScroll,
  });

  final OnlineGalleryState gallery;
  final bool wrap;
  final VoidCallback saveScroll;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final filters = gallery.activeFilters;
    void clear([OnlineGalleryFilter? only]) {
      saveScroll();
      unawaited(
        ref
            .read(onlineGalleryNotifierProvider.notifier)
            .resetSourceFilters(only: only),
      );
    }

    final controls = <Widget>[
      if (!gallery.isLoading)
        Text(
          l.onlineGallery_loadedCount(gallery.posts.length),
          key: const ValueKey('online-gallery-filter-loaded'),
          style: Theme.of(context).textTheme.labelMedium,
        ),
      if (filters.isNotEmpty)
        TextButton.icon(
          key: const ValueKey('online-gallery-filter-reset'),
          onPressed: clear,
          icon: const Icon(Icons.restart_alt_rounded, size: 18),
          label: Text(l.common_reset),
        ),
      for (final filter in filters)
        _chip(
          context,
          filter,
          _label(context, ref, filter),
          () => clear(filter),
        ),
    ];
    return wrap
        ? Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: controls,
          )
        : Row(mainAxisSize: MainAxisSize.min, spacing: 8, children: controls);
  }

  Widget _chip(
    BuildContext context,
    OnlineGalleryFilter filter,
    String label,
    VoidCallback remove,
  ) => InputChip(
    key: ValueKey('online-gallery-filter-${filter.name}'),
    tooltip: label,
    label: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 180),
      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
    deleteButtonTooltipMessage: '${context.l10n.common_clear} · $label',
    onDeleted: remove,
  );

  String _label(
    BuildContext context,
    WidgetRef ref,
    OnlineGalleryFilter filter,
  ) {
    final l = context.l10n;
    final codex = gallery.activeCodexQuery;
    final game = gallery.characterAssetsFilter.game;
    switch (filter) {
      case OnlineGalleryFilter.query:
        return '${l.onlineGallery_search} · ${gallery.activeQuery}';
      case OnlineGalleryFilter.prompt:
        return 'Prompt · ${gallery.activePrompt}';
      case OnlineGalleryFilter.fuzzy:
        return l.onlineGallery_fuzzySearch;
      case OnlineGalleryFilter.dateRange:
        return ref
            .watch(dateFormattingServiceProvider)
            .formatDateRange(gallery.dateRangeStart, gallery.dateRangeEnd);
      case OnlineGalleryFilter.rankDate:
        return ref
            .watch(dateFormattingServiceProvider)
            .formatWithPattern(gallery.popularDate!, 'yyyy-MM-dd');
      case OnlineGalleryFilter.rankScale:
        return gallery.popularScale == PopularScale.week
            ? l.onlineGallery_weekRank
            : l.onlineGallery_monthRank;
      case OnlineGalleryFilter.aiTime:
        final range = gallery.aiTagTimeRange;
        return range == 'older'
            ? l.onlineGallery_aiTagOlderMonthly
            : gallery.aiTagConfig?.timeRanges[range] ?? range;
      case OnlineGalleryFilter.aiPeriod:
        return gallery.aiTagPopularPeriod == 'older'
            ? l.onlineGallery_aiTagOlderMonthly
            : gallery.aiTagPopularPeriod;
      case OnlineGalleryFilter.artistHunt:
        return l.onlineGallery_artistHunt;
      case OnlineGalleryFilter.game:
        final language = Localizations.localeOf(context).toLanguageTag();
        final catalog = ref.watch(characterAssetsCatalogProvider).value;
        return '${l.characterAssetsGame} · ${catalog?.gameLabel(game, language) ?? game}';
      case OnlineGalleryFilter.category:
        return '${l.characterAssetsCategory} · ${gallery.characterAssetsFilter.category}';
      case OnlineGalleryFilter.codex:
        final catalog = ref.watch(quickTagCloudCatalogProvider).value;
        final id = codex!.codexId;
        return '${l.onlineGallery_codexLabel} · ${catalog?.findCodex(id)?.title ?? id}';
      case OnlineGalleryFilter.codexCategory:
        return '${l.onlineGallery_codexCategory} · ${codex!.categoryPath.join(' / ')}';
      case OnlineGalleryFilter.codexScope:
        return codex!.scope == QuickTagCloudBrowseScope.latest
            ? l.onlineGallery_codexLatest
            : l.onlineGallery_codexRecent;
      case OnlineGalleryFilter.codexUpdate:
        final catalog = ref.watch(quickTagCloudCatalogProvider).value;
        final query = codex!;
        final batch = catalog
            ?.findCodex(query.codexId)
            ?.updateFilters
            .where((item) => item.id == query.updateFilterId)
            .firstOrNull;
        return '${l.onlineGallery_codexUpdateBatch} · ${batch?.label ?? query.updateFilterId}';
      case OnlineGalleryFilter.codexMedia:
        return codex!.mediaFilter == QuickTagCloudMediaFilter.withImages
            ? l.onlineGallery_codexWithImages
            : l.onlineGallery_codexWithoutImages;
    }
  }
}
