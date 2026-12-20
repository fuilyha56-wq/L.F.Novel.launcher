import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:msgpack_dart/msgpack_dart.dart' as msgpack;

import '../../../../core/lfn/lfn_image_container.dart';
import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/zip_utils.dart';
import '../../../datasources/remote/nai_generation_response_processor.dart';
import '../../../models/image/image_stream_chunk.dart';
import '../artifacts/lfn_artifacts.dart';
import '../lfn_api_client.dart';
import '../lfn_client.dart';
import 'lfn_composited_png_utils.dart';
import 'lfn_generation_response.dart';

typedef LfnGenerationPreviewCallback =
    void Function(
      Uint8List imageBytes,
      double progress, {
      int sampleIndex,
      int? currentStep,
      int? totalSteps,
      FocusedStreamPreviewPlacement? focusedPreviewPlacement,
    });

typedef LfnVerifyOriginalFn =
    Future<Uint8List> Function(LfnSession session, Uint8List bytes);

/// Decodes LFN native API image responses (`/ai/generate-image-stream` and
/// `/ai/generate-image`). When client-side inpaint / focused compositing runs,
/// the composited PNG is re-signed losslessly via `/api/images/editor-export`
/// before verifying every final image with [LfnArtifacts.verifyOriginal].
abstract final class LfnApiStreamDecoder {
  static const int maxBufferedBytes = 64 * 1024 * 1024;
  static const int _maxSseBlockBytes = 64 * 1024 * 1024;

  static Future<List<Uint8List>> decodeBuffered({
    required LfnSession session,
    required Uint8List bytes,
    required int expectedSamples,
    required void Function() check,
    NaiGenerationResponseContext? responseContext,
    NaiGenerationResponseProcessor? responseProcessor,
    CancelToken? cancelToken,
    LfnVerifyOriginalFn? verifyOriginal,
    @visibleForTesting int maxSignedBytes = LfnArtifacts.maxOriginalBytes,
  }) async {
    check();
    if (expectedSamples < 1 || expectedSamples > 8 || bytes.isEmpty) {
      throw const LfnException('invalid_generation_result');
    }
    final List<Uint8List> rawImages;
    if (_isZip(bytes)) {
      rawImages = await ZipUtils.extractAllImagesAsync(bytes);
    } else if (detectImageExtensionFromHeader(bytes) != null) {
      rawImages = [bytes];
    } else {
      throw const LfnException('invalid_generation_result');
    }
    check();
    if (rawImages.isEmpty || rawImages.length > expectedSamples) {
      throw const LfnException('invalid_generation_result');
    }
    return finalizeImages(
      session: session,
      rawImages: rawImages,
      check: check,
      responseContext: responseContext,
      responseProcessor: responseProcessor,
      cancelToken: cancelToken,
      verifyOriginal: verifyOriginal,
      maxSignedBytes: maxSignedBytes,
    );
  }

