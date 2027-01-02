import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/core/watermark/watermark_logo_service.dart';
import 'package:lfn_launcher/core/watermark/watermark_render_service.dart';
import 'package:lfn_launcher/data/models/mosaic/mosaic_settings.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_library.dart';
import 'package:lfn_launcher/data/models/watermark/watermark_settings.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/data/services/metadata/unified_metadata_parser.dart';
import 'package:lfn_launcher/data/services/watermark/watermark_assets.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/watermark_settings_provider.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_editor_canvas.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_editor_panel.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_editor_screen.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_editor_session.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_editor_state.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_preview_images.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/derivative_source.dart';
import 'package:lfn_launcher/presentation/screens/derivatives/watermark_preset_card.dart';
import 'package:lfn_launcher/presentation/screens/settings/widgets/watermark/watermark_preset_selector.dart';
import 'package:lfn_launcher/presentation/widgets/common/lfn_select.dart';

import '../../helpers/reachability_expectations.dart';

Finder _preset(String name) => find.byKey(ValueKey('watermark-preset-$name'));

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tapVisiblePart(tester, target);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final storage = LocalStorageService();
  final png = Uint8List.fromList(img.encodePng(img.Image(width: 60, height: 40)));
  late Directory directory;
  late ui.Image preview;
  var decodes = 0;

  setUpAll(() async {
    final temp = await Directory('tool/.tmp').create(recursive: true);
    directory = await temp.createTemp('preset-editor-');
    Hive.init(directory.path);
    await Hive.openBox<dynamic>(StorageKeys.settingsBox, bytes: Uint8List(0));
    preview = await WatermarkRenderService.decodePreview(png);
  });

  setUp(() async {
    decodes = 0;
    await Hive.box<dynamic>(StorageKeys.settingsBox).clear();
  });

  tearDownAll(() async {
    preview.dispose();
    await Hive.close().timeout(const Duration(seconds: 5));
    await directory.delete(recursive: true);
  });

  Widget app({
    Uint8List? bytes,
    DerivativePreviewDecoder? decoder,
    VoidCallback? onSessionRead,
    bool defaultsOnly = true,
    double scale = 1,
    double keyboard = 0,
  }) => ProviderScope(
    overrides: [
      localStorageServiceProvider.overrideWithValue(storage),
      watermarkAssetsProvider.overrideWithValue(
        WatermarkAssets.memory(storage, const WatermarkLogoService()),
      ),
      if (onSessionRead != null)
        lfnSessionProvider.overrideWith((_) {
          onSessionRead();
          return null;
        }),
    ],
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          textScaler: TextScaler.linear(scale),
          viewInsets: EdgeInsets.only(bottom: keyboard),
        ),
        child: child!,
      ),
      home: Scaffold(
        body: DerivativeEditorScreen(
          defaultsOnly: defaultsOnly,
          initialTool: DerivativeEditorTool.watermark,
          sources: [
            DerivativeSource.memory(
              bytes: bytes ?? png,
              fileName: 'sample.png',
            ),
          ],
          initialState: DerivativeEditorState(
            mosaic: const MosaicSettings(effect: MosaicEffect.solid),
            watermark: const WatermarkSettings(),
            addsWatermark: true,
            preservesMetadata: false,
            images: const [DerivativeImageEdits()],
          ),
          decodePreview:
              decoder ??
              (_, {requireStatic = false}) async {
                decodes++;
                return preview.clone();
              },
        ),
      ),
    ),
  );

  DerivativeEditorSession sessionOf(WidgetTester tester) => tester
      .widget<DerivativeEditorCanvas>(find.byType(DerivativeEditorCanvas))
      .session;

  Finder panelScroll() => find
      .descendant(
        of: find.byType(DerivativeEditorPanel),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Scrollable && widget.axisDirection == AxisDirection.down,
        ),
      )
      .first;

  testWidgets(
    'marked local PNG previews and edits offline without changing the source',
    (tester) async {
      final marked = UnifiedMetadataParser.embedTextChunkOnly(
        png,
        'LFN-Watermark',
        'fixture',
      );
      final before = Uint8List.fromList(marked);
      var sessionReads = 0;
      var httpClients = 0;
      final inputs = <Uint8List>[];
      final staticChecks = <bool>[];
      final canvasFinder = find.byType(DerivativeEditorCanvas);
      double textX() => sessionOf(tester)
          .watermarkPreset
          .layer('text')
          .placements[WatermarkLayoutKind.universal]!
          .offsetXRatio;

      await HttpOverrides.runZoned(
        () async {
          final decoded = (await tester.runAsync(
            () => WatermarkRenderService.decodePreview(
              marked,
              requireStatic: true,
            ),
          ))!;
          addTearDown(decoded.dispose);
          await tester.pumpWidget(
            app(
              bytes: marked,
              defaultsOnly: false,
              onSessionRead: () => sessionReads++,
              decoder: (bytes, {requireStatic = false}) async {
                inputs.add(Uint8List.fromList(bytes));
                staticChecks.add(requireStatic);
                return decoded.clone();
              },
            ),
          );
          await tester.pumpAndSettle();
          expect(find.textContaining('protected'), findsNothing);
          expect(canvasFinder, findsOneWidget);
          expect(find.byType(WatermarkPresetCard), findsOneWidget);
          expect(sessionOf(tester).selectedWatermarkLayerId, 'text');
          final originalX = textX();
          tester
              .widget<DerivativeEditorCanvas>(canvasFinder)
              .focusNode
              .requestFocus();
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
          await tester.pumpAndSettle();
          expect(textX(), lessThan(originalX));
          await _tap(tester, find.byTooltip('Undo'));
          expect(textX(), originalX);
        },
        createHttpClient: (_) {
          httpClients++;
          throw StateError('Unexpected HTTP client during local preview');
        },
      );
      expect(inputs.single, orderedEquals(before));
      expect(staticChecks.single, isTrue);
      expect(marked, orderedEquals(before));
      expect(sessionReads, 0);
      expect(httpClients, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('failed preview decoding shows retry', (tester) async {
    final invalid = Uint8List.fromList([1, 2, 3]);
    await tester.pumpWidget(
      app(
        bytes: invalid,
        defaultsOnly: false,
        decoder: (bytes, {requireStatic = false}) async {
          decodes++;
          throw const FormatException('Invalid image data');
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(decodes, 1);
    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    await _tap(tester, find.byIcon(Icons.refresh));
    expect(decodes, 2);
    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    expect(find.byType(DerivativeEditorCanvas), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'new text layer survives breakpoints; undo, redo and explicit save apply to draft',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1180, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Add text'),
        160,
        scrollable: panelScroll(),
        maxScrolls: 12,
      );
      await tester.tap(find.text('Add text'));
      await tester.pumpAndSettle();
      expect(sessionOf(tester).watermarkPreset.layers, hasLength(3));
      final selected = sessionOf(tester).selectedWatermarkLayerId;
      expect(selected, isNot('text'));
      expect(storage.getSetting<Object?>(WatermarkLibraryV2.key), isNull);
      for (final width in <double>[320, 600, 840, 1180, 1600]) {
        await tester.binding.setSurfaceSize(Size(width, 800));
        await tester.pumpAndSettle();
        expect(sessionOf(tester).selectedWatermarkLayerId, selected);
        expect(tester.takeException(), isNull, reason: 'width=$width');
      }
      await tester.tap(find.byTooltip('Undo'));
      await tester.pumpAndSettle();
      expect(sessionOf(tester).watermarkPreset.layers, hasLength(2));
      await tester.tap(find.byTooltip('Redo'));
      await tester.pumpAndSettle();
      expect(sessionOf(tester).selectedWatermarkLayerId, selected);
      await _tap(tester, find.byTooltip('Reset'));
      expect(sessionOf(tester).watermarkPreset.layers, hasLength(2));
      await _tap(tester, find.byTooltip('Undo'));
      expect(sessionOf(tester).selectedWatermarkLayerId, selected);
      await tester.scrollUntilVisible(
        find.text('Save preset'),
        -160,
        scrollable: panelScroll(),
        maxScrolls: 12,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save preset'));
      await tester.pumpAndSettle();
      final saved = WatermarkLibraryV2.decode(
        storage.getSetting<String>(WatermarkLibraryV2.key)!,
      );
      expect(saved.active.layers, hasLength(3));
      await tester.tap(find.byTooltip('Undo'));
      await tester.pumpAndSettle();
      expect(sessionOf(tester).watermarkPreset.layers, hasLength(2));
      expect(
        storage.getSetting<String>(WatermarkLibraryV2.key),
        saved.encode(),
      );
      expect(decodes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '3x active preset menu separates long labels, arrow and selected check',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final original = WatermarkLibraryV2.migrate(const WatermarkSettings());
      final next = original.active.duplicate('A longer default preset');
      final library = original.save(next, apply: true, setDefault: true);
      final choices = <String>[];
      Widget settings({bool enabled = true}) => MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(3)),
          child: child!,
        ),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: WatermarkPresetSelector(
              library: library,
              selected: library.activeId,
              active: true,
              onChanged: enabled ? choices.add : null,
            ),
          ),
        ),
      );
      await tester.pumpWidget(settings());
      await tester.pumpAndSettle();
      expect(_preset('select'), findsOneWidget);
      expect(find.byType(LfnSelect<String>), findsOneWidget);
      expect(find.byIcon(Icons.check), findsNothing);
      final arrow = tester.getRect(find.byIcon(Icons.arrow_drop_down));
      expect(tester.getRect(find.text(next.name)).right, lessThan(arrow.left));
      await _tap(tester, _preset('select'));
      final options = find.byType(PopupMenuItem<String>);
      expect(options, findsNWidgets(2));
      final first = tester.getRect(options.first);
      final second = tester.getRect(options.last);
      expect(first.bottom, lessThanOrEqualTo(second.top));
      final label = find.text('${next.name} · Active preset · Default');
      final check = tester.getRect(find.byIcon(Icons.check));
      expect(tester.getRect(label).right, lessThan(check.left));
      expect(second.contains(check.center), isTrue);
      await _tap(tester, options.first);
      expect(choices, [original.activeId]);
      await tester.pumpWidget(settings(enabled: false));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PopupMenuButton<String>>(
              find.byType(PopupMenuButton<String>),
            )
            .enabled,
        isFalse,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'management keeps save-as separate from apply and confirms destructive actions',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1180, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      WatermarkLibraryV2 saved() => WatermarkLibraryV2.decode(
        storage.getSetting<String>(WatermarkLibraryV2.key)!,
      );
      Future<void> manage(String command) async {
        await _tap(tester, _preset('manage'));
        await _tap(tester, _preset(command));
      }

      expect(tester.widget(_preset('apply')), isA<FilledButton>());
      expect(tester.widget(_preset('save')), isA<FilledButton>());
      expect(_preset('saveAs'), findsNothing);
      await manage('remove');
      expect(
        find.text('Reset the last preset and discard its layers?'),
        findsOneWidget,
      );
      await _tap(tester, find.text('Cancel'));
      expect(storage.getSetting<Object?>(WatermarkLibraryV2.key), isNull);
      await manage('saveAs');
      await tester.enterText(find.byType(TextFormField), 'Studio');
      await _tap(tester, find.text('Confirm'));
      expect(saved().presets, hasLength(2));
      expect(saved().active.name, 'Default');
      expect(saved().template.name, 'Default');
      await manage('setDefault');
      expect(saved().template.name, 'Studio');
      expect(saved().active.name, 'Default');
      await _tap(tester, _preset('apply'));
      expect(saved().active.name, 'Studio');
      await manage('remove');
      expect(find.textContaining('Delete "Studio"?'), findsOneWidget);
      await _tap(tester, find.text('Cancel'));
      expect(saved().presets, hasLength(2));
      await manage('remove');
      await _tap(tester, find.text('Delete'));
      expect(saved().presets, hasLength(1));
      expect(saved().active.name, 'Default');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow 3x and short IME: all grouped controls remain reachable',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(app(scale: 3));
      await tester.pumpAndSettle();
      expect(find.text('Watermark presets'), findsOneWidget);
      await _tap(tester, _preset('manage'));
      final actions = [
        'saveAs',
        'rename',
        'duplicate',
        'setDefault',
        'fromDefault',
        'remove',
      ];
      for (final action in actions) {
        final entry = _preset(action);
        await tester.ensureVisible(entry);
        await tester.pumpAndSettle();
        expect(entry.hitTestable(), findsOneWidget, reason: action);
      }
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_preset('remove'), findsNothing);
      await tester.ensureVisible(_preset('apply'));
      await tester.pumpAndSettle();
      for (final label in [
        'Save preset',
        'Add logo',
        'Group layers',
        'Watermark text',
        'Auto placement',
      ]) {
        await tester.scrollUntilVisible(
          find.text(label),
          150,
          scrollable: panelScroll(),
          maxScrolls: 60,
        );
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
        expect(tester.takeException(), isNull, reason: label);
      }
      await tester.binding.setSurfaceSize(const Size(740, 360));
      await tester.pumpWidget(app(scale: 3, keyboard: 132));
      await tester.pumpAndSettle();
      expect(find.byType(DerivativeEditorPanel), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
