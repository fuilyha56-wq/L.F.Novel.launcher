import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/enums/precise_ref_type.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_item.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/models/precise_ref/precise_ref_library_entry.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_library_category.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_library_entry.dart';
import 'package:lfn_launcher/data/models/vibe/vibe_reference.dart';
import 'package:lfn_launcher/data/services/precise_ref_library_storage_service.dart';
import 'package:lfn_launcher/data/services/vibe_library_storage_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_provider.dart';
import 'package:lfn_launcher/presentation/providers/precise_ref_library_provider.dart';
import 'package:lfn_launcher/presentation/providers/vibe_library_provider.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/gallery_media_actions.dart';
import 'package:lfn_launcher/presentation/screens/vibe_library/widgets/vibe_image_encode_dialog.dart';

import '../../../helpers/grayscale_png_fixture.dart';

void main() {
  testWidgets('精确参考经原图导入一次，就地刷新并对比同长原件', (tester) async {
    final app = _App();
    final container = await app.open(tester);
    await tester.tap(find.text('precise'));
    await tester.pumpAndSettle();
    expect(app.precise.imports, [app.gallery.bytes]);
    final state = container.read(preciseRefLibraryNotifierProvider);
    expect(state.entries.single.type, PreciseRefType.characterAndStyle);
    expect(state.filteredEntries.single.name, contains('character_assets'));
    await tester.tap(find.text('precise'));
    await tester.pumpAndSettle();
    expect(app.precise.imports, hasLength(1));
    expect(app.precise.reads, 1);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('Vibe 确认后只存可再次编码的原图，刷新且不重复保存', (tester) async {
    final app = _App();
    final container = await app.open(tester);
    await tester.tap(find.text('vibe'));
    await tester.pumpAndSettle();
    final dialog = find.byType(VibeImageEncodeDialog);
    expect(tester.widget<VibeImageEncodeDialog>(dialog).encodeImage, isFalse);
    expect(app.vibe.saved, isEmpty);
    await _confirm(tester);
    final saved = app.vibe.saved.single;
    expect(saved.rawImageData, app.gallery.bytes);
    expect(saved.sourceType, VibeSourceType.rawImage);
    expect(saved.vibeEncoding, isEmpty);
    expect(app.vibe.refreshes, 1);
    expect(
      container.read(vibeLibraryNotifierProvider).entries.single.id,
      saved.id,
    );
    await tester.tap(find.text('vibe'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(app.vibe.saved, hasLength(1));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('取消或切换媒体后确认不写入 Vibe', (tester) async {
    final app = _App();
    await app.open(tester);
    await tester.tap(find.text('vibe'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(VibeImageEncodeDialog))).pop();
    await tester.pumpAndSettle();
    expect(app.vibe.saved, isEmpty);
    await tester.tap(find.text('vibe'));
    await tester.pumpAndSettle();
    app.active = false;
    await _confirm(tester);
    expect(app.vibe.saved, isEmpty);
    expect(app.vibe.refreshes, 0);
  });
}

Future<void> _confirm(WidgetTester tester) async {
  final button = find.descendant(
    of: find.byType(VibeImageEncodeDialog),
    matching: find.byType(FilledButton),
  );
  await tester.ensureVisible(button);
  await tester.pump();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

class _App {
  final gallery = _Gallery();
  final precise = _Precise();
  final vibe = _Vibe();
  bool active = true;

  Future<ProviderContainer> open(WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: [
        onlineGalleryRepositoryProvider.overrideWithValue(gallery),
        preciseRefLibraryStorageServiceProvider.overrideWithValue(precise),
        vibeLibraryStorageServiceProvider.overrideWithValue(vibe),
      ],
    );
    addTearDown(container.dispose);
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final item = GalleryItem(
      id: 8,
      sourceId: GallerySourceId.characterAssets,
      fileSize: gallery.bytes.length,
      cover: const GalleryMedia(
        id: '8:precise',
        width: 3,
        height: 2,
        downloadUrl:
            'https://raw.githubusercontent.com/2786886095/'
            'novelai-reference-assets/main/assets/example.png',
      ),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () => GalleryMediaActions.addToPreciseLibrary(
                        context,
                        ref,
                        item,
                      ),
                      child: const Text('precise'),
                    ),
                    TextButton(
                      onPressed: () => GalleryMediaActions.addToVibeLibrary(
                        context,
                        ref,
                        item,
                        isCurrent: () => active,
                      ),
                      child: const Text('vibe'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return container;
  }
}

class _Gallery extends Fake implements OnlineGalleryRepository {
  final bytes = grayscalePng(width: 3, height: 2);

  @override
  Future<Uint8List> downloadCharacterAsset(
    GalleryItem item, {
    bool thumbnail = false,
    CancelToken? cancelToken,
  }) async {
    if (thumbnail) throw StateError('Expected the original');
    return bytes;
  }
}

class _Precise extends Fake implements PreciseRefLibraryStorageService {
  final imports = <Uint8List>[];
  int reads = 0;

  @override
  Future<List<PreciseRefLibraryEntry>> getAllEntries() async => const [];

  @override
  Future<int?> getImageLength(String id) async => imports.first.length;

  @override
  Future<Uint8List?> readImageBytes(String id) async {
    reads++;
    return Uint8List.fromList(imports.first);
  }

  @override
  Future<PreciseRefLibraryEntry> importFromBytes(
    Uint8List bytes, {
    required String name,
    PreciseRefType type = PreciseRefType.characterAndStyle,
    bool? preferSameOutfit,
    double strength = 1,
    double fidelity = 1,
  }) async {
    imports.add(bytes);
    return PreciseRefLibraryEntry.create(
      id: 'precise',
      name: name,
      imagePath: 'memory.png',
      type: type,
    );
  }
}

class _Vibe extends Fake implements VibeLibraryStorageService {
  final saved = <VibeLibraryEntry>[];
  int refreshes = 0;

  @override
  Future<VibeLibraryEntry?> findMatchingEntry(VibeReference vibe) async =>
      saved.firstOrNull;

  @override
  Future<VibeLibraryEntry> saveEntry(VibeLibraryEntry entry) async {
    saved.add(entry);
    return entry;
  }

  @override
  Future<List<VibeLibraryEntry>> getDisplayEntries() async {
    refreshes++;
    return saved.map((entry) => entry.toDisplayEntry()).toList();
  }

  @override
  Future<List<VibeLibraryCategory>> getAllCategories() async => const [];
}
