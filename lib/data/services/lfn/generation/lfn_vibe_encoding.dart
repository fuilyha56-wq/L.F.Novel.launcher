import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;

import '../../../../core/utils/exif_orientation.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../lfn_client.dart';

/// Cookie-only equivalent of the native encodeVibe callback. Never pass the
/// website cookie to the NovelAI Dio client, or retry an ambiguous debit.
abstract final class LfnVibeEncoding {
  static void checkEmbedding(String value) {
    // The billing service treats short strings and raster signatures as a
    // fresh encoding order, even in a slot meant for an existing embedding.
    if (value.length < 1024 ||
        value.length % 4 != 0 ||
        !RegExp(r'^[A-Za-z0-9+/]+={0,2}$').hasMatch(value)) {
      throw const LfnException('unsupported_parameters');
    }
    final prefix = base64Decode(value.substring(0, 64));
    final magic = ByteData.sublistView(prefix).getUint32(0);
    if (detectImageExtensionFromHeader(prefix) != null ||
        magic == 0x52494646 ||
        magic == 0x00000100) {
      throw const LfnException('unsupported_parameters');
    }
  }

  static Future<String> encode({
    required LfnSession session,
    required String wireId,
    required Uint8List image,
    required double informationExtracted,
    required void Function() check,
    CancelToken? cancellation,
  }) async {
    check();
    final upload = await ExifOrientation.bakeToPngAsync(image);
    check();
    final mime = switch (detectImageExtensionFromHeader(upload)) {
      '.png' => 'image/png',
      '.jpg' => 'image/jpeg',
      '.webp' => 'image/webp',
      _ => throw const LfnException('unsupported_parameters'),
    };
    try {
      final result = await session.client.postBytes(
        '/api/images/references/encode',
        data: {
          'model': wireId,
          'image': 'data:$mime;base64,${base64Encode(upload)}',
          'information_extracted': informationExtracted,
        },
        cancelToken: cancellation,
      );
      check();
      final value = base64Encode(result);
      checkEmbedding(value);
      return value;
    } on LfnException catch (e) {
      check();
      if (e.status == 402) {
        throw const LfnException('insufficient_balance', status: 402);
      }
      if (e.status == null || e.status == 408 || e.status! >= 500) {
        throw LfnException('generation_outcome_unknown', status: e.status);
      }
      throw LfnException(e.code, status: e.status, retryAfter: e.retryAfter);
    }
  }
}
