import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/constants/storage_keys.dart';
import '../../../core/storage/local_storage_service.dart';
import '../../models/online_gallery/gallery_item.dart';
import '../../models/online_gallery/gallery_source.dart';
import '../../models/online_gallery/lfn_gallery.dart';
import '../lfn/artifacts/lfn_artifacts.dart';
import '../lfn/lfn_client.dart';

/// One lifetime per active gallery source and identity. Nothing here is a disk
/// cache: the last visible consumer releases the transfer and its result.
class LfnGalleryAccess {
  LfnGalleryAccess({
    this.session,
    LfnClient? guest,
    LocalStorageService? storage,
  }) : _storage = storage,
       client = session?.client ?? guest ?? LfnClient(LfnClient.defaultOrigin) {
    final saved = storage?.getSetting<Object>(_ratingKey);
    if (saved is String) {
      final values = saved.split(',').toSet();
      if (values.every(LfnGalleryPolicy.levels.contains) &&
          (session != null || !values.any(const {'r18', 'r18g'}.contains))) {
        _policy = LfnGalleryPolicy(ratings: Set.unmodifiable(values));
      }
    }
  }

  final LocalStorageService? _storage;
  String get _ratingKey =>
      '${StorageKeys.lfnGalleryRatingsPrefix}$favoriteScope';
  static const _preference = '/api/gallery/preference';
  CancelToken? _saving;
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
  // Suggestions belong to one server policy and identity, never to disk.
  String? _suggestionScope;
  List<String> _suggestions = const [];
  List<String> get tagSuggestions =>
      isCurrent && _suggestionScope == scope ? _suggestions : const [];
  void updateTagSuggestions(Object? tags) {
    if (tags is! List || !isCurrent) return;
    _suggestionScope = scope;
    _suggestions = List.unmodifiable(
      tags
          .whereType<String>()
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty && e.length <= 120)
          .take(200)
          .toSet(),
    );
  }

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

  /// Only a user action can enable a site group. Deselecting a level is
  /// local, so it never disables a sibling rating or changes other devices.
  Future<void> applyRatings(
    Set<String> next, {
    bool adultConfirmed = false,
    bool enableR17 = false,
  }) async {
    final expected = scope;
    check(expected);
    if (_saving != null) throw const LfnException('gallery_preference_busy');
    final requested = Set<String>.unmodifiable(next);
    var selected = policy.select(requested);
    final openRestricted = policy.needsRestricted(
      requested,
      enableR17: enableR17,
    );
    final openGore = requested.contains('r18g') && !policy.gore;
    final token = CancelToken();
    _saving = token;
    try {
      if (openRestricted || openGore) {
        if (session == null) {
          throw const LfnException('unauthenticated', status: 401);
        }
        if (!adultConfirmed) {
          throw const LfnException('gallery_adult_required', status: 403);
        }
        final response = await client.post(
          _preference,
          data: <String, dynamic>{
            if (openRestricted) 'showRestricted': true,
            if (openGore) 'showR18G': true,
            'adultConfirmed': adultConfirmed,
          },
          cancelToken: token,
        );
        check(expected, token);
        selected = selected.withServer(response);
        if ((openRestricted && !selected.restricted) ||
            (openGore && !selected.gore) ||
            !selected.ratings.containsAll(requested)) {
          updateServerPolicy(response);
          throw const LfnException(
            'gallery_restricted_unavailable',
            status: 403,
          );
        }
      }
      if (identical(selected, _policy)) return;
      await _storage?.setSetting(
        _ratingKey,
        LfnGalleryPolicy.levels.where(requested.contains).join(','),
      );
      check(expected, token);
      _applyPolicy(selected);
    } finally {
      _saving = null;
    }
  }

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
    final value = await client.get(_preference, cancelToken: token);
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
      (!large || item.rawSourceMetadata['approvedDetail'] == true);

  bool canExport(GalleryItem item) =>
      _canPreview(item, true) && item.rawSourceMetadata['hasOriginal'] == true;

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
    final locked = item.rawSourceMetadata['parametersLocked'] == true;
    final key = '${item.detailStableKey}:$large:$locked';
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
    final expectedLocked = item.rawSourceMetadata['parametersLocked'];
    _imageTokens.add(token);
    try {
      // The image endpoint treats v as a cache buster, not a version check.
      // Recheck the public revision on explicit originals, never per card.
      var locked = expectedLocked == true;
      if (large) {
        final row = await readPublished(item, token);
        final rowLocked = row['parametersLocked'] == true;
        if (!current() ||
            row['rating'] != item.rating ||
            row['hasOriginal'] == false ||
            lfnPublicationVersion(row) != version ||
            (expectedLocked is bool && rowLocked != expectedLocked)) {
          throw const LfnException('unavailable');
        }
        locked = rowLocked;
      }
      final data = await client.bytes(
        '${path(item.sourceWorkId)}/image',
        query: {
          'variant': large ? 'download' : 'thumbnail',
          if (version != null && version != '') 'v': version,
          if (large && locked) 'locked': '1',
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
    _saving?.cancel();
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
