import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'gallery_item.dart';
import 'gallery_source.dart';

/// The site groups R17/R18 together. Keep the user's individual filters
/// separate so that opening R17 on the site never selects R18 in the app.
class LfnGalleryPolicy {
  const LfnGalleryPolicy({
    this.ratings = defaults,
    this.restricted = false,
    this.gore = false,
    this.revision = 0,
  });
  static const levels = ['general', 'r13', 'r17', 'r18', 'r18g'];
  static const defaults = {'general', 'r13', 'r17'};
  final Set<String> ratings;
  final bool restricted;
  final bool gore;
  final int revision;

  String get queryRating => ratings.length == 1 ? ratings.single : 'all';

  bool available(String rating) => switch (rating) {
    'general' || 'r13' => true,
    'r17' || 'r18' => restricted,
    'r18g' => gore,
    _ => false,
  };

  bool allows(String rating) => ratings.contains(rating) && available(rating);

  bool needsRestricted(Set<String> next, {bool enableR17 = false}) =>
      !restricted &&
      (next.contains('r18') || enableR17 && next.contains('r17'));

  bool needsConfirmation(Set<String> next, {bool enableR17 = false}) =>
      needsRestricted(next, enableR17: enableR17) ||
      next.contains('r18g') && !gore;

  LfnGalleryPolicy withServer(Map<String, dynamic> policy) {
    final eligible =
        policy['signedIn'] == true && policy['restrictedAvailable'] == true;
    final allow = eligible && policy['showRestricted'] == true;
    final allowGore = eligible && policy['showR18G'] == true;
    final kept = {...ratings};
    if (!allow) kept.remove('r18');
    if (!allowGore) kept.remove('r18g');
    if (allow == restricted &&
        allowGore == gore &&
        kept.length == ratings.length) {
      return this;
    }
    return LfnGalleryPolicy(
      ratings: kept.isEmpty ? defaults : Set.unmodifiable(kept),
      restricted: allow,
      gore: allowGore,
      revision: revision + 1,
    );
  }

  LfnGalleryPolicy select(Set<String> values) {
    if (values.isEmpty || !values.every(levels.contains)) {
      throw const FormatException('Invalid gallery selection');
    }
    if (ratings.length == values.length && ratings.containsAll(values)) {
      return this;
    }
    return LfnGalleryPolicy(
      ratings: Set.unmodifiable(values),
      restricted: restricted,
      gore: gore,
      revision: revision + 1,
    );
  }

  LfnGalleryPolicy toggle(String rating) {
    if (!available(rating)) return this;
    final values = {...ratings};
    if (!values.remove(rating)) values.add(rating);
    return values.any(available) ? select(values) : this;
  }
}

/// The image URL uses createdAt for publications predating revision IDs.
String lfnPublicationVersion(Map<String, dynamic> item) {
  final version = item['publicationVersion'];
  if (version is num || version is String && version.isNotEmpty) {
    return '$version';
  }
  return item['createdAt'] as String? ?? '';
}

/// Durable references deliberately exclude local session IDs, names and epochs.
String lfnFavoriteScope(String origin, String? owner) =>
    sha256.convert(utf8.encode(jsonEncode([origin, owner]))).toString();

GalleryItem lfnFavoriteReference(String scope, String id) {
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(scope) ||
      id.trim().isEmpty ||
      id == '.' ||
      id == '..') {
    throw const FormatException('Malformed gallery reference');
  }
  return GalleryItem(
    id: int.tryParse(id) ?? 0,
    sourceId: GallerySourceId.lfn,
    site: 'lfn',
    workId: id,
    rating: null,
    cover: GalleryMedia.noImage,
    rawSourceMetadata: {'favoriteScope': scope, 'unavailable': true},
  );
}

class LfnCampaign {
  const LfnCampaign(this.id, this.name, this.phase);
  final String id;
  final String name;
  final String phase;
  bool get active => phase == '进行中';
}

/// Immutable header only. No rows, private responses or prompts are retained.
class LfnActivity {
  const LfnActivity({
    required this.campaigns,
    required this.campaign,
    required this.period,
    required this.periods,
    required this.boards,
    required this.boardId,
    required this.rewards,
    required this.cutoff,
    required this.frozen,
    required this.settled,
    required this.live,
    required this.scoring,
    required this.legacyMetric,
    required this.minimumScore,
  });
  final List<LfnCampaign> campaigns;
  final LfnCampaign campaign;
  final String period;
  final Map<String, String> periods;
  final Map<String, String> boards;
  final String boardId;
  final List<num> rewards;
  final String cutoff;
  final String frozen;
  final String settled;
  final bool live;
  final String legacyMetric;
  final Map<String, num> scoring;
  final num minimumScore;
  String get key => jsonEncode([campaign.id, period, boardId]);
}