  static Future<List<Uint8List>> decodeStream({
    required LfnSession session,
    required LfnApiStreamResponse response,
    required int expectedSamples,
    required int totalSteps,
    required void Function() check,
    CancelToken? cancelToken,
    LfnGenerationPreviewCallback? onPreview,
    void Function(int sampleIndex)? onFinalizing,
    NaiGenerationResponseContext? responseContext,
    NaiGenerationResponseProcessor? responseProcessor,
    LfnVerifyOriginalFn? verifyOriginal,
    @visibleForTesting int maxSignedBytes = LfnArtifacts.maxOriginalBytes,
  }) async {
    check();
    if (expectedSamples < 1 || expectedSamples > 8) {
      throw const LfnException('invalid_generation_result');
    }
    final contentType = response.contentType;
    if (contentType.contains('text/event-stream')) {
      return _decodeSseStream(
        session: session,
        stream: response.stream,
        expectedSamples: expectedSamples,
        totalSteps: totalSteps,
        check: check,
        cancelToken: cancelToken,
        onPreview: onPreview,
        onFinalizing: onFinalizing,
        responseContext: responseContext,
        responseProcessor: responseProcessor,
        verifyOriginal: verifyOriginal,
        maxSignedBytes: maxSignedBytes,
      );
    }
    if (contentType.contains('zip')) {
      final bytes = await _collectStream(response.stream, check);
      return decodeBuffered(
        session: session,
        bytes: bytes,
        expectedSamples: expectedSamples,
        check: check,
        responseContext: responseContext,
        responseProcessor: responseProcessor,
        cancelToken: cancelToken,
        verifyOriginal: verifyOriginal,
        maxSignedBytes: maxSignedBytes,
      );
    }
    if (contentType.contains('application/json')) {
      final bytes = await _collectStream(response.stream, check);
      final rawImages = await LfnGenerationResponse.decode(
        bytes,
        expectedSamples,
      );
      check();
      return finalizeImages(
        session: session,
        rawImages: rawImages,
        check: check,
        responseContext: responseContext,
        responseProcessor: responseProcessor,
        cancelToken: cancelToken,
        verifyOriginal: verifyOriginal,
        maxSignedBytes: maxSignedBytes,
      );
    }
    if (contentType.startsWith('image/')) {
      final bytes = await _collectStream(response.stream, check);
      return decodeBuffered(
        session: session,
        bytes: bytes,
        expectedSamples: expectedSamples,
        check: check,
        responseContext: responseContext,
        responseProcessor: responseProcessor,
        cancelToken: cancelToken,
        verifyOriginal: verifyOriginal,
        maxSignedBytes: maxSignedBytes,
      );
    }
    return _decodeMsgPackStream(
      session: session,
      stream: response.stream,
      expectedSamples: expectedSamples,
      totalSteps: totalSteps,
      check: check,
      cancelToken: cancelToken,
      onPreview: onPreview,
      onFinalizing: onFinalizing,
      responseContext: responseContext,
      responseProcessor: responseProcessor,
      verifyOriginal: verifyOriginal,
      maxSignedBytes: maxSignedBytes,
    );
  }

