import 'dart:async';
import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/lfn/lfn_original_store.dart';
import 'package:lfn_launcher/core/network/dio_client.dart';
import 'package:lfn_launcher/core/utils/inpaint_mask_utils.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_enhancement_api_service.dart';
import 'package:lfn_launcher/data/models/director/director_tool_output.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/models/image/image_stream_chunk.dart';
import 'package:lfn_launcher/data/services/lfn/auth/lfn_api_key_manager.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_api_stream_decoder.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_composited_png_utils.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_generation.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_container_codec.dart';
import 'package:lfn_launcher/presentation/providers/lfn_vibe_transport.dart';
import 'package:msgpack_dart/msgpack_dart.dart' as msgpack;

import '../../../lfn/artifacts/artifact_fixtures.dart';
import '../../../lfn/tiled/tile_fixtures.dart' show MemoryStorage, code;

Uint8List _frame(Map<String, dynamic> payload) {
  final encoded = msgpack.serialize(payload);
  final out = Uint8List(4 + encoded.length);
  ByteData.sublistView(out).setUint32(0, encoded.length, Endian.big);
  out.setRange(4, out.length, encoded);
  return out;
}

Uint8List _zipPngs(List<Uint8List> images) {
  final archive = Archive();
  for (var i = 0; i < images.length; i++) {
    archive.addFile(ArchiveFile('image_$i.png', images[i].length, images[i]));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List _sizedSignedPng(int width, int height, String proof) {
  final raw = Uint8List.fromList(
    img.encodePng(img.Image(width: width, height: height, numChannels: 4)),
  );
  return ImageMetadataContainerCodec.embedTextChunkOnly(
    raw,
    'LFN-Watermark',
    proof,
  );
}

Uint8List _solidPng(
  int width,
  int height,
  int r,
  int g,
  int b, {
  int level = 1,
}) {
  final canvas = img.Image(width: width, height: height, numChannels: 4);
  img.fill(canvas, color: img.ColorRgba8(r, g, b, 255));
  return Uint8List.fromList(img.encodePng(canvas, level: level));
}

Uint8List _rectMaskPng(
  int width,
  int height, {
  required int x1,
  required int y1,
  required int x2,
  required int y2,
}) {
  final mask = img.Image(width: width, height: height, numChannels: 4);
  img.fill(mask, color: img.ColorRgba8(0, 0, 0, 255));
  img.fillRect(
    mask,
    x1: x1,
    y1: y1,
    x2: x2,
    y2: y2,
    color: img.ColorRgba8(255, 255, 255, 255),
  );
  return Uint8List.fromList(img.encodePng(mask, level: 1));
}

/// Mimics `/api/images/editor-export`: strips any stale `LFN-Watermark` tEXt
/// chunk and embeds a freshly signed one without touching pixel data or other
/// metadata chunks.
Uint8List _serverResignPng(Uint8List pngBytes, String proof) {
  final view = ByteData.sublistView(pngBytes);
  final out = BytesBuilder(copy: false)..add(Uint8List.sublistView(pngBytes, 0, 8));
  var offset = 8;
  var inserted = false;
  void writeCarrier() {
    final payload = latin1.encode('LFN-Watermark\x00$proof');
    final typeBytes = latin1.encode('tEXt');
    final len = ByteData(4)..setUint32(0, payload.length);
    final crcInput = Uint8List(4 + payload.length)
      ..setRange(0, 4, typeBytes)
      ..setRange(4, 4 + payload.length, payload);
    final crc = ByteData(4)..setUint32(0, getCrc32(crcInput));
    out
      ..add(len.buffer.asUint8List())
      ..add(typeBytes)
      ..add(payload)
      ..add(crc.buffer.asUint8List());
  }

  while (offset + 12 <= pngBytes.length) {
    final size = view.getUint32(offset);
    final type = latin1.decode(Uint8List.sublistView(pngBytes, offset + 4, offset + 8));
    final end = offset + 12 + size;
    if (end > pngBytes.length) break;
    if (type == 'tEXt') {
      final data = Uint8List.sublistView(pngBytes, offset + 8, offset + 8 + size);
      final sep = data.indexOf(0);
      if (sep > 0 && latin1.decode(data.sublist(0, sep)) == 'LFN-Watermark') {
        offset = end;
        continue;
      }
    }
    if (!inserted && type == 'IDAT') {
      writeCarrier();
      inserted = true;
    }
    out.add(Uint8List.sublistView(pngBytes, offset, end));
    offset = end;
  }
  return out.takeBytes();
}

Uint8List _insertZtxtChunk(Uint8List pngBytes, String keyword, String text) {
  final view = ByteData.sublistView(pngBytes);
  final out = BytesBuilder(copy: false)..add(Uint8List.sublistView(pngBytes, 0, 8));
  final keyBytes = latin1.encode(keyword);
  final compressed = ZLibCodec().encode(latin1.encode(text));
  final payload = Uint8List(keyBytes.length + 2 + compressed.length)
    ..setRange(0, keyBytes.length, keyBytes)
    ..[keyBytes.length] = 0
    ..[keyBytes.length + 1] = 0
    ..setRange(keyBytes.length + 2, keyBytes.length + 2 + compressed.length, compressed);
  final typeBytes = latin1.encode('zTXt');
  final len = ByteData(4)..setUint32(0, payload.length);
  final crcInput = Uint8List(4 + payload.length)
    ..setRange(0, 4, typeBytes)
    ..setRange(4, 4 + payload.length, payload);
  final crc = ByteData(4)..setUint32(0, getCrc32(crcInput));

  var offset = 8;
  var inserted = false;
  while (offset + 12 <= pngBytes.length) {
    final size = view.getUint32(offset);
    final type = latin1.decode(Uint8List.sublistView(pngBytes, offset + 4, offset + 8));
    final end = offset + 12 + size;
    if (!inserted && type == 'IDAT') {
      out
        ..add(len.buffer.asUint8List())
        ..add(typeBytes)
        ..add(payload)
        ..add(crc.buffer.asUint8List());
      inserted = true;
    }
    out.add(Uint8List.sublistView(pngBytes, offset, end));
    offset = end;
  }
  return out.takeBytes();
}

class _CookieAdapter implements HttpClientAdapter {
  _CookieAdapter({required this.supportsApiKeys});

  bool supportsApiKeys;
  final List<String> paths = [];
  final List<Uint8List> verifiedBytes = [];
  final List<Uint8List> editorExports = [];
  final List<Map<String, dynamic>> editorExportHeaders = [];
  final List<LfnJson> operateBodies = [];
  int keyCounter = 0;
  String activeKey = 'sk-initial-key';
  String? operateResponseJson;
  bool verifyShaMatch = true;
  ResponseBody Function(Uint8List input, RequestOptions options)?
  editorExportHandler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    paths.add('${options.method} $path');

    if (path == '/api/auth/login') {
      return ResponseBody.fromString(
        '{}',
        200,
        headers: {
          'content-type': ['application/json'],
          'set-cookie': [
            'lfn_session=cookie-token; HttpOnly; Max-Age=7200; Path=/; Secure',
          ],
        },
      );
    }

    if (path == '/api/wallet') {
      return _jsonResponse({
        'capabilities': {
          'auth': {
            'provider': supportsApiKeys ? 'newapi' : 'local',
            'keys': supportsApiKeys,
          },
        },
      });
    }

    if (path == '/api/models') {
      return _jsonResponse({
        'items': [
          {'kind': '图像模型', 'id': 'nai-v5-full'},
          {'kind': '图像模型', 'id': 'nai-v5-inpaint'},
          {'kind': '图像模型', 'id': 'nai-v4.5-full'},
          {'kind': '图像模型', 'id': 'nai-v4.5-inpaint'},
        ],
      });
    }

    if (path == '/api/keys' && options.method == 'GET') {
      return _jsonResponse({
        'items': [
          {
            'id': 10 + keyCounter,
            'name': LfnApiKeyManager.managedKeyName,
            'status': 1,
            'deleted_at': null,
            'allow_ips': '',
            'expired_time': -1,
            'model_limits_enabled': false,
            'unlimited_quota': true,
          },
        ],
        'groups': [
          {'name': 'draw', 'desc': 'Draw', 'ratio': 1},
        ],
      });
    }

    if (RegExp(r'^/api/keys/\d+/key$').hasMatch(path)) {
      return _jsonResponse({'key': activeKey});
    }

    if (path == '/api/images/verify-watermark') {
      final chunks = BytesBuilder(copy: false);
      if (requestStream != null) {
        await for (final chunk in requestStream) {
          chunks.add(chunk);
        }
      }
      verifiedBytes.add(chunks.takeBytes());
      return _jsonResponse({'valid': true, 'shaMatch': verifyShaMatch});
    }

    if (path == '/api/images/editor-export') {
      final raw = await _readBody(requestStream);
      editorExports.add(raw);
      editorExportHeaders.add(Map<String, dynamic>.from(options.headers));
      final custom = editorExportHandler;
      if (custom != null) {
        return custom(raw, options);
      }
      final signed = _serverResignPng(raw, 'editor-export-proof');
      return ResponseBody.fromBytes(
        signed,
        200,
        headers: {
          'content-type': ['image/png'],
        },
      );
    }

    if (path == '/api/images/operate') {
      final raw = await _readBody(requestStream);
      operateBodies.add(jsonDecode(utf8.decode(raw)) as LfnJson);
      return ResponseBody.fromString(
        operateResponseJson ?? '{}',
        200,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }

    throw StateError('Unexpected cookie request: ${options.method} $path');
  }

  static Future<Uint8List> _readBody(Stream<Uint8List>? stream) async {
    final builder = BytesBuilder(copy: false);
    if (stream != null) {
      await for (final chunk in stream) {
        builder.add(chunk);
      }
    }
    return builder.takeBytes();
  }

  static ResponseBody _jsonResponse(LfnJson body, {int status = 200}) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          'content-type': ['application/json'],
        },
      );

  @override
  void close({bool force = false}) {}
}

