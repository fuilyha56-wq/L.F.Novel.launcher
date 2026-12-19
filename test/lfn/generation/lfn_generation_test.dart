import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_model_migration.dart';
import 'package:lfn_launcher/core/utils/nai_resolution_adapter.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/auth/lfn_api_key_manager.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_generation.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_api_client.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';

import '../artifacts/artifact_fixtures.dart';

String _png(Uint8List image) => 'data:image/png;base64,${base64Encode(image)}';

Matcher _fails(String code) =>
    throwsA(isA<LfnException>().having((e) => e.code, 'code', code));

class _Client extends Fake implements LfnClient {
  @override
  final origin = 'https://generation.invalid';
  List<String> ids = ['nai-v5-full'];
  final paths = <String>[];
  final originals = <Uint8List>[];
  final purchases = <LfnJson>[];
  String result = '{}';
  LfnException? failure;
  CancelToken? cancellation;
  bool shaMatches = true;
  void Function()? onCatalog;
  void Function()? onSubmit;
  void Function()? onVerify;

  @override
  Future<LfnJson> get(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    paths.add(path);
    expect(path, '/api/models');
    onCatalog?.call();
    return {
      'items': [
        {'kind': '文本模型', 'id': 'nai-v5-full'},
        for (final id in ids) {'kind': '图像模型', 'id': id},
      ],
    };
  }

  @override
  Future<Uint8List> postBytes(
    String path, {
    Object? data,
    CancelToken? cancelToken,
  }) async {
    paths.add(path);
    purchases.add(data! as LfnJson);
    cancellation = cancelToken;
    onSubmit?.call();
    if (failure != null) throw failure!;
    return utf8.encode(result);
  }

  @override
  Future<LfnJson> post(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    paths.add(path);
    expect(path, '/api/images/verify-watermark');
    expect(headers?['content-type'], 'image/png');
    originals.add(data! as Uint8List);
    onVerify?.call();
    return {'valid': true, 'shaMatch': shaMatches};
  }
}

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  @override
  LfnApiClient? get apiClient => null;
  @override
  LfnApiKeyManager? get apiKeyManager => null;
  @override
  final accountId = 'local-id';
  @override
  final ownerId = '123';
  @override
  final epoch = 5;
  @override
  String get origin => client.origin;
  @override
  bool isCurrent = true;
  @override
  void checkCurrent() {
    if (!isCurrent) throw const LfnException('session_changed');
  }
}

const _params = ImageParams(prompt: 'sunlit hills', seed: 123);

