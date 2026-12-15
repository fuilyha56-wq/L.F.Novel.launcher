import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'gallery_item.dart';
import 'gallery_source.dart';

/// Local preferences narrow the site policy, never grant an extra rating.
class LfnGalleryPolicy {
  const LfnGalleryPolicy({
    this.ratings = const {'general', 'r13'},
    this.restricted = false,
    this.gore = false,
    this.revision = 0,
  });
  static const levels = ['general', 'r13', 'r17', 'r18', 'r18g'];
  final Set<String> ratings;
  final bool restricted;
  final bool gore;
  final int revision;

  bool available(String rating) => switch (rating) {
    'general' || 'r13' => true,
    'r17' || 'r18' => restricted,
    'r18g' => gore,
    _ => false,
  };

  bool allows(String rating) => ratings.contains(rating) && available(rating);
  static bool masked(String? rating) => rating != 'general' && rating != 'r13';

  LfnGalleryPolicy withServer(Map<String, dynamic> policy) {
    final eligible =
        policy['signedIn'] == true && policy['restrictedAvailable'] == true;
    final allow = eligible && policy['showRestricted'] == true;
    final allowGore = eligible && policy['showR18G'] == true;
    if (allow == restricted && allowGore == gore) return this;
    final next = LfnGalleryPolicy(
      restricted: allow,
      gore: allowGore,
      revision: revision + 1,
    );
    final kept = ratings.where(next.available).toSet();
    if (kept.isEmpty) return next;
    return LfnGalleryPolicy(
      ratings: Set.unmodifiable(kept),
      restricted: allow,
      gore: allowGore,
      revision: revision + 1,
    );
  }

  LfnGalleryPolicy toggle(String rating) {
    if (!available(rating)) return this;
    final values = {...ratings};
    if (!values.remove(rating)) values.add(rating);
    if (!values.any(available)) return this;
    return LfnGalleryPolicy(
      ratings: Set.unmodifiable(values),
      restricted: restricted,
      gore: gore,
      revision: revision + 1,
    );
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
