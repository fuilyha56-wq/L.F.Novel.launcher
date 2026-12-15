import 'dart:math' as math;

/// Only the projection used by the studio. Do not retain arbitrary API bodies,
/// embedded generation parameters, payment secrets or untrusted media URLs.
typedef CreatorJson = Map<String, dynamic>;

String creatorText(Object? value) => value is String ? value : '';
List<String> _strings(Object? value) => value is List
    ? value.whereType<String>().toList(growable: false)
    : const [];
CreatorJson creatorObject(Object? value) =>
    value is CreatorJson ? value : const {};
List<CreatorJson> creatorRows(Object? value) {
  if (value is! List || value.any((e) => e is! CreatorJson)) {
    throw const FormatException();
  }
  return value.cast<CreatorJson>();
}

String creatorId(Object? value) {
  if (value is! String ||
      value.trim().isEmpty ||
      value == '.' ||
      value == '..' ||
      value.contains(RegExp(r'[/\\?#\x00-\x1f]'))) {
    throw const FormatException();
  }
  return value;
}

String? creatorMedia(CreatorJson data, String id, {bool history = false}) {
  final expected = '/api/${history ? 'history' : 'gallery'}/$id/image';
  if (data['imageUrl'] != expected ||
      data['thumbnailUrl'] != '$expected?variant=thumbnail') {
    return null;
  }
  return '$expected?variant=thumbnail';
}

enum CreatorStatus { pending, approved, rejected, withdrawn, unknown }

enum CreatorAction { withdraw, resubmit }

enum CreatorMode {
  hidden,
  none,
  partial,
  full;

  bool get exposes => this == full || this == partial;
}

enum CreatorRating { general, r13, r17, r18, r18g }

enum CreatorSource { local, other, lfn }

class CreatorWork {
  CreatorWork.fromJson(CreatorJson data)
    : id = creatorId(data['id']),
      owner = data['ownerId'].toString(),
      title = creatorText(data['title']),
      author = creatorText(data['authorName']),
      version = creatorText(data['publicationVersion']),
      submittedAt = creatorText(data['submittedAt']),
      reviewNote = creatorText(data['reviewNote']),
      source = creatorText(data['source']),
      rating = creatorText(data['rating']),
      tags = _strings(data['tags']),
      likes = _count(data['likes']),
      uses = _count(data['uses']),
      downloads = _count(data['downloads']),
      thumbnail = creatorMedia(data, creatorId(data['id'])),
      upscaled = data['upscaled'] == true,
      stripped = data['imageMetadataStripped'] == true,
      lock = data['requireLikeForParameters'] == true,
      readable = data['metadataState'] == 'readable',
      mode =
          CreatorMode.values.asNameMap()[data['promptMode']] ??
          CreatorMode.hidden,
      status =
          CreatorStatus.values.asNameMap()[data['status']] ??
          CreatorStatus.unknown;

  static int? _count(Object? value) =>
      value is int && value >= 0 ? value : null;
  final String id,
      owner,
      title,
      author,
      version,
      submittedAt,
      reviewNote,
      source,
      rating;
  final List<String> tags;
  final int? likes, uses, downloads;
  final String? thumbnail;
  final CreatorStatus status;
  final CreatorMode mode;
  final bool upscaled, stripped, lock, readable;

  CreatorAction? get action => switch (status) {
    CreatorStatus.approved || CreatorStatus.pending => CreatorAction.withdraw,
    CreatorStatus.rejected || CreatorStatus.withdrawn => CreatorAction.resubmit,
    CreatorStatus.unknown => null,
  };

  // PATCH unconditionally re-encodes the public image on the reference server.
  bool get canEdit =>
      stripped && thumbnail != null && status != CreatorStatus.unknown;
}

enum CreatorMetric {
  likes,
  uses,
  downloads;

  int? of(CreatorWork item) => switch (this) {
    likes => item.likes,
    uses => item.uses,
    downloads => item.downloads,
  };
}

class CreatorPortfolio {
  CreatorPortfolio(Iterable<CreatorWork> items)
    : byId = Map.unmodifiable({for (final item in items) item.id: item}),
      fetchedAt = DateTime.now();
  final Map<String, CreatorWork> byId;
  final DateTime fetchedAt;
  List<CreatorWork> filtered(CreatorStatus? status) => byId.values
      .where((work) => status == null || work.status == status)
      .toList(growable: false);

  int? total(CreatorMetric metric, {bool approvedOnly = false}) {
    var sum = 0;
    for (final work in byId.values) {
      if (approvedOnly && work.status != CreatorStatus.approved) continue;
      final value = metric.of(work);
      if (value == null) return null;
      sum += value;
    }
    return sum;
  }

  List<CreatorWork> top(CreatorMetric metric, {bool approvedOnly = false}) {
    final list = filtered(
      approvedOnly ? CreatorStatus.approved : null,
    ).where((item) => metric.of(item) != null).toList();
    list.sort((a, b) => metric.of(b)!.compareTo(metric.of(a)!));
    return list.take(10).toList(growable: false);
  }
}

class CreatorCampaign {
  CreatorCampaign.fromJson(CreatorJson data)
    : id = creatorId(data['id']),
      name = creatorText(data['name']),
      endsAt = creatorText(data['endsAt']),
      phase = creatorText(data['phase']),
      requiredTags = _strings(data['requiredTags']).isNotEmpty
          ? _strings(data['requiredTags'])
          : [
              if (creatorText(data['requiredTag']).isNotEmpty)
                data['requiredTag'] as String,
            ],
      anyTags = _strings(data['requiredAnyTags']),
      excludedTags = _strings(data['excludedTags']),
      ratings = _strings(data['allowedRatings']),
      sources = _strings(data['allowedSources']),
      proof = data['proofBoard'] is CreatorJson;
  final String id, name, endsAt, phase;
  final List<String> requiredTags, anyTags, excludedTags, ratings, sources;
  final bool proof;
  static String _tag(String raw) {
    final tag = raw.trim().toLowerCase();
    return tag == '万圣节' ? 'halloween' : tag;
  }

