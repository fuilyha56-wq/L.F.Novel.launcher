import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/constants/api_constants.dart';
import 'package:nai_launcher/core/enums/precise_ref_type.dart';
import 'package:nai_launcher/core/lfn/lfn_image_container.dart';
import 'package:nai_launcher/core/network/nai_api_endpoint_service.dart';
import 'package:nai_launcher/data/datasources/remote/nai_image_enhancement_api_service.dart';
import 'package:nai_launcher/data/datasources/remote/nai_image_generation_api_service.dart';
import 'package:nai_launcher/data/models/image/image_params.dart';
import 'package:nai_launcher/data/models/vibe/vibe_reference.dart';
import 'package:nai_launcher/data/services/lfn/generation/lfn_generation_input.dart';

import '../artifacts/artifact_fixtures.dart';

const _v45 = ImageModels.animeDiffusionV45Full;
final _protected = throwsA(isA<LfnProtectedImageException>());

PreciseReference _precise(Uint8List data) =>
    PreciseReference(image: data, type: PreciseRefType.character);

VibeReference _vibe(Uint8List data) =>
    VibeReference(displayName: 'source', vibeEncoding: '', rawImageData: data);

void main() {
  const prepare = LfnGenerationInput.prepareLegacy;

  test('img2img and infill reject carriers, duplicates and damaged files', () {
    final png = signedPng();
    for (final bytes in [
      png,
      jpeg(),
      webp(),
      webp(markers: 2),
      jpeg(markers: 2),
      Uint8List.sublistView(png, 0, png.length - 5),
    ]) {
      final params = ImageParams(
        action: ImageGenerationAction.img2img,
        sourceImage: bytes,
      );
      expect(() => prepare(params), _protected);
      expect(
        () => prepare(
          params.copyWith(
            action: ImageGenerationAction.infill,
            maskImage: ordinaryPng(),
          ),
        ),
        _protected,
      );
      expect(
        () => prepare(
          params.copyWith(
            action: ImageGenerationAction.infill,
            sourceImage: ordinaryPng(),
            maskImage: bytes,
          ),
        ),
        _protected,
      );
    }
  });

  test('only images used for this request participate in preflight', () {
    final precise = _precise(signedPng());
    final raw = _vibe(webp());
    final params = ImageParams(
      model: _v45,
      sourceImage: signedPng(),
      maskImage: jpeg(),
      preciseReferences: [precise.copyWith(enabled: false)],
      vibeReferencesV4: [raw.copyWith(enabled: false)],
    );
    expect(prepare(params), params);
    expect(
      () => prepare(params.copyWith(preciseReferences: [precise])),
      _protected,
    );
    expect(() => prepare(params.copyWith(vibeReferencesV4: [raw])), _protected);
    final encoded = raw.copyWith(vibeEncoding: 'AQID', encodingModel: _v45);
    final cached = params.copyWith(vibeReferencesV4: [encoded]);
    expect(prepare(cached), cached);
    // V3 sends raw pixels even when another model has an encoding.
    expect(
      () => prepare(cached.copyWith(model: ImageModels.animeDiffusionV3)),
      _protected,
    );
    expect(
      () => prepare(cached.copyWith(model: ImageModels.animeDiffusionV4Full)),
      _protected,
    );
    final noVibe = params.copyWith(
      preciseReferences: [_precise(ordinaryPng())],
      vibeReferencesV4: [raw],
    );
    final checked = prepare(noVibe);
    expect(
      checked.preciseReferences.single.image,
      orderedEquals(ordinaryPng()),
    );
    expect(checked.vibeReferencesV4.single, same(raw));
  });

  test(
    'ordinary image snapshots are immutable and reused for later batches',
    () {
      final source = ordinaryPng();
      final mask = jpeg(markers: 0);
      final reference = webp(markers: 0);
      final refs = [_precise(reference)];
      final params = ImageParams(
        action: ImageGenerationAction.infill,
        sourceImage: source,
        maskImage: mask,
      );
      final checked = prepare(params);
      final precise = prepare(ImageParams(preciseReferences: refs));
      final raw = prepare(
        ImageParams(model: _v45, vibeReferencesV4: [_vibe(source)]),
      );
      source[0] = mask[0] = reference[0] = 0;
      refs[0] = _precise(signedPng());
      expect(checked.sourceImage, orderedEquals(ordinaryPng()));
      expect(checked.maskImage, orderedEquals(jpeg(markers: 0)));
      expect(
        precise.preciseReferences.single.image,
        orderedEquals(webp(markers: 0)),
      );
      expect(
        raw.vibeReferencesV4.single.rawImageData,
        orderedEquals(ordinaryPng()),
      );
      expect(() => checked.sourceImage![0] = 0, throwsUnsupportedError);
      expect(prepare(checked).sourceImage, same(checked.sourceImage));
      expect(prepare(checked).maskImage, same(checked.maskImage));
    },
  );

  test('caller read-only views cannot cache a verdict for mutable storage', () {
    final original = signedPng();
    final buffer = Uint8List(original.length)..setAll(0, ordinaryPng());
    final view = buffer.asUnmodifiableView();
    final snapshot = LfnGenerationInput.snapshot(view);
    buffer.setAll(0, original);
    expect(() => LfnGenerationInput.snapshot(view), _protected);
    expect(LfnImageContainer.inspect(snapshot), LfnImageContainer.ordinary);
  });

  group('ordinary NovelAI transport', () {
    late NAIImageGenerationApiService generation;
    late NAIImageEnhancementApiService tools;
    late List<RequestOptions> requests;

    setUp(() {
      requests = [];
      final dio = Dio();
      addTearDown(dio.close);
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            requests.add(request);
            handler.resolve(
              Response<dynamic>(
                requestOptions: request,
                statusCode: 200,
                data: request.responseType == ResponseType.json
                    ? <String, dynamic>{'tag': 1}
                    : Uint8List.fromList([1, 2, 3]),
              ),
            );
          },
        ),
      );
      final endpoint = NaiApiEndpointService();
      tools = NAIImageEnhancementApiService(dio, endpoint);
      generation = NAIImageGenerationApiService(dio, tools, endpoint);
    });

    test('ZIP and stream reject before cropping an inpaint source', () async {
      final params = ImageParams(
        action: ImageGenerationAction.infill,
        sourceImage: signedPng(),
        maskImage: ordinaryPng(),
      );
      await expectLater(
        generation.generateImage(params, focusedInpaintEnabled: true),
        _protected,
      );
      final chunk = await generation
          .generateImageStream(params, focusedInpaintEnabled: true)
          .single;
      expect(chunk.error, const LfnProtectedImageException().toString());
      expect(chunk.hasFinalImage, isFalse);
      expect(requests, isEmpty);
    });

    test('a later protected Vibe prevents the first paid encoding', () async {
      final params = ImageParams(
        model: _v45,
        vibeReferencesV4: [_vibe(ordinaryPng()), _vibe(jpeg())],
      );
      await expectLater(generation.generateImage(params), _protected);
      expect(requests, isEmpty);
    });

    test('direct tools reject before conversion and upload', () async {
      await expectLater(tools.upscaleImage(signedPng()), _protected);
      await expectLater(tools.toSketch(jpeg()), _protected);
      await expectLater(tools.encodeVibe(webp(), model: _v45), _protected);
      await expectLater(tools.extractCannyEdge(webp(markers: 2)), _protected);
      await expectLater(tools.extractPose(jpeg()), _protected);
      await expectLater(tools.generateDepthMap(signedPng()), _protected);
      expect(requests, isEmpty);
    });

    test('ordinary encoding and text-only annotation still work', () async {
      expect(await tools.encodeVibe(ordinaryPng(), model: _v45), 'AQID');
      expect(await tools.getImageTags(signedPng()), {'tag': 1});
      expect(requests, hasLength(2));
    });
  });
}
