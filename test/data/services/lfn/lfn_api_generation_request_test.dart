import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/core/enums/precise_ref_type.dart';
import 'package:lfn_launcher/core/utils/inpaint_mask_utils.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_reference.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_api_generation_request.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';

import '../../../lfn/artifacts/artifact_fixtures.dart';

void main() {
  const baseParams = ImageParams(
    prompt: 'sunlit garden',
    model: ImageModels.animeDiffusionV45Full,
    seed: 12345,
    width: 832,
    height: 1216,
    steps: 28,
  );

  test(
    'streaming request uses /ai/generate-image-stream, msgpack, and removes controlnet_strength',
    () async {
      final request = await LfnApiGenerationRequest.prepare(
        baseParams,
        stream: true,
      );

      expect(request.path, '/ai/generate-image-stream');
      expect(request.acceptHeader, 'application/x-msgpack');
      final body = request.forWireModel('nai-v4.5-full');
      expect(body['model'], ImageModels.animeDiffusionV45Full);
      expect(body['action'], 'generate');
      expect(body['input'], contains('sunlit garden'));
      expect(body.containsKey('stream'), isFalse);

      final parameters = body['parameters'] as Map<String, dynamic>;
      expect(parameters['stream'], 'msgpack');
      expect(parameters.containsKey('controlnet_strength'), isFalse);
      expect(parameters['width'], 832);
      expect(parameters['height'], 1216);
      expect(parameters['steps'], 28);
      expect(parameters['seed'], 12345);
      expect(parameters.containsKey('cache_secret_key'), isFalse);
      expect(
        parameters.keys.any((key) => key.endsWith('_cached')),
        isFalse,
      );
    },
  );

  test(
    'buffered request uses /ai/generate-image, application/zip, and omits stream',
    () async {
      final request = await LfnApiGenerationRequest.prepare(
        baseParams,
        stream: false,
      );

      expect(request.path, '/ai/generate-image');
      expect(request.acceptHeader, 'application/zip');
      final body = request.forWireModel('nai-v4.5-full');
      final parameters = body['parameters'] as Map<String, dynamic>;
      expect(parameters.containsKey('stream'), isFalse);
      expect(parameters.containsKey('controlnet_strength'), isFalse);
    },
  );

  test(
    'inpainting keeps add_original_image=false, retains buildResult, and allows LFN-signed inputs',
    () async {
      final signedSource = signedPng('inpaint-source');
      final maskImg = img.Image(width: 64, height: 64);
      img.fillRect(
        maskImg,
        x1: 8,
        y1: 8,
        x2: 32,
        y2: 32,
        color: img.ColorRgb8(255, 255, 255),
      );
      final mask = Uint8List.fromList(img.encodePng(maskImg));
      final params = baseParams.copyWith(
        width: 64,
        height: 64,
        action: ImageGenerationAction.infill,
        sourceImage: signedSource,
        maskImage: mask,
        addOriginalImage: true,
      );

      final request = await LfnApiGenerationRequest.prepare(
        params,
        stream: true,
      );
      final body = request.forWireModel('nai-v4.5-inpaint');
      expect(body['model'], ImageModels.animeDiffusionV45FullInpainting);
      expect(body['action'], 'infill');

      final parameters = body['parameters'] as Map<String, dynamic>;
      expect(parameters['add_original_image'], isFalse);
      expect(parameters['image'], isA<String>());
      expect(parameters['mask'], isA<String>());
      expect(parameters.containsKey('controlnet_strength'), isFalse);
      expect(request.buildResult.normalizedSourceImageBytes, isNotNull);
      expect(request.buildResult.inpaintMaskArtifacts, isNotNull);
      expect(
        request.buildResult.inpaintMaskArtifacts!.compositeMaskBytes,
        isNotEmpty,
      );
      expect(
        request.buildResult.inpaintMaskArtifacts!.isLatentMaskEmpty,
        isFalse,
      );
    },
  );

  test(
    'empty inpaint mask propagates EmptyInpaintMaskException directly',
    () async {
      final emptyMask = Uint8List.fromList(
        img.encodePng(img.Image(width: 64, height: 64)),
      );
      final params = baseParams.copyWith(
        width: 64,
        height: 64,
        action: ImageGenerationAction.infill,
        sourceImage: signedPng('inpaint-empty-mask'),
        maskImage: emptyMask,
      );

      await expectLater(
        LfnApiGenerationRequest.prepare(params, stream: true),
        throwsA(isA<EmptyInpaintMaskException>()),
      );
    },
  );

  test(
    'allows LFN-watermarked img2img, precise reference, and raw vibe inputs',
    () async {
      final signedSource = signedPng('img2img-source');
      final signedRef = signedPng('precise-ref');
      final img2imgReq = await LfnApiGenerationRequest.prepare(
        baseParams.copyWith(
          width: 64,
          height: 64,
          action: ImageGenerationAction.img2img,
          sourceImage: signedSource,
          preciseReferences: [
            PreciseReference(
              image: signedRef,
              type: PreciseRefType.character,
              strength: 0.7,
            ),
          ],
        ),
        stream: true,
      );
      final paramsMap = img2imgReq.body['parameters'] as Map<String, dynamic>;
      expect(paramsMap['image'], isA<String>());
      expect(paramsMap['director_reference_images'], isA<List>());
      expect(paramsMap.containsKey('controlnet_strength'), isFalse);

      // Raw V4.5 vibe with LFN-watermarked image encoded via callback
      final fakeEmbedding = base64Encode(Uint8List(1024)..[0] = 7);
      final vibeReq = await LfnApiGenerationRequest.prepare(
        baseParams.copyWith(
          vibeReferencesV4: [
            VibeReference(
              displayName: 'signed-vibe',
              vibeEncoding: '',
              rawImageData: signedSource,
            ),
          ],
        ),
        stream: false,
        encodeVibe: (image, {required model, informationExtracted = 1}) async {
          expect(image, orderedEquals(signedSource));
          return fakeEmbedding;
        },
      );
      final vibeParams = vibeReq.body['parameters'] as Map<String, dynamic>;
      expect(vibeParams['reference_image_multiple'], [fakeEmbedding]);
      expect(vibeParams.containsKey('controlnet_strength'), isFalse);
    },
  );

  test('rejects retired wire models and empty prompts/masks', () async {
    final request = await LfnApiGenerationRequest.prepare(
      baseParams,
      stream: true,
    );
    expect(
      () => request.forWireModel('nai-v5-full-limit'),
      throwsA(
        isA<LfnException>().having((e) => e.code, 'code', 'model_unavailable'),
      ),
    );
    await expectLater(
      LfnApiGenerationRequest.prepare(const ImageParams(), stream: true),
      throwsA(
        isA<LfnException>().having(
          (e) => e.code,
          'code',
          'unsupported_parameters',
        ),
      ),
    );
  });
}
