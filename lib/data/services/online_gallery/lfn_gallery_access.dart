import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../models/online_gallery/gallery_item.dart';
import '../../models/online_gallery/gallery_source.dart';
import '../../models/online_gallery/lfn_gallery.dart';
import '../lfn/artifacts/lfn_artifacts.dart';
import '../lfn/lfn_client.dart';

/// One lifetime per active gallery source and identity. Nothing here is a disk
/// cache: the last visible consumer releases the transfer and its result.
class LfnGalleryAccess {
  LfnGalleryAccess({this.session, LfnClient? guest})
    : client = session?.client ?? guest ?? LfnClient(LfnClient.defaultOrigin);

  final LfnSession? session;
  final LfnClient client;
  static int _serial = 0;
  final int _instance = ++_serial;
  late final String favoriteScope = lfnFavoriteScope(
    client.origin,
    session?.ownerId,
  );
  bool _disposed = false;
  LfnGalleryPolicy _policy = const LfnGalleryPolicy();
  LfnGalleryPolicy get policy => _policy;
  void Function()? onPolicyChanged;
  String get scope =>
      '$favoriteScope:${session?.epoch ?? 0}:$_instance:${policy.revision}';
  bool get isCurrent => !_disposed && (session?.isCurrent ?? true);

  void check(String expected, [CancelToken? token]) {
    session?.checkCurrent();
    if (!isCurrent || scope != expected || token?.isCancelled == true) {
      throw const LfnException('session_changed');
    }
  }

  bool ownsReference(GalleryItem item) =>
      item.sourceId == GallerySourceId.lfn &&
      item.rawSourceMetadata['favoriteScope'] == favoriteScope;

  bool allows(GalleryItem item) {
    final info = item.rawSourceMetadata;
    return isCurrent &&
        ownsReference(item) &&
        info['origin'] == client.origin &&
        info['accessScope'] == scope &&
        info['unavailable'] != true &&
        (info['status'] == 'approved' ||
            item.rank != null && !info.containsKey('status')) &&
        policy.allows(item.rating ?? '');
  }

  void updateServerPolicy(LfnJson value) =>
      _applyPolicy(policy.withServer(session == null ? const {} : value));

  void toggleRating(String rating) => _applyPolicy(policy.toggle(rating));

  void _applyPolicy(LfnGalleryPolicy next) {
    if (!isCurrent || identical(next, _policy)) return;
    _policy = next;
    cancelImages();
    onPolicyChanged?.call();
  }

  Future<void> refreshPolicy(CancelToken token) async {
    final expected = scope;
    check(expected, token);
    final value = await client.get(
      '/api/gallery/preference',
      cancelToken: token,
    );
    check(expected, token);
    updateServerPolicy(value);
  }

  /// The server also returns the owner's unpublished submissions. A successful
  /// response alone is not permission to display one in the public gallery.
  Future<LfnJson> readPublished(GalleryItem item, CancelToken token) async {
    final expected = scope;
    check(expected, token);
    if (!ownsReference(item)) {
      throw const LfnException('unavailable', status: 404);
    }
    final data = await client.get(path(item.sourceWorkId), cancelToken: token);
    check(expected, token);
    final row = data['item'] as LfnJson;
    if (row['id'] != item.sourceWorkId ||
        row['status'] != 'approved' ||
        row['unavailable'] == true ||
        !policy.allows(row['rating'] as String? ?? '')) {
      throw const LfnException('unavailable', status: 404);
    }
    return row;
  }

  bool _canPreview(GalleryItem item, bool large) =>
      allows(item) &&
      (large
          ? item.rawSourceMetadata['approvedDetail'] == true
          : !LfnGalleryPolicy.masked(item.rating));

  bool canExport(GalleryItem item) =>
      _canPreview(item, true) &&
      item.rawSourceMetadata['hasOriginal'] == true &&
      !LfnGalleryPolicy.masked(item.rating);

  static String path(String id) {
    if (id.trim().isEmpty || id == '.' || id == '..') {
      throw const LfnException('invalid_id');
    }
    return '/api/gallery/${Uri.encodeComponent(id)}';
  }

