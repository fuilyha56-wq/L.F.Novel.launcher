import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, SystemChannels;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/cache/online_gallery_detail_coordinator.dart';
import 'package:lfn_launcher/core/cache/online_gallery_prefetch_coordinator.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_item.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/models/tag_library/tag_library_category.dart';
import 'package:lfn_launcher/data/services/online_gallery/lfn_gallery_access.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/agent_chat/providers/agent_chat_notifier.dart';
import 'package:lfn_launcher/presentation/agent_chat/widgets/agent_image_attachment.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_dependencies.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_output_filter_provider.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_provider.dart';
import 'package:lfn_launcher/presentation/providers/tag_library_page_provider.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/online_gallery_detail_launcher.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/online_gallery_screen_controller.dart';
import 'package:lfn_launcher/presentation/screens/tag_library_page/widgets/entry_add_dialog.dart';
import 'package:lfn_launcher/presentation/widgets/online_gallery/gallery_detail_dialog.dart';
import 'package:lfn_launcher/presentation/widgets/online_gallery/gallery_prompt_copy_dialog.dart';

import '../../../helpers/grayscale_png_fixture.dart';
import '../../../helpers/memory_local_storage.dart';

const _copy = ValueKey('gallery-detail-action-copy');
const _save = ValueKey('gallery-save-artist-chain');
const _ai = GalleryItem(id: 1, sourceId: GallerySourceId.aiTag);
const _first = GalleryMedia(id: 'first', prompt: 'artist:first');
const _second = GalleryMedia(
  id: 'second',
  prompt: 'sky, 1.25::{artist:one}, artist:two, night::, [artist:three]',
  negativePrompt: 'artist:negative',
);
const _album = GalleryDetail(
  item: _ai,
  media: [_first, _second],
  prompt: 'artist:first',
  characterPrompts: [GalleryCharacterPrompt(label: '', prompt: 'artist:role')],
);

const _outputMenu = ValueKey('image-output-menu');
const _sendToAgent = ValueKey('image-send-to-agent');
// A download target is sufficient for the header; no public image loader is
// needed for the preview. Only the fake access service supplies original bytes.
const _original = GalleryMedia(
  id: '31',
  mediaType: 'image',
  downloadUrl: 'memory:original.png',
  metadata: {'hasOriginal': true},
);
const _lfnItem = GalleryItem(
  id: 31,
  sourceId: GallerySourceId.lfn,
  rating: 'general',
  cover: GalleryMedia(
    id: '31',
    mediaType: 'image',
    downloadUrl: 'memory:cover.png',
    metadata: {'hasOriginal': true},
  ),
  rawSourceMetadata: {
    'accessScope': 'active',
    'publicationVersion': '2',
    'approvedDetail': true,
    'hasOriginal': true,
  },
);
const _lfnDetail = GalleryDetail(item: _lfnItem, media: [_original]);

