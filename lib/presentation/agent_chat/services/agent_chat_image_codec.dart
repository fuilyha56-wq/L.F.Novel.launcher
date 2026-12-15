import 'dart:convert';
import 'dart:typed_data';

import '../../../core/agent/agent_types.dart';
import '../../../core/utils/isolate_pool.dart';

List<String> _encodeImages(List<Uint8List> batch) =>
    batch.map(base64Encode).toList(growable: false);

/// Keep isolate copies bounded. A single large image runs in its own batch.
Future<Map<Uint8List, String>> encodeChatImages(
  Iterable<Uint8List> images, {
  required bool Function() isCurrent,
}) async {
  final unique = Set<Uint8List>.identity()..addAll(images);
  final result = Map<Uint8List, String>.identity();
  final batch = <Uint8List>[];
  var size = 0;
  Future<void> flush() async {
    final encoded = size < 32 * 1024
        ? _encodeImages(batch)
        : await ComputeGate().runCompute(
            _encodeImages,
            batch,
            debugLabel: 'agent-chat-encode',
          );
    for (var i = 0; i < batch.length; i++) {
      result[batch[i]] = encoded[i];
    }
    batch.clear();
    size = 0;
  }

  for (final bytes in unique) {
    if (size > 0 && size + bytes.length > 4 * 1024 * 1024) {
      await flush();
      if (!isCurrent()) return result;
    }
    batch.add(bytes);
    size += bytes.length;
  }
  if (batch.isNotEmpty && isCurrent()) await flush();
  return result;
}

Uint8List? _decodeImage(String data) {
  try {
    return base64Decode(data);
  } on FormatException {
    return null;
  }
}

/// Session-local encoded image bytes; the engine maintains its own separate
/// cache of DPR-sized decoded frames. Failed loads never pin a history entry.
final class AgentChatImageCache {
  AgentChatImageCache({this.byteLimit = 32 * 1024 * 1024});

  final int byteLimit;
  final _cache = <ImageSource, Uint8List>{};
  final _loading = <ImageSource, Future<Uint8List?>>{};
  var _failed = Expando<bool>();
  var _size = 0;
  var _epoch = 0;

  void clear() {
    _epoch++;
    _cache.clear();
    _loading.clear();
    _failed = Expando<bool>();
    _size = 0;
  }

  void remember(ImageSource source, Uint8List bytes) {
    if (bytes.length > byteLimit) return;
    _size -= _cache.remove(source)?.length ?? 0;
    _size += bytes.length;
    _cache[source] = bytes;
    while (_size > byteLimit || _cache.length > 128) {
      _size -= _cache.remove(_cache.keys.first)!.length;
    }
  }

  Uint8List? lookup(ImageSource source) {
    final cached = _cache.remove(source);
    if (cached != null) _cache[source] = cached;
    return cached;
  }

  Future<Uint8List?> resolve(ImageSource source) {
    final cached = lookup(source);
    final data = source.base64Data;
    if (cached != null || data == null || _failed[source] == true) {
      return Future.value(cached);
    }
    if (data.length <= 16384) {
      final bytes = _decodeImage(data);
      if (bytes == null) {
        _failed[source] = true;
      } else {
        remember(source, bytes);
      }
      return Future.value(bytes);
    }
    final epoch = _epoch;
    return _loading.putIfAbsent(source, () async {
      try {
        final bytes = await ComputeGate().runCompute(
          _decodeImage,
          data,
          debugLabel: 'agent-chat-decode',
        );
        if (_epoch != epoch) return null;
        if (bytes == null) {
          _failed[source] = true;
        } else {
          remember(source, bytes);
        }
        return bytes;
      } finally {
        if (_epoch == epoch) _loading.remove(source);
      }
    });
  }
}
