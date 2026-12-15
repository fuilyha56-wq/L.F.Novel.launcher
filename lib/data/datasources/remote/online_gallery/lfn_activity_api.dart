import 'package:dio/dio.dart';

import '../../../models/online_gallery/lfn_gallery.dart';
import '../../../services/lfn/lfn_client.dart';
import '../../../services/online_gallery/lfn_gallery_access.dart';

/// Uses server phase, period and rank verbatim; no device-clock ranking.
class LfnActivityApi {
  LfnActivityApi(this.access);
  final LfnGalleryAccess access;

  Future<List<LfnCampaign>> list(CancelToken token) async {
    final expected = access.scope;
    final campaigns = <String, LfnCampaign>{};
    for (int page = 1; page <= 6; page++) {
      access.check(expected, token);
      final result = await access.client.get(
        '/api/activities',
        query: {'page': page},
        cancelToken: token,
      );
      access.check(expected, token);
      if (result['page'] != page) break;
      final rows = (result['items'] as List).cast<LfnJson>();
      for (final row in rows) {
        final id = row['id'] as String;
        if (id == '.' || id == '..' || id.isEmpty) continue;
        campaigns[id] = LfnCampaign(
          id,
          row['name'] as String,
          row['phase'] as String,
        );
      }
      if (rows.isEmpty || page >= (result['pageCount'] as int)) break;
    }
    return List.unmodifiable(campaigns.values);
  }

  Future<({LfnActivity header, LfnJson board})> fetch(
    List<LfnCampaign> campaigns,
    LfnCampaign selected, {
    required CancelToken token,
    int page = 1,
    String period = '',
    String boardId = '',
  }) async {
    final expected = access.scope;
    if (!selected.active ||
        selected.id.isEmpty ||
        selected.id == '.' ||
        selected.id == '..') {
      throw const FormatException();
    }
    final data = await access.client.get(
      '/api/activities/${Uri.encodeComponent(selected.id)}',
      query: {'page': page, if (period.isNotEmpty) 'period': period},
      cancelToken: token,
    );
    access.check(expected, token);
    final campaign = data['campaign'] as LfnJson;
    if (campaign['id'] != selected.id) throw const FormatException();
    if (campaign['enabled'] == false || data['closed'] == true) {
      throw const LfnException('activity_ended', status: 404);
    }
    final boards = (data['boards'] as List).cast<LfnJson>();
    final board =
        boards.where((b) => b['id'] == boardId).firstOrNull ??
        boards.firstOrNull ??
        <String, dynamic>{
          'id': '',
          'rows': const [],
          'page': 1,
          'total': 0,
          'pageCount': 0,
        };
    final ranking = data['ranking'] as LfnJson;
    final legacy = data['legacy'] == true;
    final periods = (data['periods'] as List? ?? const []).cast<LfnJson>();
    final end = (data['week'] as LfnJson?)?['endsAt'] as String? ?? '';
    final active =
        end.isEmpty ||
        periods.any((p) => p['endsAt'] == end && p['status'] == '进行中');
    final frozen = data['frozenAt'] as String? ?? '';
    final settled = data['settledAt'] as String? ?? '';
    final scoring = ranking['scoring'] as LfnJson? ?? const {};
    final header = LfnActivity(
      campaigns: campaigns,
      campaign: selected,
      period: end,
      boardId: board['id'] as String,
      periods: {
        for (final p in periods)
          p['endsAt'] as String: '${p['label']} · ${p['status']}',
      },
      boards: {for (final b in boards) b['id'] as String: b['name'] as String},
      rewards: (board['rewards'] as List? ?? const [])
          .whereType<num>()
          .toList(),
      cutoff: end.isNotEmpty ? end : campaign['endsAt'] as String? ?? '',
      frozen: frozen,
      settled: settled,
      live:
          active &&
          frozen.isEmpty &&
          settled.isEmpty &&
          data['closed'] != true &&
          boards.isNotEmpty,
      legacyMetric: legacy ? _legacyMetric(campaign) : '',
      minimumScore: legacy
          ? (campaign['minWeeklyMetric'] ?? campaign['minWeeklyLikes'] ?? 1)
                as num
          : ranking['minimumScore'] as num? ?? 0,
      scoring: legacy
          ? const {}
          : {
              for (final key in ['likes', 'imports'])
                if (scoring[key] is num) key: scoring[key] as num,
            },
    );
    return (header: header, board: board);
  }

  String _legacyMetric(LfnJson campaign) => switch (campaign['weeklyMetric']) {
    'downloads' => 'downloads',
    'uses' => 'uses',
    _ => 'likes',
  };
}