void main() {
  testWidgets('详情长按与更多按当前页决定入库动作，不回退封面', (tester) async {
    const media = GalleryMedia(
      id: 'one',
      mediaType: 'image',
      downloadUrl: 'https://example.invalid/original.png',
    );
    const menuKey = ValueKey('gallery-detail-image-menu');
    final l10n = lookupAppLocalizations(const Locale('zh'));
    await _openDetail(
      tester,
      const GalleryDetail(item: _ai, media: [media, _second]),
    );
    expect(find.byKey(menuKey), findsOneWidget);
    final viewer = find.byType(PageView);
    await tester.longPress(viewer);
    await tester.pumpAndSettle();
    expect(find.text(l10n.galleryAddToPreciseLibrary), findsOneWidget);
    expect(find.text(l10n.galleryAddToVibeLibrary), findsOneWidget);
    Navigator.of(tester.element(find.text(l10n.galleryAddToVibeLibrary))).pop();
    await tester.pumpAndSettle();
    tester.widget<PageView>(viewer).controller!.jumpToPage(1);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.byKey(menuKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  group('LFN Web 详情图片菜单 #31/#34', () {
    testWidgets('两项入库复用图片菜单；撤销导出权限后不读原图', (tester) async {
      final access = _Access();
      final item = _lfnItem.copyWith(
        rawSourceMetadata: {
          ..._lfnItem.rawSourceMetadata,
          'status': 'approved',
        },
      );
      await _openDetail(
        tester,
        GalleryDetail(item: item, media: const [_original]),
        access: access,
      );
      await tester.tap(find.byKey(_outputMenu));
      await tester.pumpAndSettle();
      final l10n = lookupAppLocalizations(const Locale('zh'));
      expect(find.text(l10n.galleryAddToPreciseLibrary), findsOneWidget);
      expect(find.text(l10n.galleryAddToVibeLibrary), findsOneWidget);
      expect(find.byKey(_sendToAgent), findsOneWidget);
      access.exportAllowed = false;
      await tester.tap(find.text(l10n.galleryAddToPreciseLibrary));
      await tester.pumpAndSettle();
      expect(access.reads, isEmpty);
      expect(tester.takeException(), isNull);
    });
    testWidgets('仅主动添加时读取最新详情的原图，保留原草稿且不发布', (tester) async {
      final access = _Access();
      final container = await _openOutputMenu(tester, access);
      expect(find.byKey(const ValueKey('image-copy')), findsOneWidget);
      expect(find.byKey(const ValueKey('image-save-clean')), findsOneWidget);
      expect(find.byKey(_sendToAgent), findsOneWidget);
      expect(find.byKey(const ValueKey('image-publish-lfn')), findsNothing);
      expect(access.reads, isEmpty);

      await tester.tap(find.byKey(_sendToAgent));
      await tester.pumpAndSettle();
      expect(access.reads, [(item: _lfnItem, large: true, guestExport: false)]);
      expect(access.outputCurrent!(), isTrue);
      expect(container.read(agentImageDraftProvider), isEmpty);
      final png = grayscalePng(width: 3, height: 2);
      access.original.complete(png);
      await tester.pumpAndSettle();
      final attachment = container.read(agentImageDraftProvider).single;
      expect(attachment.bytes, orderedEquals(png));
      expect(attachment.mimeType, 'image/png');
      final chat = container.read(agentChatNotifierProvider);
      expect(chat.composerText, 'draft [image1] ');
      expect(chat.messages, isEmpty);
      expect(access.reads, hasLength(1));
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    for (final action in ['image-copy', 'image-save-clean']) {
      testWidgets('$action 也经原图读取，失效后中断', (tester) async {
        final access = _Access();
        final container = await _openOutputMenu(tester, access);
        expect(access.reads, isEmpty);
        await tester.tap(find.byKey(ValueKey(action)));
        await tester.pumpAndSettle();
        expect(access.reads, [
          (item: _lfnItem, large: true, guestExport: false),
        ]);
        expect(access.outputCurrent!(), isTrue);
        access.exportAllowed = false;
        expect(access.outputCurrent!(), isFalse);
        // Stop at the access boundary, before any clipboard or file picker IO.
        access.original.completeError(StateError('Export revoked'));
        await tester.pumpAndSettle();
        expect(container.read(agentImageDraftProvider), isEmpty);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('可查看但无导出权限的单图不显示菜单', (tester) async {
      final access = _Access()..exportAllowed = false;
      await _openDetail(tester, _lfnDetail, access: access);
      expect(find.byKey(_outputMenu), findsNothing);
      expect(access.reads, isEmpty);
    });

    for (final (reason, media) in [
      (
        '未声明原图',
        const GalleryMedia(
          id: '31',
          mediaType: 'image',
          downloadUrl: 'memory:original.png',
        ),
      ),
      (
        '明确没有原图',
        const GalleryMedia(
          id: '31',
          mediaType: 'image',
          downloadUrl: 'memory:original.png',
          metadata: {'hasOriginal': false},
        ),
      ),
      ('缺少下载地址', _original.copyWith(downloadUrl: '')),
      ('非静态图片', _original.copyWith(mediaType: 'animation')),
    ]) {
      testWidgets('有导出权限但不显示菜单：$reason', (tester) async {
        final access = _Access();
        await _openDetail(
          tester,
          GalleryDetail(item: _lfnItem, media: [media]),
          access: access,
        );
        expect(find.byKey(_outputMenu), findsNothing);
        expect(access.reads, isEmpty);
      });
    }

    testWidgets('同 ID 的其他媒体不能复用当前单图的输出回调', (tester) async {
      final access = _Access();
      await _openDetail(tester, _lfnDetail, access: access);
      final dialog = tester.widget<GalleryDetailDialog>(
        find.byType(GalleryDetailDialog),
      );
      final outputsFor = dialog.imageOutputs!;
      expect(outputsFor(_original), isNotNull);
      expect(outputsFor(dialog.item.cover), isNull);
      expect(outputsFor(_original.copyWith()), isNull);
      expect(access.reads, isEmpty);
    });

    testWidgets('同一作品重开新版本后，旧菜单回调不再取图', (tester) async {
      final access = _Access();
      final container = await _openOutputMenu(tester, access);
      final oldAction = tester
          .widget<PopupMenuItem<Object>>(find.byKey(_sendToAgent))
          .onTap!;
      Navigator.of(tester.element(find.byKey(_sendToAgent))).pop();
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(GalleryDetailDialog))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(GalleryDetailDialog), findsNothing);

      final next = _original.copyWith(downloadUrl: 'memory:next.png');
      final gallery =
          container.read(onlineGalleryNotifierProvider.notifier) as _Gallery;
      gallery.detail = GalleryDetail(
        item: _lfnItem.copyWith(
          cover: next,
          rawSourceMetadata: {
            ..._lfnItem.rawSourceMetadata,
            'publicationVersion': '3',
          },
        ),
        media: [next],
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final current = tester.widget<GalleryDetailDialog>(
        find.byType(GalleryDetailDialog),
      );
      expect(current.detail.media.single, same(next));
      expect(find.byKey(_outputMenu), findsOneWidget);
      expect(access.canExport(_lfnItem), isTrue);
      oldAction();
      await tester.pumpAndSettle();
      expect(access.reads, isEmpty);
      expect(container.read(agentImageDraftProvider), isEmpty);
    });

    testWidgets('多图详情翻页前后都不绑定单图输出', (tester) async {
      final access = _Access();
      await _openDetail(
        tester,
        GalleryDetail(
          item: _lfnItem,
          media: [
            _original,
            _original.copyWith(id: '34'),
          ],
        ),
        access: access,
      );
      expect(find.text('1 / 2'), findsOneWidget);
      expect(find.byKey(_outputMenu), findsNothing);
      tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(1);
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      expect(find.byKey(_outputMenu), findsNothing);
      expect(access.reads, isEmpty);
    });

    testWidgets('菜单打开后撤销导出权限，点击不读取原图', (tester) async {
      final access = _Access();
      final container = await _openOutputMenu(tester, access);
      access.exportAllowed = false;
      await tester.tap(find.byKey(_sendToAgent));
      await tester.pumpAndSettle();
      expect(access.reads, isEmpty);
      expect(container.read(agentImageDraftProvider), isEmpty);
      expect(container.read(agentChatNotifierProvider).composerText, 'draft');
    });

    testWidgets('读取中访问失效，丢弃迟到的原图且不修改草稿', (tester) async {
      final access = _Access();
      final container = await _openOutputMenu(tester, access);
      await tester.tap(find.byKey(_sendToAgent));
      await tester.pumpAndSettle();
      expect(access.reads, hasLength(1));
      expect(access.outputCurrent!(), isTrue);
      access.scope = 'expired';
      expect(access.outputCurrent!(), isFalse);
      access.original.complete(grayscalePng(width: 2, height: 2));
      await tester.pumpAndSettle();
      expect(container.read(agentImageDraftProvider), isEmpty);
      expect(container.read(agentChatNotifierProvider).composerText, 'draft');
      expect(tester.takeException(), isNull);
    });

    for (final source in GallerySourceId.values) {
      if (source == GallerySourceId.lfn) continue;
      testWidgets('${source.label} 同样带原图标记也只保留普通操作', (tester) async {
        final access = _Access();
        await _openDetail(
          tester,
          GalleryDetail(
            item: _lfnItem.copyWith(sourceId: source),
            media: const [_original],
          ),
          access: access,
        );
        expect(
          find.byKey(const ValueKey('gallery-detail-action-download')),
          findsOneWidget,
        );
        expect(find.byKey(_outputMenu), findsNothing);
        expect(access.reads, isEmpty);
      });
    }
  });

  testWidgets('当前图片主正向按原权重预填，沿用分类，不写剪贴板', (tester) async {
    final writes = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') writes.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final category = TagLibraryCategory.create(name: 'Existing');
    await _openCopy(
      tester,
      _album,
      page: 1,
      library: TagLibraryPageState(
        categories: [category],
        selectedCategoryId: category.id,
      ),
    );
    final l10n = lookupAppLocalizations(const Locale('zh'));
    expect(
      find.text(l10n.onlineGallery_saveArtistChainToLibrary),
      findsOneWidget,
    );
    await tester.tap(find.byKey(_save));
    await tester.pumpAndSettle();

    expect(find.byType(GalleryPromptCopyDialog), findsNothing);
    final editor = tester.widget<EntryAddDialog>(find.byType(EntryAddDialog));
    expect(
      editor.initialContent,
      '1.25::{artist:one}, artist:two::, [artist:three]',
    );
    expect(editor.categories, [category]);
    expect(editor.initialCategoryId, category.id);
    expect(writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分类源只保存过滤后的画师分类，不要求勾选画师', (tester) async {
    const item = GalleryItem(
      id: 2,
      tagString: 'solo a b',
      tagStringGeneral: 'solo artist:general',
      tagStringArtist: 'a b',
      tagStringCharacter: 'artist:role',
    );
    await _openCopy(
      tester,
      const GalleryDetail(item: item, media: []),
      filtered: {'a'},
      library: const TagLibraryPageState(selectedCategoryId: 'favorites'),
    );
    await tester.tap(find.byKey(_save));
    await tester.pumpAndSettle();
    final editor = tester.widget<EntryAddDialog>(find.byType(EntryAddDialog));
    expect(editor.initialContent, 'artist:b');
    expect(editor.initialCategoryId, isNull);
    expect(editor.categories, isEmpty);
  });

  testWidgets('画师分类全被过滤时不从普通标签提取', (tester) async {
    const item = GalleryItem(
      id: 3,
      sourceId: GallerySourceId.safebooru,
      tagString: 'artist:fallback',
      tagStringArtist: 'hidden',
    );
    await _openCopy(
      tester,
      const GalleryDetail(item: item, media: []),
      filtered: {'hidden'},
    );
    expect(find.byType(GalleryPromptCopyDialog), findsOneWidget);
    expect(find.byKey(_save), findsNothing);
  });

  testWidgets('本图没有主正向时不回退到首图、原文、负词或角色', (tester) async {
    await _openCopy(
      tester,
      const GalleryDetail(
        item: _ai,
        media: [
          _first,
          GalleryMedia(id: 'blank', rawMetadata: 'artist:raw'),
        ],
        prompt: 'artist:first',
        negativePrompt: 'artist:negative',
        characterPrompts: [
          GalleryCharacterPrompt(label: '', prompt: 'artist:role'),
        ],
      ),
      page: 1,
    );
    expect(find.byType(GalleryPromptCopyDialog), findsOneWidget);
    expect(find.byKey(_save), findsNothing);
  });

  testWidgets('纯文字词条缺少公开主正向时不从元数据提取画师', (tester) async {
    const item = GalleryItem(
      id: 5,
      sourceId: GallerySourceId.quickTagCloud,
      cover: GalleryMedia.noImage,
      rawSourceMetadata: {'prompt': 'artist:hidden'},
    );
    await _openCopy(
      tester,
      const GalleryDetail(item: item, media: [], negativePrompt: 'lowres'),
    );
    expect(find.byType(GalleryPromptCopyDialog), findsOneWidget);
    expect(find.byKey(_save), findsNothing);
  });

  testWidgets('只有负词和角色含画师时隐藏入库动作', (tester) async {
    await _openCopy(
      tester,
      const GalleryDetail(
        item: _ai,
        media: [
          GalleryMedia(
            id: 'plain',
            prompt: 'sky | girl, artist:inline',
            negativePrompt: 'artist:negative',
          ),
        ],
        prompt: 'sky',
        characterPrompts: [
          GalleryCharacterPrompt(label: '', prompt: 'artist:role'),
        ],
      ),
    );
    expect(find.byType(GalleryPromptCopyDialog), findsOneWidget);
    expect(find.byKey(_save), findsNothing);
  });

  testWidgets('打开后全部画师被过滤时不进入词库', (tester) async {
    final container = await _openCopy(tester, _album);
    await container
        .read(onlineGalleryOutputFilterProvider.notifier)
        .addTag('first');
    await tester.pump();
    await tester.tap(find.byKey(_save));
    await tester.pumpAndSettle();
    expect(find.byType(EntryAddDialog), findsNothing);
  });

  testWidgets('弹窗打开后重新过滤，组内未被过滤的画师保留原权重', (tester) async {
    final container = await _openCopy(tester, _album, page: 1);
    await container.read(onlineGalleryOutputFilterProvider.notifier).addTags([
      'artist:two',
      'three',
    ]);
    await tester.pump();
    await tester.tap(find.byKey(_save));
    await tester.pumpAndSettle();
    final editor = tester.widget<EntryAddDialog>(find.byType(EntryAddDialog));
    expect(editor.initialContent, '1.25::{artist:one}::');
  });

  testWidgets('复制弹窗期间翻页不保存旧图的画师串', (tester) async {
    await _openCopy(tester, _album);
    tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(1);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_save));
    await tester.pumpAndSettle();
    expect(find.byType(EntryAddDialog), findsNothing);
  });

  testWidgets('LFN Web 已公开提示词在访问失效后不再预填', (tester) async {
    final access = _Access();
    const item = GalleryItem(
      id: 4,
      sourceId: GallerySourceId.lfn,
      rawSourceMetadata: {'accessScope': 'active', 'publicationVersion': '1'},
    );
    await _openCopy(
      tester,
      const GalleryDetail(
        item: item,
        media: [GalleryMedia(id: '4')],
        prompt: 'artist:published',
        rawSourceMetadata: {'parametersLocked': false, 'promptMode': 'partial'},
      ),
      access: access,
    );
    expect(find.byKey(_save), findsOneWidget);
    access.scope = 'expired';
    await tester.tap(find.byKey(_save));
    await tester.pumpAndSettle();
    expect(find.byType(EntryAddDialog), findsNothing);
  });
}

Future<ProviderContainer> _openOutputMenu(
  WidgetTester tester,
  _Access access,
) async {
  const card = GalleryItem(
    id: 31,
    sourceId: GallerySourceId.lfn,
    rawSourceMetadata: {'accessScope': 'active', 'publicationVersion': '1'},
  );
  final container = await _openDetail(
    tester,
    _lfnDetail,
    preloadedDetail: const GalleryDetail(item: card, media: []),
    access: access,
  );
  await tester.tap(find.byKey(_outputMenu));
  await tester.pumpAndSettle();
  expect(find.byKey(_sendToAgent), findsOneWidget);
  return container;
}

Future<ProviderContainer> _openCopy(
  WidgetTester tester,
  GalleryDetail detail, {
  int page = 0,
  Set<String> filtered = const {},
  TagLibraryPageState library = const TagLibraryPageState(),
  _Access? access,
}) async {
  final container = await _openDetail(
    tester,
    detail,
    filtered: filtered,
    library: library,
    access: access,
  );
  if (page != 0) {
    tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(page);
    await tester.pumpAndSettle();
  }
  await tester.tap(find.byKey(_copy));
  await tester.pumpAndSettle();
  return container;
}

Future<ProviderContainer> _openDetail(
  WidgetTester tester,
  GalleryDetail detail, {
  GalleryDetail? preloadedDetail,
  Set<String> filtered = const {},
  TagLibraryPageState library = const TagLibraryPageState(),
  _Access? access,
}) async {
  final initial = preloadedDetail ?? detail;
  tester.view.physicalSize = const Size(1280, 960);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final controller = OnlineGalleryScreenController(
    prefetchCoordinator: OnlineGalleryPrefetchCoordinator(
      preloader: (_) => fail('Unexpected media request'),
    ),
  );
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localStorageServiceProvider.overrideWithValue(MemoryLocalStorage()),
        onlineGalleryNotifierProvider.overrideWith(() => _Gallery(detail)),
        tagLibraryPageNotifierProvider.overrideWith(() => _Library(library)),
        agentChatNotifierProvider.overrideWith(_DraftChat.new),
        if (access != null)
          lfnGalleryAccessProvider.overrideWith((_) => access),
      ],
      child: MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Consumer(
          builder: (context, ref, _) => Scaffold(
            body: TextButton(
              onPressed: () => OnlineGalleryDetailLauncher(
                context: context,
                ref: ref,
                controller: controller,
              ).show(context, initial.item, preloadedDetail: initial),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  final container = ProviderScope.containerOf(
    tester.element(find.text('open')),
    listen: false,
  );
  await container
      .read(onlineGalleryOutputFilterProvider.notifier)
      .addTags(filtered);
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  final dialog = tester.widget<GalleryDetailDialog>(
    find.byType(GalleryDetailDialog),
  );
  expect(dialog.detail, same(detail));
  return container;
}

class _DraftChat extends AgentChatNotifier {
  @override
  AgentChatState build() => const AgentChatState(
    initialized: true,
    activeSessionId: 'local',
    composerText: 'draft',
  );

  @override
  void setComposerText(String value) =>
      state = state.copyWith(composerText: value);
}

class _Gallery extends OnlineGalleryNotifier {
  _Gallery(this.detail);
  GalleryDetail detail;

  @override
  OnlineGalleryState build() {
    // Match the real notifier across closing and reopening a detail route.
    ref.keepAlive();
    return OnlineGalleryState(
      sourceId: detail.item.sourceId,
      lfnScope: 'active',
    );
  }

  @override
  bool isFavorited(Object postOrId) => false;

  @override
  Future<void> recordQuickTagCloudViewed(GalleryItem item) async {}

  @override
  Future<GalleryDetail> loadDetail(
    GalleryItem item, {
    bool forceRefresh = false,
    GalleryDetailPriority priority = GalleryDetailPriority.interactive,
  }) async => detail;
}

class _Library extends TagLibraryPageNotifier {
  _Library(this.library);
  final TagLibraryPageState library;

  @override
  TagLibraryPageState build() => library;
}

class _Access extends Fake implements LfnGalleryAccess {
  @override
  String scope = 'active';

  bool exportAllowed = true;
  final original = Completer<Uint8List>();
  final reads = <({GalleryItem item, bool large, bool guestExport})>[];
  bool Function()? outputCurrent;

  @override
  bool allows(GalleryItem item) =>
      item.rawSourceMetadata['accessScope'] == scope;

  @override
  bool canExport(GalleryItem item) =>
      exportAllowed &&
      allows(item) &&
      item.rawSourceMetadata['approvedDetail'] == true &&
      item.rawSourceMetadata['hasOriginal'] == true;

  // The multi-page viewer also requests thumbnails; none are available here.
  @override
  LfnPreviewLease acquire(GalleryItem item, {required bool large}) =>
      throw StateError('No preview in this fixture');

  @override
  Future<Uint8List> readImage(
    GalleryItem item,
    CancelToken token, {
    required bool large,
    bool Function()? outputCurrent,
    bool guestExport = false,
  }) {
    reads.add((item: item, large: large, guestExport: guestExport));
    this.outputCurrent = outputCurrent;
    return original.future;
  }
}
