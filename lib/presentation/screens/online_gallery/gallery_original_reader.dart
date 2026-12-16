import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/cache/online_gallery_image_cache_manager.dart';
import '../../../core/utils/decoded_image_size.dart';
import '../../../core/utils/image_file_signature.dart';
import '../../../data/datasources/remote/online_gallery/character_assets_gallery_source_adapter.dart';
import '../../../data/models/online_gallery/gallery_item.dart';
import '../../../data/models/online_gallery/gallery_media_capability.dart';
import '../../../data/models/online_gallery/gallery_source.dart';
import '../../../data/models/online_gallery/lfn_gallery.dart';
import '../../../data/services/online_gallery/lfn_gallery_access.dart';

/// A single action's input, never a cache entry or a reusable download grant.
final class GalleryOriginal {
  GalleryOriginal._(
    this.item,
    this.media,
    this.bytes,
    this._active,
    this._access,
  );

  final GalleryItem item;
  final GalleryMedia media;
  final Uint8List bytes;
  final bool Function() _active;
  final LfnGalleryAccess? _access;

  bool get authorized => _access?.canExport(item) ?? true;
  bool get isCurrent => _active() && authorized;

  // In particular a Vibe dialog can outlive the publication or account.
  Future<void> checkBeforeSave() async {
    if (!isCurrent) throw const GalleryOriginalUnavailable();
    final access = _access;
    if (access == null) return;
    final row = await access.readPublished(item, CancelToken());
    if (!isCurrent ||
        row['rating'] != item.rating ||
        row['hasOriginal'] == false ||
        lfnPublicationVersion(row) !=
            item.rawSourceMetadata['publicationVersion']) {
      throw const GalleryOriginalUnavailable();
    }
  }
}

class GalleryOriginalUnavailable implements Exception {
  const GalleryOriginalUnavailable();
}

/// Shared by the tile and detail actions. Only public media URLs may enter the
/// ordinary gallery cache. In particular, a failed private read has no fallback.
final class GalleryOriginalReader {
  const GalleryOriginalReader({
    required this.loadDetail,
    required this.readCharacterAsset,
    required this.isCurrent,
    this.access,
    this.readPublic = _readPublic,
  });

  final Future<GalleryDetail> Function(GalleryItem) loadDetail;
  final Future<Uint8List> Function(GalleryItem) readCharacterAsset;
  final Future<Uint8List> Function(String) readPublic;
  final bool Function() isCurrent;
  final LfnGalleryAccess? access;

  static Future<Uint8List> _readPublic(String url) async {
    final file = await OnlineGalleryImageCacheManager.instance.getSingleFile(
      url,
      key: onlineGalleryImageCacheKeyForUrl(url),
      headers: onlineGalleryImageHeadersForUrl(url),
    );
    return file.readAsBytes();
  }

  static bool _needsMedia(GalleryItem post) =>
      post.sourceId == GallerySourceId.aiTag &&
      (post.hasPendingCover ||
          post.focusedMediaId != null && post.focusedMediaId != post.cover.id);

