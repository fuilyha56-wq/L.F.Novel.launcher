import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/models/online_gallery/character_assets_catalog.dart';
import '../../../../providers/online_gallery_provider.dart';
import '../../../../widgets/common/lfn_select.dart';

/// Uses the same catalog as the feed; display names never become filter IDs.
class CharacterAssetsControls extends ConsumerWidget {
  const CharacterAssetsControls({
    super.key,
    required this.filter,
    required this.wrap,
    required this.onChanged,
    required this.onRetry,
  });

  final CharacterAssetsFilter filter;
  final bool wrap;
  final ValueChanged<CharacterAssetsFilter> onChanged;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final result = ref.watch(characterAssetsCatalogProvider);
    final catalog = result.value;
    final l10n = context.l10n;
    final language = Localizations.localeOf(context).toLanguageTag();
    final games = {
      '': l10n.onlineGallery_all,
      if (catalog != null)
        for (final game in catalog.games)
          game: catalog.gameLabel(game, language),
    };
    final categories = {
      '': l10n.onlineGallery_all,
      if (catalog != null)
        for (final category in catalog.categoriesFor(filter.game))
          category: category,
    };
    final controls = [
      _selector(
        key: const ValueKey('character-assets-game'),
        label: l10n.characterAssetsGame,
        selected: filter.game,
        options: games,
        onSelected: (game) {
          final keepCategory =
              catalog?.categoriesFor(game).contains(filter.category) == true;
          onChanged(
            CharacterAssetsFilter(
              game: game,
              category: keepCategory ? filter.category : '',
            ),
          );
        },
      ),
      _selector(
        key: const ValueKey('character-assets-category'),
        label: l10n.characterAssetsCategory,
        selected: filter.category,
        options: categories,
        onSelected: (category) =>
            onChanged(filter.copyWith(category: category)),
      ),
      if (result.isLoading)
        SizedBox.square(
          dimension: 16,
          child: CircularProgressIndicator(
            semanticsLabel: l10n.common_loading,
            strokeWidth: 2,
          ),
        )
      else if (result.hasError)
        TextButton.icon(
          onPressed: onRetry,
          icon: const Icon(Icons.refresh, size: 18),
          label: Text(l10n.common_retry),
        ),
    ];
    if (wrap) {
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: controls,
      );
    }
    return Row(mainAxisSize: MainAxisSize.min, spacing: 8, children: controls);
  }

  Widget _selector({
    required Key key,
    required String label,
    required String selected,
    required Map<String, String> options,
    required ValueChanged<String> onSelected,
  }) {
    final text = '$label · ${options[selected] ?? selected}';
    return LfnSelect<String>(
      key: key,
      selected: selected,
      selectedLabel: text,
      tooltip: text,
      options: options,
      maxLabelWidth: 240,
      // Keep a restored value clearable even after its catalog entry disappears.
      onChanged: options.length > 1 || selected.isNotEmpty ? onSelected : null,
    );
  }
}
