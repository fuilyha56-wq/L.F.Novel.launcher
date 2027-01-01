import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_generation_api_service.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_generation_transport.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_backend.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_band_writer.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_exception.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_plan.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_request.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_service.dart';

Uint8List _makeSolidPng(int width, int height, int r, int g, int b) {
  final rgb = Uint8List(width * height * 3);
  for (var i = 0; i < rgb.length; i += 3) {
    rgb[i] = r;
    rgb[i + 1] = g;
    rgb[i + 2] = b;
  }
  return TiledUpscaleBandWriter.encodeBytes(
    rgb,
    width: width,
    height: height,
    channels: 3,
  );
}

Uint8List _makeWatermarkedPng(int width, int height, String payloadText) {
  final tempDir = Directory.systemTemp.createTempSync('wm_fixture_');
  try {
    final file = File('${tempDir.path}/wm.png');
    final carrier = Uint8List.fromList(
      ascii.encode('LFN-Watermark\x00$payloadText'),
    );
    final writer = TiledUpscaleBandWriter(
      file,
      width,
      height,
      channels: 3,
      textChunkData: carrier,
    );
    final row = Uint8List(width * 3)..fillRange(0, width * 3, 128);
    for (var y = 0; y < height; y++) {
      writer.writeRow(row);
    }
    writer.finish();
    return file.readAsBytesSync();
  } finally {
    tempDir.deleteSync(recursive: true);
  }
}

Uint8List _zipPng(Uint8List pngBytes) {
  final archive = Archive()
    ..addFile(ArchiveFile('image_0.png', pngBytes.length, pngBytes));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

class _RecordedHttpRequest {
  _RecordedHttpRequest({
    required this.method,
    required this.path,
    required this.headers,
    required this.bytes,
  });

  final String method;
  final String path;
  final Map<String, dynamic> headers;
  final Uint8List bytes;

  Map<String, dynamic> get jsonBody =>
      jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
}

class _MockHttpAdapter implements HttpClientAdapter {
  _MockHttpAdapter(this.handler);

  final Future<ResponseBody> Function(_RecordedHttpRequest req) handler;
  final requests = <_RecordedHttpRequest>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = BytesBuilder(copy: false);
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        body.add(chunk);
      }
    }
    final recorded = _RecordedHttpRequest(
      method: options.method,
      path: options.uri.path,
      headers: Map<String, dynamic>.from(options.headers),
      bytes: body.takeBytes(),
    );
    requests.add(recorded);
    return handler(recorded);
  }

  @override
  void close({bool force = false}) {}
}

Future<({LfnSession session, _MockHttpAdapter web, _MockHttpAdapter api})>
_createTestLfnSession({
  required bool supportsApiKeys,
  required Future<ResponseBody> Function(_RecordedHttpRequest req) onApi,
  Future<ResponseBody> Function(_RecordedHttpRequest req)? onWebExtra,
}) async {
  late _MockHttpAdapter webAdapter;
  webAdapter = _MockHttpAdapter((req) async {
    if (req.path == '/api/auth/login') {
      return ResponseBody.fromString(
        '{}',
        200,
        headers: const <String, List<String>>{
          'set-cookie': <String>['lfn_session=test_cookie; Max-Age=3600; Path=/; Secure'],
        },
      );
    }
    if (req.path == '/api/wallet') {
      return ResponseBody.fromString(
        jsonEncode(<String, dynamic>{
          'capabilities': <String, dynamic>{
            'auth': <String, dynamic>{
              'provider': supportsApiKeys ? 'newapi' : 'local',
              'keys': supportsApiKeys,
            },
          },
        }),
        200,
      );
    }
    if (req.path == '/api/keys' && req.method == 'GET') {
      return ResponseBody.fromString(
        jsonEncode(<String, dynamic>{
          'items': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 42,
              'name': 'lfn-launcher-api',
              'status': 1,
              'expired_time': -1,
              'unlimited_quota': true,
            },
          ],
        }),
        200,
      );
    }
    if (req.path == '/api/keys/42/key' && req.method == 'POST') {
      return ResponseBody.fromString(
        jsonEncode(<String, dynamic>{'key': 'sk-test-tiled-key'}),
        200,
      );
    }
    if (onWebExtra != null) {
      return onWebExtra(req);
    }
    return ResponseBody.fromString('{}', 404);
  });

  final apiAdapter = _MockHttpAdapter(onApi);
  final client = LfnClient('https://lfn.invalid', adapter: webAdapter);
  await client.post('/api/auth/login');
  final session = LfnSession(
    accountId: 'acc-1',
    ownerId: '77',
    displayName: 'Tester',
    epoch: 1,
    client: client,
    onExpired: () {},
    apiAdapter: apiAdapter,
  );
  return (session: session, web: webAdapter, api: apiAdapter);
}

