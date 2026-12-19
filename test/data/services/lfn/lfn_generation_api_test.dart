import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/core/lfn/lfn_original_store.dart';
import 'package:lfn_launcher/core/network/dio_client.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_enhancement_api_service.dart';
import 'package:lfn_launcher/data/models/director/director_tool_output.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/auth/lfn_api_key_manager.dart';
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
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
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

class _CookieAdapter implements HttpClientAdapter {
  _CookieAdapter({required this.supportsApiKeys});

  bool supportsApiKeys;
  final List<String> paths = [];
  final List<Uint8List> verifiedBytes = [];
  final List<LfnJson> operateBodies = [];
  int keyCounter = 0;
  String activeKey = 'sk-initial-key';
  String? operateResponseJson;
  bool verifyShaMatch = true;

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
          {'kind': '图像模型', 'id': 'nai-v4.5-full'},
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
}
