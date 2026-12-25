import 'package:flutter/material.dart';

import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/models/online_gallery/lfn_discovery_filter.dart';
import '../../../../../data/models/online_gallery/lfn_gallery.dart';
import '../../../../themes/core/layered_surface_style.dart';
import '../../../../themes/theme_extension.dart';
import '../../../../widgets/common/lfn_select.dart';

class LfnDiscoveryControls extends StatefulWidget {
  const LfnDiscoveryControls({
    super.key,
    required this.filter,
    required this.query,
    required this.policy,
    required this.wrap,
    required this.total,
    required this.suggestions,
    required this.onApply,
    required this.refresh,
  });
  final LfnDiscoveryFilter filter;
  final TextEditingController query;
  final LfnGalleryPolicy policy;
  final bool wrap;
  final int? total;
  final List<String> suggestions;
  final void Function(LfnDiscoveryFilter filter, String query) onApply;
  final VoidCallback refresh;

  @override
  State<LfnDiscoveryControls> createState() => _LfnDiscoveryControlsState();
}

class _LfnDiscoveryControlsState extends State<LfnDiscoveryControls> {
  final _tags = TextEditingController();
  final _focus = FocusNode();
  bool _overflow = false;
  @override
  void dispose() {
    _tags.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit([String? selection]) {
    final input = _tags.text;
    final parts = input.split(RegExp(r'[,，\r\n]'));
    if (selection != null) parts.last = selection;
    final next = LfnDiscoveryFilter.parseTags(
      [...widget.filter.tags, ...parts].join(','),
    );
    if (next.length > LfnDiscoveryFilter.maxTags) {
      setState(() => _overflow = true);
      return;
    }
    _tags.clear();
    if (_overflow) setState(() => _overflow = false);
    widget.onApply(widget.filter.copyWith(tags: next), widget.query.text);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final filter = widget.filter;
    final sortNames = {
      'random': t.lfnDiscoveryRandom,
      'newest': t.lfnDiscoveryNewest,
      'likes': t.lfnDiscoveryLikes,
      'downloads': t.lfnDiscoveryDownloads,
      'uses': t.lfnDiscoveryUses,
    };
    final categories = {
      'all': t.lfnDiscoveryAllImages,
      'no-original-data': t.lfnDiscoveryNoData,
    };
    final ratings = {
      'all': t.onlineGallery_all,
      for (final code in LfnGalleryPolicy.levels.where(widget.policy.allows))
        code: code == 'general' ? 'G' : code.toUpperCase(),
    };
    void apply(LfnDiscoveryFilter value) =>
        widget.onApply(value, widget.query.text);
    Widget select(
      String id,
      String title,
      String selected,
      Map<String, String> values,
      ValueChanged<String> onChanged,
    ) {
      final current = values.containsKey(selected) ? selected : 'all';
      return LfnSelect<String>(
        key: ValueKey('lfn-discovery-$id'),
        selected: current,
        selectedLabel: '$title · ${values[current]}',
        options: values,
        maxLabelWidth: 200,
        tooltip: title,
        onChanged: onChanged,
      );
    }

    Widget chip(String value, VoidCallback remove) => InputChip(
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 160),
        child: Text(value, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      onDeleted: remove,
      deleteButtonTooltipMessage: t.common_clear,
    );
    final tagField = RawAutocomplete<String>(
      textEditingController: _tags,
      focusNode: _focus,
      optionsBuilder: (input) {
        final word = input.text
            .split(RegExp(r'[,，\r\n]'))
            .last
            .trim()
            .toLowerCase();
        return widget.suggestions
            .where(
              (tag) =>
                  !filter.tags.contains(tag) &&
                  tag.toLowerCase().contains(word),
            )
            .take(12);
      },
      onSelected: (selection) => _submit(),
      displayStringForOption: (tag) {
        final parts = _tags.text.split(RegExp(r'[,，\r\n]'));
        parts.last = tag;
        return parts.join(', ');
      },
      optionsViewBuilder: (context, choose, options) {
        final overlayTheme = Theme.of(context);
        return Align(
          alignment: AlignmentDirectional.topStart,
          child: Material(
            color: overlaySurfaceColor(overlayTheme.colorScheme),
            elevation: 6,
            borderRadius: BorderRadius.circular(
              overlayTheme.appTheme.controlRadius,
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260, maxHeight: 192),
              child: ListView(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                children: [
                  for (final tag in options)
                    ListTile(
                      dense: true,
                      title: Text(
                        tag,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => choose(tag),
                    ),
                ],
              ),
            ),
          ),
        );
      },
      fieldViewBuilder: (context, controller, focus, submit) => TextField(
        key: const ValueKey('lfn-discovery-tags'),
        controller: controller,
        focusNode: focus,
        textInputAction: TextInputAction.search,
        onChanged: (_) {
          if (_overflow) setState(() => _overflow = false);
        },
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          isDense: true,
          hintText: t.lfnDiscoveryTags,
          hintMaxLines: 1,
          suffixIcon: IconButton(
            icon: const Icon(Icons.add_rounded, size: 18),
            tooltip: t.common_apply,
            onPressed: _submit,
          ),
        ),
      ),
    );
    final controls = <Widget>[
      if (widget.wrap)
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 280),
          child: tagField,
        )
      else
        SizedBox(width: 224, child: tagField),
      if (_overflow)
        Text(
          t.onlineGallery_maxTagsExceeded(LfnDiscoveryFilter.maxTags),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      select(
        'category',
        t.lfnDiscoveryCategory,
        filter.category,
        categories,
        (v) => apply(filter.copyWith(category: v)),
      ),
      select(
        'rating',
        t.onlineGallery_ratingLabel,
        filter.rating,
        ratings,
        (v) => apply(filter.copyWith(rating: v)),
      ),
      select(
        'sort',
        t.lfnDiscoverySort,
        filter.sort,
        sortNames,
        (v) => apply(filter.copyWith(sort: v)),
      ),
      if (widget.total case final total?)
        Text(
          t.onlineGallery_imageCount(total),
          style: Theme.of(context).textTheme.labelMedium,
        ),
      IconButton(
        tooltip: t.common_refresh,
        icon: const Icon(Icons.refresh_rounded, size: 18),
        onPressed: widget.refresh,
      ),
      TextButton.icon(
        key: const ValueKey('lfn-discovery-reset'),
        icon: const Icon(Icons.restart_alt_rounded, size: 18),
        label: Text(t.common_reset),
        onPressed: () {
          _tags.clear();
          widget.query.clear();
          if (_overflow) setState(() => _overflow = false);
          widget.onApply(const LfnDiscoveryFilter(), '');
        },
      ),
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: widget.query,
        builder: (_, value, _) => value.text.trim().isEmpty
            ? const SizedBox.shrink()
            : chip(value.text.trim(), () {
                widget.query.clear();
                widget.onApply(filter, '');
              }),
      ),
      for (final tag in filter.tags)
        chip(
          '#$tag',
          () => apply(
            filter.copyWith(tags: filter.tags.where((e) => e != tag).toList()),
          ),
        ),
      if (filter.category != 'all')
        chip(
          categories[filter.category]!,
          () => apply(filter.copyWith(category: 'all')),
        ),
      if (filter.rating != 'all' && ratings.containsKey(filter.rating))
        chip(
          ratings[filter.rating]!,
          () => apply(filter.copyWith(rating: 'all')),
        ),
    ];
    return widget.wrap
        ? Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: controls,
          )
        : Row(mainAxisSize: MainAxisSize.min, spacing: 8, children: controls);
  }
}