class _FakeNaiApiService extends Fake implements NAIImageGenerationApiService {
  final receivedParams = <ImageParams>[];
  int activeCalls = 0;
  int peakActiveCalls = 0;

  @override
  NaiGenerationCancellationLease createCancellationLease() =>
      NaiGenerationCancellationLease();

  @override
  void cancelGeneration([NaiGenerationCancellationLease? lease]) {}

  @override
  void releaseCancellationLease(NaiGenerationCancellationLease lease) {}

  @override
  Future<List<Uint8List>> generateImageCancellable(
    ImageParams params, {
    void Function(int, int)? onProgress,
    bool focusedInpaintEnabled = false,
    double minimumContextMegaPixels = 88.0,
    Rect? focusedSelectionRect,
    Rect? focusedContextCrop,
    NaiGenerationCancellationLease? cancellationLease,
  }) async {
    activeCalls++;
    peakActiveCalls = math.max(peakActiveCalls, activeCalls);
    receivedParams.add(params);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    activeCalls--;
    return <Uint8List>[_makeSolidPng(params.width, params.height, 90, 140, 190)];
  }
}

class _ScriptedBackend implements TiledUpscaleTileBackend {
  _ScriptedBackend({
    required this.onRenderTile,
    this.concurrency = 3,
  });

  final Future<Uint8List> Function(TiledUpscaleTileInput input, int attempt)
  onRenderTile;
  final int concurrency;

  final attemptsByTile = <int, int>{};
  int active = 0;
  int peakActive = 0;

  @override
  TiledUpscaleBackendKind get kind => TiledUpscaleBackendKind.lfn;

  @override
  void guardSource(Uint8List sourceBytes) {}

  @override
  Future<List<TiledUpscaleModelOption>> loadAvailableModels({
    CancelToken? cancelToken,
  }) async => officialNaiTiledUpscaleModels();

  @override
  Future<int> resolveConcurrency(
    TiledUpscaleRequest request, {
    CancelToken? cancelToken,
  }) async => concurrency;

  @override
  Future<TiledUpscaleQuote> quote({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    CancelToken? cancelToken,
  }) async => TiledUpscaleQuote.forNai(
    plan: plan,
    request: request,
    isOpus: true,
  );

  @override
  Future<Uint8List> renderTile(
    TiledUpscaleTileInput input, {
    CancelToken? cancelToken,
  }) async {
    final attempt = (attemptsByTile[input.tile.index] ?? 0) + 1;
    attemptsByTile[input.tile.index] = attempt;
    active++;
    peakActive = math.max(peakActive, active);
    try {
      return await onRenderTile(input, attempt);
    } finally {
      active--;
    }
  }

  @override
  Future<({Uint8List? bytes, bool signed})> watermarkStitchedPng(
    File stitchedPngFile, {
    CancelToken? cancelToken,
  }) async => (bytes: null, signed: false);
}