class _ApiAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = [];
  final List<LfnJson> requestBodies = [];
  bool closed = false;
  Future<ResponseBody> Function(RequestOptions options, LfnJson body)? handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final builder = BytesBuilder(copy: false);
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        builder.add(chunk);
      }
    }
    final bytes = builder.takeBytes();
    final body = bytes.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(utf8.decode(bytes)) as LfnJson;
    requestBodies.add(body);
    return handler!(options, body);
  }

  @override
  void close({bool force = false}) {
    closed = true;
  }
}

Future<({
  LfnSession session,
  _CookieAdapter cookie,
  _ApiAdapter api,
  MemoryStorage storage,
})> _createSession({bool supportsApiKeys = true}) async {
  final storage = MemoryStorage();
  final cookie = _CookieAdapter(supportsApiKeys: supportsApiKeys);
  final api = _ApiAdapter();
  final client = LfnClient('https://lfn.example.invalid', adapter: cookie);
  await client.post('/api/auth/login');
  final session = LfnSession(
    accountId: 'acc-api',
    ownerId: '42',
    displayName: 'API Tester',
    epoch: 1,
    client: client,
    revision: 'rev-api',
    vault: LfnVault(storage),
    apiAdapter: api,
    onExpired: () {},
  );
  return (session: session, cookie: cookie, api: api, storage: storage);
}

