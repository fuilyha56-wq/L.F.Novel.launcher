import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute;

import '../../../../core/cache/online_gallery_character_assets.dart';
import '../../../models/online_gallery/character_assets_catalog.dart';
import '../../../models/online_gallery/gallery_source.dart';
import 'gallery_source_adapter.dart';

/// A single in-memory projection. No raw catalog or image blob is persisted
/// with gallery settings. Concurrent toolbar and grid requests share the load.
class CharacterAssetsCatalogLoader {
  CharacterAssetsCatalogLoader(this._dio);

  static const endpoints = [
    'https://2786886095.github.io/novelai-image-desktop/reference-catalog/index.json',
    'https://raw.githubusercontent.com/2786886095/novelai-reference-assets/main/catalog/index.json',
  ];
  static const _lifetime = Duration(hours: 6);
  final Dio _dio;
  CharacterAssetsCatalog? _catalog;
  DateTime? _expiresAt;
  Future<CharacterAssetsCatalog>? _loading;
  CancelToken? _transfer;
  int _readers = 0;

  CharacterAssetsCatalog? get current => _catalog;

  void invalidate() {
    _transfer?.cancel();
    _transfer = null;
    _loading = null;
    _readers = 0;
    _catalog = null;
    _expiresAt = null;
  }

  Future<CharacterAssetsCatalog> load({
    bool forceRefresh = false,
    CancelToken? cancelToken,
  }) async {
    CharacterAssetTransport.checkCancelled(cancelToken);
    final cached = _catalog;
    if (!forceRefresh &&
        cached != null &&
        DateTime.now().isBefore(_expiresAt!)) {
      return cached;
    }
    final transfer = _transfer ??= CancelToken();
    final loading = _loading ??= _load(transfer).whenComplete(() {
      if (identical(_transfer, transfer)) {
        _loading = null;
        _transfer = null;
        _readers = 0;
      }
    });
    _readers++;
    try {
      if (cancelToken == null) return await loading;
      return await Future.any([
        loading,
        cancelToken.whenCancel.then<CharacterAssetsCatalog>(
          (error) => throw error,
        ),
      ]);
    } finally {
      if (identical(_transfer, transfer) && --_readers == 0) {
        _transfer = null;
        _loading = null;
        transfer.cancel();
      }
    }
  }

  Future<CharacterAssetsCatalog> _load(CancelToken token) async {
    Object? cause;
    for (final url in endpoints) {
      try {
        final catalog = await _readIndex(url, token);
        CharacterAssetTransport.checkCancelled(token);
        _catalog = catalog;
        _expiresAt = DateTime.now().add(_lifetime);
        return catalog;
      } on Exception catch (error) {
        if (error is DioException && CancelToken.isCancel(error)) rethrow;
        CharacterAssetTransport.checkCancelled(token);
        cause = error;
      }
    }
    if (cause is DioException) {
      throw mapGalleryDioException(cause, GallerySourceId.characterAssets);
    }
    throw GallerySourceException(
      GallerySourceErrorCode.malformedResponse,
      source: GallerySourceId.characterAssets,
      cause: cause,
    );
  }

  Future<CharacterAssetsCatalog> _readIndex(
    String index,
    CancelToken token,
  ) async {
    final parts = <_PartRef>[(url: index, hash: null)];
    final entries = <String, CharacterAssetEntry>{};
    var remaining = CharacterAssetTransport.catalogLimit;
    var remainingRows = _maxRows;
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      final bytes = await CharacterAssetTransport.read(
        _dio,
        part.url,
        limit: remaining,
        catalog: true,
        cancelToken: token,
      );
      final parsed = await compute(_parse, (bytes, remaining, part.hash));
      CharacterAssetTransport.checkCancelled(token);
      remaining -= parsed.length;
      remainingRows -= parsed.rows;
      if (remainingRows < 0 || (i != 0 && parsed.parts.isNotEmpty)) {
        throw const FormatException('Invalid federated catalog structure');
      }
      parts.addAll(parsed.parts);
      for (final asset in parsed.assets) {
        entries.putIfAbsent(asset.id, () => asset);
      }
    }
    return CharacterAssetsCatalog(entries.values);
  }
}

const _maxRows = 15000;
typedef _PartRef = ({String url, String? hash});
typedef _Part = ({
  List<_PartRef> parts,
  List<CharacterAssetEntry> assets,
  int rows,
  int length,
});

