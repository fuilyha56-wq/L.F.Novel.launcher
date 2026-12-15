import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import '../../data/datasources/remote/online_gallery/lfn_activity_api.dart';
import '../../data/datasources/remote/online_gallery/lfn_gallery_source_adapter.dart';
import '../../data/models/online_gallery/gallery_item.dart';
import '../../data/models/online_gallery/gallery_source.dart';
import '../../data/models/online_gallery/lfn_gallery.dart';
import '../../data/services/lfn/lfn_client.dart';
import '../../data/services/online_gallery/lfn_gallery_access.dart';
import 'online_gallery_state.dart';

/// Owns event discovery, first page and the foreground change indicator.
/// Appending and page jumps stay in the shared pagination service.
class OnlineGalleryLfnActivityService {
  OnlineGalleryLfnActivityService({
    required this.read,
    required this.reduce,
    required this.access,
    required this.paused,
    required this.cancelPage,
    required this.loadNormal,
    required this.prepareFilter,
    required this.filter,
  });
  final OnlineGalleryState Function() read;
  final void Function(OnlineGalleryState) reduce;
  final LfnGalleryAccess Function() access;
  final bool Function() paused;
  final void Function() cancelPage;
  final Future<void> Function() loadNormal;
  final Future<void> Function() prepareFilter;
  final List<GalleryItem> Function(List<GalleryItem>) filter;
  CancelToken? _flight;
  Timer? _timer;
  String? _watchKey;
  String? _signature;

  void cancel() {
    _flight?.cancel();
    _flight = null;
    _timer?.cancel();
    _timer = null;
    _watchKey = null;
  }

  void onState(OnlineGalleryState state) {
    final header = state.activeLfnActivity;
    if (state.lfnActivity == null) _signature = null;
    final key = !paused() && header?.live == true && !state.lfnActivityChanged
        ? state.currentCacheKey
        : null;
    if (key == _watchKey) return;
    _timer?.cancel();
    _watchKey = key;
    if (key == null) return;
    _timer = Timer.periodic(const Duration(seconds: 30), (_) {
      final current = read();
      if (!paused() &&
          _flight == null &&
          !current.isLoading &&
          !current.isLoadingMore &&
          current.currentCacheKey == key) {
        unawaited(open(probe: true));
      }
    });
  }

  Future<void> close({bool noEvents = false}) async {
    if (read().activeSourceId != GallerySourceId.lfn ||
        read().viewMode != GalleryViewMode.search) {
      return;
    }
    cancelPage();
    final next = read().copyWith(
      clearLfnActivity: true,
      clearError: true,
      isLoading: false,
      isLoadingMore: false,
      notice: noEvents ? OnlineGalleryNotice.lfnNoActivities : null,
    );
    reduce(next);
    if (next.currentCache.posts.isEmpty && next.currentCache.hasMore) {
      await loadNormal();
    }
  }

  Future<void> open({
    String? campaignId,
    String? period,
    String? boardId,
    bool probe = false,
    bool rediscover = false,
  }) async {
    if (paused() ||
        read().activeSourceId != GallerySourceId.lfn ||
        read().viewMode != GalleryViewMode.search) {
      return;
    }
    final current = read().activeLfnActivity;
    if (probe && (current == null || _flight != null)) return;
    if (!probe) cancelPage();
    final token = _flight = CancelToken();
    final a = access();
    final expected = a.scope;
    final key = read().currentCacheKey;
    bool valid() =>
        _flight == token &&
        !token.isCancelled &&
        !paused() &&
        a.isCurrent &&
        a.scope == expected &&
        read().currentCacheKey == key;
    final api = LfnActivityApi(a);
    if (!probe) reduce(read().copyWith(isLoading: true, clearError: true));
    try {
      await prepareFilter();
      if (!valid()) return;
      await a.refreshPolicy(token);
      if (!valid()) return;
      final campaigns =
          current == null || rediscover || probe || read().lfnActivityChanged
          ? await api.list(token)
          : current.campaigns;
      if (!valid()) return;
      final active = campaigns.where((c) => c.active);
      final selected =
          active
              .where((c) => c.id == (campaignId ?? current?.campaign.id))
              .firstOrNull ??
          active.firstOrNull;
      if (selected == null) {
        if (probe) {
          reduce(read().copyWith(lfnActivityChanged: true));
        } else {
          await close(noEvents: true);
        }
        return;
      }
      final reset = rediscover || current?.campaign.id != selected.id;
      final data = await api.fetch(
        campaigns,
        selected,
        token: token,
        period: reset ? '' : period ?? current?.period ?? '',
        boardId: reset ? '' : boardId ?? current?.boardId ?? '',
      );
      if (!valid()) return;
      final page = LfnGallerySourceAdapter(() => a).boardPage(a, data.board, 1);
      _accept(data.header, page, probe);
    } on LfnException catch (e) {
      if (!valid()) return;
      if (e.status == 404 && probe) {
        reduce(read().copyWith(lfnActivityChanged: true));
      } else if (e.status == 404 && !rediscover) {
        await open(rediscover: true);
      } else if (!probe) {
        reduce(
          read().copyWith(
            isLoading: false,
            errorCode: e.status == 429
                ? OnlineGalleryErrorCode.rateLimited
                : OnlineGalleryErrorCode.network,
          ),
        );
      }
    } catch (_) {
      if (valid() && !probe) {
        reduce(
          read().copyWith(
            isLoading: false,
            errorCode: OnlineGalleryErrorCode.malformedResponse,
          ),
        );
      }
    } finally {
      if (_flight == token) _flight = null;
    }
  }

  void _accept(LfnActivity header, GalleryPage page, bool probe) {
    final items = filter(page.items);
    final signature = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              header.key,
              header.frozen,
              header.settled,
              header.live,
              header.periods,
              header.scoring,
              header.minimumScore,
              header.rewards,
              page.total,
              for (final item in items)
                [item.sourceWorkId, item.rating, item.rawSourceMetadata],
            ]),
          ),
        )
        .toString();
    if (probe) {
      if (_signature != signature) {
        reduce(read().copyWith(lfnActivityChanged: true));
      }
      return;
    }
    _signature = signature;
    final next = read().copyWith(
      lfnActivity: header,
      lfnActivityChanged: false,
      isLoading: false,
      clearError: true,
    );
    final previous = next.currentCache;
    final cache = ModeCache(
      posts: items,
      page: 1,
      total: page.total,
      hasMore: page.hasMore,
      nextCursor: page.nextCursor,
      scrollOffset: previous.scrollOffset,
      anchorStableKey: previous.anchorStableKey,
      anchorLocalOffset: previous.anchorLocalOffset,
      lastRawPageIdentity: page.rawPageIdentity,
      pageBoundaries: [
        GalleryPageBoundary(
          page: 1,
          cursor: '1',
          startIndex: 0,
          endIndex: items.length,
          rawItemCount: page.rawItemCount,
          nextCursor: page.nextCursor,
        ),
      ],
    );
    reduce(next.updateCurrentCache(cache));
  }
}
