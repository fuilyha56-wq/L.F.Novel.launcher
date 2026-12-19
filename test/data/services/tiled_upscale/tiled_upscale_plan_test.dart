import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_exception.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_plan.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_request.dart';

void main() {
  group('planSeamFreeAxis & TiledUpscalePlan', () {
    void expectValidSeamFreePlan(
      TiledUpscalePlan plan, {
      int minOverlap = TiledUpscalePlan.defaultMinOverlap,
    }) {
      expect(plan.outputWidth, plan.sourceWidth * plan.scale);
      expect(plan.outputHeight, plan.sourceHeight * plan.scale);
      expect(plan.tileCount, plan.rows * plan.columns);

      // Verify X segments cover [0, outputWidth) with zero gaps & zero clamping.
      for (var i = 0; i < plan.xSegments.length; i++) {
        final seg = plan.xSegments[i];
        expect(seg.index, i);
        expect(seg.start, greaterThanOrEqualTo(0));
        expect(seg.end, lessThanOrEqualTo(plan.outputWidth));
        expect(seg.modelLength % 64, 0);
        expect(seg.modelLength, inInclusiveRange(64, plan.tileEdge));
        if (i == 0) {
          expect(seg.start, 0);
          expect(seg.overlapBefore, 0);
        } else {
          final prev = plan.xSegments[i - 1];
          final overlap = prev.end - seg.start;
          expect(overlap, greaterThanOrEqualTo(minOverlap));
          expect(overlap, greaterThan(0));
          expect(seg.overlapBefore, overlap);
          expect(prev.overlapAfter, overlap);
        }
        if (i == plan.xSegments.length - 1) {
          expect(seg.end, plan.outputWidth);
          expect(seg.overlapAfter, 0);
        }
      }

      // Verify Y segments cover [0, outputHeight) with zero gaps & zero clamping.
      for (var i = 0; i < plan.ySegments.length; i++) {
        final seg = plan.ySegments[i];
        expect(seg.index, i);
        expect(seg.start, greaterThanOrEqualTo(0));
        expect(seg.end, lessThanOrEqualTo(plan.outputHeight));
        expect(seg.modelLength % 64, 0);
        expect(seg.modelLength, inInclusiveRange(64, plan.tileEdge));
        if (i == 0) {
          expect(seg.start, 0);
          expect(seg.overlapBefore, 0);
        } else {
          final prev = plan.ySegments[i - 1];
          final overlap = prev.end - seg.start;
          expect(overlap, greaterThanOrEqualTo(minOverlap));
          expect(overlap, greaterThan(0));
          expect(seg.overlapBefore, overlap);
          expect(prev.overlapAfter, overlap);
        }
        if (i == plan.ySegments.length - 1) {
          expect(seg.end, plan.outputHeight);
          expect(seg.overlapAfter, 0);
        }
      }

      // Verify every tile stays strictly inside output bounds.
      for (var idx = 0; idx < plan.tileCount; idx++) {
        final tile = plan.tileAt(idx);
        expect(tile.index, idx);
        expect(tile.outputX, greaterThanOrEqualTo(0));
        expect(tile.outputY, greaterThanOrEqualTo(0));
        expect(tile.outputRight, lessThanOrEqualTo(plan.outputWidth));
        expect(tile.outputBottom, lessThanOrEqualTo(plan.outputHeight));
      }
    }

    test('1024x1024 @ 2x produces 3x3 grid with exact 512px overlap (never 0px)', () {
      final plan = TiledUpscalePlan.create(
        sourceWidth: 1024,
        sourceHeight: 1024,
        scale: 2,
      );

      expect(plan.outputWidth, 2048);
      expect(plan.outputHeight, 2048);
      expect(plan.columns, 3);
      expect(plan.rows, 3);
      expect(plan.tileCount, 9);

      expect(plan.xSegments.map((s) => s.start).toList(), [0, 512, 1024]);
      expect(plan.ySegments.map((s) => s.start).toList(), [0, 512, 1024]);
      expect(plan.xSegments[0].overlapAfter, 512);
      expect(plan.xSegments[1].overlapBefore, 512);
      expect(plan.xSegments[1].overlapAfter, 512);
      expect(plan.xSegments[2].overlapBefore, 512);
      expectValidSeamFreePlan(plan);
    });

    test('2048x2048 @ 2x has guaranteed >= 128px interior overlaps', () {
      final plan = TiledUpscalePlan.create(
        sourceWidth: 2048,
        sourceHeight: 2048,
        scale: 2,
      );

      expect(plan.outputWidth, 4096);
      expect(plan.outputHeight, 4096);
      // ceil((4096 - 128) / 896) = ceil(3968 / 896) = 5
      expect(plan.columns, 5);
      expect(plan.rows, 5);
      expect(plan.tileCount, 25);
      expectValidSeamFreePlan(plan);
    });

    test('boundary lengths around 1024 and 1920 satisfy seam-free guarantees', () {
      final exact1024 = planSeamFreeAxis(1024);
      expect(exact1024, hasLength(1));
      expect(exact1024.single.start, 0);
      expect(exact1024.single.length, 1024);
      expect(exact1024.single.modelLength, 1024);
      expect(exact1024.single.needsPadding, isFalse);

      final justOver1024 = planSeamFreeAxis(1025);
      expect(justOver1024, hasLength(2));
      expect(justOver1024[0].start, 0);
      expect(justOver1024[1].start, 1);
      expect(justOver1024[0].overlapAfter, 1023);
      expect(justOver1024[1].overlapBefore, 1023);

      final exact1920 = planSeamFreeAxis(1920);
      expect(exact1920, hasLength(2));
      expect(exact1920[0].start, 0);
      expect(exact1920[1].start, 896);
      expect(exact1920[0].overlapAfter, 128);
      expect(exact1920[1].overlapBefore, 128);

      final justOver1920 = planSeamFreeAxis(1921);
      expect(justOver1920, hasLength(3));
      expect(justOver1920[0].overlapAfter, greaterThanOrEqualTo(128));
      expect(justOver1920[1].overlapAfter, greaterThanOrEqualTo(128));
      expect(justOver1920.last.end, 1921);
    });

    test('small images < 1024 use a single tile padded to the 64px grid', () {
      final plan = TiledUpscalePlan.create(
        sourceWidth: 200,
        sourceHeight: 150,
        scale: 2,
      );

      expect(plan.tileCount, 1);
      final tile = plan.tileAt(0);
      expect(tile.outputX, 0);
      expect(tile.outputY, 0);
      expect(tile.outputWidth, 400);
      expect(tile.outputHeight, 300);
      expect(tile.modelWidth, 448);
      expect(tile.modelHeight, 320);
      expect(tile.needsPadding, isTrue);
      expect(tile.overlapLeft, 0);
      expect(tile.overlapRight, 0);
      expect(tile.overlapTop, 0);
      expect(tile.overlapBottom, 0);

      final tiny = TiledUpscalePlan.create(
        sourceWidth: 10,
        sourceHeight: 15,
        scale: 2,
      );
      expect(tiny.tileAt(0).modelWidth, 64);
      expect(tiny.tileAt(0).modelHeight, 64);
    });

    test('odd dimensions across all scales 2..6 always maintain >= 128px interior overlap', () {
      const sizes = <(int, int)>[
        (333, 777),
        (832, 1216),
        (1001, 1503),
        (1920, 1080),
        (2500, 1777),
      ];
      for (final (w, h) in sizes) {
        for (var scale = TiledUpscalePlan.minScale;
            scale <= TiledUpscalePlan.maxScale;
            scale++) {
          if (w * scale > TiledUpscalePlan.maxOutputDimension ||
              h * scale > TiledUpscalePlan.maxOutputDimension) {
            expect(
              () => TiledUpscalePlan.create(
                sourceWidth: w,
                sourceHeight: h,
                scale: scale,
              ),
              throwsA(
                isA<TiledUpscaleException>().having(
                  (e) => e.code,
                  'code',
                  TiledUpscaleException.invalidSize,
                ),
              ),
            );
            continue;
          }
          final plan = TiledUpscalePlan.create(
            sourceWidth: w,
            sourceHeight: h,
            scale: scale,
          );
          expectValidSeamFreePlan(plan);
        }
      }
    });

    test('rejects invalid scale and dimensions', () {
      expect(
        () => TiledUpscalePlan.create(
          sourceWidth: 512,
          sourceHeight: 512,
          scale: 1,
        ),
        throwsA(
          isA<TiledUpscaleException>().having(
            (e) => e.code,
            'code',
            TiledUpscaleException.invalidParameters,
          ),
        ),
      );
      expect(
        () => TiledUpscalePlan.create(
          sourceWidth: 512,
          sourceHeight: 512,
          scale: 7,
        ),
        throwsA(
          isA<TiledUpscaleException>().having(
            (e) => e.code,
            'code',
            TiledUpscaleException.invalidParameters,
          ),
        ),
      );
      expect(
        () => TiledUpscalePlan.create(
          sourceWidth: 0,
          sourceHeight: 512,
          scale: 2,
        ),
        throwsA(
          isA<TiledUpscaleException>().having(
            (e) => e.code,
            'code',
            TiledUpscaleException.invalidSource,
          ),
        ),
      );
      expect(
        () => TiledUpscalePlan.create(
          sourceWidth: 5000,
          sourceHeight: 5000,
          scale: 4,
        ),
        throwsA(
          isA<TiledUpscaleException>().having(
            (e) => e.code,
            'code',
            TiledUpscaleException.invalidSize,
          ),
        ),
      );
    });
  });

  group('TiledUpscaleRequest, prompt, models, concurrency, and quotes', () {
    test('buildTiledUpscalePrompt aligns with LFN Web and is idempotent', () {
      final emptyPrompt = buildTiledUpscalePrompt('   ');
      expect(
        emptyPrompt,
        'high quality, detailed image, preserve the source composition, '
        'subject identity, colors, and local geometry; continue details '
        'naturally across the crop edges',
      );
      expect(buildTiledUpscalePrompt(emptyPrompt), emptyPrompt);

      final custom = buildTiledUpscalePrompt('1girl, sunlit garden');
      expect(
        custom,
        '1girl, sunlit garden, preserve the source composition, subject '
        'identity, colors, and local geometry; continue details naturally '
        'across the crop edges',
      );
      expect(
        buildTiledUpscalePrompt('1girl, sunlit garden,'),
        custom,
      );
    });

    test('filterTiledUpscaleModels excludes inpaint, retired, and non-NAI models', () {
      final lfnFiltered = filterTiledUpscaleModels(
        const [
          'nai-v5-full',
          'nai-v5-full-medium',
          'nai-v5-inpaint',
          'nai-v5-inpaint-medium',
          'nai-v4.5-full',
          'nai-v4.5-full-limit',
          'nai-v4.5-inpaint',
          'nai-diffusion-4-5-full-inpainting',
          'gpt-image-1',
          'flux-pro',
          'nai-v3',
          'nai-v3-inpaint',
        ],
        lfnCatalog: true,
      );

      expect(
        lfnFiltered.map((m) => m.nativeModelId).toList(),
        [
          ImageModels.animeDiffusionV5Full,
          ImageModels.animeDiffusionV45Full,
          ImageModels.animeDiffusionV3,
          ImageModels.animeDiffusionV5FullMedium,
        ],
      );
      expect(
        lfnFiltered.map((m) => m.wireId).toList(),
        ['nai-v5-full', 'nai-v4.5-full', 'nai-v3', 'nai-v5-full-medium'],
      );

      final naiModels = officialNaiTiledUpscaleModels();
      expect(naiModels, isNotEmpty);
      expect(
        naiModels.any((m) => isTiledUpscaleInpaintModel(m.nativeModelId)),
        isFalse,
      );
    });

    test('v5-medium auto-clamps effectiveSteps to 14', () {
      const reqByAlias = TiledUpscaleRequest(
        scale: 2,
        model: 'nai-v5-full-medium',
        steps: 28,
      );
      expect(reqByAlias.effectiveSteps, 14);
      expect(reqByAlias.nativeModelId, ImageModels.animeDiffusionV5FullMedium);

      const reqByNative = TiledUpscaleRequest(
        scale: 2,
        model: ImageModels.animeDiffusionV5FullMedium,
        steps: 40,
      );
      expect(reqByNative.effectiveSteps, 14);

      const reqV45 = TiledUpscaleRequest(
        scale: 2,
        model: ImageModels.animeDiffusionV45Full,
        steps: 28,
      );
      expect(reqV45.effectiveSteps, 28);
    });

    test('tileUpscaleConcurrencyLimit matches LFN Web /api/image-capacity rules', () {
      const capacity = <String, dynamic>{
        'available': true,
        'capacity': <String, dynamic>{
          'total': 12,
          'v5': 6,
          'v45': 9,
          'anlas': 4,
          'v5_and_anlas': 3,
          'v45_and_anlas': 5,
          'concurrency': 4,
        },
      };

      expect(
        tileUpscaleConcurrencyLimit('nai-v5-full', 28, capacity),
        6,
      );
      expect(
        tileUpscaleConcurrencyLimit('nai-v5-full', 32, capacity),
        3,
      );
      expect(
        tileUpscaleConcurrencyLimit(
          ImageModels.animeDiffusionV5FullMedium,
          40,
          capacity,
        ),
        6, // v5-medium auto-clamps to 14 steps (<= 28)
      );
      expect(
        tileUpscaleConcurrencyLimit(
          ImageModels.animeDiffusionV45Full,
          28,
          capacity,
        ),
        9,
      );
      expect(
        tileUpscaleConcurrencyLimit('nai-v4.5-full', 35, capacity),
        5,
      );
      expect(
        tileUpscaleConcurrencyLimit('nai-v3', 28, capacity),
        4,
      );
      // Fallback when unavailable
      expect(
        tileUpscaleConcurrencyLimit('nai-v5-full', 28, null),
        2,
      );
      expect(
        tileUpscaleConcurrencyLimit(
          'nai-v5-full',
          28,
          const {'available': false},
        ),
        2,
      );
      // Clamped to 1..30
      expect(
        tileUpscaleConcurrencyLimit(
          'nai-v5-full',
          28,
          const {'v5': 99},
        ),
        30,
      );
      expect(
        tileUpscaleConcurrencyLimit(
          'nai-v5-full',
          28,
          const {'v5': 0},
        ),
        1,
      );
      expect(
        parseTileUpscaleGatewaySlots('nai-v5-full', 28, const {'v5': 0}),
        0,
      );
      // Official NAI locked to 1
      expect(
        tileUpscaleConcurrencyLimit(
          ImageModels.animeDiffusionV5Full,
          28,
          capacity,
          isNai: true,
        ),
        1,
      );
    });

    test('TiledUpscaleQuote.forNai computes Opus free and paid Anlas accurately', () {
      final plan = TiledUpscalePlan.create(
        sourceWidth: 1024,
        sourceHeight: 1024,
        scale: 2,
      );
      const request = TiledUpscaleRequest(
        scale: 2,
        model: ImageModels.animeDiffusionV45Full,
        steps: 28,
        strength: 0.10,
      );

      final opusQuote = TiledUpscaleQuote.forNai(
        plan: plan,
        request: request,
        isOpus: true,
      );
      expect(opusQuote.tileCount, 9);
      expect(opusQuote.concurrencyLimit, 1);
      expect(opusQuote.anlasCost, 0);
      expect(opusQuote.isOpusFree, isTrue);

      final paidQuote = TiledUpscaleQuote.forNai(
        plan: plan,
        request: request,
        isOpus: false,
      );
      expect(paidQuote.anlasCost, greaterThan(0));
      expect(paidQuote.isOpusFree, isFalse);
    });
  });
}
