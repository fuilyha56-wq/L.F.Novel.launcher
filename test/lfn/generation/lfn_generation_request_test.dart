import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/core/enums/image_model_mode.dart';
import 'package:lfn_launcher/core/enums/precise_ref_type.dart';
import 'package:lfn_launcher/core/network/request_builders/nai_image_request_builder.dart';
import 'package:lfn_launcher/core/network/request_builders/precise_reference_limit_exception.dart';
import 'package:lfn_launcher/core/utils/inpaint_mask_utils.dart';
import 'package:lfn_launcher/core/utils/nai_api_utils.dart';
import 'package:lfn_launcher/core/utils/prompt_effective_params.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_reference.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_generation.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_generation_request.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/data/services/lfn/models/lfn_models.dart';

import '../artifacts/artifact_fixtures.dart';

const _v5 = ImageParams(prompt: 'orchard');
const _v45 = ImageParams(
  prompt: 'orchard',
  model: ImageModels.animeDiffusionV45Full,
);
const _medium = ImageParams(
  prompt: 'sea',
  model: ImageModels.animeDiffusionV5FullMedium,
);
final _unsupported = throwsA(
  isA<LfnException>().having((e) => e.code, 'code', 'unsupported_parameters'),
);

Future<LfnJson> _operate(ImageParams params) async {
  final request = await LfnGenerationRequest.prepare(params);
  expect(request.path, '/api/images/operate');
  return request.forModel('wire-id');
}