  static Future<List<Uint8List>> _decodeMsgPackStream({
    required LfnSession session,
    required Stream<Uint8List> stream,
    required int expectedSamples,
    required int totalSteps,
    required void Function() check,
    CancelToken? cancelToken,
    LfnGenerationPreviewCallback? onPreview,
    void Function(int sampleIndex)? onFinalizing,
    NaiGenerationResponseContext? responseContext,
    NaiGenerationResponseProcessor? responseProcessor,
    LfnVerifyOriginalFn? verifyOriginal,
    int maxSignedBytes = LfnArtifacts.maxOriginalBytes,
  }) async {
    final processor = responseProcessor ?? NaiGenerationResponseProcessor();
    final verify = verifyOriginal ?? LfnArtifacts.verifyOriginal;
    final previewPlacement = responseContext == null
        ? null
        : processor.previewPlacement(responseContext);
    final frames = _LengthPrefixedFrameBuffer(maxFrameBytes: maxBufferedBytes);
    final verifiedBySample = <int, Uint8List>{};
    final safeTotalSteps = totalSteps > 0 ? totalSteps : 1;
    var messageCount = 0;
    var looksLikeZip = false;
    LfnException? streamError;
    LfnException? rejected;

    Future<bool> verifyFinal(int sampleIndex, Uint8List imageBytes) async {
      if (sampleIndex < 0 || sampleIndex >= expectedSamples) {
        throw const LfnException('invalid_generation_result');
      }
      if (verifiedBySample.containsKey(sampleIndex)) {
        return true;
      }
      onFinalizing?.call(sampleIndex);
      try {
        final verified = await _finalizeSample(
          session: session,
          rawImage: imageBytes,
          check: check,
          responseContext: responseContext,
          responseProcessor: processor,
          cancelToken: cancelToken,
          verifyOriginal: verify,
          maxSignedBytes: maxSignedBytes,
        );
        check();
        verifiedBySample[sampleIndex] = verified;
        return true;
      } on LfnException catch (error) {
        check();
        if (error.status == 401 ||
            error.code == 'artifact_scope_changed' ||
            error.code == 'session_changed' ||
            error.code == 'cancelled') {
          rethrow;
        }
        rejected ??= error;
        return error.code.startsWith('artifact_');
      }
    }

    await for (final chunk in stream) {
      check();
      frames.add(chunk);
      if (messageCount == 0 && !looksLikeZip && frames.startsWithZipMagic) {
        looksLikeZip = true;
      }
      if (looksLikeZip) {
        if (frames.length > maxBufferedBytes) {
          throw const LfnException('response_too_large');
        }
        continue;
      }

      for (
        var frameBytes = frames.takeFrame();
        frameBytes != null;
        frameBytes = frames.takeFrame()
      ) {
        messageCount += 1;
        final message = _decodeMsgPackMap(frameBytes);
        if (message == null) continue;

        final eventType = message['event_type']?.toString();
        final sampleIndex = _optionalInt(message['samp_ix']) ?? 0;

        if (eventType == 'error' || message.containsKey('error')) {
          final code = message['code']?.toString();
          streamError = code == 'lfn_image_watermark_failed'
              ? const LfnException('artifact_invalid_signature')
              : const LfnException('generation_outcome_unknown');
          break;
        }

        final image = _decodeImagePayload(message['image'] ?? message['data']);
        if (image == null || image.isEmpty) continue;

        if (eventType == 'final') {
          final keepGoing = await verifyFinal(sampleIndex, image);
          if (!keepGoing) break;
        } else if (eventType == null ||
            eventType.isEmpty ||
            eventType == 'intermediate') {
          final currentStep =
              (_optionalInt(message['step_ix']) ?? messageCount) + 1;
          final progress = (currentStep / safeTotalSteps).clamp(0.0, 0.99);
          onPreview?.call(
            image,
            progress,
            sampleIndex: sampleIndex,
            currentStep: currentStep,
            totalSteps: safeTotalSteps,
            focusedPreviewPlacement: previewPlacement,
          );
        }
      }

      if (streamError != null) break;
    }

    check();

    if (looksLikeZip || (frames.isNotEmpty && messageCount == 0)) {
      final remaining = frames.takeRemaining();
      if (_isZip(remaining) || detectImageExtensionFromHeader(remaining) != null) {
        return decodeBuffered(
          session: session,
          bytes: remaining,
          expectedSamples: expectedSamples,
          check: check,
          responseContext: responseContext,
          responseProcessor: processor,
          cancelToken: cancelToken,
          verifyOriginal: verify,
          maxSignedBytes: maxSignedBytes,
        );
      }
      if (verifiedBySample.isEmpty) {
        throw const LfnException('invalid_generation_result');
      }
    }

    if (verifiedBySample.isNotEmpty) {
      final ordered = verifiedBySample.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      return List<Uint8List>.unmodifiable(ordered.map((e) => e.value));
    }

    if (rejected != null) throw rejected!;
    if (streamError != null) throw streamError;
    throw const LfnException('generation_outcome_unknown');
  }

