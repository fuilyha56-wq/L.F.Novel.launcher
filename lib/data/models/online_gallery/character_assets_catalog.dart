import '../../../core/cache/online_gallery_character_assets.dart';
import '../../../core/utils/tag_normalizer.dart';
import 'gallery_item.dart';
import 'gallery_source.dart';

class CharacterAssetsFilter {
  const CharacterAssetsFilter({this.game = '', this.category = ''});

  /// Stable catalog IDs, never translated dropdown labels. Empty means all.
  final String game;
  final String category;

  bool get isActive => game.isNotEmpty || category.isNotEmpty;

  CharacterAssetsFilter copyWith({String? game, String? category}) =>
      CharacterAssetsFilter(
        game: game ?? this.game,
        category: category ?? this.category,
      );

  bool accepts(Object? gameId, Object? categoryId) =>
      (game.isEmpty || game == gameId) &&
      (category.isEmpty || category == categoryId);

  bool matches(
    GalleryItem item, {
    List<String> terms = const [],
    Set<String> blacklist = const {},
  }) {
    if (item.sourceId != GallerySourceId.characterAssets) return false;
    final metadata = item.rawSourceMetadata;
    if (!accepts(metadata['game'], metadata['category'])) return false;
    if (terms.isEmpty && blacklist.isEmpty) return true;
    final fields = <String>[
      if (item.title case final String title) title,
      ...item.searchTerms,
      ...item.tags,
      if (item.description case final String description) description,
    ];
    return matchesText(searchText(fields), terms, blacklist);
  }

  static String searchText(Iterable<String> fields) =>
      fields.map((s) => TagNormalizer.toDisplay(s.toLowerCase())).join('\n');

  static bool matchesText(
    String text,
    List<String> terms,
    Set<String> blacklist,
  ) {
    if (blacklist.isNotEmpty &&
        text
            .split('\n')
            .any((s) => blacklist.contains(s.replaceAll(' ', '_')))) {
      return false;
    }
    return terms.every(text.contains);
  }

  @override
  bool operator ==(Object other) =>
      other is CharacterAssetsFilter &&
      game == other.game &&
      category == other.category;

  @override
  int get hashCode => Object.hash(game, category);
}

/// Only the searchable projection is kept in memory. Gallery objects are
/// materialized for a requested page, not for every row in the catalog.
class CharacterAssetsCatalog {
  CharacterAssetsCatalog(Iterable<CharacterAssetEntry> entries)
    : entries = List.unmodifiable(entries) {
    final groups = <String, Set<String>>{'': {}};
    for (final entry in this.entries) {
      _byId[entry.id] = entry;
      _names.putIfAbsent(entry.game, () => entry.gameNames);
      groups['']!.add(entry.category);
      groups.putIfAbsent(entry.game, () => {}).add(entry.category);
    }
    games = List.unmodifiable(_names.keys);
    _categories = {
      for (final group in groups.entries)
        group.key: List.unmodifiable(group.value),
    };
  }

  final List<CharacterAssetEntry> entries;
  final _byId = <String, CharacterAssetEntry>{};
  final _names = <String, Map<String, String>>{};
  late final Map<String, List<String>> _categories;
  late final List<String> games;
  int get total => entries.length;

  CharacterAssetEntry? find(String id) => _byId[id];

  List<String> categoriesFor(String game) => _categories[game] ?? const [];

  String gameLabel(String game, String languageTag) {
    final names = _names[game];
    if (names == null) return game;
    final tag = languageTag.replaceAll('_', '-');
    final fallback = switch (tag.split('-').first) {
      'zh' =>
        tag.contains('Hant') || tag.contains('TW') || tag.contains('HK')
            ? 'zh-TW'
            : 'zh-CN',
      'ja' => 'ja-JP',
      'ko' => 'ko-KR',
      _ => 'en-US',
    };
    return names[tag] ?? names[fallback] ?? names['zh-CN'] ?? game;
  }
}

