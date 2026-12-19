import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/core/platform/platform_capabilities.dart';
import 'package:lfn_launcher/data/services/lfn/tiled/lfn_tile_quote.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_backend.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_exception.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_plan.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_request.dart';
import 'package:lfn_launcher/data/services/tiled_upscale/tiled_upscale_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/screens/tiled_upscale/tiled_editor.dart';
import 'package:lfn_launcher/presentation/screens/tiled_upscale/tiled_media.dart';
import 'package:lfn_launcher/presentation/screens/tiled_upscale/tiled_upscale_screen.dart';

final class _FakeTiledBackend implements TiledUpscaleTileBackend {
  _FakeTiledBackend({
    this.kind = TiledUpscaleBackendKind.lfn,
    List<TiledUpscaleModelOption>? models,
    this.totalAff = 2.5,
    this.isFree = false,
    this.failIndicesOnFirstRun = const <int>{},
    this.watermarkSigned = true,
  }) : models =
           models ??
           const [
             TiledUpscaleModelOption(
               nativeModelId: ImageModels.animeDiffusionV45Full,
               label: 'NAI Diffusion V4.5 Full',
               wireId: 'nai-v4.5-full',
             ),
             TiledUpscaleModelOption(
               nativeModelId: ImageModels.animeDiffusionV5FullMedium,
               label: 'NAI Diffusion V5 Full (Medium)',
               wireId: 'nai-v5-full-medium',
             ),
           ];

  @override
  final TiledUpscaleBackendKind kind;
  final List<TiledUpscaleModelOption> models;
  final double totalAff;
  final bool isFree;
  final Set<int> failIndicesOnFirstRun;
  final bool watermarkSigned;

  final List<int> renderedTileIndices = <int>[];
  final Set<int> _alreadyFailedOnce = <int>{};
  int quoteCalls = 0;

  @override
  void guardSource(Uint8List sourceBytes) {
    if (sourceBytes.isEmpty) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
  }

  @override
  Future<List<TiledUpscaleModelOption>> loadAvailableModels({
    CancelToken? cancelToken,
  }) async => models;

  @override
  Future<int> resolveConcurrency(
    TiledUpscaleRequest request, {
    CancelToken? cancelToken,
  }) async => kind == TiledUpscaleBackendKind.nai ? 1 : 4;

  @override
  Future<TiledUpscaleQuote> quote({
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    CancelToken? cancelToken,
  }) async {
    quoteCalls++;
    if (kind == TiledUpscaleBackendKind.lfn) {
      final aff = isFree ? 0.0 : totalAff;
      return TiledUpscaleQuote(
        backend: TiledUpscaleBackendKind.lfn,
        tileCount: plan.tileCount,
        outputWidth: plan.outputWidth,
        outputHeight: plan.outputHeight,
        rows: plan.rows,
        columns: plan.columns,
        effectiveSteps: request.effectiveSteps,
        concurrencyLimit: 4,
        lfnQuote: LfnTileQuote(
          requests: plan.tileCount,
          packageAff: 0,
          personalAff: aff,
          anlas: 0,
        ),
      );
    }
    return TiledUpscaleQuote(
      backend: TiledUpscaleBackendKind.nai,
      tileCount: plan.tileCount,
      outputWidth: plan.outputWidth,
      outputHeight: plan.outputHeight,
      rows: plan.rows,
      columns: plan.columns,
      effectiveSteps: request.effectiveSteps,
      concurrencyLimit: 1,
      anlasCost: isFree ? 0 : 12,
      isOpusFree: isFree,
    );
  }

  @override
  Future<Uint8List> renderTile(
    TiledUpscaleTileInput input, {
    CancelToken? cancelToken,
  }) async {
    renderedTileIndices.add(input.tile.index);
    if (failIndicesOnFirstRun.contains(input.tile.index) &&
        _alreadyFailedOnce.add(input.tile.index)) {
      throw const TiledUpscaleException(
        TiledUpscaleException.apiUnavailable,
        status: 503,
      );
    }
    return input.pngBytes;
  }

  @override
  Future<({Uint8List? bytes, bool signed})> watermarkStitchedPng(
    File stitchedPngFile, {
    CancelToken? cancelToken,
  }) async {
    if (!watermarkSigned) return (bytes: null, signed: false);
    return (bytes: await stitchedPngFile.readAsBytes(), signed: true);
  }
}