void main() {
  group('LfnTiledUpscaleBackend zero-cloud-storage & payload contracts', () {
    test('uses ONLY /ai/generate-image + /api/images/editor-export, never /operate or /tiled-upscale/*', () async {
      final idempotencyKeys = <String>{};
      var activeTiles = 0;
      var peakTiles = 0;
      Uint8List? exportedWatermarkBytes;
      Map<String, dynamic>? exportHeaders;

      final env = await _createTestLfnSession(
        supportsApiKeys: true,
        onApi: (req) async {
          expect(req.path, '/ai/generate-image');
          expect(req.headers['authorization'], 'Bearer sk-test-tiled-key');
          expect(req.headers['Accept'], 'application/zip');
          final key = req.headers['Idempotency-Key'] as String?;
          expect(key, isNotNull);
          expect(key, isNotEmpty);
          idempotencyKeys.add(key!);

          final body = req.jsonBody;
          expect(body['action'], 'img2img');
          expect(body['model'], ImageModels.animeDiffusionV45Full);
          expect(
            body['input'],
            contains('preserve the source composition, subject identity'),
          );

          final params = body['parameters'] as Map<String, dynamic>;
          expect(params.containsKey('controlnet_strength'), isFalse);
          expect(params.containsKey('cache_secret_key'), isFalse);
          expect(params['n_samples'], 1);
          expect(params['qualityToggle'], isFalse);
          expect(params['ucPreset'], 3);
          expect(params['legacy'], isFalse);
          expect(params['add_original_image'], isTrue);
          expect(params['params_version'], 3);
          expect(params['noise'], 0.0);
          expect(params['v4_prompt'], isA<Map<String, dynamic>>());
          expect(params['v4_negative_prompt'], isA<Map<String, dynamic>>());

          activeTiles++;
          peakTiles = math.max(peakTiles, activeTiles);
          await Future<void>.delayed(const Duration(milliseconds: 10));
          activeTiles--;

          final w = params['width'] as int;
          final h = params['height'] as int;
          return ResponseBody.fromBytes(
            _zipPng(_makeSolidPng(w, h, 80, 120, 160)),
            200,
            headers: const <String, List<String>>{
              Headers.contentTypeHeader: <String>['application/zip'],
            },
          );
        },
        onWebExtra: (req) async {
          if (req.path == '/api/image-capacity') {
            return ResponseBody.fromString(
              jsonEncode(<String, dynamic>{
                'available': true,
                'capacity': <String, dynamic>{
                  'total': 6,
                  'v5': 2,
                  'v45': 2,
                  'anlas': 2,
                  'v5_and_anlas': 1,
                  'v45_and_anlas': 1,
                  'concurrency': 2,
                },
              }),
              200,
            );
          }
          if (req.path == '/api/images/editor-export') {
            exportHeaders = req.headers;
            final decoded = img.decodePng(req.bytes);
            expect(decoded, isNotNull);
            exportedWatermarkBytes = _makeWatermarkedPng(
              decoded!.width,
              decoded.height,
              'signed-export-proof',
            );
            return ResponseBody.fromBytes(
              exportedWatermarkBytes!,
              200,
              headers: const <String, List<String>>{
                Headers.contentTypeHeader: <String>['image/png'],
                'x-lfn-watermark': <String>['embedded'],
              },
            );
          }
          fail('Unexpected web endpoint called: ${req.path}');
        },
      );
      addTearDown(env.session.close);

      // LFN backend MUST allow LFN-watermarked source inputs!
      final watermarkedSourceBytes = _makeWatermarkedPng(
        600,
        600,
        'existing-lfn-origin',
      );
      final source = await TiledUpscaleSource.fromBytes(watermarkedSourceBytes);
      expect(source.hasLfnMarker, isTrue);

      final outDir = Directory.systemTemp.createTempSync('lfn_tiled_out_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final backend = LfnTiledUpscaleBackend(env.session);
      final indexed = <String>[];
      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (path, w, h) async => indexed.add('$path:${w}x$h'),
        tempBaseDirectory: outDir,
      );

      final result = await service.run(
        source: source,
        request: const TiledUpscaleRequest(
          scale: 2,
          model: ImageModels.animeDiffusionV45Full,
          prompt: 'anime landscape',
          negativePrompt: 'blurry',
          seed: 12345,
        ),
        backend: backend,
        includeOutputBytes: true,
      );

      // 600x600 @ 2x = 1200x1200 -> 2x2 = 4 tiles.
      expect(result.plan.tileCount, 4);
      expect(result.width, 1200);
      expect(result.height, 1200);
      expect(result.seed, 12345);
      expect(result.watermarkSigned, isTrue);
      expect(File(result.savedPath).existsSync(), isTrue);
      expect(File(result.savedPath).readAsBytesSync(), orderedEquals(exportedWatermarkBytes!));
      expect(indexed, ['${result.savedPath}:1200x1200']);

      // Concurrency strictly honored (/api/image-capacity v45 = 2).
      expect(peakTiles, lessThanOrEqualTo(2));
      expect(idempotencyKeys, hasLength(4));

      // Verify zero cloud/history endpoints were touched.
      final allPaths = <String>[
        ...env.web.requests.map((r) => r.path),
        ...env.api.requests.map((r) => r.path),
      ];
      expect(allPaths, isNot(contains('/api/images/operate')));
      expect(
        allPaths.any((p) => p.contains('/tiled-upscale')),
        isFalse,
      );
      expect(env.api.requests.every((r) => r.path == '/ai/generate-image'), isTrue);
      expect(exportHeaders?['X-LFN-Export-Source'], 'editor');
    });

    test('skips /api/images/editor-export when stitched PNG exceeds maxWatermarkBytes', () async {
      var editorExportCalled = false;
      final env = await _createTestLfnSession(
        supportsApiKeys: true,
        onApi: (req) async {
          final params = req.jsonBody['parameters'] as Map<String, dynamic>;
          return ResponseBody.fromBytes(
            _zipPng(
              _makeSolidPng(
                params['width'] as int,
                params['height'] as int,
                100,
                100,
                100,
              ),
            ),
            200,
            headers: const <String, List<String>>{
              Headers.contentTypeHeader: <String>['application/zip'],
            },
          );
        },
        onWebExtra: (req) async {
          if (req.path == '/api/image-capacity') {
            return ResponseBody.fromString('{"available":false}', 200);
          }
          if (req.path == '/api/images/editor-export') {
            editorExportCalled = true;
          }
          return ResponseBody.fromString('{}', 404);
        },
      );
      addTearDown(env.session.close);

      final source = await TiledUpscaleSource.fromBytes(
        _makeSolidPng(128, 128, 50, 60, 70),
      );
      final outDir = Directory.systemTemp.createTempSync('lfn_tiled_big_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      // Force maxWatermarkBytes = 10 bytes to simulate > 128 MiB stitched PNG.
      final backend = LfnTiledUpscaleBackend(
        env.session,
        maxWatermarkBytes: 10,
      );
      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: outDir,
      );

      final result = await service.run(
        source: source,
        request: const TiledUpscaleRequest(
          scale: 2,
          model: ImageModels.animeDiffusionV5FullMedium,
        ),
        backend: backend,
      );

      expect(editorExportCalled, isFalse);
      expect(result.watermarkSigned, isFalse);
      expect(File(result.savedPath).existsSync(), isTrue);
      // Verify V5 Medium sent steps=14 and params_version=4.
      final sentParams =
          env.api.requests.single.jsonBody['parameters'] as Map<String, dynamic>;
      expect(sentParams['steps'], 14);
      expect(sentParams['params_version'], 4);
    });

    test('falls back to /api/images/operate with _lfnSkipServerHistory=true when authProvider is local', () async {
      final operatePayloads = <Map<String, dynamic>>[];
      final env = await _createTestLfnSession(
        supportsApiKeys: false,
        onApi: (_) async => fail('Must not call /ai/generate-image in local auth mode'),
        onWebExtra: (req) async {
          if (req.path == '/api/image-capacity') {
            return ResponseBody.fromString('{"available":false}', 200);
          }
          if (req.path == '/api/images/operate') {
            final body = req.jsonBody;
            operatePayloads.add(body);
            final png = _makeSolidPng(
              body['width'] as int,
              body['height'] as int,
              70,
              80,
              90,
            );
            return ResponseBody.fromString(
              jsonEncode(<String, dynamic>{
                'image': 'data:image/png;base64,${base64Encode(png)}',
              }),
              200,
            );
          }
          if (req.path == '/api/images/editor-export') {
            return ResponseBody.fromBytes(
              req.bytes,
              200,
              headers: const <String, List<String>>{
                Headers.contentTypeHeader: <String>['image/png'],
              },
            );
          }
          return ResponseBody.fromString('{}', 404);
        },
      );
      addTearDown(env.session.close);

      final source = await TiledUpscaleSource.fromBytes(
        _makeSolidPng(128, 128, 30, 40, 50),
      );
      final outDir = Directory.systemTemp.createTempSync('lfn_tiled_local_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: outDir,
      );

      final result = await service.run(
        source: source,
        request: const TiledUpscaleRequest(
          scale: 2,
          model: 'nai-v4.5-full',
        ),
        backend: LfnTiledUpscaleBackend(env.session),
      );

      expect(result.plan.tileCount, 1);
      expect(operatePayloads, hasLength(1));
      expect(operatePayloads.single['_lfnSkipServerHistory'], isTrue);
      expect(operatePayloads.single['operation'], 'img2img');
      expect(operatePayloads.single['model'], 'nai-v4.5-full');
    });
  });

  group('NaiTiledUpscaleBackend guards & sequential execution', () {
    test('rejects suspect LFN source images with tiled_protected_source before any API call', () async {
      final apiService = _FakeNaiApiService();
      final backend = NaiTiledUpscaleBackend(apiService, isOpus: true);
      final singleCarrier = _makeWatermarkedPng(200, 200, 'dup-carrier');
      // Append raw marker bytes after IEND so container inspection marks suspect.
      final suspectBytes = Uint8List.fromList([
        ...singleCarrier,
        ...utf8.encode('LFN-Watermark\x00extra'),
      ]);
      final source = await TiledUpscaleSource.fromBytes(suspectBytes);
      final outDir = Directory.systemTemp.createTempSync('nai_tiled_guard_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: outDir,
      );

      await expectLater(
        service.run(
          source: source,
          request: const TiledUpscaleRequest(
            scale: 2,
            model: ImageModels.animeDiffusionV45Full,
          ),
          backend: backend,
        ),
        throwsA(
          isA<TiledUpscaleException>().having(
            (e) => e.code,
            'code',
            TiledUpscaleException.protectedSource,
          ),
        ),
      );
      expect(apiService.receivedParams, isEmpty);
    });

    test('strips valid LFN carrier before tile upload and writes opaque carrier back onto stitched PNG', () async {
      final apiService = _FakeNaiApiService();
      final backend = NaiTiledUpscaleBackend(apiService, isOpus: true);
      final source = await TiledUpscaleSource.fromBytes(
        _makeWatermarkedPng(200, 200, 'official-tiled-carrier'),
      );
      final outDir = Directory.systemTemp.createTempSync('nai_tiled_carrier_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: outDir,
      );

      final result = await service.run(
        source: source,
        request: const TiledUpscaleRequest(
          scale: 2,
          model: ImageModels.animeDiffusionV45Full,
        ),
        backend: backend,
      );

      expect(apiService.receivedParams, isNotEmpty);
      for (final params in apiService.receivedParams) {
        expect(
          LfnImageContainer.inspect(params.sourceImage!),
          LfnImageContainer.ordinary,
        );
      }
      expect(result.watermarkSigned, isFalse);
      final savedBytes = await File(result.savedPath).readAsBytes();
      Uint8List? carrier;
      expect(
        LfnImageContainer.inspect(
          savedBytes,
          onCarrier: (start, end) => carrier = savedBytes.sublist(start, end),
        ),
        LfnImageContainer.carrier,
      );
      expect(
        carrier,
        orderedEquals(utf8.encode('LFN-Watermark\x00official-tiled-carrier')),
      );
    });

    test('executes ordinary images sequentially with concurrency strictly locked to 1', () async {
      final apiService = _FakeNaiApiService();
      final backend = NaiTiledUpscaleBackend(apiService, isOpus: true);
      final source = await TiledUpscaleSource.fromBytes(
        _makeSolidPng(600, 600, 120, 130, 140),
      );
      final outDir = Directory.systemTemp.createTempSync('nai_tiled_run_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: outDir,
      );

      final result = await service.run(
        source: source,
        request: const TiledUpscaleRequest(
          scale: 2,
          model: ImageModels.animeDiffusionV45Full,
          concurrency: 4, // Must still be locked to 1 for official NAI.
          seed: 777,
        ),
        backend: backend,
      );

      expect(result.plan.tileCount, 4);
      expect(result.watermarkSigned, isFalse);
      expect(apiService.receivedParams, hasLength(4));
      expect(apiService.peakActiveCalls, 1);
      expect(
        apiService.receivedParams.every(
          (p) => p.action == ImageGenerationAction.img2img,
        ),
        isTrue,
      );
      expect(File(result.savedPath).existsSync(), isTrue);
    });
  });

  group('TiledUpscaleService retries, cache resume, cancel, and Riverpod activity', () {
    test('auto-retries ONLY 429 (honoring Retry-After up to 2 retries), NEVER auto-retries 5xx, and caches completed tiles for retry', () async {
      final delays = <Duration>[];
      var failTile2Once = true;

      final backend = _ScriptedBackend(
        concurrency: 1,
        onRenderTile: (input, attempt) async {
          if (input.tile.index == 1 && attempt <= 2) {
            throw const TiledUpscaleException(
              TiledUpscaleException.rateLimit,
              status: 429,
              retryAfter: 3,
            );
          }
          if (input.tile.index == 2 && failTile2Once) {
            failTile2Once = false;
            throw const TiledUpscaleException(
              TiledUpscaleException.apiUnavailable,
              status: 502,
            );
          }
          return _makeSolidPng(
            input.tile.modelWidth,
            input.tile.modelHeight,
            100,
            110,
            120,
          );
        },
      );

      final source = await TiledUpscaleSource.fromBytes(
        _makeSolidPng(600, 600, 100, 110, 120),
      );
      final outDir = Directory.systemTemp.createTempSync('tiled_retry_cache_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        delay: (d) async => delays.add(d),
        tempBaseDirectory: outDir,
      );

      const request = TiledUpscaleRequest(
        scale: 2,
        model: ImageModels.animeDiffusionV45Full,
        seed: 555,
      );

      final cache = await service.createSessionCache(
        source: source,
        request: request,
        backend: backend,
      );
      addTearDown(cache.dispose);

      // First run: tile 0 succeeds, tile 1 hits 429 twice and succeeds on 3rd
      // attempt, tile 2 hits 502 and MUST NOT auto-retry!
      await expectLater(
        service.run(
          source: source,
          request: request,
          backend: backend,
          sessionCache: cache,
        ),
        throwsA(
          isA<TiledUpscaleException>()
              .having(
                (e) => e.code,
                'code',
                TiledUpscaleException.partialFailure,
              )
              .having((e) => e.failedTileIndices, 'failedTileIndices', [2]),
        ),
      );

      // 429 honored Retry-After=3 twice.
      expect(delays, const [Duration(seconds: 3), Duration(seconds: 3)]);
      // Tile 2 was attempted strictly ONCE (never auto-retried on 502!).
      expect(backend.attemptsByTile[0], 1);
      expect(backend.attemptsByTile[1], 3);
      expect(backend.attemptsByTile[2], 1);
      expect(backend.attemptsByTile[3], isNull);
      // Completed tiles 0 and 1 are preserved on disk.
      expect(cache.completedIndices, {0, 1});
      expect(cache.hasCompletedTile(0), isTrue);
      expect(cache.hasCompletedTile(1), isTrue);

      // Explicit retry with the same cache MUST NOT re-request tiles 0 or 1!
      final result = await service.run(
        source: source,
        request: request,
        backend: backend,
        sessionCache: cache,
      );

      expect(backend.attemptsByTile[0], 1); // Never double-charged!
      expect(backend.attemptsByTile[1], 3); // Never double-charged!
      expect(backend.attemptsByTile[2], 2); // Retried once!
      expect(backend.attemptsByTile[3], 1); // Executed remaining tile!
      expect(File(result.savedPath).existsSync(), isTrue);
      // Cache cleaned up automatically upon full completion.
      expect(cache.isDisposed, isTrue);
    });

    test('cancellation stops cleanly and leaves no committed output or .part files', () async {
      final cancelToken = CancelToken();
      final backend = _ScriptedBackend(
        concurrency: 1,
        onRenderTile: (input, _) async {
          if (input.tile.index == 0) {
            cancelToken.cancel('user_cancelled');
          }
          return _makeSolidPng(
            input.tile.modelWidth,
            input.tile.modelHeight,
            50,
            50,
            50,
          );
        },
      );

      final source = await TiledUpscaleSource.fromBytes(
        _makeSolidPng(600, 600, 50, 50, 50),
      );
      final outDir = Directory.systemTemp.createTempSync('tiled_cancel_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: outDir,
      );

      await expectLater(
        service.run(
          source: source,
          request: const TiledUpscaleRequest(
            scale: 2,
            model: ImageModels.animeDiffusionV45Full,
          ),
          backend: backend,
          cancelToken: cancelToken,
        ),
        throwsA(
          isA<TiledUpscaleException>().having(
            (e) => e.code,
            'code',
            TiledUpscaleException.cancelled,
          ),
        ),
      );

      // Only tile 0 ran before cancellation stopped dispatch.
      expect(backend.attemptsByTile.keys, [0]);
      final upscaleDir = Directory('${outDir.path}/Upscale');
      if (upscaleDir.existsSync()) {
        expect(upscaleDir.listSync(), isEmpty);
      }
    });

    test('tiledUpscaleActivityProvider tracks active runs without waking before first run', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Exists is false prior to first touch (lazy-check friendly for update_provider).
      expect(container.read(tiledUpscaleActivityProvider.exists), isFalse);

      var sawRunningInsideTile = false;
      final backend = _ScriptedBackend(
        concurrency: 1,
        onRenderTile: (input, _) async {
          sawRunningInsideTile =
              container.read(tiledUpscaleActivityProvider) == 1 &&
              container.read(tiledUpscaleIsRunningProvider);
          return _makeSolidPng(
            input.tile.modelWidth,
            input.tile.modelHeight,
            10,
            20,
            30,
          );
        },
      );

      final source = await TiledUpscaleSource.fromBytes(
        _makeSolidPng(128, 128, 10, 20, 30),
      );
      final outDir = Directory.systemTemp.createTempSync('tiled_activity_');
      addTearDown(() => outDir.deleteSync(recursive: true));

      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => outDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: outDir,
        onRunStart: () =>
            container.read(tiledUpscaleActivityProvider.notifier).beginRun(),
        onRunEnd: () =>
            container.read(tiledUpscaleActivityProvider.notifier).endRun(),
      );

      await service.run(
        source: source,
        request: const TiledUpscaleRequest(
          scale: 2,
          model: ImageModels.animeDiffusionV45Full,
        ),
        backend: backend,
      );

      expect(sawRunningInsideTile, isTrue);
      expect(container.read(tiledUpscaleActivityProvider), 0);
      expect(container.read(tiledUpscaleIsRunningProvider), isFalse);
    });
  });
}