  /// Synchronous menu eligibility, not permission to export. LFN summaries
  /// intentionally set hasOriginal=false until an approved detail is loaded.
  static bool canResolve(GalleryItem post, {GalleryMedia? media}) {
    final info = post.rawSourceMetadata;
    if (info['unavailable'] == true || post.sourceWorkId.trim().isEmpty) {
      return false;
    }
    if (media == null && _needsMedia(post)) return true;
    final image = media ?? post.cover;
    if (image.id.trim().isEmpty ||
        GalleryMedia.isPlaceholderId(image.id, post.sourceWorkId) ||
        image.capability.kind != GalleryMediaKind.staticImage) {
      return false;
    }
    switch (post.sourceId) {
      case GallerySourceId.lfn:
        if (info['accessScope'] is! String ||
            image.id != post.cover.id ||
            !(info['status'] == 'approved' ||
                post.rank != null && !info.containsKey('status'))) {
          return false;
        }
        if (info['approvedDetail'] != true) return media == null;
        final version = info['publicationVersion'];
        final mediaVersion = image.metadata['publicationVersion'];
        return info['hasOriginal'] == true &&
            image.metadata['hasOriginal'] == true &&
            version is String &&
            version.isNotEmpty &&
            (mediaVersion == null || mediaVersion == version);
      case GallerySourceId.characterAssets:
        return image.id == post.cover.id &&
            CharacterAssetsGallerySourceAdapter.canDownloadOriginal(post);
      case GallerySourceId.danbooru:
      case GallerySourceId.safebooru:
      case GallerySourceId.gelbooru:
        // Legacy booru covers fill downloadUrl with a sample/thumbnail when
        // file_url is absent. That is fine for viewing but not for importing.
        if ((post.fileUrl ?? '').trim().isEmpty &&
            (image.downloadUrl == post.largeFileUrl ||
                image.downloadUrl == post.sampleUrl ||
                image.downloadUrl == post.previewFileUrl)) {
          return false;
        }
      case GallerySourceId.quickTagCloud:
      case GallerySourceId.aiTag:
        break;
    }
    final uri = Uri.tryParse(image.downloadUrl.trim());
    return image.metadata['hasOriginal'] != false &&
        uri != null &&
        (uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.path.startsWith('/api/gallery/');
  }

  Future<GalleryOriginal> read(GalleryItem post, {GalleryMedia? media}) async {
    if (!isCurrent() || !canResolve(post, media: media)) {
      throw const GalleryOriginalUnavailable();
    }
    if (post.sourceId == GallerySourceId.lfn) return _readLfn(post, media);
    var image = media ?? post.cover;
    if (media == null && _needsMedia(post)) {
      final detail = await loadDetail(post);
      final focus = post.focusedMediaId;
      final resolved = focus == null
          ? detail.media.firstOrNull
          : detail.media.where((entry) => entry.id == focus).firstOrNull;
      if (!isCurrent() ||
          detail.item.stableKey != post.stableKey ||
          resolved == null ||
          !canResolve(detail.item, media: resolved)) {
        throw const GalleryOriginalUnavailable();
      }
      image = resolved;
    }
    final bytes = post.sourceId == GallerySourceId.characterAssets
        ? await readCharacterAsset(post)
        : await readPublic(image.downloadUrl.trim());
    return _original(post, image, bytes);
  }

  Future<GalleryOriginal> _readLfn(
    GalleryItem post,
    GalleryMedia? media,
  ) async {
    final grant = access;
    if (grant == null || grant.session == null || !grant.allows(post)) {
      throw const GalleryOriginalUnavailable();
    }
    var item = post;
    var image = media ?? post.cover;
    if (post.rawSourceMetadata['approvedDetail'] != true) {
      final detail = await loadDetail(post);
      final version = post.rawSourceMetadata['publicationVersion'];
      if (!isCurrent() ||
          !grant.allows(post) ||
          detail.item.stableKey != post.stableKey ||
          detail.item.rating != post.rating ||
          (version != null &&
              version != '' &&
              detail.item.rawSourceMetadata['publicationVersion'] != version) ||
          detail.media.length != 1) {
        throw const GalleryOriginalUnavailable();
      }
      item = detail.item;
      image = detail.media.single;
    }
    bool active() => isCurrent() && grant.canExport(item);
    if (!active() || !canResolve(item, media: image)) {
      throw const GalleryOriginalUnavailable();
    }
    final bytes = await grant.readImage(
      item,
      CancelToken(),
      large: true,
      outputCurrent: active,
    );
    return _original(item, image, bytes, grant);
  }

  GalleryOriginal _original(
    GalleryItem item,
    GalleryMedia image,
    Uint8List bytes, [
    LfnGalleryAccess? grant,
  ]) {
    final original = GalleryOriginal._(item, image, bytes, isCurrent, grant);
    final extension = detectImageExtensionFromHeader(bytes);
    if (!original.isCurrent ||
        extension == null ||
        extension == '.gif' ||
        (item.sourceId == GallerySourceId.characterAssets &&
            extension != '.png') ||
        DecodedImageSize.readDeclaredSize(bytes) == null) {
      throw const GalleryOriginalUnavailable();
    }
    return original;
  }
}
