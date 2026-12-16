import 'dart:convert';

import 'package:uuid/uuid.dart';

/// Temporary discovery filters are independent of account visibility settings.
/// A single random ordering must be reused across every page of one search.
class LfnDiscoveryFilter {
  const LfnDiscoveryFilter({
    this.sort = 'random',
    this.category = 'all',
    this.rating = 'all',
    this.tags = const [],
    this.seed = '',
  });

  static const sorts = ['random', 'newest', 'likes', 'downloads', 'uses'];
  static const categories = ['all', 'no-original-data'];
  static const maxTags = 10;
  final String sort;
  final String category;
  final String rating;
  final List<String> tags;
  final String seed;

  static List<String> parseTags(String input) {
    final seen = <String>{};
    return [
      for (final raw in input.split(RegExp(r'[,，\r\n]')))
        if (raw.trim().isNotEmpty && seen.add(raw.trim().toLowerCase()))
          raw.trim(),
    ];
  }

  int get count =>
      tags.length +
      (category == 'all' ? 0 : 1) +
      (rating == 'all' ? 0 : 1) +
      (sort == 'random' ? 0 : 1);

  String get cacheKey =>
      jsonEncode([sort, category, rating, tags, if (sort == 'random') seed]);

  LfnDiscoveryFilter copyWith({
    String? sort,
    String? category,
    String? rating,
    List<String>? tags,
    String? seed,
  }) => LfnDiscoveryFilter(
    sort: sort ?? this.sort,
    category: category ?? this.category,
    rating: rating ?? this.rating,
    tags: tags == null ? this.tags : List.unmodifiable(tags),
    seed: seed ?? this.seed,
  );

  LfnDiscoveryFilter reseed() =>
      copyWith(seed: sort == 'random' ? const Uuid().v4() : '');

  @override
  bool operator ==(Object other) =>
      other is LfnDiscoveryFilter && cacheKey == other.cacheKey;
  @override
  int get hashCode => cacheKey.hashCode;
}
