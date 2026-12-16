import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute;

import '../utils/decoded_image_size.dart';

/// The catalog is public data, not a general-purpose URL resolver. Restrict
/// every transport (including cached favorites and federated parts) to the
/// published repositories. In particular, never forward credentials or follow
/// redirects to an arbitrary host supplied in the catalog.
abstract final class CharacterAssetTransport {
  static const catalogLimit = 24 * 1024 * 1024;
  static const originalLimit = 40 * 1024 * 1024;
  static const thumbnailLimit = 3 * 1024 * 1024;
  static final _unsafePath = RegExp(r'[\x00-\x1f\x7f\\/]|%[0-9a-fA-F]{2}');
  static final _giteeRepo = RegExp(r'^novelai-ref-[a-z0-9-]+$');
  static final _revision = RegExp(r'^(main|[0-9a-f]{40})$');

  static bool trusted(String url, {bool catalog = false}) {
    if (url.length > 2048 || url.contains('\\') || url.contains('@')) {
      return false;
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return false;
    }
    try {
      final path = uri.pathSegments;
      if (path.any((s) => s.isEmpty || s.contains(_unsafePath))) return false;
      if (uri.host == '2786886095.github.io') {
        return catalog &&
            path.length >= 3 &&
            path[0] == 'novelai-image-desktop' &&
            path[1] == 'reference-catalog';
      }
      if (uri.host == 'gitee.com') {
        return !catalog &&
            path.length >= 6 &&
            path[0] == 'langbai666' &&
            _giteeRepo.hasMatch(path[1]) &&
            path[2] == 'raw' &&
            path[3] == 'main' &&
            _mediaFolder(path[4]);
      }
      final media = uri.host == 'media.githubusercontent.com';
      if (!media && uri.host != 'raw.githubusercontent.com') return false;
      if (media && (path.isEmpty || path.first != 'media')) return false;
      final i = media ? 1 : 0;
      if (path.length < i + 5 ||
          path[i] != '2786886095' ||
          !_revision.hasMatch(path[i + 2])) {
        return false;
      }
      final repo = path[i + 1];
      final folder = path[i + 3];
      if (catalog) {
        return (repo == 'novelai-reference-assets' && folder == 'catalog') ||
            (repo == 'novelai-image-desktop' && folder == 'reference-catalog');
      }
      return repo == 'novelai-reference-assets' && _mediaFolder(folder);
    } on FormatException {
      return false;
    }
  }

  static bool _mediaFolder(String name) =>
      name == 'assets' || name == 'thumbnails';

  static Future<Uint8List> read(
    Dio dio,
    String url, {
    required int limit,
    bool catalog = false,
    CancelToken? cancelToken,
  }) async {
    checkCancelled(cancelToken);
    if (!trusted(url, catalog: catalog) || limit <= 0) {
      throw const FormatException('Invalid character asset request');
    }
    final response = await dio.get<ResponseBody>(
      url,
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: false,
        receiveDataWhenStatusError: false,
        validateStatus: (status) => status == 200,
        receiveTimeout: const Duration(seconds: 25),
      ),
    );
    final body = response.data;
    if (body == null) throw const FormatException('Missing asset body');
    final type = response.headers
        .value(Headers.contentTypeHeader)
        ?.split(';')
        .first
        .trim()
        .toLowerCase();
    final validType =
        type == null ||
        type == 'application/octet-stream' ||
        (catalog
            ? type == 'application/json' ||
                  type == 'text/plain' ||
                  type.endsWith('+json')
            : const {'image/png', 'image/webp', 'image/jpeg'}.contains(type));
    final size = int.tryParse(
      response.headers.value(Headers.contentLengthHeader) ?? '',
    );
    if (!validType || (size != null && size > limit)) {
      await body.stream.listen(null).cancel();
      throw const FormatException('Unexpected asset response headers');
    }
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in body.stream) {
      checkCancelled(cancelToken);
      if (buffer.length + chunk.length > limit) {
        throw const FormatException('Character asset exceeds byte limit');
      }
      buffer.add(chunk);
    }
    checkCancelled(cancelToken);
    if (buffer.isEmpty) throw const FormatException('Empty asset body');
    return buffer.takeBytes();
  }

  static void checkCancelled(CancelToken? token) {
    final error = token?.cancelError;
    if (error != null) throw error;
  }
}