_Part _parse((Uint8List, int, String?) request) {
  final (bytes, remaining, hash) = request;
  if (hash != null && sha256.convert(bytes).toString() != hash) {
    throw const FormatException('Catalog checksum mismatch');
  }
  var root = _object(jsonDecode(utf8.decode(bytes)));
  var length = bytes.length;
  if (root['encoding'] == 'gzip-base64') {
    final payload = root['payload'];
    if (payload is! String) throw const FormatException('Missing gzip payload');
    final sink = _BoundedSink(remaining);
    final decoder = gzip.decoder.startChunkedConversion(sink);
    decoder.add(base64Decode(payload));
    decoder.close();
    final decoded = sink.buffer.takeBytes();
    if (decoded.length > length) length = decoded.length;
    root = _object(jsonDecode(utf8.decode(decoded)));
  }
  if (root['schema'] == 'langbai-reference-catalog/federated-v1') {
    final chunks = root['chunks'];
    if (chunks is! List || chunks.isEmpty || chunks.length > 32) {
      throw const FormatException('Invalid character catalog chunks');
    }
    final parts = <_PartRef>[];
    for (final chunk in chunks) {
      final row = _object(chunk);
      final url = _text(row['url'], max: 2048);
      final hash = row['sha256'];
      if (!CharacterAssetTransport.trusted(url, catalog: true) ||
          parts.any((p) => p.url == url) ||
          (hash != null && (hash is! String || hash.length != 64))) {
        throw const FormatException('Invalid catalog chunk reference');
      }
      parts.add((url: url, hash: (hash as String?)?.toLowerCase()));
    }
    return (parts: parts, assets: const [], rows: 0, length: length);
  }
  final rows = root['assets'];
  if (root['schema'] != 'langbai-reference-catalog/v1' ||
      rows is! List ||
      rows.isEmpty ||
      rows.length > _maxRows) {
    throw const FormatException('Unsupported or empty character catalog');
  }
  final games = <String, Map<String, String>>{};
  if (root['games'] case final List list) {
    if (list.length > 512) throw const FormatException('Too many games');
    for (final game in list.whereType<Map<String, dynamic>>()) {
      games[_text(game['id'])] = _translations(game['names']);
    }
  }
  final assets = <CharacterAssetEntry>[];
  for (final row in rows.whereType<Map<String, dynamic>>()) {
    final entry = _entry(row, games);
    if (entry != null) assets.add(entry);
  }
  if (assets.isEmpty) throw const FormatException('No usable character images');
  return (parts: const [], assets: assets, rows: rows.length, length: length);
}

CharacterAssetEntry? _entry(
  Map<String, dynamic> row,
  Map<String, Map<String, String>> games,
) {
  final id = _text(row['id']);
  final game = _text(row['game']);
  final category = _text(row['category']);
  // Hive keys are limited to 255 UTF-8 bytes, including the source prefix.
  if (id.isEmpty ||
      id.startsWith('local:') ||
      utf8.encode(id).length > 230 ||
      game.isEmpty ||
      category.isEmpty) {
    return null;
  }
  final files = _object(row['files']);
  // The public top-level download points at the precise reference rendition,
  // not files.original or files.processed (different dimensions and digests).
  final precise = _object(files['precise']);
  final original = CharacterAssetImage.parse(
    candidates: _mirrors(row, 'download', precise),
    thumbnail: false,
    bytes: _int(row['bytes'] ?? precise['bytes']),
    width: _int(row['width'] ?? precise['width']),
    height: _int(row['height'] ?? precise['height']),
    sha256: precise['sha256'] ?? row['sha256'],
  );
  if (original == null) return null;
  final thumb = _object(files['thumbnail']);
  final thumbBytes = row['thumbnailBytes'] ?? thumb['bytes'];
  final thumbnail = CharacterAssetImage.parse(
    candidates: _mirrors(row, 'thumbnail', thumb),
    thumbnail: true,
    bytes: thumbBytes == null ? null : _int(thumbBytes),
    sha256: thumb['sha256'] ?? row['thumbnailSha256'],
  );
  final names = _translations(row['names']);
  final gameNames = Map<String, String>.unmodifiable({
    ...?games[game],
    ..._translations(row['gameNames']),
  });
  final role = _text(row['roleId']);
  final variant = _text(row['variant']);
  final title = [
    names['zh-CN'],
    names['en-US'],
    role,
    variant,
    id,
  ].whereType<String>().firstWhere((s) => s.isNotEmpty);
  final aliases = <String>{
    game,
    category,
    role,
    variant,
    _text(row['gameSlug']),
    title,
    ...names.values,
    ...gameNames.values,
    if (row['searchAliases'] case final List list)
      ...list.take(64).map((value) => _text(value)),
  }..remove('');
  return CharacterAssetEntry(
    id: id,
    game: game,
    gameNames: gameNames,
    category: category,
    names: names,
    title: title,
    variant: variant,
    aliases: List.unmodifiable(aliases),
    original: original,
    thumbnail: thumbnail,
  );
}

Iterable<Object?> _mirrors(
  Map<String, dynamic> row,
  String kind,
  Map<String, dynamic> file,
) sync* {
  final links = _object(row['${kind}Mirrors']);
  final nested = _object(file['mirrors']);
  yield links['github'];
  yield nested['github'];
  yield file['url'];
  yield row['${kind}Url'];
  yield* links.values;
  yield* nested.values;
}

Map<String, dynamic> _object(Object? value) =>
    value is Map<String, dynamic> ? value : const {};

Map<String, String> _translations(Object? value) {
  final result = <String, String>{};
  for (final entry in _object(value).entries.take(16)) {
    final name = _text(entry.value);
    if (entry.key.length <= 24 && name.isNotEmpty) result[entry.key] = name;
  }
  return Map.unmodifiable(result);
}

final _control = RegExp(r'[\x00-\x1f\x7f]');
String _text(Object? value, {int max = 256}) =>
    value is String && value.length <= max && !value.contains(_control)
    ? value.trim()
    : '';

int _int(Object? value) => switch (value) {
  final int n => n,
  final String s when s.length <= 10 => int.tryParse(s) ?? 0,
  _ => 0,
};

class _BoundedSink implements Sink<List<int>> {
  _BoundedSink(this.limit);
  final int limit;
  final buffer = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (buffer.length + data.length > limit) {
      throw const FormatException('Expanded catalog exceeds byte limit');
    }
    buffer.add(data);
  }

  @override
  void close() {}
}