  static Future<List<Uint8List>> _decodeSseStream({
    required LfnSession session,
    required Stream<Uint8List> stream,
    required int expectedSamples,
    required int totalSteps,
    required void Function() check,
    CancelToken? cancelToken,
    LfnGenerationPreviewCallback? onPreview,
    void Function(int sampleIndex)? onFinalizing,
    NaiGenerationResponseContext? responseContext,
    NaiGenerationResponseProcessor? responseProcessor,
    LfnVerifyOriginalFn? verifyOriginal,
    int maxSignedBytes = LfnArtifacts.maxOriginalBytes,
  }) async {
    final processor = responseProcessor ?? NaiGenerationResponseProcessor();
    final verify = verifyOriginal ?? LfnArtifacts.verifyOriginal;
    final previewPlacement = responseContext == null
        ? null
        : processor.previewPlacement(responseContext);
    final verifiedBySample = <int, Uint8List>{};
    final safeTotalSteps = totalSteps > 0 ? totalSteps : 1;
    var pending = '';
    var messageCount = 0;
    LfnException? streamError;
    LfnException? rejected;
    var stop = false;

    Future<bool> verifySlot(int sampleIndex, Uint8List imageBytes) async {
      if (sampleIndex < 0 || sampleIndex >= expectedSamples) {
        throw const LfnException('invalid_generation_result');
      }
      if (verifiedBySample.containsKey(sampleIndex)) return true;
      onFinalizing?.call(sampleIndex);
      try {
        final verified = await _finalizeSample(
          session: session,
          rawImage: imageBytes,
          check: check,
          responseContext: responseContext,
          responseProcessor: processor,
          cancelToken: cancelToken,
          verifyOriginal: verify,
          maxSignedBytes: maxSignedBytes,
        );
        check();
        verifiedBySample[sampleIndex] = verified;
        return true;
      } on LfnException catch (error) {
        check();
        if (error.status == 401 ||
            error.code == 'artifact_scope_changed' ||
            error.code == 'session_changed' ||
            error.code == 'cancelled') {
          rethrow;
        }
        rejected ??= error;
        return error.code.startsWith('artifact_');
      }
    }

    Future<void> handleBlock(String block) async {
      var eventName = '';
      final dataLines = <String>[];
      for (final line in block.split('\n')) {
        if (line.startsWith('event:')) {
          eventName = line.substring(6).trim();
        } else if (line.startsWith('data:')) {
          dataLines.add(line.substring(5).trimLeft());
        }
      }
      final payloadText = dataLines.join('\n').trim();
      if (payloadText.isEmpty || payloadText == '[DONE]') return;
      final Object? parsed;
      try {
        parsed = jsonDecode(payloadText);
      } on FormatException {
        return;
      }
      if (parsed is! Map) return;
      final payload = parsed.map((k, v) => MapEntry(k.toString(), v));
      final kind = (eventName.isNotEmpty && eventName != 'message')
          ? eventName
          : (payload['event_type'] ?? payload['type'])?.toString() ?? '';

      if (kind == 'error' || payload.containsKey('error')) {
        final errorObj = payload['error'];
        final code =
            (payload['code'] ?? (errorObj is Map ? errorObj['code'] : null))
                ?.toString();
        streamError = code == 'lfn_image_watermark_failed'
            ? const LfnException('artifact_invalid_signature')
            : const LfnException('generation_outcome_unknown');
        stop = true;
        return;
      }

      if (kind == 'final') {
        final index =
            _optionalInt(
              payload['samp_ix'] ??
                  payload['sampleIndex'] ??
                  payload['sample_index'],
            ) ??
            0;
        final image = _decodeImagePayload(
          payload['image'] ?? payload['b64_json'] ?? payload['data'],
        );
        if (image == null || image.isEmpty) {
          throw const LfnException('invalid_generation_result');
        }
        if (!await verifySlot(index, image)) stop = true;
        return;
      }

      if (kind == 'done' || kind == 'image_generation.completed') {
        if (verifiedBySample.isEmpty) {
          final items = payload['images'] ?? payload['data'];
          if (items is List) {
            if (items.length > expectedSamples) {
              throw const LfnException('invalid_generation_result');
            }
            for (var i = 0; i < items.length; i++) {
              final raw = items[i];
              final image = raw is Map
                  ? _decodeImagePayload(
                      raw['image'] ?? raw['b64_json'] ?? raw['data'],
                    )
                  : _decodeImagePayload(raw);
              if (image == null || image.isEmpty) continue;
              if (!await verifySlot(i, image)) {
                stop = true;
                break;
              }
            }
          } else {
            final single = _decodeImagePayload(
              payload['image'] ?? payload['b64_json'],
            );
            if (single != null && single.isNotEmpty) {
              await verifySlot(0, single);
            }
          }
        }
        return;
      }

      if (kind == 'preview' || kind == 'intermediate') {
        messageCount += 1;
        final image = _decodeImagePayload(
          payload['image'] ?? payload['b64_json'] ?? payload['data'],
        );
        if (image == null || image.isEmpty) return;
        final index =
            _optionalInt(
              payload['samp_ix'] ??
                  payload['sampleIndex'] ??
                  payload['sample_index'],
            ) ??
            0;
        final step =
            _optionalInt(payload['currentStep']) ??
            ((_optionalInt(payload['step_ix']) ?? (messageCount - 1)) + 1);
        final steps = _optionalInt(payload['totalSteps']) ?? safeTotalSteps;
        final safeSteps = steps > 0 ? steps : safeTotalSteps;
        onPreview?.call(
          image,
          (step / safeSteps).clamp(0.0, 0.99),
          sampleIndex: index,
          currentStep: step,
          totalSteps: safeSteps,
          focusedPreviewPlacement: previewPlacement,
        );
      }
    }

    await for (final chunk in stream) {
      check();
      pending = (pending + utf8.decode(chunk, allowMalformed: true))
          .replaceAll('\r\n', '\n');
      if (pending.length > _maxSseBlockBytes) {
        throw const LfnException('response_too_large');
      }
      while (true) {
        final boundary = pending.indexOf('\n\n');
        if (boundary < 0) break;
        final block = pending.substring(0, boundary);
        pending = pending.substring(boundary + 2);
        await handleBlock(block);
        if (stop) break;
      }
      if (stop) break;
    }

    if (!stop && pending.trim().isNotEmpty) {
      await handleBlock(pending);
    }

    check();
    if (verifiedBySample.isNotEmpty) {
      final ordered = verifiedBySample.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      return List<Uint8List>.unmodifiable(ordered.map((e) => e.value));
    }
    if (rejected != null) throw rejected!;
    if (streamError != null) throw streamError!;
    throw const LfnException('generation_outcome_unknown');
  }