  bool matches(String source, String rating, List<String> tags) {
    final present = tags.map(_tag).toSet();
    bool has(String tag) => present.contains(_tag(tag));
    return (sources.isEmpty || sources.contains(source)) &&
        (ratings.isEmpty || ratings.contains(rating)) &&
        !excludedTags.any(has) &&
        requiredTags.every(has) &&
        (anyTags.isEmpty || anyTags.any(has));
  }
}

class CreatorOptions {
  CreatorOptions.fromJson(CreatorJson data)
    : activities = creatorRows(
        data['activities'],
      ).map(CreatorCampaign.fromJson).toList(),
      serverTime = data['serverTime'] as int,
      nextChangeAt = data['nextChangeAt'] as int?;
  final List<CreatorCampaign> activities;
  final int serverTime;
  final int? nextChangeAt;
  Duration? get refreshAfter => nextChangeAt == null
      ? null
      : Duration(milliseconds: math.max(nextChangeAt! - serverTime, 1000));
}

class CreatorPage<T> {
  const CreatorPage(this.items, this.page, this.pageCount);
  final List<T> items;
  final int page, pageCount;
}

class CreatorRank {
  CreatorRank._(this.work, this.board, CreatorJson data)
    : rank = data['rank'] as int,
      score = data['score'] as num?,
      rewardRank = data['rewardRank'] as int?,
      reward = data['reward'] as num?,
      awardStatus = creatorText(data['awardStatus']),
      versionConfirmed =
          work.version.isNotEmpty && work.version == data['publicationVersion'];
  final CreatorWork work;
  final String board, awardStatus;
  final bool versionConfirmed;
  final int rank;
  final int? rewardRank;
  final num? score, reward;
}

class CreatorStandings {
  CreatorStandings.fromJson(CreatorJson data, CreatorPortfolio mine, int page)
    : frozen = data['frozenAt'] != null,
      settled = data['settledAt'] != null,
      currentPeriod = creatorText(creatorObject(data['week'])['endsAt']),
      periods = [
        for (final row in creatorRows(data['periods'] ?? []))
          if (DateTime.tryParse(creatorText(row['endsAt'])) != null)
            creatorText(row['endsAt']),
      ],
      legacy = data['legacy'] == true {
    var pages = 1;
    final rows = <CreatorRank>[];
    for (final board in creatorRows(data['boards'])) {
      pages = math.max(pages, board['pageCount'] as int);
      for (final row in creatorRows(board['rows'])) {
        final work = mine.byId[row['id']];
        if (row['unavailable'] == true ||
            work == null ||
            work.status != CreatorStatus.approved) {
          continue;
        }
        if (row['ownerId'] != null && row['ownerId'].toString() != work.owner) {
          continue;
        }
        if (row['publicationVersion'] != null &&
            work.version.isNotEmpty &&
            row['publicationVersion'] != work.version) {
          continue;
        }
        if (row['submittedAt'] != null &&
            work.submittedAt.isNotEmpty &&
            row['submittedAt'] != work.submittedAt) {
          continue;
        }
        rows.add(CreatorRank._(work, creatorText(board['name']), row));
      }
    }
    results = CreatorPage(rows, page, pages);
  }
  final bool frozen, settled, legacy;
  final String currentPeriod;
  final List<String> periods;
  late final CreatorPage<CreatorRank> results;
}

class CreatorWallet {
  CreatorWallet.fromJson(CreatorJson data)
    : balance = creatorObject(data['aff'])['balance'] as num?,
      package = creatorObject(data['aff'])['packageBalance'] as num?,
      affPerPackage =
          creatorObject(data['imagePackage'])['affPerPackage'] as num?,
      packagePrice = creatorObject(data['imagePackage'])['priceUsd'] as num?,
      total = creatorObject(data['aff'])['totalBalance'] as num?,
      upstream = creatorObject(data['newApi'])['balance'] as num?,
      used = creatorObject(data['newApi'])['used'] as num?,
      group = creatorText(creatorObject(data['newApi'])['group']);
  final num? balance,
      package,
      total,
      upstream,
      used,
      affPerPackage,
      packagePrice;
  final String group;
}

class CreatorLedger {
  CreatorLedger.fromJson(CreatorJson data)
    : total = creatorObject(data['sourceTotals'])['creator-reward'] as num?,
      rewards = [
        for (final row in creatorRows(data['transactions']))
          if (row['origin'] == 'creator-reward')
            (
              date: creatorText(row['createdAt']),
              amount: row['amount'] as num,
              description: creatorText(row['description']),
            ),
      ];
  final num? total;
  final List<({String date, num amount, String description})> rewards;
}

class CreatorUsage {
  CreatorUsage.fromJson(CreatorJson data)
    : page = data['page'] as int,
      hasMore = data['hasMore'] == true,
      limited = creatorText(data['notice']).isNotEmpty,
      rows = [
        for (final row in creatorRows(data['items']))
          (
            date: row['created_at'] as num?,
            model: creatorText(row['model_name']),
            payment: creatorText(row['payment_source']),
            charged: row['charged_aff'] as num?,
            status: creatorText(row['status']),
          ),
      ];
  final int page;
  final bool hasMore, limited;
  final List<
    ({num? date, String model, String payment, num? charged, String status})
  >
  rows;
}
