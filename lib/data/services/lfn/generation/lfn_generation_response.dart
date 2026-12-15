import 'dart:convert';
import 'dart:typed_data';

import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/isolate_pool.dart';
import '../artifacts/lfn_artifacts.dart';
import '../lfn_client.dart';

/// Decode only the bounded response of this purchase. No URL fetch, job
/// polling, preview promotion or conversion of the original file is allowed.
abstract final class LfnGenerationResponse {
  static const _invalid = LfnException('invalid_generation_result');
  static const _interrupted = LfnException('generation_outcome_unknown');
  static const _prefixes = {
    'data:image/png;base64,': '.png',
    'data:image/jpeg;base64,': '.jpg',
    'data:image/webp;base64,': '.webp',
  };

  static Future<List<Uint8List>> decode(Uint8List response, int expected) {
    if (response.length < 256 * 1024) {
      return Future.sync(() => _parse(response, expected));
    }
    return ComputeGate().runIsolate(
      () => _parse(response, expected),
      debugName: 'LFN generation response',
    );
  }

  static List<Uint8List> _parse(Uint8List raw, int expected) {
    try {
      final text = utf8.decode(raw).trimLeft();
      if (expected < 1 || expected > 8 || text.isEmpty) throw _invalid;
      final images = text.startsWith('{')
          ? _images(_object(text), expected)
          : _events(text, expected);
      if (images.isEmpty) throw _invalid;
      return [for (final image in images) _decodeImage(image)];
    } on FormatException {
      // Never include upstream JSON, event text, or undecodable bytes.
      throw _invalid;
    }
  }

  static LfnJson _object(String value) {
    final result = jsonDecode(value);
    if (result is! LfnJson) throw _invalid;
    return result;
  }

  static List<String> _images(LfnJson data, int expected) {
    final images = data['images'];
    if (images != null) {
      if (images is! List || images.length > expected) throw _invalid;
      if (images.isNotEmpty) {
        if (images.any((e) => e is! String || e.isEmpty)) throw _invalid;
        return images.cast<String>();
      }
    }
    final image = data['image'];
    if (image == null) return const [];
    if (image is! String || image.isEmpty) throw _invalid;
    return [image];
  }

  // /operate can force SSE regardless of client preference. Match the site's
  // sse.ts contract: done.images supersedes indexed finals, never append both.
  // A disconnected batch may already contain valid signed final slots.
  static List<String> _events(String text, int expected) {
    final slots = List<String?>.filled(expected, null);
    var event = '';
    final data = StringBuffer();
    var sawEvent = false;
    for (final line in LineSplitter.split(text).followedBy(const [''])) {
      if (line.startsWith('event:')) {
        event = line.substring(6).trim();
        sawEvent = true;
      } else if (line.startsWith('data:') &&
          (event == 'final' || event == 'done')) {
        if (data.isNotEmpty) data.writeln();
        data.write(line.substring(5));
      } else if (line.isEmpty) {
        if (event == 'error') break;
        if (event == 'final') {
          final item = _object(data.toString());
          final index = item['sampleIndex'];
          final image = item['image'];
          if (index is! int ||
              index < 0 ||
              index >= expected ||
              image is! String ||
              image.isEmpty ||
              (slots[index] != null && slots[index] != image)) {
            throw _invalid;
          }
          slots[index] = image;
        } else if (event == 'done') {
          final item = _object(data.toString());
          final images = _images(item, expected);
          if (item['images'] is List && (item['images'] as List).isNotEmpty) {
            return images;
          }
          if (!slots.any((e) => e != null)) return images;
          break;
        }
        event = '';
        data.clear();
      }
    }
    final finals = slots.whereType<String>().toList(growable: false);
    if (finals.isEmpty && sawEvent) throw _interrupted;
    return finals;
  }

  static Uint8List _decodeImage(String value) {
    const limit = LfnArtifacts.maxOriginalBytes;
    final comma = value.indexOf(',');
    if (comma < 0 || comma > 24) throw _invalid;
    final extension = _prefixes[value.substring(0, comma + 1)];
    final length = value.length - comma - 1;
    if (extension == null || length == 0 || length % 4 != 0) throw _invalid;
    if (length > ((limit + 2) ~/ 3) * 4) {
      throw const LfnException('artifact_too_large', status: 413);
    }
    final encoded = value.substring(comma + 1);
    if (!RegExp(r'^[A-Za-z0-9+/]+={0,2}$').hasMatch(encoded)) throw _invalid;
    final bytes = base64Decode(encoded);
    if (bytes.length > limit) {
      throw const LfnException('artifact_too_large', status: 413);
    }
    if (detectImageExtensionFromHeader(bytes) != extension) throw _invalid;
    return bytes;
  }
}