void main() {
  const params = ImageParams(
    prompt: 'starry sky',
    model: ImageModels.animeDiffusionV5Full,
    steps: 20,
    seed: 99,
  );

  test(
    'streaming MsgPack emits intermediate previews, verifies final watermark, and registers lease',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final preview1 = ordinaryPng();
      final preview2 = ordinaryPng();
      final finalSigned = signedPng('stream-final-proof');
      final streamPayload = BytesBuilder(copy: false)
        ..add(
          _frame({
            'event_type': 'intermediate',
            'samp_ix': 0,
            'step_ix': 4,
            'image': preview1,
          }),
        )
        ..add(
          _frame({
            'event_type': 'intermediate',
            'samp_ix': 0,
            'step_ix': 14,
            'image': preview2,
          }),
        )
        ..add(
          _frame({
            'event_type': 'final',
            'samp_ix': 0,
            'image': finalSigned,
          }),
        );
      final fullBytes = streamPayload.takeBytes();

      env.api.handler = (options, body) async {
        expect(options.uri.path, '/ai/generate-image-stream');
        expect(options.headers['authorization'], 'Bearer sk-initial-key');
        expect(options.headers['Cookie'], isNull);
        expect(options.headers['cookie'], isNull);
        expect(options.followRedirects, isFalse);
        expect(options.headers['Accept'], 'application/x-msgpack');
        expect(options.headers['Idempotency-Key'], isNotEmpty);
        final reqParams = body['parameters'] as Map<String, dynamic>;
        expect(reqParams['stream'], 'msgpack');
        expect(reqParams.containsKey('controlnet_strength'), isFalse);

        // Split payload across awkward chunk boundaries to test incremental framing.
        final controller = StreamController<Uint8List>();
        Future<void>.microtask(() async {
          controller.add(Uint8List.sublistView(fullBytes, 0, 7));
          await Future<void>.delayed(Duration.zero);
          controller.add(Uint8List.sublistView(fullBytes, 7, 45));
          await Future<void>.delayed(Duration.zero);
          controller.add(Uint8List.sublistView(fullBytes, 45));
          await controller.close();
        });
        return ResponseBody(
          controller.stream,
          200,
          headers: {
            'content-type': ['application/x-msgpack'],
          },
        );
      };

      final previews = <({Uint8List bytes, double progress, int? step, int? total})>[];
      final finalizing = <int>[];
      final images = await LfnGeneration(env.session).generate(
        params,
        streamPreviewEnabled: true,
        onPreview: (
          bytes,
          progress, {
          int sampleIndex = 0,
          int? currentStep,
          int? totalSteps,
          FocusedStreamPreviewPlacement? focusedPreviewPlacement,
        }) {
          previews.add((
            bytes: bytes,
            progress: progress,
            step: currentStep,
            total: totalSteps,
          ));
        },
        onFinalizing: finalizing.add,
      );

      expect(previews, hasLength(2));
      expect(previews[0].bytes, orderedEquals(preview1));
      expect(previews[0].step, 5);
      expect(previews[0].total, 20);
      expect(previews[0].progress, closeTo(0.25, 1e-6));
      expect(previews[1].step, 15);
      expect(previews[1].progress, closeTo(0.75, 1e-6));
      expect(finalizing, [0]);

      expect(images, hasLength(1));
      expect(images.single, orderedEquals(finalSigned));
      expect(env.cookie.verifiedBytes.single, orderedEquals(finalSigned));
      // Verify LfnOriginalLease was acquired for the exact verified bytes.
      final lease = await LfnOriginalLease.require(images.single);
      expect(lease.proof.length, finalSigned.length);
      expect(env.cookie.operateBodies, isEmpty);
    },
  );

  test(
    'buffered ZIP mode uses /ai/generate-image, unzips verbatim, verifies and leases',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final img0 = signedPng('zip-0');
      final img1 = signedPng('zip-1');
      final zipBytes = _zipPngs([img0, img1]);

      env.api.handler = (options, body) async {
        expect(options.uri.path, '/ai/generate-image');
        expect(options.headers['Accept'], 'application/zip');
        expect(options.headers['Idempotency-Key'], isNotEmpty);
        final reqParams = body['parameters'] as Map<String, dynamic>;
        expect(reqParams.containsKey('stream'), isFalse);
        expect(reqParams.containsKey('controlnet_strength'), isFalse);
        return ResponseBody.fromBytes(
          zipBytes,
          200,
          headers: {
            'content-type': ['application/zip'],
          },
        );
      };

      final images = await LfnGeneration(env.session).generate(
        params.copyWith(nSamples: 2),
        streamPreviewEnabled: false,
      );

      expect(images, hasLength(2));
      expect(images[0], orderedEquals(img0));
      expect(images[1], orderedEquals(img1));
      expect(env.cookie.verifiedBytes, hasLength(2));
      expect(await LfnOriginalLease.require(images[0]), isNotNull);
      expect(await LfnOriginalLease.require(images[1]), isNotNull);
    },
  );

  test(
    'recovers once from pre-charge 401 invalid_api_key and succeeds on retry',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final signed = signedPng('recovered-proof');
      var attempts = 0;
      env.api.handler = (options, body) async {
        attempts++;
        if (attempts == 1) {
          expect(options.headers['authorization'], 'Bearer sk-initial-key');
          // Rotate active key on server for re-provisioning.
          env.cookie.keyCounter++;
          env.cookie.activeKey = 'sk-rotated-key';
          return ResponseBody.fromString(
            jsonEncode({
              'error': {
                'message': 'API Key 无效',
                'type': 'invalid_request_error',
                'code': 'invalid_api_key',
              },
            }),
            401,
            headers: {
              'content-type': ['application/json'],
              'www-authenticate': ['Bearer'],
            },
          );
        }
        expect(options.headers['authorization'], 'Bearer sk-rotated-key');
        return ResponseBody.fromBytes(
          _zipPngs([signed]),
          200,
          headers: {
            'content-type': ['application/zip'],
          },
        );
      };

      final images = await LfnGeneration(env.session).generate(
        params,
        streamPreviewEnabled: false,
      );
      expect(attempts, 2);
      expect(images.single, orderedEquals(signed));
      expect(
        await LfnVault(env.storage).readApiKey('acc-api', 'rev-api'),
        'sk-rotated-key',
      );
    },
  );

  test('never retries on 5xx errors', () async {
    final env = await _createSession();
    addTearDown(env.session.close);

    var attempts = 0;
    env.api.handler = (options, body) async {
      attempts++;
      return ResponseBody.fromString(
        jsonEncode({
          'error': {
            'message': 'upstream failed',
            'type': 'api_error',
            'code': 'lfn_image_upstream_error',
          },
        }),
        502,
        headers: {
          'content-type': ['application/json'],
        },
      );
    };

    await expectLater(
      LfnGeneration(env.session).generate(params, streamPreviewEnabled: true),
      throwsA(code('generation_outcome_unknown')),
    );
    expect(attempts, 1);
  });

  test(
    'local-auth LFN falls back to /api/images/operate with _lfnSkipServerHistory: true',
    () async {
      final env = await _createSession(supportsApiKeys: false);
      addTearDown(env.session.close);

      final signed = signedPng('local-fallback');
      env.cookie.operateResponseJson = jsonEncode({
        'image': 'data:image/png;base64,${base64Encode(signed)}',
      });

      final images = await LfnGeneration(env.session).generate(
        params,
        streamPreviewEnabled: true,
      );

      expect(images.single, orderedEquals(signed));
      expect(env.api.requests, isEmpty);
      expect(env.cookie.operateBodies, hasLength(1));
      expect(env.cookie.operateBodies.single['_lfnSkipServerHistory'], isTrue);
    },
  );

  test(
    'LfnVibeTransport routes /ai/upscale (2x) and /ai/augment-image (bg-removal) through session.apiClient',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final container = ProviderContainer(
        overrides: [
          lfnSessionProvider.overrideWithValue(env.session),
          dioClientProvider.overrideWithValue(Dio()),
          naiImageEnhancementApiServiceProvider.overrideWith(
            LfnVibeTransport.new,
          ),
        ],
      );
      addTearDown(container.dispose);

      final transport = container.read(naiImageEnhancementApiServiceProvider);
      final signedInput = _sizedSignedPng(64, 64, 'input-proof');
      final upscaledOutput = _sizedSignedPng(128, 128, 'upscale-proof');
      final bgMasked = _sizedSignedPng(64, 64, 'bg-masked');
      final bgGenerated = _sizedSignedPng(64, 64, 'bg-generated');
      final bgBlend = _sizedSignedPng(64, 64, 'bg-blend');

      env.api.handler = (options, body) async {
        expect(options.headers['authorization'], 'Bearer sk-initial-key');
        if (options.uri.path == '/ai/upscale') {
          expect(body['model'], ImageModels.animeDiffusionV5Curated);
          expect(body['declared_blur_sigma'], 0);
          expect(body['image'], isA<String>());
          return ResponseBody.fromBytes(
            _zipPngs([upscaledOutput]),
            200,
            headers: {
              'content-type': ['application/zip'],
            },
          );
        }
        if (options.uri.path == '/ai/augment-image') {
          expect(body['req_type'], 'bg-removal');
          expect(body['width'], 64);
          expect(body['height'], 64);
          return ResponseBody.fromBytes(
            _zipPngs([bgMasked, bgGenerated, bgBlend]),
            200,
            headers: {
              'content-type': ['application/zip'],
            },
          );
        }
        throw StateError('Unexpected API path: ${options.uri.path}');
      };

      // Upscale accepts LFN-signed input, verifies & leases signed output.
      final upscaled = await transport.upscaleImage(signedInput, scale: 2);
      expect(upscaled, orderedEquals(upscaledOutput));
      expect(await LfnOriginalLease.require(upscaled), isNotNull);

      // Director tool (bg-removal) accepts LFN-signed input, verifies all 3 outputs.
      final augmented = await transport.removeBackground(signedInput);
      expect(augmented.images, hasLength(3));
      expect(augmented.images[0].variant, DirectorResultVariant.masked);
      expect(augmented.images[0].bytes, orderedEquals(bgMasked));
      expect(augmented.images[1].variant, DirectorResultVariant.generated);
      expect(augmented.images[1].bytes, orderedEquals(bgGenerated));
      expect(augmented.images[2].variant, DirectorResultVariant.blend);
      expect(augmented.images[2].bytes, orderedEquals(bgBlend));
      for (final item in augmented.images) {
        expect(await LfnOriginalLease.require(item.bytes), isNotNull);
      }

      // Closing session closes apiClient adapter cleanly.
      env.session.close();
      expect(env.api.closed, isTrue);
    },
  );

  test(
    'LFN normal inpaint sends add_original_image=false, emits preview placement, composites with Gaussian feathering, signs via editor-export and verifies',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final source = _serverResignPng(_solidPng(256, 256, 10, 20, 240), 'src');
      final mask = _rectMaskPng(256, 256, x1: 96, y1: 96, x2: 160, y2: 160);
      final rawGenerated = ImageMetadataContainerCodec.embedTextChunks(
        _solidPng(256, 256, 240, 20, 10),
        {
          'Comment': jsonEncode({
            'prompt': 'crimson flower',
            'width': 256,
            'height': 256,
          }),
          'Description': 'crimson flower',
          'Software': 'NovelAI',
          'Source': 'NovelAI Diffusion V4.5',
        },
      );
      final serverFinal = _serverResignPng(rawGenerated, 'server-inpaint');
      final previewBytes = _solidPng(64, 64, 100, 100, 100);
      final streamPayload = BytesBuilder(copy: false)
        ..add(
          _frame({
            'event_type': 'intermediate',
            'samp_ix': 0,
            'step_ix': 5,
            'image': previewBytes,
          }),
        )
        ..add(
          _frame({
            'event_type': 'final',
            'samp_ix': 0,
            'image': serverFinal,
          }),
        );

      env.api.handler = (options, body) async {
        expect(options.uri.path, '/ai/generate-image-stream');
        expect(body['action'], 'infill');
        final reqParams = body['parameters'] as Map<String, dynamic>;
        expect(reqParams['add_original_image'], isFalse);
        expect(reqParams['width'], 256);
        expect(reqParams['height'], 256);
        return ResponseBody.fromBytes(
          streamPayload.takeBytes(),
          200,
          headers: {
            'content-type': ['application/x-msgpack'],
          },
        );
      };

      final placements = <FocusedStreamPreviewPlacement?>[];
      final images = await LfnGeneration(env.session).generate(
        params.copyWith(
          action: ImageGenerationAction.infill,
          width: 256,
          height: 256,
          sourceImage: source,
          maskImage: mask,
        ),
        streamPreviewEnabled: true,
        onPreview: (
          bytes,
          progress, {
          int sampleIndex = 0,
          int? currentStep,
          int? totalSteps,
          FocusedStreamPreviewPlacement? focusedPreviewPlacement,
        }) {
          placements.add(focusedPreviewPlacement);
        },
      );

      expect(placements, hasLength(1));
      expect(placements.single, isNotNull);
      expect(placements.single!.xPercent, 0);
      expect(placements.single!.yPercent, 0);
      expect(placements.single!.widthPercent, 1);
      expect(placements.single!.heightPercent, 1);

      expect(env.cookie.editorExports, hasLength(1));
      expect(
        env.cookie.editorExportHeaders.single['X-LFN-Export-Source'],
        'editor',
      );
      expect(env.cookie.verifiedBytes, hasLength(1));
      expect(images.single, orderedEquals(env.cookie.verifiedBytes.single));
      expect(await LfnOriginalLease.require(images.single), isNotNull);

      final decoded = img.decodePng(images.single)!;
      expect((decoded.width, decoded.height), (256, 256));
      final corner = decoded.getPixel(4, 4);
      expect((corner.r, corner.g, corner.b), (10, 20, 240));
      final center = decoded.getPixel(128, 128);
      expect((center.r, center.g, center.b), (240, 20, 10));

      final metadata = ImageMetadataContainerCodec.extractPngTextData(
        images.single,
      );
      expect(metadata['Description'], 'crimson flower');
      expect(metadata['Software'], 'NovelAI');
      expect(metadata['Source'], 'NovelAI Diffusion V4.5');
      expect(jsonDecode(metadata['Comment']!)['prompt'], 'crimson flower');
    },
  );

  test(
    'LFN regular outpaint (isOutpaint=true, non-focused) pastes back unmasked pixels and re-signs via editor-export',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final source = _solidPng(256, 256, 15, 25, 35);
      final mask = _rectMaskPng(256, 256, x1: 0, y1: 0, x2: 64, y2: 256);
      final serverFinal = _serverResignPng(
        _solidPng(256, 256, 200, 180, 160),
        'server-outpaint',
      );
      final streamPayload = BytesBuilder(copy: false)
        ..add(
          _frame({
            'event_type': 'intermediate',
            'samp_ix': 0,
            'step_ix': 2,
            'image': _solidPng(64, 64, 80, 80, 80),
          }),
        )
        ..add(
          _frame({
            'event_type': 'final',
            'samp_ix': 0,
            'image': serverFinal,
          }),
        );

      env.api.handler = (options, body) async {
        final reqParams = body['parameters'] as Map<String, dynamic>;
        expect(reqParams['add_original_image'], isFalse);
        return ResponseBody.fromBytes(
          streamPayload.takeBytes(),
          200,
          headers: {
            'content-type': ['application/x-msgpack'],
          },
        );
      };

      final placements = <FocusedStreamPreviewPlacement?>[];
      final images = await LfnGeneration(env.session).generate(
        params.copyWith(
          action: ImageGenerationAction.infill,
          isOutpaint: true,
          width: 256,
          height: 256,
          sourceImage: source,
          maskImage: mask,
        ),
        streamPreviewEnabled: true,
        focusedInpaintEnabled: false,
        onPreview: (
          bytes,
          progress, {
          int sampleIndex = 0,
          int? currentStep,
          int? totalSteps,
          FocusedStreamPreviewPlacement? focusedPreviewPlacement,
        }) {
          placements.add(focusedPreviewPlacement);
        },
      );

      expect(placements, hasLength(1));
      expect(placements.single, isNotNull);
      expect(placements.single!.xPercent, 0);
      expect(placements.single!.yPercent, 0);
      expect(placements.single!.widthPercent, 1);
      expect(placements.single!.heightPercent, 1);
      expect(env.cookie.editorExports, hasLength(1));
      expect(
        env.cookie.editorExportHeaders.single['X-LFN-Export-Source'],
        'editor',
      );
      expect(env.cookie.verifiedBytes, hasLength(1));
      expect(images.single, orderedEquals(env.cookie.verifiedBytes.single));
      expect(await LfnOriginalLease.require(images.single), isNotNull);

      final decoded = img.decodePng(images.single)!;
      final generatedStrip = decoded.getPixel(16, 128);
      expect((generatedStrip.r, generatedStrip.g, generatedStrip.b), (200, 180, 160));
      final keptOriginal = decoded.getPixel(192, 128);
      expect((keptOriginal.r, keptOriginal.g, keptOriginal.b), (15, 25, 35));
    },
  );

  test(
    'LFN focused inpaint on >3.14MP source sends cropped target size, pastes onto full canvas, signs and verifies',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      // 2048x2048 = 4.19 MP (> 3.14 MP limit), small 128x128 mask at center.
      final source = _solidPng(2048, 2048, 20, 220, 40);
      final mask = _rectMaskPng(
        2048,
        2048,
        x1: 960,
        y1: 960,
        x2: 1087,
        y2: 1087,
      );

      int? sentWidth;
      int? sentHeight;
      env.api.handler = (options, body) async {
        final reqParams = body['parameters'] as Map<String, dynamic>;
        expect(reqParams['add_original_image'], isFalse);
        sentWidth = reqParams['width'] as int;
        sentHeight = reqParams['height'] as int;
        expect(sentWidth! * sentHeight!, lessThanOrEqualTo(1048576));
        final generated = ImageMetadataContainerCodec.embedTextChunks(
          _solidPng(sentWidth!, sentHeight!, 230, 10, 220),
          {
            'Comment': jsonEncode({
              'prompt': 'focused gem',
              'width': sentWidth,
              'height': sentHeight,
            }),
          },
        );
        final signed = _serverResignPng(generated, 'focused-server');
        final payload = BytesBuilder(copy: false)
          ..add(
            _frame({
              'event_type': 'intermediate',
              'samp_ix': 0,
              'step_ix': 3,
              'image': _solidPng(64, 64, 150, 50, 150),
            }),
          )
          ..add(
            _frame({
              'event_type': 'final',
              'samp_ix': 0,
              'image': signed,
            }),
          );
        return ResponseBody.fromBytes(
          payload.takeBytes(),
          200,
          headers: {
            'content-type': ['application/x-msgpack'],
          },
        );
      };

      FocusedStreamPreviewPlacement? placement;
      final images = await LfnGeneration(env.session).generate(
        params.copyWith(
          action: ImageGenerationAction.infill,
          width: 2048,
          height: 2048,
          sourceImage: source,
          maskImage: mask,
        ),
        streamPreviewEnabled: true,
        focusedInpaintEnabled: true,
        minimumContextMegaPixels: 64.0,
        onPreview: (
          bytes,
          progress, {
          int sampleIndex = 0,
          int? currentStep,
          int? totalSteps,
          FocusedStreamPreviewPlacement? focusedPreviewPlacement,
        }) {
          placement = focusedPreviewPlacement;
        },
      );

      expect(sentWidth, isNotNull);
      expect(sentHeight, isNotNull);
      expect(sentWidth, lessThan(2048));
      expect(placement, isNotNull);
      expect(placement!.widthPercent, lessThan(1.0));
      expect(placement!.heightPercent, lessThan(1.0));
      expect(env.cookie.editorExports, hasLength(1));
      expect(env.cookie.verifiedBytes, hasLength(1));
      expect(await LfnOriginalLease.require(images.single), isNotNull);

      final decoded = img.decodePng(images.single)!;
      expect((decoded.width, decoded.height), (2048, 2048));
      final corner = decoded.getPixel(16, 16);
      expect((corner.r, corner.g, corner.b), (20, 220, 40));
      final center = decoded.getPixel(1024, 1024);
      expect((center.r, center.g, center.b), (230, 10, 220));
      final comment =
          jsonDecode(
                ImageMetadataContainerCodec.extractPngTextData(
                  images.single,
                )['Comment']!,
              )
              as Map<String, dynamic>;
      expect(comment['width'], 2048);
      expect(comment['height'], 2048);
    },
  );

  test(
    'LFN focus outpaint sends framed crop, pastes back onto expanded canvas, signs and verifies',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      // Expanded 1024x512 canvas; left 256px is newly expanded outpaint area.
      final expanded = img.Image(width: 1024, height: 512, numChannels: 4);
      img.fill(expanded, color: img.ColorRgba8(20, 30, 40, 255));
      img.fillRect(
        expanded,
        x1: 0,
        y1: 0,
        x2: 255,
        y2: 511,
        color: img.ColorRgba8(0, 0, 0, 255),
      );
      final source = Uint8List.fromList(img.encodePng(expanded, level: 1));
      final mask = _rectMaskPng(1024, 512, x1: 0, y1: 0, x2: 255, y2: 511);

      int? sentWidth;
      int? sentHeight;
      env.api.handler = (options, body) async {
        final reqParams = body['parameters'] as Map<String, dynamic>;
        sentWidth = reqParams['width'] as int;
        sentHeight = reqParams['height'] as int;
        final signed = _serverResignPng(
          _solidPng(sentWidth!, sentHeight!, 240, 220, 30),
          'focus-outpaint-server',
        );
        return ResponseBody.fromBytes(
          _zipPngs([signed]),
          200,
          headers: {
            'content-type': ['application/zip'],
          },
        );
      };

      final images = await LfnGeneration(env.session).generate(
        params.copyWith(
          action: ImageGenerationAction.infill,
          isOutpaint: true,
          width: 1024,
          height: 512,
          sourceImage: source,
          maskImage: mask,
        ),
        streamPreviewEnabled: false,
        focusedInpaintEnabled: true,
        focusedContextCrop: const Rect.fromLTWH(0, 0, 512, 512),
      );

      expect((sentWidth, sentHeight), (1024, 1024));
      expect(env.cookie.editorExports, hasLength(1));
      expect(env.cookie.verifiedBytes, hasLength(1));
      expect(await LfnOriginalLease.require(images.single), isNotNull);

      final decoded = img.decodePng(images.single)!;
      expect((decoded.width, decoded.height), (1024, 512));
      final untouchedRight = decoded.getPixel(900, 256);
      expect((untouchedRight.r, untouchedRight.g, untouchedRight.b), (20, 30, 40));
      final outpaintedLeft = decoded.getPixel(64, 256);
      expect((outpaintedLeft.r, outpaintedLeft.g, outpaintedLeft.b), (240, 220, 30));
    },
  );

  test(
    'LfnCompositedPngUtils losslessly recompresses oversized PNG while preserving tEXt, iTXt and zTXt metadata',
    () async {
      // Build a 192x192 gradient+stripe image whose level-1 encoding is noticeably
      // larger than level-6/9.
      final image = img.Image(width: 192, height: 192, numChannels: 4);
      for (var y = 0; y < image.height; y++) {
        for (var x = 0; x < image.width; x++) {
          image.setPixelRgba(
            x,
            y,
            (x * 7 + y * 3) & 0xff,
            (x * 11 ^ y * 5) & 0xff,
            ((x + y) * 13) & 0xff,
            255,
          );
        }
      }
      final level1 = Uint8List.fromList(img.encodePng(image, level: 1));
      final withText = ImageMetadataContainerCodec.embedTextChunks(level1, {
        'Comment': jsonEncode({'prompt': 'starry meadow', 'seed': 77}),
        'Description': '星空と草原',
        'Software': 'NovelAI',
        'Source': 'NovelAI Diffusion V4.5',
      });
      final withAllMeta = _insertZtxtChunk(withText, 'CustomZtxt', 'compressed-meta');
      final level9Baseline = Uint8List.fromList(img.encodePng(image, level: 9));
      expect(withAllMeta.length, greaterThan(level9Baseline.length));

      final threshold = withAllMeta.length - 1;
      final recompressed = await LfnCompositedPngUtils.ensureWithinByteLimit(
        withAllMeta,
        maxBytes: threshold,
      );

      expect(recompressed.length, lessThan(withAllMeta.length));
      expect(recompressed.length, lessThanOrEqualTo(threshold));

      // Verify pixel-for-pixel lossless fidelity.
      final beforePixels = img.decodePng(withAllMeta)!;
      final afterPixels = img.decodePng(recompressed)!;
      expect(
        (afterPixels.width, afterPixels.height),
        (beforePixels.width, beforePixels.height),
      );
      for (var y = 0; y < beforePixels.height; y += 7) {
        for (var x = 0; x < beforePixels.width; x += 7) {
          final a = beforePixels.getPixel(x, y);
          final b = afterPixels.getPixel(x, y);
          expect((b.r, b.g, b.b, b.a), (a.r, a.g, a.b, a.a));
        }
      }

      // Verify all tEXt, iTXt and zTXt chunks survived intact.
      final meta = ImageMetadataContainerCodec.extractPngTextData(recompressed);
      expect(jsonDecode(meta['Comment']!)['prompt'], 'starry meadow');
      expect(meta['Description'], '星空と草原');
      expect(meta['Software'], 'NovelAI');
      expect(meta['Source'], 'NovelAI Diffusion V4.5');
      expect(meta['CustomZtxt'], 'compressed-meta');
    },
  );

  test(
    'editor-export signing is fail-closed and never returns unsigned bytes',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final source = _solidPng(128, 128, 10, 20, 240);
      final mask = _rectMaskPng(128, 128, x1: 32, y1: 32, x2: 96, y2: 96);
      final serverFinal = _serverResignPng(
        _solidPng(128, 128, 240, 20, 10),
        'inpaint-fail-closed',
      );
      env.api.handler = (options, body) async => ResponseBody.fromBytes(
        _zipPngs([serverFinal]),
        200,
        headers: {
          'content-type': ['application/zip'],
        },
      );
      env.cookie.editorExportHandler = (_, _) => ResponseBody.fromString(
        '{"message":"signing failed"}',
        502,
        headers: {
          'content-type': ['application/json'],
        },
      );

      await expectLater(
        LfnGeneration(env.session).generate(
          params.copyWith(
            action: ImageGenerationAction.infill,
            width: 128,
            height: 128,
            sourceImage: source,
            maskImage: mask,
          ),
          streamPreviewEnabled: false,
        ),
        throwsA(code('generation_outcome_unknown')),
      );
      expect(env.cookie.editorExports, hasLength(1));
      expect(env.cookie.verifiedBytes, isEmpty);

      // Unsigned server image fails immediately without calling editor-export.
      env.cookie.editorExports.clear();
      final unsignedServer = _solidPng(128, 128, 240, 20, 10);
      expect(
        LfnImageContainer.inspect(unsignedServer),
        LfnImageContainer.ordinary,
      );
      await expectLater(
        LfnApiStreamDecoder.decodeBuffered(
          session: env.session,
          bytes: _zipPngs([unsignedServer]),
          expectedSamples: 1,
          check: () {},
        ),
        throwsA(code('artifact_signature_missing')),
      );
      expect(env.cookie.editorExports, isEmpty);
    },
  );

  test(
    'EmptyInpaintMaskException propagates directly on LFN without charging',
    () async {
      final env = await _createSession();
      addTearDown(env.session.close);

      final source = _solidPng(128, 128, 10, 20, 30);
      final emptyMask = _solidPng(128, 128, 0, 0, 0);

      await expectLater(
        LfnGeneration(env.session).generate(
          params.copyWith(
            action: ImageGenerationAction.infill,
            width: 128,
            height: 128,
            sourceImage: source,
            maskImage: emptyMask,
          ),
          streamPreviewEnabled: true,
        ),
        throwsA(isA<EmptyInpaintMaskException>()),
      );
      expect(env.api.requests, isEmpty);
      expect(env.cookie.editorExports, isEmpty);
    },
  );
}