void main() {
  late _Session session;
  late _Client client;
  late LfnGeneration service;
  final original = signedPng('generation-original');
  final uri = _png(original);

  setUp(() {
    session = _Session();
    client = session.client..result = jsonEncode({'image': uri});
    service = LfnGeneration(session);
  });
  tearDown(() => session.isCurrent = false);

  test(
    'one catalog check, one purchase and the exact verified bytes',
    () async {
      final token = CancelToken();
      final images = await service.generate(
        _params,
        cancelToken: token,
        expectedWireId: 'nai-v5-full',
      );
      expect(client.paths, [
        '/api/models',
        '/api/images/operate',
        '/api/images/verify-watermark',
      ]);
      expect(client.cancellation, same(token));
      expect(client.purchases.single['model'], 'nai-v5-full');
      expect(client.purchases.single['_lfnSkipServerHistory'], isTrue);
      expect(images.single, same(client.originals.single));
      expect(images.single, orderedEquals(original));
      expect(() => images.single[0] = 0, throwsUnsupportedError);
      expect(() => images.clear(), throwsUnsupportedError);
    },
  );

  test(
    'LFN img2img preserves the source and verifies the new original',
    () async {
      final source = signedPng('previous-original');
      final images = await service.generate(
        _params.copyWith(
          action: ImageGenerationAction.img2img,
          sourceImage: source,
        ),
      );
      expect(client.purchases.single['image'], _png(source));
      expect(client.paths.last, '/api/images/verify-watermark');
      expect(images.single, same(client.originals.single));
      expect(images.single, orderedEquals(original));
      expect(images.single, isNot(orderedEquals(source)));
    },
  );

  test('actual native ID is used only when advertised and approved', () async {
    client.ids = [ImageModels.animeDiffusionV5Full];
    await service.generate(_params, expectedWireId: _params.model);
    expect(client.purchases.single['model'], _params.model);
  });

  test('catalog change cannot reprice an approved wire model', () async {
    client.ids = [ImageModels.animeDiffusionV5Full];
    await expectLater(
      service.generate(_params, expectedWireId: 'nai-v5-full'),
      _fails('model_unavailable'),
    );
    client.ids = ['nai-v5-full-limit'];
    await expectLater(service.generate(_params), _fails('model_unavailable'));
    client.ids = ['nai-v5-full'];
    await expectLater(
      service.generate(
        ImageParams.fromJson(
          visibleGenerationSnapshot({
            ..._params.toJson(),
            'lfnLimitTier': true,
          }),
        ),
      ),
      _fails('model_unavailable'),
    );
    expect(client.purchases, isEmpty);
  });

  test(
    'infill sends only the available inpaint alias and original mask',
    () async {
      final source = ordinaryPng();
      final mask = img.encodePng(
        img.Image(width: 2, height: 1)..setPixelRgb(0, 0, 255, 255, 255),
      );
      final params = _params.copyWith(
        action: ImageGenerationAction.infill,
        sourceImage: source,
        maskImage: mask,
        inpaintStrength: 0.42,
      );
      await expectLater(service.generate(params), _fails('model_unavailable'));
      final expected = _png(source);
      client.ids = ['nai-v5-inpaint'];
      client.onCatalog = () => source[0] = 0;
      await service.generate(params);
      expect(client.paths, contains('/api/images/operate'));
      final body = client.purchases.single;
      expect(body['model'], 'nai-v5-inpaint');
      expect(body['operation'], 'inpainting');
      expect(body['mask'], _png(mask));
      expect(body['image'], expected);
      expect(body['inpaintImg2ImgStrength'], 0.42);
    },
  );

  test('no charge for blank prompts or unselected masks', () async {
    await expectLater(
      service.generate(const ImageParams()),
      _fails('unsupported_parameters'),
    );
    await expectLater(
      service.generate(
        _params.copyWith(
          action: ImageGenerationAction.infill,
          sourceImage: ordinaryPng(),
          maskImage: img.encodePng(img.Image(width: 2, height: 1)),
        ),
      ),
      _fails('unsupported_parameters'),
    );
    expect(client.paths, isEmpty);
  });

  test(
    'SSE verifies every final slot once, not previews or the done mirror',
    () async {
      final second = signedPng('generation-second');
      final urls = [uri, _png(second)];
      client.result = [
        'event: preview\ndata: ${jsonEncode({'image': _png(ordinaryPng())})}',
        'event: final\ndata: ${jsonEncode({'sampleIndex': 1, 'image': urls[1]})}',
        'event: done\ndata: ${jsonEncode({'images': urls, 'image': uri})}',
      ].join('\n\n');
      final images = await service.generate(
        _params.copyWith(nSamples: 2, qualityToggle: false),
      );
      expect(client.purchases, hasLength(1));
      expect(client.originals, hasLength(2));
      expect(images.first, orderedEquals(original));
      expect(images.last, orderedEquals(second));
      expect(images.last, same(client.originals.last));
    },
  );

  test(
    'partial JSON returns exactly 1..n verified originals without top-ups',
    () async {
      final params = _params.copyWith(nSamples: 4);
      for (var count = 1; count <= params.nSamples; count++) {
        final slots = List.generate(count, (i) => signedPng('batch-$count-$i'));
        client.result = jsonEncode({
          'partial': count < params.nSamples,
          'images': slots.map(_png).toList(),
        });
        final verified = client.originals.length;
        final images = await service.generate(params);
        expect(images, hasLength(count));
        expect(client.originals, hasLength(verified + count));
        expect(client.purchases, hasLength(count));
        for (var i = 0; i < count; i++) {
          expect(images[i], orderedEquals(slots[i]));
          expect(images[i], same(client.originals[verified + i]));
        }
      }
    },
  );

  test(
    'catalog await cannot change the prepared text, positions or image',
    () async {
      final source = ordinaryPng();
      final originalSource = _png(
        NaiResolutionAdapter.normalizeImageForRequest(
          source,
          targetWidth: 64,
          targetHeight: 64,
        )!,
      );
      final characters = [
        const CharacterPrompt(
          prompt: 'blue scarf',
          negativePrompt: 'hat',
          positionX: 0.4,
          positionY: 0.7,
        ),
      ];
      final params = _params.copyWith(
        action: ImageGenerationAction.img2img,
        sourceImage: source,
        width: 64,
        height: 64,
        prompt: 'orchard, /*disabled:ignored*/',
        negativePrompt: 'rain',
        qualityToggle: false,
        ucPreset: UcPresets.noneApiValue,
        characters: characters,
        useCoords: true,
      );
      client.onCatalog = () {
        characters[0] = const CharacterPrompt(prompt: 'red scarf');
        source.fillRange(0, source.length, 0);
      };
      await service.generate(params);
      final body = client.purchases.single;
      expect(body['prompt'], 'orchard');
      expect(body['negative_prompt'], 'rain');
      expect(body['image'], originalSource);
      expect(body['characterPrompts'], [
        {
          'prompt': 'blue scarf',
          'uc': 'hat',
          'enabled': true,
          'center': {'x': 0.4, 'y': 0.7},
        },
      ]);
    },
  );

  test('a marker alone or an incorrect SHA never yields an image', () async {
    client.result = jsonEncode({'image': _png(ordinaryPng())});
    await expectLater(
      service.generate(_params),
      _fails('artifact_signature_missing'),
    );
    expect(client.originals, isEmpty);
    client.result = jsonEncode({'image': uri});
    client.shaMatches = false;
    await expectLater(
      service.generate(_params),
      _fails('artifact_invalid_signature'),
    );
    expect(client.originals, hasLength(1));
    expect(client.purchases, hasLength(2));
  });

  test(
    'a rejected signature does not discard neighboring verified originals',
    () async {
      final last = signedPng('last');
      client.result = jsonEncode({
        'images': [uri, _png(signedPng('damaged')), _png(last)],
      });
      client.onVerify = () {
        client.shaMatches = client.originals.length != 2;
      };
      final received = await service.generate(_params.copyWith(nSamples: 3));
      expect(received, hasLength(2));
      expect(received.first, orderedEquals(original));
      expect(received.last, orderedEquals(last));
      expect(client.originals, hasLength(3));
      expect(client.purchases, hasLength(1));
    },
  );

  test('a changed session invalidates previously verified slots too', () async {
    client.result = jsonEncode({
      'images': [uri, _png(signedPng('second'))],
    });
    client.onVerify = () {
      if (client.originals.length == 2) session.isCurrent = false;
    };
    await expectLater(
      service.generate(_params.copyWith(nSamples: 2)),
      _fails('session_changed'),
    );
    expect(client.purchases, hasLength(1));
  });

  test('interrupted or ambiguous purchase is never replayed', () async {
    for (final error in const [
      LfnException('timeout'),
      LfnException('network'),
      LfnException('response_too_large'),
      LfnException('invalid_response'),
      LfnException('http_error', status: 408),
      LfnException('http_error', status: 503),
    ]) {
      final before = client.purchases.length;
      client.failure = error;
      await expectLater(
        service.generate(_params),
        _fails('generation_outcome_unknown'),
      );
      expect(client.purchases, hasLength(before + 1));
    }
    expect(client.originals, isEmpty);
  });

  test(
    '4xx preserves status, not upstream text or retry side effects',
    () async {
      client.failure = const LfnException(
        'http_error',
        status: 429,
        retryAfter: 17,
        body: {'message': 'untrusted'},
      );
      await expectLater(
        service.generate(_params),
        throwsA(
          isA<LfnException>()
              .having((e) => e.status, 'status', 429)
              .having((e) => e.retryAfter, 'retryAfter', 17)
              .having((e) => e.body, 'body', isEmpty),
        ),
      );
      expect(client.purchases, hasLength(1));
    },
  );

  test('cancellation before and during catalog never buys a sample', () async {
    final token = CancelToken()..cancel();
    await expectLater(
      service.generate(_params, cancelToken: token),
      _fails('cancelled'),
    );
    expect(client.paths, isEmpty);
    final later = CancelToken();
    client.onCatalog = () => later.cancel();
    await expectLater(
      service.generate(_params, cancelToken: later),
      _fails('cancelled'),
    );
    expect(client.purchases, isEmpty);
  });

  test(
    'late verification cannot publish or continue a cancelled batch',
    () async {
      final token = CancelToken();
      client.result = jsonEncode({
        'images': [uri, uri],
      });
      client.onVerify = () => token.cancel();
      await expectLater(
        service.generate(_params.copyWith(nSamples: 2), cancelToken: token),
        _fails('cancelled'),
      );
      expect(client.purchases, hasLength(1));
      expect(client.originals, hasLength(1));
    },
  );

  test(
    'late account change drops a successful response before verification',
    () async {
      client.onSubmit = () => session.isCurrent = false;
      await expectLater(service.generate(_params), _fails('session_changed'));
      expect(client.purchases, hasLength(1));
      expect(client.originals, isEmpty);
    },
  );
}
