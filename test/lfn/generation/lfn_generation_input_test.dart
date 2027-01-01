import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/core/enums/precise_ref_type.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/network/nai_api_endpoint_service.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_enhancement_api_service.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_generation_api_service.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_reference.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_generation_input.dart';
import 'package:msgpack_dart/msgpack_dart.dart' as msgpack;

import '../artifacts/artifact_fixtures.dart';

const _v45 = ImageModels.animeDiffusionV45Full;
final _protected = throwsA(isA<LfnProtectedImageException>());

PreciseReference _precise(Uint8List data) =>
    PreciseReference(image: data, type: PreciseRefType.character);

VibeReference _vibe(Uint8List data) =>
    VibeReference(displayName: 'source', vibeEncoding: '', rawImageData: data);

Uint8List _zipOfPng(Uint8List png) {
  final archive = Archive()..addFile(ArchiveFile('image.png', png.length, png));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List _streamFrame(Map<String, Object?> payload) {
  final encoded = msgpack.serialize(payload);
  final frame = Uint8List(4 + encoded.length);
  ByteData.sublistView(frame).setUint32(0, encoded.length);
  frame.setRange(4, frame.length, encoded);
  return frame;
}

void _expectCarrier(Uint8List png, String proof) {
  Uint8List? carrier;
  expect(
    LfnImageContainer.inspect(
      png,
      onCarrier: (start, end) => carrier = png.sublist(start, end),
    ),
    LfnImageContainer.carrier,
  );
  expect(carrier, orderedEquals(utf8.encode('LFN-Watermark\x00$proof')));
}

void main() {
  const prepare = LfnGenerationInput.prepareLegacy;

  test('stripCarrier strips PNG, JPEG and WebP carriers and rejects suspect containers', () {
    final png = signedPng('png-proof');
    final jpg = jpeg();
    final wbp = webp();
    for (final (bytes, proof) in [
      (png, 'png-proof'),
      (jpg, 'jpeg-proof'),
      (wbp, 'webp-proof'),
    ]) {
      final stripped = LfnImageContainer.stripCarrier(bytes);
      expect(LfnImageContainer.inspect(stripped.bytes), LfnImageContainer.ordinary);
      expect(latin1.decode(stripped.bytes), isNot(contains('LFN-Watermark')));
      expect(latin1.decode(stripped.bytes), isNot(contains('LFNW')));
      expect(
        stripped.carrierPayload,
        orderedEquals(utf8.encode('LFN-Watermark\x00$proof')),
      );
      final restored = LfnGenerationInput.preserveCarrier(
        stripped.carrierPayload,
        ordinaryPng(),
      );
      _expectCarrier(restored, proof);
    }

    for (final bad in [
      webp(markers: 2),
      jpeg(markers: 2),
      Uint8List.sublistView(png, 0, png.length - 5),
    ]) {
      expect(() => LfnImageContainer.stripCarrier(bad), _protected);
    }
  });

  test('img2img and infill reject suspect carriers and strip valid carriers cleanly', () {
    final png = signedPng();
    for (final bad in [
      webp(markers: 2),
      jpeg(markers: 2),
      Uint8List.sublistView(png, 0, png.length - 5),
    ]) {
      final params = ImageParams(
        action: ImageGenerationAction.img2img,
        sourceImage: bad,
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
            maskImage: bad,
          ),
        ),
        _protected,
      );
    }

    for (final (valid, proof) in [
      (signedPng('p1'), 'p1'),
      (jpeg(), 'jpeg-proof'),
      (webp(), 'webp-proof'),
    ]) {
      final prepared = prepare(
        ImageParams(
          action: ImageGenerationAction.img2img,
          sourceImage: valid,
        ),
      );
      expect(
        LfnImageContainer.inspect(prepared.sourceImage!),
        LfnImageContainer.ordinary,
      );
      final payload = LfnGenerationInput.carrierPayloadForParams(prepared);
      expect(payload, orderedEquals(utf8.encode('LFN-Watermark\x00$proof')));
      // Re-running prepareLegacy on already-prepared params keeps the payload.
      final second = prepare(prepared);
      expect(second.sourceImage, same(prepared.sourceImage));
      expect(
        LfnGenerationInput.carrierPayloadForParams(second),
        orderedEquals(utf8.encode('LFN-Watermark\x00$proof')),
      );
    }
  });

  test('only images used for this request participate in preflight and carrier propagation', () {
    final suspectPrecise = _precise(jpeg(markers: 2));
    final suspectVibe = _vibe(webp(markers: 2));
    final validPrecise = _precise(signedPng('ref-proof'));
    final validVibe = _vibe(webp());
    final params = ImageParams(
      model: _v45,
      sourceImage: signedPng('inactive-src'),
      maskImage: jpeg(),
      preciseReferences: [suspectPrecise.copyWith(enabled: false)],
      vibeReferencesV4: [suspectVibe.copyWith(enabled: false)],
    );
    expect(prepare(params), params);
    expect(LfnGenerationInput.carrierPayloadForParams(params), isNull);

    expect(
      () => prepare(params.copyWith(preciseReferences: [suspectPrecise])),
      _protected,
    );
    expect(
      () => prepare(params.copyWith(vibeReferencesV4: [suspectVibe])),
      _protected,
    );

    final preparedRef = prepare(
      params.copyWith(preciseReferences: [validPrecise]),
    );
    expect(
      LfnImageContainer.inspect(preparedRef.preciseReferences.single.image),
      LfnImageContainer.ordinary,
    );
    expect(
      LfnGenerationInput.carrierPayloadForParams(preparedRef),
      orderedEquals(utf8.encode('LFN-Watermark\x00ref-proof')),
    );

    final preparedVibe = prepare(
      params.copyWith(vibeReferencesV4: [validVibe]),
    );
    expect(
      LfnImageContainer.inspect(
        preparedVibe.vibeReferencesV4.single.rawImageData!,
      ),
      LfnImageContainer.ordinary,
    );
    expect(
      LfnGenerationInput.carrierPayloadForParams(preparedVibe),
      orderedEquals(utf8.encode('LFN-Watermark\x00webp-proof')),
    );

    final encoded = suspectVibe.copyWith(
      vibeEncoding: 'AQID',
      encodingModel: _v45,
    );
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
      vibeReferencesV4: [suspectVibe],
    );
    final checked = prepare(noVibe);
    expect(
      checked.preciseReferences.single.image,
      orderedEquals(ordinaryPng()),
    );
    expect(checked.vibeReferencesV4.single, same(suspectVibe));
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
      refs[0] = _precise(jpeg(markers: 2));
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
    final suspect = jpeg(markers: 2);
    final buffer = Uint8List(suspect.length)..setAll(0, ordinaryPng());
    final view = buffer.asUnmodifiableView();
    final snapshot = LfnGenerationInput.snapshot(view);
    buffer.setAll(0, suspect);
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
            if (request.responseType == ResponseType.json) {
              handler.resolve(
                Response<dynamic>(
                  requestOptions: request,
                  statusCode: 200,
                  data: <String, dynamic>{'tag': 1},
                ),
              );
              return;
            }
            if (request.responseType == ResponseType.stream) {
              final frame = _streamFrame({
                'event_type': 'final',
                'samp_ix': 0,
                'image': ordinaryPng(),
              });
              handler.resolve(
                Response<dynamic>(
                  requestOptions: request,
                  statusCode: 200,
                  data: ResponseBody.fromBytes(frame, 200),
                ),
              );
              return;
            }
            final path = request.uri.path;
            final Uint8List responseData;
            if (path.contains('generate-image') ||
                path.contains('augment-image')) {
              responseData = _zipOfPng(ordinaryPng());
            } else if (path.contains('encode-vibe')) {
              responseData = Uint8List.fromList([1, 2, 3]);
            } else {
              responseData = ordinaryPng();
            }
            handler.resolve(
              Response<dynamic>(
                requestOptions: request,
                statusCode: 200,
                data: responseData,
              ),
            );
          },
        ),
      );
      final endpoint = NaiApiEndpointService();
      tools = NAIImageEnhancementApiService(dio, endpoint);
      generation = NAIImageGenerationApiService(dio, tools, endpoint);
    });

    test('ZIP and stream reject suspect carriers before cropping an inpaint source', () async {
      final params = ImageParams(
        action: ImageGenerationAction.infill,
        sourceImage: jpeg(markers: 2),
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

    test('a later suspect Vibe prevents the first paid encoding', () async {
      final params = ImageParams(
        model: _v45,
        vibeReferencesV4: [_vibe(ordinaryPng()), _vibe(jpeg(markers: 2))],
      );
      await expectLater(generation.generateImage(params), _protected);
      expect(requests, isEmpty);
    });

    test('direct tools reject suspect containers before conversion and upload', () async {
      await expectLater(tools.upscaleImage(jpeg(markers: 2)), _protected);
      await expectLater(tools.toSketch(jpeg(markers: 2)), _protected);
      await expectLater(
        tools.encodeVibe(webp(markers: 2), model: _v45),
        _protected,
      );
      await expectLater(tools.extractCannyEdge(webp(markers: 2)), _protected);
      await expectLater(tools.extractPose(jpeg(markers: 2)), _protected);
      await expectLater(tools.generateDepthMap(webp(markers: 2)), _protected);
      expect(requests, isEmpty);
    });

    test('valid LFN carriers are stripped on upload and written back on PNG outputs', () async {
      final img2imgParams = ImageParams(
        action: ImageGenerationAction.img2img,
        sourceImage: signedPng('img2img-proof'),
      );
      final (zipImages, _) = await generation.generateImage(img2imgParams);
      _expectCarrier(zipImages.single, 'img2img-proof');

      final streamChunks = await generation
          .generateImageStream(img2imgParams)
          .toList();
      final finalChunk = streamChunks.singleWhere((c) => c.hasFinalImage);
      _expectCarrier(finalChunk.finalImage!, 'img2img-proof');

      final upscaled = await tools.upscaleImage(signedPng('upscale-proof'));
      _expectCarrier(upscaled, 'upscale-proof');

      final sketched = await tools.toSketch(jpeg());
      _expectCarrier(sketched.images.single.bytes, 'jpeg-proof');

      final posed = await tools.extractPose(signedPng('pose-proof'));
      _expectCarrier(posed, 'pose-proof');

      expect(await tools.encodeVibe(signedPng('vibe-proof'), model: _v45), 'AQID');

      // No outbound request payload leaked the LFN-Watermark or LFNW carrier.
      for (final req in requests) {
        final raw = switch (req.data) {
          final Uint8List b => latin1.decode(b),
          final List<int> b => latin1.decode(b),
          final Map m => jsonEncode(m),
          final Object? o => '$o',
        };
        expect(raw, isNot(contains('LFN-Watermark')));
        expect(raw, isNot(contains('LFNW')));
      }
    });

    test('ordinary encoding and text-only annotation still work', () async {
      expect(await tools.encodeVibe(ordinaryPng(), model: _v45), 'AQID');
      expect(await tools.getImageTags(signedPng()), {'tag': 1});
      expect(requests, hasLength(2));
    });
  });
}