void main() {
  test(
    'one flat transport with stable materialized seed and no private parameters',
    () async {
      final request = await LfnGenerationRequest.prepare(
        _v5.copyWith(nSamples: 2),
      );
      expect(request.path, '/api/images/operate');
      final body = request.forModel('nai-v5-full');
      expect(body['seed'], inInclusiveRange(0, 0xffffffff));
      expect(request.forModel('nai-v5-full'), body);
      expect(body['n'], 2);
      expect(body['n_samples'], body['n']);
      expect(body['prompt'], contains('masterpiece'));
      expect(body['qualityToggle'], isFalse);
      expect(body['_lfnSkipServerHistory'], isTrue);
      expect(body['ucPreset'], UcPresets.noneApiValue);
      for (final key in [
        'parameters',
        'extra_params',
        'controlnet_strength',
        'lfnLimitTier',
      ]) {
        expect(body, isNot(contains(key)));
      }
      for (final id in ['', 'nai-v5-LiMiT-full']) {
        expect(() => request.forModel(id), throwsA(isA<LfnException>()));
      }
      expect(LfnGeneration.hasPaidExtras(_v5), isFalse);
      expect(
        () => LfnGeneration.validateParameters(const ImageParams()),
        returnsNormally,
      );
    },
  );

  Future<NAIImageRequestBuildResult> official(ImageParams p) =>
      NAIImageRequestBuilder(
        params: effectivePromptParams(p),
        encodeVibe: (_, {required model, informationExtracted = 1}) async =>
            fail('no paid encoding'),
      ).build(sampler: Samplers.resolveForModel(p.sampler, p.model));

  for (final id in ImageModels.supportedModels) {
    test(
      'standard prompt, sampling, seed, roles and parameter parity: $id',
      () async {
        final v4 = ImageModels.isV4Model(id);
        for (final sampler in [Samplers.ddim, Samplers.kEulerAncestral]) {
          final p = _v5.copyWith(
            model: id,
            sampler: sampler,
            width: 640,
            height: 832,
            seed: 491,
            nSamples: 2,
            noiseSchedule: NoiseSchedules.native,
            prompt: 'orchard, /*disabled:ignored*/, "Hello"',
            negativePrompt: 'rain',
            varietyPlus: v4,
            smea: v4,
            cfgRescale: 0.4,
            steps: 31,
            characters: v4
                ? const [
                    CharacterPrompt(
                      prompt: 'tree',
                      negativePrompt: 'hat',
                      positionX: 0.1,
                      positionY: 0.7,
                    ),
                  ]
                : const [],
            useCoords: v4,
          );
          final expected = await official(p);
          final wire = id == ImageModels.furryDiffusion
              ? id
              : lfnBillingModel(id);
          final request = await LfnGenerationRequest.prepare(p);
          final body = request.forModel(
            id == ImageModels.furryDiffusion ? id : resolveLfnModel(p, [wire]),
          );
          expect(body['model'], wire);
          expect(body['prompt'], expected.requestData['input']);
          expect(body['negative_prompt'], expected.effectiveNegativePrompt);
          expect(body['n'], expected.requestParameters['n_samples']);
          for (final key in [
            'width',
            'height',
            'steps',
            'sampler',
            'scale',
            'n_samples',
            'seed',
            'noise_schedule',
            'cfg_rescale',
            'skip_cfg_above_sigma',
            'tag_hint_qt',
            'tag_hint_uc_preset',
            'characterPrompts',
            'use_coords',
            'v4_prompt',
            'v4_negative_prompt',
            'prefer_brownian',
            'deliberate_euler_ancestral_bug',
          ]) {
            expect(
              body.containsKey(key),
              expected.requestParameters.containsKey(key),
              reason: key,
            );
            expect(body[key], expected.requestParameters[key], reason: key);
          }
        }
      },
    );
  }

  test(
    'retired IDs are blocked at the LFN boundary, not inside the upstream builder',
    () async {
      for (final id in ['', 'nai-diffusion-5-full-LiMiT']) {
        final p = _v5.copyWith(model: id);
        await expectLater(
          LfnGenerationRequest.prepare(p),
          throwsA(isA<LfnException>()),
        );
      }
    },
  );

  test('one-purchase sample limits follow area boundaries', () {
    expect(LfnGeneration.maxSamples(_v5.copyWith(width: 512, height: 704)), 8);
    expect(LfnGeneration.maxSamples(_v5.copyWith(width: 640, height: 640)), 6);
    expect(LfnGeneration.maxSamples(_v5), 4);
    for (final p in [
      _v5.copyWith(nSamples: 5),
      _v5.copyWith(width: 512, height: 704, nSamples: 9),
      _v5.copyWith(width: 640, height: 640, nSamples: 7),
    ]) {
      expect(() => LfnGeneration.validateParameters(p), _unsupported);
    }
  });

  test(
    'no fork-specific switches block native controls or seed zero',
    () async {
      for (final p in [
        _v5.copyWith(seed: 0, transparentBackground: true, e2eUpscale: true),
        _v5.copyWith(seed: 37, upscaledEnhance: true, addOriginalImage: false),
        _v5.copyWith(
          seed: 22,
          model: ImageModels.animeDiffusionV3,
          smeaAuto: false,
          smea: true,
          smeaDyn: true,
          decrisp: true,
          varietyPlus: true,
        ),
      ]) {
        final expected = await official(p);
        final body = await _operate(p);
        for (final entry in expected.requestParameters.entries) {
          if (const {'controlnet_strength', 'uc'}.contains(entry.key)) continue;
          expect(body[entry.key], entry.value, reason: entry.key);
        }
      }
      for (final bad in [
        _v5.copyWith(prompt: '/*disabled:orchard*/'),
        _v5.copyWith(
          useCoords: true,
          characters: const [CharacterPrompt(prompt: 'a')],
        ),
      ]) {
        await expectLater(_operate(bad), _unsupported);
      }
    },
  );

  test(
    'Medium applies fixed settings to an ordinary draft without mutating it',
    () async {
      final draft = _medium.copyWith(
        cfgRescale: 0.4,
        sampler: Samplers.kEuler,
        steps: 45,
        negativePrompt: 'rain',
        ucPreset: UcPresets.noneApiValue,
        characters: const [
          CharacterPrompt(prompt: 'dog', negativePrompt: 'hat'),
        ],
      );
      final body = await _operate(draft);
      expect(body['steps'], 14);
      expect(body['sampler'], 'k_euler_ancestral');
      expect(body.containsKey('cfg_rescale'), isFalse);
      expect(
        body['negative_prompt'],
        (await official(draft)).effectiveNegativePrompt,
      );
      expect(body['characterPrompts'][0]['uc'], isEmpty);
      expect(body['ucPreset'], 0);
      expect(body['tag_hint_uc_preset'], 2);
      expect(draft.negativePrompt, 'rain');
      expect(draft.characters.single.negativePrompt, 'hat');
    },
  );

  test(
    'composed text preserves characters, positions, UC and auto text once',
    () async {
      final p = _v5.copyWith(
        prompt: 'poster, /*disabled:ignored*/, "Hello"',
        seed: 123,
        qualityTier: QualityTags.lightTier,
        ucPreset: UcPresets.noneApiValue,
        negativePrompt: 'rain',
        modelMode: ImageModelMode.furry,
        useCoords: true,
        characters: const [
          CharacterPrompt(
            prompt: 'dog',
            negativePrompt: 'hat',
            positionX: 0.2,
            positionY: 0.7,
          ),
        ],
      );
      final body = await _operate(p);
      expect(body['operation'], 'generate');
      expect(body['prompt'], startsWith('fur dataset, '));
      expect(body['prompt'], isNot(contains('ignored')));
      expect(body['prompt'], contains('teXt:'));
      expect(body['prompt'], contains('amazing quality'));
      expect(body['negative_prompt'], 'rain');
      expect(body['seed'], 123);
      expect(body['qualityToggle'], isFalse);
      expect(body['ucPreset'], 3);
      expect(body['use_coords'], isTrue);
      expect(body['characterPrompts'], [
        {
          'prompt': 'dog',
          'uc': 'hat',
          'enabled': true,
          'center': {'x': 0.2, 'y': 0.7},
        },
      ]);
      expect(LfnGeneration.hasPaidExtras(p), isTrue);
    },
  );

  test(
    'automatic text and mixed prompts keep quality before the boundary',
    () async {
      for (final prompt in [
        'sign, "Hello"',
        'sign, Text: Hello',
        'sign|rain',
      ]) {
        final body = await _operate(_v5.copyWith(prompt: prompt));
        final text = body['prompt'] as String;
        final marker = prompt.contains('|') ? '|' : 'text:';
        final boundary = text.toLowerCase().indexOf(marker);
        expect(boundary, greaterThan(0));
        expect(text.substring(0, boundary), contains('masterpiece'));
        expect(text.substring(boundary), isNot(contains('masterpiece')));
        expect(body['qualityToggle'], isFalse);
      }
    },
  );

  test(
    'img2img normalizes the upload; inpaint retains the original canvas and mask',
    () async {
      final input = ordinaryPng();
      final mask = img.encodePng(
        img.Image(width: 2, height: 1)..setPixelRgb(0, 0, 255, 255, 255),
      );
      final p = _v5.copyWith(
        width: 64,
        height: 64,
        action: ImageGenerationAction.img2img,
        sourceImage: input,
        strength: 0.4,
        noise: 0.1,
        seed: 0,
      );
      final body = await _operate(p);
      final native = await official(p);
      expect(
        body['image'],
        'data:image/png;base64,${native.requestParameters['image']}',
      );
      expect(body['extra_noise_seed'], -1);
      expect(body['strength'], 0.4);
      expect(body['noise'], 0.1);
      expect(body['operation'], 'img2img');
      expect(body.containsKey('mask'), isFalse);
      final edit = p.copyWith(
        action: ImageGenerationAction.infill,
        isOutpaint: true,
        maskImage: mask,
        inpaintStrength: 0.85,
      );
      final edited = await _operate(edit);
      expect(edited['operation'], 'outpainting');
      expect(edited['inpaintImg2ImgStrength'], 0.85);
      expect(edited['image'], 'data:image/png;base64,${base64Encode(input)}');
      expect(edited['mask'], 'data:image/png;base64,${base64Encode(mask)}');
      for (final bad in [
        p.copyWith(sourceImage: null),
        edit.copyWith(maskImage: null),
      ]) {
        await expectLater(_operate(bad), _unsupported);
      }
      await expectLater(
        LfnGenerationRequest.prepare(
          edit.copyWith(
            maskImage: img.encodePng(img.Image(width: 64, height: 64)),
          ),
        ),
        throwsA(isA<EmptyInpaintMaskException>()),
      );
      final normalizedReq = await LfnGenerationRequest.prepare(
        edit,
        useNormalizedInpaintInputs: true,
      );
      expect(normalizedReq.buildResult.normalizedSourceImageBytes, isNotNull);
      expect(normalizedReq.buildResult.inpaintMaskArtifacts, isNotNull);
      final normalizedBody = normalizedReq.forModel('wire-id');
      expect(
        normalizedBody['image'],
        'data:image/png;base64,${base64Encode(normalizedReq.buildResult.normalizedSourceImageBytes!)}',
      );
      expect(
        normalizedBody['mask'],
        'data:image/png;base64,${base64Encode(normalizedReq.buildResult.inpaintMaskArtifacts!.requestMaskBytes)}',
      );
    },
  );

  final inputs = List.generate(
    4,
    (i) => img.encodePng(
      img.Image(width: 1024, height: 1024)..setPixelRgb(5, 5, i + 1, 50, 100),
    ),
  );
  final precise = [
    for (final (i, type) in PreciseRefType.values.indexed)
      PreciseReference(
        image: inputs[i],
        type: type,
        strength: 0.4 + i,
        fidelity: 0.3 + i / 10,
        preferSameOutfit: i == 0,
      ),
  ];
  // The editor caches the full V4.5 canvas at import. Exercise the same
  // path here; repeatedly scaling four 1MP sources is not a payload test.
  final cached45 = [
    for (final (i, ref) in precise.indexed)
      ref.copyWith(
        image: NAIApiUtils.markNormalizedPreciseReferencePng(
          img.encodePng(
            img.Image(width: 1536, height: 1024)
              ..setPixelRgb(5, 5, i + 1, 50, 100),
          ),
        ),
      ),
  ];
  final raw = List.generate(
    5,
    (i) => VibeReference(
      displayName: 'raw-$i',
      vibeEncoding: '',
      rawImageData: ordinaryPng(),
      infoExtracted: 0.2 + i / 10,
      strength: 0.8,
    ),
  );
  for (final id in [
    ImageModels.animeDiffusionV5Full,
    ImageModels.animeDiffusionV5Curated,
    ImageModels.animeDiffusionV5FullMedium,
    ImageModels.animeDiffusionV45Full,
    ImageModels.animeDiffusionV45Curated,
  ]) {
    test(
      'all native precise images, ordering, flags, strengths and Vibe precedence: $id',
      () async {
        final p = _v5.copyWith(
          model: id,
          preciseReferences: [
            precise.first.copyWith(enabled: false),
            ...ImageModels.isV5Model(id) ? precise : cached45,
          ],
          vibeReferencesV4: raw,
        );
        final expected = (await official(p)).requestParameters;
        final body = await _operate(p);
        expect(body['operation'], 'precise-reference');
        expect(body.containsKey('reference_images'), isFalse);
        final refs = body['references'] as List;
        final v5 = ImageModels.isV5Model(id);
        expect(refs.map((r) => r['reference_type']), [
          'character',
          'style',
          'character&style',
          if (v5) 'outfit',
        ]);
        expect(
          refs.map((r) => r['reference_image']),
          expected['director_reference_images'],
        );
        expect(
          refs.map((r) => r['strength']),
          expected['director_reference_strength_values'],
        );
        if (v5) {
          expect(refs.first['prefer_same_outfit'], isTrue);
          expect(refs[2]['prefer_same_outfit'], isFalse);
          expect(refs.last, isNot(contains('fidelity')));
        } else {
          for (final (i, ref) in refs.indexed) {
            expect(ref['fidelity'], closeTo(precise[i].fidelity, 1e-12));
            expect(ref, isNot(contains('prefer_same_outfit')));
          }
        }
      },
    );
  }
  test(
    'upstream limit: 16 precise slots accepted, 17 raises the original exception',
    () async {
      final p = _v45.copyWith(
        preciseReferences: List.filled(16, cached45.first),
      );
      expect((await _operate(p))['references'], hasLength(16));
      await expectLater(
        _operate(
          p.copyWith(preciseReferences: List.filled(17, cached45.first)),
        ),
        throwsA(isA<PreciseReferenceLimitException>()),
      );
    },
  );
  test(
    'inpaint uses request model for precise eligibility and never forwards Vibe',
    () async {
      final input = ordinaryPng();
      final mask = img.encodePng(
        img.Image(width: 2, height: 1)..setPixelRgb(1, 0, 255, 255, 255),
      );
      for (final id in [
        ImageModels.animeDiffusionV5Full,
        ImageModels.animeDiffusionV5Curated,
        ImageModels.animeDiffusionV45Full,
      ]) {
        final p = _v5.copyWith(
          width: 64,
          height: 64,
          model: id,
          action: ImageGenerationAction.infill,
          sourceImage: input,
          maskImage: mask,
          preciseReferences: cached45,
          vibeReferencesV4: raw,
        );
        final body = await _operate(p);
        expect(body['operation'], 'inpainting');
        expect(body.containsKey('reference_images'), isFalse);
        expect(
          body.containsKey('references'),
          (await official(
            p,
          )).requestParameters.containsKey('director_reference_images'),
        );
      }
    },
  );
  for (final id in [
    ImageModels.animeDiffusionV3,
    ImageModels.furryDiffusionV3,
    ImageModels.animeDiffusionV4Full,
    ImageModels.animeDiffusionV4Curated,
    ImageModels.animeDiffusionV45Full,
    ImageModels.animeDiffusionV45Curated,
    ImageModels.animeDiffusionV5Full,
  ]) {
    test('five Vibes follow native arrays and normalization: $id', () async {
      for (final normalize in [true, false]) {
        final draft = _v5.copyWith(model: id, normalizeVibeStrength: normalize);
        final p = draft.copyWith(
          vibeReferencesV4: [
            raw.last.copyWith(enabled: false),
            for (final (i, vibe) in raw.indexed)
              draft.capabilities.supportsEncodedVibeTransfer
                  ? vibe.withEncodedVibe(
                      base64Encode(Uint8List(1024)..[0] = i + 1),
                      model: id,
                    )
                  : vibe,
          ],
        );
        final expected = (await official(p)).requestParameters;
        final body = await _operate(p);
        expect(body['reference_images'], expected['reference_image_multiple']);
        for (final field in [
          'reference_strength_multiple',
          'reference_information_extracted_multiple',
          'normalize_reference_strength_multiple',
        ]) {
          expect(body[field], expected[field], reason: field);
        }
        expect(
          body['operation'],
          expected.containsKey('reference_image_multiple')
              ? 'vibe-transfer'
              : 'generate',
        );
      }
    });
  }
  test('failed encoding never produces an incomplete paid order', () async {
    final p = _v45.copyWith(vibeReferencesV4: raw);
    var calls = 0;
    await expectLater(
      LfnGenerationRequest.prepare(
        p,
        encodeVibe: (_, {required model, informationExtracted = 1}) async {
          calls++;
          throw const LfnException('cancelled');
        },
      ),
      throwsA(isA<LfnException>().having((e) => e.code, 'code', 'cancelled')),
    );
    expect(calls, 1);
    for (final bad in [
      'AA==',
      base64Encode([...ordinaryPng(), ...Uint8List(1024)]),
    ]) {
      await expectLater(
        _operate(
          _v45.copyWith(
            vibeReferencesV4: [
              VibeReference(displayName: 'wrong', vibeEncoding: bad),
            ],
          ),
        ),
        _unsupported,
      );
    }
  });
}