  final _inUse = <String, _Transfer>{};
  final _pending = Queue<_Transfer>();
  final _imageTokens = <CancelToken>{};
  int _active = 0;

  LfnPreviewLease acquire(GalleryItem item, {required bool large}) {
    if (!_canPreview(item, large)) {
      throw const LfnException('unavailable');
    }
    final key = '${item.detailStableKey}:$large';
    final transfer = _inUse.putIfAbsent(key, () {
      final request = _Transfer(item, large);
      if (large) {
        _pending.addFirst(request);
      } else {
        _pending.addLast(request);
      }
      return request;
    });
    transfer.users++;
    _pump();
    return LfnPreviewLease(transfer.result.future, () {
      if (--transfer.users > 0) return;
      if (_inUse[key] == transfer) _inUse.remove(key);
      _pending.remove(transfer);
      transfer.cancel();
    });
  }

  void _pump() {
    while (_active < 4 && _pending.isNotEmpty) {
      final request = _pending.removeFirst();
      _active++;
      unawaited(_load(request));
    }
  }

  Future<void> _load(_Transfer request) async {
    try {
      final bytes = await readImage(
        request.item,
        request.token,
        large: request.large,
      );
      if (!request.result.isCompleted &&
          _canPreview(request.item, request.large)) {
        request.result.complete(bytes);
      }
    } catch (_) {
      if (!request.result.isCompleted) {
        request.result.completeError(const LfnException('image_unavailable'));
      }
    } finally {
      if (!request.result.isCompleted) request.cancel();
      _active--;
      _pump();
    }
  }

  Future<Uint8List> readImage(
    GalleryItem item,
    CancelToken token, {
    required bool large,
    bool Function()? outputCurrent,
    bool guestExport = false,
  }) async {
    bool current() =>
        !token.isCancelled &&
        _canPreview(item, large) &&
        (!guestExport || session == null && outputCurrent != null) &&
        (outputCurrent == null || large && canExport(item) && outputCurrent());
    if (!current()) throw const LfnException('unavailable');
    final version = item.rawSourceMetadata['publicationVersion'];
    _imageTokens.add(token);
    try {
      // The image endpoint treats v as a cache buster, not a version check.
      // Recheck the public revision on explicit originals, never per card.
      if (large) {
        final row = await readPublished(item, token);
        if (!current() ||
            row['rating'] != item.rating ||
            row['hasOriginal'] == false ||
            lfnPublicationVersion(row) != version) {
          throw const LfnException('unavailable');
        }
      }
      final data = await client.bytes(
        '${path(item.sourceWorkId)}/image',
        query: {
          if (!large) 'variant': 'thumbnail',
          if (version != null && version != '') 'v': version,
        },
        cancelToken: token,
      );
      if (!current() ||
          data.isEmpty ||
          data.length > (large ? 25 : 5) * 1024 * 1024) {
        throw const LfnException('image_unavailable');
      }
      if (!large) return data;
      final verified = await LfnArtifacts.verifyPublicOriginal(
        client,
        data,
        isCurrent: guestExport ? current : null,
      );
      if (!current()) throw const LfnException('image_unavailable');
      return verified;
    } finally {
      _imageTokens.remove(token);
    }
  }

  void cancelImages() {
    for (final token in _imageTokens) {
      token.cancel();
    }
    _imageTokens.clear();
    for (final transfer in _inUse.values) {
      transfer.cancel();
    }
    _inUse.clear();
    _pending.clear();
  }

  void dispose() {
    _disposed = true;
    onPolicyChanged = null;
    cancelImages();
    if (session == null) client.close();
  }
}

class LfnPreviewLease {
  LfnPreviewLease(this.bytes, this._release);
  final Future<Uint8List> bytes;
  void Function()? _release;
  void release() {
    _release?.call();
    _release = null;
  }
}

class _Transfer {
  _Transfer(this.item, this.large);
  final GalleryItem item;
  final bool large;
  final token = CancelToken();
  final result = Completer<Uint8List>();
  int users = 0;
  void cancel() {
    token.cancel();
    if (!result.isCompleted) {
      result.completeError(const LfnException('cancelled'));
    }
  }
}