  static Future<Uint8List> _collectStream(
    Stream<Uint8List> stream,
    void Function() check,
  ) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      check();
      if (chunk.length > maxBufferedBytes - builder.length) {
        throw const LfnException('response_too_large');
      }
      builder.add(chunk);
    }
    check();
    return builder.takeBytes();
  }

  static Future<List<Uint8List>> finalizeImages({
    required LfnSession session,
    required List<Uint8List> rawImages,
    required void Function() check,
    NaiGenerationResponseContext? responseContext,
    NaiGenerationResponseProcessor? responseProcessor,
    CancelToken? cancelToken,
    LfnVerifyOriginalFn? verifyOriginal,
    @visibleForTesting int maxSignedBytes = LfnArtifacts.maxOriginalBytes,
  }) async {
    final processor = responseProcessor ?? NaiGenerationResponseProcessor();
    final verify = verifyOriginal ?? LfnArtifacts.verifyOriginal;
    final originals = <Uint8List>[];
    LfnException? rejected;
    for (final image in rawImages) {
      try {
        originals.add(
          await _finalizeSample(
            session: session,
            rawImage: image,
            check: check,
            responseContext: responseContext,
            responseProcessor: processor,
            cancelToken: cancelToken,
            verifyOriginal: verify,
            maxSignedBytes: maxSignedBytes,
          ),
        );
      } on LfnException catch (error) {
        check();
        if (error.status == 401 ||
            error.code == 'artifact_scope_changed' ||
            error.code == 'session_changed' ||
            error.code == 'cancelled') {
          rethrow;
        }
        rejected ??= error;
        if (!error.code.startsWith('artifact_')) break;
      }
      check();
    }
    check();
    if (originals.isEmpty && rejected != null) throw rejected;
    return List<Uint8List>.unmodifiable(originals);
  }

  static Future<Uint8List> _finalizeSample({
    required LfnSession session,
    required Uint8List rawImage,
    required void Function() check,
    required NaiGenerationResponseContext? responseContext,
    required NaiGenerationResponseProcessor responseProcessor,
    required CancelToken? cancelToken,
    required LfnVerifyOriginalFn verifyOriginal,
    required int maxSignedBytes,
  }) async {
    check();
    if (rawImage.isEmpty ||
        LfnImageContainer.inspect(rawImage) != LfnImageContainer.carrier) {
      throw const LfnException('artifact_signature_missing');
    }

    if (responseContext == null) {
      final verified = await verifyOriginal(session, rawImage);
      check();
      return verified;
    }

    final artifact = await responseProcessor.composeImage(
      rawImage,
      responseContext,
    );
    check();

    final wasLocallyComposited = !identical(
      artifact.displayImageBytes,
      rawImage,
    );
    if (!wasLocallyComposited) {
      final verified = await verifyOriginal(session, rawImage);
      check();
      return verified;
    }

    final uploadLimit =
        maxSignedBytes > LfnCompositedPngUtils.watermarkChunkReserveBytes
        ? maxSignedBytes - LfnCompositedPngUtils.watermarkChunkReserveBytes
        : maxSignedBytes;
    final toSign = await LfnCompositedPngUtils.ensureWithinByteLimit(
      artifact.displayImageBytes,
      maxBytes: uploadLimit,
    );
    check();
    if (toSign.length > maxSignedBytes) {
      throw const LfnException('artifact_too_large', status: 413);
    }

    final signed = await session.client.postImageWithHeaders(
      '/api/images/editor-export',
      data: toSign,
      mimeType: 'image/png',
      headers: const <String, String>{'X-LFN-Export-Source': 'editor'},
      maxBytes: maxSignedBytes,
      cancelToken: cancelToken,
    );
    check();
    if (signed.bytes.isEmpty ||
        detectImageExtensionFromHeader(signed.bytes) != '.png') {
      throw const LfnException('artifact_invalid_signature');
    }

    final verified = await verifyOriginal(session, signed.bytes);
    check();
    return verified;
  }

  static Map<String, dynamic>? _decodeMsgPackMap(Uint8List bytes) {
    try {
      final decoded = msgpack.deserialize(bytes);
      if (decoded is! Map) return null;
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    } catch (_) {
      return null;
    }
  }

  static Uint8List? _decodeImagePayload(Object? value) {
    if (value is Uint8List) return value;
    if (value is List<int>) return Uint8List.fromList(value);
    if (value is String && value.isNotEmpty) {
      var encoded = value.trim();
      final comma = encoded.indexOf(',');
      if (encoded.startsWith('data:') && comma > 0) {
        encoded = encoded.substring(comma + 1);
      }
      try {
        return Uint8List.fromList(base64Decode(encoded));
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  static bool _isZip(Uint8List bytes) =>
      bytes.length > 4 && bytes[0] == 0x50 && bytes[1] == 0x4b;

  static int? _optionalInt(Object? value) {
    if (value is int) return value;
    if (value is num && value.isFinite) return value.toInt();
    return null;
  }
}

/// Accumulates streaming chunks and extracts 4-byte big-endian length-prefixed
/// frames while guarding against unbounded frame sizes.
final class _LengthPrefixedFrameBuffer {
  _LengthPrefixedFrameBuffer({required this.maxFrameBytes});

  final int maxFrameBytes;
  final _chunks = ListQueue<Uint8List>();
  int _headOffset = 0;
  int _length = 0;

  bool get isNotEmpty => _length > 0;
  int get length => _length;

  bool get startsWithZipMagic =>
      _length >= 2 && _byteAt(0) == 0x50 && _byteAt(1) == 0x4b;

  void add(Uint8List chunk) {
    if (chunk.isEmpty) return;
    _chunks.add(chunk);
    _length += chunk.length;
  }

  Uint8List? takeFrame() {
    if (_length < 4) return null;
    final messageLength =
        (_byteAt(0) << 24) |
        (_byteAt(1) << 16) |
        (_byteAt(2) << 8) |
        _byteAt(3);
    if (messageLength == 0 || messageLength > maxFrameBytes) {
      throw const LfnException('invalid_generation_result');
    }
    if (_length < 4 + messageLength) return null;
    _advance(4);
    return _take(messageLength);
  }

  Uint8List takeRemaining() => _take(_length);

  int _byteAt(int index) {
    var remaining = _headOffset + index;
    for (final chunk in _chunks) {
      if (remaining < chunk.length) return chunk[remaining];
      remaining -= chunk.length;
    }
    throw RangeError.index(index, this, 'index', null, _length);
  }

  Uint8List _take(int count) {
    final bytes = Uint8List(count);
    _advance(count, into: bytes);
    return bytes;
  }

  void _advance(int count, {Uint8List? into}) {
    var consumed = 0;
    while (consumed < count) {
      final chunk = _chunks.first;
      final available = chunk.length - _headOffset;
      final step = available < count - consumed ? available : count - consumed;
      into?.setRange(consumed, consumed + step, chunk, _headOffset);
      consumed += step;
      _headOffset += step;
      if (_headOffset == chunk.length) {
        _chunks.removeFirst();
        _headOffset = 0;
      }
    }
    _length -= count;
  }
}