void main() {
  late PathProviderPlatform originalPathProvider;
  late Directory supportDir;

  setUp(() {
    originalPathProvider = PathProviderPlatform.instance;
    supportDir = Directory.systemTemp.createTempSync('lfn-tiled-support-');
    PathProviderPlatform.instance = _TestPathProvider(supportDir.path);
  });

  tearDown(() async {
    PathProviderPlatform.instance = originalPathProvider;
    PaintingBinding.instance.imageCache.clear();
    if (supportDir.existsSync()) {
      for (var attempt = 0; attempt < 5; attempt++) {
        try {
          supportDir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          if (attempt == 4) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  Widget launch({
    TiledUpscaleTileBackend? backend,
    TiledUpscaleService? service,
    Locale locale = const Locale('zh'),
    double scale = 1,
  }) => ProviderScope(
    overrides: [
      tiledUpscaleBackendProvider.overrideWithValue(backend),
      if (service != null)
        tiledUpscaleServiceProvider.overrideWithValue(service),
    ],
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: locale,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: const TiledUpscaleScreen(),
    ),
  );

  void configure(WidgetTester tester, Size size) {
    PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
      TargetPlatform.android,
    );
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size
      ..padding = const FakeViewPadding(left: 8, top: 24, right: 8, bottom: 16)
      ..viewInsets = const FakeViewPadding(bottom: 120);
    addTearDown(() {
      PlatformCapabilities.debugOverride = null;
      tester.view.reset();
    });
  }

  testWidgets('signed-out state displays 分块超分 title and login prompt', (
    tester,
  ) async {
    configure(tester, const Size(600, 900));
    await tester.pumpWidget(launch(backend: null, locale: const Locale('zh')));
    await tester.pump();

    expect(find.text('分块超分'), findsOneWidget);
    expect(find.text('请先登录 LFN 或 NovelAI 账号。'), findsOneWidget);
    expect(find.byKey(const Key('tiled-login-button')), findsOneWidget);
    expect(find.text('分块重绘并拼接'), findsOneWidget);
    expect(find.text('细节提示词'), findsOneWidget);
    expect(find.text('排除内容'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final scale in [1.0, 3.0]) {
    testWidgets(
      'Web controls, prompts, and collapsible advanced section stay reachable at ${scale}x across widths',
      (tester) async {
        final backend = _FakeTiledBackend();
        configure(tester, const Size(320, 640));
        await tester.pumpWidget(
          launch(backend: backend, locale: const Locale('en'), scale: scale),
        );
        await tester.pumpAndSettle();

        final editor = find.byType(TiledEditor);
        final draft = tester.widget<TiledEditor>(editor).draft;
        expect(draft.scale, 2);
        expect(draft.strength, 0.10);
        expect(draft.steps, 28);
        expect(draft.cfg, 5.0);
        expect(draft.sampler, Samplers.kEulerAncestral);
        expect(find.text('Tiled Upscale'), findsOneWidget);
        expect(find.text('Upscale & Stitch Tiles'), findsOneWidget);
        expect(find.text('Detail prompt'), findsOneWidget);
        expect(find.text('Negative prompt'), findsOneWidget);

        draft.edit(() {
          draft.scale = 4;
          draft.strength = 0.25;
        });

        for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
          tester.view.physicalSize = Size(width, 640);
          await tester.pump();
          expect(tester.widget<TiledEditor>(editor).draft, same(draft));
          expect(draft.scale, 4);
          expect(draft.strength, 0.25);
          final start = find.byKey(const Key('tiled-upscale-start'));
          await tester.ensureVisible(start);
          await tester.pump();
          expect(tester.widget<FilledButton>(start).onPressed, isNull);
          expect(tester.takeException(), isNull, reason: 'width=$width');
        }

        // Expand collapsible Advanced section and verify controls remain enclosed inside one card.
        final advancedToggle = find.byKey(const Key('tiled-advanced-toggle'));
        await tester.ensureVisible(advancedToggle);
        await tester.tap(advancedToggle);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('lfn-tile-seed')), findsOneWidget);
        expect(find.byKey(const Key('lfn-tile-seed-random')), findsOneWidget);
        await tester.ensureVisible(find.byKey(const Key('lfn-tile-seed-random')));
        await tester.tap(find.byKey(const Key('lfn-tile-seed-random')));
        await tester.pump();
        expect(draft.parsedSeed, isNotNull);

        // V5 Medium locks steps to 14.
        draft.edit(() => draft.model = ImageModels.animeDiffusionV5FullMedium);
        await tester.pump();
        expect(draft.effectiveSteps, 14);
        expect(find.text('Fixed at 14 steps for this model'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  Future<void> pumpUntilFound(
    WidgetTester tester,
    Finder finder, {
    int maxTicks = 120,
  }) async {
    for (var i = 0; i < maxTicks; i++) {
      if (finder.evaluate().isNotEmpty) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    fail('Timed out waiting for $finder');
  }

  testWidgets(
    'quote confirmation, partial failure cache reuse, and retry failed tiles flow',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('lfn-tiled-ui-');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      // 520x200 * 2 = 1040x400 -> 2x1 = 2 tiles (1024x448 each, fast & multi-tile).
      final sourceBytes = Uint8List.fromList(
        img.encodePng(img.Image(width: 520, height: 200)),
      );
      final source = TiledUpscaleSource.inspectSync(sourceBytes);
      final backend = _FakeTiledBackend(
        totalAff: 4.0,
        failIndicesOnFirstRun: const {1},
        watermarkSigned: true,
      );
      final service = TiledUpscaleService(
        resolveGalleryRoot: () async => tempDir.path,
        indexSavedImage: (_, _, _) async {},
        tempBaseDirectory: tempDir,
      );

      configure(tester, const Size(1180, 900));
      await tester.pumpWidget(
        launch(backend: backend, service: service, locale: const Locale('zh')),
      );
      await tester.pumpAndSettle();

      final draft = tester.widget<TiledEditor>(find.byType(TiledEditor)).draft;
      draft.edit(() => draft.source = source);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const Key('tiled-grid-overlay')), findsOneWidget);
      expect(find.byKey(const Key('tiled-plan-dimensions')), findsOneWidget);
      expect(find.text('520 × 200 → 1040 × 400'), findsOneWidget);
      expect(find.text('预计消耗：4 AFF'), findsOneWidget);

      // Start paid run -> opens confirmation dialog.
      final startBtn = find.byKey(const Key('tiled-upscale-start'));
      await tester.ensureVisible(startBtn);
      await tester.pump();
      await tester.tap(startBtn);
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('确认分块超分'), findsOneWidget);
      expect(find.textContaining('4 AFF'), findsWidgets);

      // Confirm inside dialog -> tile 1 fails, tile 0 cached!
      final dialogConfirm = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(FilledButton),
      );
      await tester.tap(dialogConfirm);
      await tester.pump();

      final retryBtn = find.byKey(const Key('tiled-upscale-retry-failed'));
      await pumpUntilFound(tester, retryBtn);

      expect(retryBtn, findsOneWidget);
      final callsAfterFirstRun = List<int>.from(backend.renderedTileIndices);
      expect(callsAfterFirstRun, contains(1));
      final completedBeforeRetry =
          callsAfterFirstRun.where((i) => i != 1).toSet();
      expect(completedBeforeRetry, equals({0}));

      // Retry failed tiles -> must NOT re-render tile 0!
      backend.renderedTileIndices.clear();
      await tester.ensureVisible(retryBtn);
      await tester.pump();
      await tester.tap(retryBtn);
      await tester.pump();
      await pumpUntilFound(tester, find.byType(TiledResult));

      expect(backend.renderedTileIndices, equals([1]));
      expect(find.byType(TiledResult), findsOneWidget);
      expect(
        find.byKey(const Key('tiled-result-watermark-badge')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('free NAI Opus run executes directly without paid confirmation dialog', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync('lfn-tiled-nai-');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });
    final sourceBytes = Uint8List.fromList(
      img.encodePng(img.Image(width: 64, height: 64)),
    );
    final source = TiledUpscaleSource.inspectSync(sourceBytes);
    final backend = _FakeTiledBackend(
      kind: TiledUpscaleBackendKind.nai,
      isFree: true,
      watermarkSigned: false,
    );
    final service = TiledUpscaleService(
      resolveGalleryRoot: () async => tempDir.path,
      indexSavedImage: (_, _, _) async {},
      tempBaseDirectory: tempDir,
    );

    configure(tester, const Size(1180, 900));
    await tester.pumpWidget(
      launch(backend: backend, service: service, locale: const Locale('zh')),
    );
    await tester.pumpAndSettle();

    final draft = tester.widget<TiledEditor>(find.byType(TiledEditor)).draft;
    draft.edit(() => draft.source = source);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('本次预计免费'), findsOneWidget);
    final startBtn = find.byKey(const Key('tiled-upscale-start'));
    await tester.ensureVisible(startBtn);
    await tester.pump();
    await tester.tap(startBtn);
    await tester.pump();
    await pumpUntilFound(tester, find.byType(TiledResult));

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(TiledResult), findsOneWidget);
    expect(find.byKey(const Key('tiled-result-watermark-badge')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _TestPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _TestPathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}
