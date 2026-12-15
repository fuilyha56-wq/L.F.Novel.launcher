import 'dart:async';

import '../../../core/database/datasources/gallery_data_source.dart';
import 'gallery_path_utils.dart';

/// Coalesces requests from all cards built in the same frame. This must never
/// instantiate the filesystem query or depend on the gallery's current page.
class GalleryFavoriteBatch {
  GalleryFavoriteBatch(this.source);

  final GalleryDataSource source;
  final _pending = <String, Completer<bool>>{};

  Future<bool> read(String path) {
    if (_pending.isEmpty) scheduleMicrotask(_flush);
    return _pending
        .putIfAbsent(normalizeGalleryFilePath(path), Completer<bool>.new)
        .future;
  }

  Future<void> _flush() async {
    final requests = Map.of(_pending);
    _pending.clear();
    try {
      final ids = await source.getImageIdsByPaths(requests.keys.toList());
      final matches = ids.values.whereType<int>().toSet();
      final flags = matches.isEmpty
          ? const <int, bool>{}
          : await source.getFavoritesByImageIds(matches.toList());
      for (final entry in requests.entries) {
        entry.value.complete(flags[ids[entry.key]] ?? false);
      }
    } catch (error, stack) {
      for (final request in requests.values) {
        if (!request.isCompleted) request.completeError(error, stack);
      }
    }
  }
}