class CharacterAssetEntry {
  CharacterAssetEntry({
    required this.id,
    required this.game,
    required this.gameNames,
    required this.category,
    required this.names,
    required this.variant,
    required this.title,
    required this.aliases,
    required this.original,
    this.thumbnail,
  }) : searchText = CharacterAssetsFilter.searchText(aliases);

  final String id;
  final String game;
  final Map<String, String> gameNames;
  final String category;
  final Map<String, String> names;
  final String variant;
  final String title;
  final List<String> aliases;
  final String searchText;
  final CharacterAssetImage original;
  final CharacterAssetImage? thumbnail;

  GalleryItem toItem() {
    const source = GallerySourceId.characterAssets;
    original.register();
    thumbnail?.register();
    final (width, height) = original.size!;
    final url = original.urls.first;
    final preview = thumbnail?.urls.first ?? url;
    final gameName = gameNames['zh-CN'] ?? game;
    final ext = Uri.parse(url).pathSegments.last.split('.').last.toLowerCase();
    final cover = GalleryMedia(
      id: '$id:precise',
      mediaType: 'image',
      extension: ext,
      width: width,
      height: height,
      previewUrl: preview,
      displayUrl: url,
      downloadUrl: url,
      metadata: Map.unmodifiable({
        if (original.checksum != null) 'sha256': original.checksum,
        'mirrors': original.urls.skip(1).toList(growable: false),
        if (thumbnail case final thumb?) ...{
          'thumbnailMirrors': thumb.urls.skip(1).toList(growable: false),
          if (thumb.checksum != null) 'thumbnailSha256': thumb.checksum,
          if (thumb.bytes != null) 'thumbnailBytes': thumb.bytes,
        },
      }),
    );
    // The full upstream string is the identity. The numeric ID exists only
    // for legacy gallery consumers and must not depend on ordering or locale.
    var numeric = 0x811c9dc5;
    for (final unit in id.codeUnits) {
      numeric = ((numeric ^ unit) * 0x01000193) & 0x7fffffff;
    }
    return GalleryItem(
      id: numeric,
      workId: id,
      sourceId: source,
      site: source.key,
      title: title,
      description: '$gameName · $category',
      source: source.baseUrl,
      rating: null,
      width: width,
      height: height,
      fileExt: ext,
      fileSize: original.bytes,
      fileUrl: url,
      previewFileUrl: preview,
      cover: cover,
      searchTerms: aliases,
      rawSourceMetadata: Map.unmodifiable({
        'game': game,
        'gameName': gameName,
        'category': category,
        'variant': variant,
        'names': names,
        'gameNames': gameNames,
        'detailRevision': original.checksum ?? '$url:${original.bytes}',
      }),
    );
  }

  /// Reconstruct requests from a local favorite, revalidating untrusted
  /// persisted metadata. A compact cloud reference must first resolve by ID.
  static CharacterAssetImage? imageFor(
    GalleryItem item, {
    bool thumbnail = false,
  }) {
    if (item.sourceId != GallerySourceId.characterAssets) return null;
    final cover = item.cover;
    final data = cover.metadata;
    if (thumbnail && cover.previewUrl == cover.downloadUrl) {
      return imageFor(item);
    }
    final mirrors = data[thumbnail ? 'thumbnailMirrors' : 'mirrors'];
    final bytes = thumbnail ? data['thumbnailBytes'] : item.fileSize;
    return CharacterAssetImage.parse(
      candidates: [
        thumbnail ? cover.previewUrl : cover.downloadUrl,
        if (mirrors is List) ...mirrors.take(4),
      ],
      thumbnail: thumbnail,
      width: cover.width,
      height: cover.height,
      bytes: bytes is int ? bytes : null,
      sha256: data[thumbnail ? 'thumbnailSha256' : 'sha256'],
    );
  }
}