/// A validated request descriptor, shared by the image cache and the explicit
/// original-image download path. It never retains downloaded image bytes.
class CharacterAssetImage {
  CharacterAssetImage._(this.urls, this.bytes, this.size, this.checksum);

  final List<String> urls;
  final int? bytes;
  final (int, int)? size;
  final String? checksum;
  bool get isThumbnail => size == null;

  static bool validSize(int width, int height) =>
      width > 0 &&
      height > 0 &&
      width <= 16384 &&
      height <= 16384 &&
      width * height <= 40000000;

  static final _digest = RegExp(r'^[0-9a-fA-F]{64}$');

  static CharacterAssetImage? parse({
    required Iterable<Object?> candidates,
    required bool thumbnail,
    int? bytes,
    int width = 0,
    int height = 0,
    Object? sha256,
  }) {
    if (!thumbnail && (bytes == null || !validSize(width, height))) return null;
    final limit = thumbnail
        ? CharacterAssetTransport.thumbnailLimit
        : CharacterAssetTransport.originalLimit;
    if (bytes != null && (bytes <= 0 || bytes > limit)) return null;
    if (sha256 != null && (sha256 is! String || !_digest.hasMatch(sha256))) {
      return null;
    }
    final urls = <String>{};
    for (final url in candidates.whereType<String>().take(16)) {
      if (CharacterAssetTransport.trusted(url)) {
        urls.add(Uri.parse(url).toString());
      }
      if (urls.length == 4) break;
    }
    if (urls.isEmpty) return null;
    return CharacterAssetImage._(
      List.unmodifiable(urls),
      bytes,
      thumbnail ? null : (width, height),
      (sha256 as String?)?.toLowerCase(),
    );
  }

  Future<Uint8List> download(Dio dio, {CancelToken? cancelToken}) async {
    for (final url in urls) {
      CharacterAssetTransport.checkCancelled(cancelToken);
      try {
        final data = await CharacterAssetTransport.read(
          dio,
          url,
          limit: bytes ?? CharacterAssetTransport.thumbnailLimit,
          cancelToken: cancelToken,
        );
        final actual = DecodedImageSize.readHeader(data);
        if ((bytes != null && bytes != data.length) ||
            actual == null ||
            !validSize(actual.$1, actual.$2) ||
            (size != null && actual != size) ||
            (isThumbnail && actual.$1 * actual.$2 > 8000000)) {
          throw const FormatException('Invalid image dimensions or size');
        }
        if (checksum != null && await compute(_hash, data) != checksum) {
          throw const FormatException('Invalid character image SHA-256');
        }
        CharacterAssetTransport.checkCancelled(cancelToken);
        return data;
      } on Exception catch (error) {
        if (error is DioException && CancelToken.isCancel(error)) rethrow;
        CharacterAssetTransport.checkCancelled(cancelToken);
        if (url == urls.last) rethrow;
      }
    }
    throw const FormatException('Missing character image');
  }

  static String _hash(Uint8List data) => sha256.convert(data).toString();

  // CachedNetworkImage only passes a URL to FileService. Retain descriptors
  // for requested pages, not whole catalog rows or binary responses.
  static final _requests = <String, CharacterAssetImage>{};

  void register() {
    _requests.remove(urls.first);
    _requests[urls.first] = this;
    if (_requests.length > 30000) _requests.remove(_requests.keys.first);
  }

  static CharacterAssetImage? forUrl(String url) => _requests[url];

  String get cacheKey =>
      'character-assets-v1:${urls.first}:${checksum ?? bytes ?? ''}';
}
