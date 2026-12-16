import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/cache/box_fit_resize_image.dart';
import 'package:lfn_launcher/core/enums/precise_ref_type.dart';
import 'package:lfn_launcher/data/models/precise_ref/precise_ref_library_entry.dart';
import 'package:lfn_launcher/data/services/precise_ref_library_storage_service.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/adaptive/interaction_policy.dart';
import 'package:lfn_launcher/presentation/providers/precise_ref_library_provider.dart';
import 'package:lfn_launcher/presentation/screens/precise_ref_library/widgets/precise_ref_card.dart';
import 'package:lfn_launcher/presentation/screens/precise_ref_library/widgets/precise_ref_hover_preview.dart';
import 'package:lfn_launcher/presentation/screens/precise_ref_library/widgets/precise_ref_selector_dialog.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_actions.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_hover_motion.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_hover_preview.dart';
import 'package:lfn_launcher/presentation/widgets/common/library_card_badges.dart';

class _FakeStorage extends PreciseRefLibraryStorageService {
  _FakeStorage({this.imageBytes, this.copyOnRead = false});

  Uint8List? imageBytes;
  final bool copyOnRead;
  final List<Uint8List?> imageReads = [];
  List<PreciseRefLibraryEntry> entries = const [];
  Uint8List? cached;
  Completer<Uint8List?>? pending;
  int thumbnailReads = 0;
  bool Function()? cancelled;

  @override
  Future<List<PreciseRefLibraryEntry>> getAllEntries() async => entries;

  @override
  Uint8List? peekDisplayThumbnail(String id) => cached;

  @override
  Future<Uint8List?> getDisplayThumbnail(
    String id, {
    bool Function()? isCancelled,
  }) {
    thumbnailReads++;
    cancelled = isCancelled;
    return pending?.future ?? Future.value(imageBytes);
  }

  @override
  Future<Uint8List?> readImageBytes(String id) async {
    final bytes = imageBytes;
    final read = copyOnRead && bytes != null
        ? Uint8List.fromList(bytes)
        : bytes;
    imageReads.add(read);
    return read;
  }
}

void main() {
  final entry = PreciseRefLibraryEntry(
    id: 'entry-1',
    name: '银发少女',
    imagePath: r'C:\refs\entry-1.png',
    typeIndex: PreciseRefType.character.index,
    strength: 1.0,
    fidelity: 0.85,
    isFavorite: true,
    createdAt: DateTime(2026, 8, 1),
  );

  Future<void> pumpCard(
    WidgetTester tester, {
    InteractionPolicy initialPolicy = InteractionPolicy.neutral,
    VoidCallback? onSendToPreciseRef,
    VoidCallback? onSendToImg2Img,
    VoidCallback? onEdit,
    VoidCallback? onDelete,
    VoidCallback? onToggleFavorite,
    VoidCallback? onClassify,
    VoidCallback? onAddToAgent,
    bool isSelectionMode = false,
    bool isSelected = false,
    VoidCallback? onToggleSelection,
    VoidCallback? onEnterSelectionMode,
  }) async {
    final card = PreciseRefCard(
      entry: entry,
      onSendToPreciseRef: onSendToPreciseRef,
      onSendToImg2Img: onSendToImg2Img,
      onEdit: onEdit,
      onDelete: onDelete,
      onToggleFavorite: onToggleFavorite,
      onClassify: onClassify,
      isSelectionMode: isSelectionMode,
      isSelected: isSelected,
      onToggleSelection: onToggleSelection,
      onEnterSelectionMode: onEnterSelectionMode,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          preciseRefLibraryStorageServiceProvider.overrideWithValue(
            _FakeStorage(),
          ),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: InteractionPolicyScope(
            initialPolicy: initialPolicy,
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 200,
                  height: 250,
                  child: onAddToAgent == null
                      ? card
                      : ImageCardActionScope(
                          onAddToAgent: onAddToAgent,
                          child: card,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<PreciseRefLibraryNotifier> pumpLibrary(
    WidgetTester tester,
    _FakeStorage storage, {
    bool selector = false,
  }) async {
    storage.entries = [entry];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          preciseRefLibraryStorageServiceProvider.overrideWithValue(storage),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 160,
                  height: 200,
                  child: PreciseRefCard(entry: entry),
                ),
                if (selector) const Expanded(child: PreciseRefSelectorDialog()),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(PreciseRefCard)),
      listen: false,
    );
    return container.read(preciseRefLibraryNotifierProvider.notifier);
  }

  testWidgets('同 ID 换图同步更新已挂载卡片、选择器与悬浮原图', (tester) async {
    final storage = _FakeStorage(imageBytes: _onePixelPng)
      ..cached = _onePixelPng;
    final notifier = await pumpLibrary(tester, storage, selector: true);
    final card = find.byType(PreciseRefCard);
    final cardState = tester.state(card);
    final item = find.byKey(const Key('precise-ref-selector-item-entry-1'));
    Uint8List thumbnail(Finder parent) {
      final image = tester.widget<Image>(
        find.descendant(of: parent, matching: find.byType(Image)),
      );
      return (image.image as MemoryImage).bytes;
    }

    expect(thumbnail(card), same(_onePixelPng));
    expect(thumbnail(item), same(_onePixelPng));
    await tester.tap(item);
    await tester.pump();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(card));
    await tester.pump(const Duration(milliseconds: 281));
    await tester.pump();
    expect(storage.imageReads, hasLength(1));

    final replacement = Uint8List.fromList(_onePixelPng);
    storage.cached = replacement;
    storage.imageBytes = replacement;
    await notifier.reload(showLoading: true);
    await tester.pump();
    await tester.pump();
    expect(tester.state(card), same(cardState));
    expect(thumbnail(card), same(replacement));
    expect(thumbnail(item), same(replacement));
    expect(
      find.descendant(of: item, matching: find.byIcon(Icons.check)),
      findsOneWidget,
    );
    final preview = tester.widget<PreciseRefHoverPreview>(
      find.byType(PreciseRefHoverPreview),
    );
    expect(await preview.imageFuture, same(replacement));
    expect(preview.fallbackImage, same(replacement));
    expect(storage.thumbnailReads, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('换图取消精准参考旧缩略图请求，迟到的结果不回写', (tester) async {
    final pending = Completer<Uint8List?>();
    final storage = _FakeStorage()..pending = pending;
    final notifier = await pumpLibrary(tester, storage);
    final oldCancelled = storage.cancelled!;
    expect(oldCancelled(), isFalse);
    final replacement = Uint8List.fromList(_onePixelPng);
    storage.cached = replacement;
    await notifier.reload(showLoading: true);
    await tester.pump();
    expect(oldCancelled(), isTrue);
    pending.complete(_onePixelPng);
    await tester.pump();
    final image = tester.widget<Image>(find.byType(Image));
    expect((image.image as MemoryImage).bytes, same(replacement));
    expect(tester.takeException(), isNull);
  });

  testWidgets('显示名称、参数与类型徽标', (tester) async {
    await pumpCard(tester);

    expect(find.text('银发少女'), findsOneWidget);
    expect(find.text('S 1.0 · F 0.85'), findsOneWidget);
    // 触控布局收起徽标文字，但仍保留可访问名称。
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Icon && widget.semanticLabel == '角色',
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('precise-ref-card-favorite-badge-entry-1')),
      findsOneWidget,
    );
    expect(find.byType(LibraryCardFavoriteBadge), findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(
      location: tester.getCenter(find.byType(PreciseRefCard)),
    );
    await tester.pump();
    expect(find.byIcon(Icons.favorite_rounded), findsOneWidget);
    expect(
      tester
          .widget<ImageCardHoverMotion>(find.byType(ImageCardHoverMotion))
          .hovered,
      isTrue,
    );
  });

  testWidgets('悬浮预览读取原图、展示参数并避让窗口边缘', (tester) async {
    tester.view.physicalSize = const Size(700, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final imageBytes = Uint8List.fromList(_onePixelPng);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          preciseRefLibraryStorageServiceProvider.overrideWithValue(
            _FakeStorage(imageBytes: imageBytes),
          ),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Stack(
              children: [
                Positioned(
                  right: 4,
                  bottom: 4,
                  width: 160,
                  height: 200,
                  child: PreciseRefCard(entry: entry),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.byType(PreciseRefCard)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 281));
    await tester.pump();

    const previewKey = ValueKey('precise-ref-hover-preview');
    expect(find.byKey(previewKey), findsOneWidget);
    expect(find.byType(ImageHoverPreviewSurface), findsOneWidget);
    expect(find.byType(ImageHoverPreviewMetric), findsNWidgets(3));
    final previewRect = tester.getRect(find.byKey(previewKey));
    expect(previewRect.left, greaterThanOrEqualTo(10));
    expect(previewRect.top, greaterThanOrEqualTo(10));
    expect(previewRect.right, lessThanOrEqualTo(690));
    expect(previewRect.bottom, lessThanOrEqualTo(510));
    expect(find.text('银发少女'), findsWidgets);
    expect(find.text('角色'), findsOneWidget);
    expect(find.text('参考强度 1.0'), findsOneWidget);
    expect(find.text('保真度 0.85'), findsOneWidget);
    expect(find.text('使用次数 0'), findsOneWidget);

    final image = tester.widget<Image>(
      find.descendant(
        of: find.byKey(const ValueKey('precise-ref-hover-media')),
        matching: find.byType(Image),
      ),
    );
    final resized = image.image as BoxFitResizeImage;
    expect((resized.imageProvider as MemoryImage).bytes, same(imageBytes));
    expect(tester.takeException(), isNull);
  });

  testWidgets('指针短暂经过不读原图，预览弹出才读取且关闭后释放原图缓存', (tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final storage = _FakeStorage(
      imageBytes: Uint8List.fromList(_onePixelPng),
      copyOnRead: true,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          preciseRefLibraryStorageServiceProvider.overrideWithValue(storage),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 160,
                height: 200,
                child: PreciseRefCard(entry: entry),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    const outside = Offset(850, 650);
    final center = tester.getCenter(find.byType(PreciseRefCard));
    final preview = find.byKey(const ValueKey('precise-ref-hover-preview'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: outside);

    await mouse.moveTo(center);
    await tester.pump(const Duration(milliseconds: 200));
    await mouse.moveTo(outside);
    await tester.pump(const Duration(milliseconds: 400));
    expect(preview, findsNothing);
    expect(storage.imageReads, isEmpty);

    await mouse.moveTo(center);
    await tester.pump(const Duration(milliseconds: 281));
    await tester.pump();
    expect(preview, findsOneWidget);
    expect(storage.imageReads, hasLength(1));
    final image = tester.widget<Image>(
      find.descendant(
        of: find.byKey(const ValueKey('precise-ref-hover-media')),
        matching: find.byType(Image),
      ),
    );
    final resized = image.image as BoxFitResizeImage;
    expect(
      (resized.imageProvider as MemoryImage).bytes,
      same(storage.imageReads.single),
    );
    final cacheKey = await resized.obtainKey(ImageConfiguration.empty);
    final imageCache = PaintingBinding.instance.imageCache;
    expect(imageCache.statusForKey(cacheKey).tracked, isTrue);

    await mouse.moveTo(outside);
    await tester.pump();
    expect(preview, findsNothing);
    expect(imageCache.statusForKey(cacheKey).untracked, isTrue);
    await mouse.moveTo(center);
    await tester.pump(const Duration(milliseconds: 281));
    await tester.pump();
    expect(storage.imageReads, hasLength(2));
  });

  test('悬浮预览按比例适配且有最大尺寸', () {
    expect(
      computePreciseRefHoverPreviewBounds(const Size(700, 520)),
      const Size(380, 500),
    );
    expect(
      computePreciseRefHoverPreviewBounds(const Size(1200, 1000)),
      const Size(380, 680),
    );
    expect(
      resolveImageHoverPreviewMediaLayout(
        sourceAspectRatio: 2,
        width: 380,
        maxHeight: 500,
      ).size,
      const Size(380, 190),
    );
  });

  testWidgets('点击卡片触发发送回调，点击爱心触发收藏回调', (tester) async {
    var sendCount = 0;
    var favoriteCount = 0;
    await pumpCard(
      tester,
      onSendToPreciseRef: () => sendCount++,
      onToggleFavorite: () => favoriteCount++,
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(
      location: tester.getCenter(find.byType(PreciseRefCard)),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const Key('precise-ref-card-favorite-entry-1')),
    );
    expect(favoriteCount, 1);

    await tester.tap(find.text('银发少女'));
    expect(sendCount, 1);
  });

  testWidgets('选择模式点击切换选择，长按普通卡片进入选择模式', (tester) async {
    var toggleCount = 0;
    var enterCount = 0;
    await pumpCard(
      tester,
      isSelectionMode: true,
      isSelected: true,
      onToggleSelection: () => toggleCount++,
    );

    expect(find.byType(Checkbox), findsOneWidget);
    expect(find.byIcon(Icons.favorite_rounded), findsNothing);
    await tester.tap(find.text('银发少女'));
    expect(toggleCount, 1);

    await pumpCard(tester, onEnterSelectionMode: () => enterCount++);
    await tester.longPress(find.text('银发少女'));
    expect(enterCount, 1);
  });

  testWidgets('Android touch 无需 hover 可从更多菜单触发全部卡片命令', (tester) async {
    var sendCount = 0;
    var img2imgCount = 0;
    var editCount = 0;
    var deleteCount = 0;
    var favoriteCount = 0;
    var classifyCount = 0;
    await pumpCard(
      tester,
      initialPolicy: const InteractionPolicy(
        modality: InteractionModality.touch,
        touchAvailable: true,
        precisePointerAvailable: false,
      ),
      onSendToPreciseRef: () => sendCount++,
      onSendToImg2Img: () => img2imgCount++,
      onEdit: () => editCount++,
      onDelete: () => deleteCount++,
      onToggleFavorite: () => favoriteCount++,
      onClassify: () => classifyCount++,
    );

    await tester.tap(
      find.byKey(const Key('precise-ref-card-favorite-entry-1')),
      kind: PointerDeviceKind.touch,
    );
    expect(favoriteCount, 1);
    expect(
      find.byKey(const Key('precise-ref-card-more-entry-1')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('precise-ref-card-img2img-entry-1')),
      findsNothing,
    );

    Future<void> selectAction(String label) async {
      await tester.tap(
        find.byKey(const Key('precise-ref-card-more-entry-1')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last, kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
    }

    await selectAction('发送到精准参考');
    await selectAction('发送到图生图');
    await selectAction('编辑参数');
    await selectAction('参考类型');
    await selectAction('删除');

    expect(sendCount, 1);
    expect(img2imgCount, 1);
    expect(editCount, 1);
    expect(classifyCount, 1);
    expect(deleteCount, 1);
  });

  testWidgets('Windows mouse 保留 hover 快捷操作且全部回调可达', (tester) async {
    var sendCount = 0;
    var img2imgCount = 0;
    var editCount = 0;
    var deleteCount = 0;
    var favoriteCount = 0;
    await pumpCard(
      tester,
      initialPolicy: const InteractionPolicy(
        modality: InteractionModality.pointer,
        touchAvailable: false,
        precisePointerAvailable: true,
      ),
      onSendToPreciseRef: () => sendCount++,
      onSendToImg2Img: () => img2imgCount++,
      onEdit: () => editCount++,
      onDelete: () => deleteCount++,
      onToggleFavorite: () => favoriteCount++,
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(
      location: tester.getCenter(find.byType(PreciseRefCard)),
    );
    await tester.pump();
    await mouse.down(
      tester.getCenter(
        find.byKey(const Key('precise-ref-card-favorite-entry-1')),
      ),
    );
    await mouse.up();
    expect(favoriteCount, 1);
    expect(
      find.byKey(const Key('precise-ref-card-more-entry-1')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('precise-ref-card-img2img-entry-1')),
      findsOneWidget,
    );

    await mouse.moveTo(tester.getCenter(find.byType(PreciseRefCard)));
    await tester.pump();

    await tester.tap(
      find.byKey(const Key('precise-ref-card-send-entry-1')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.tap(
      find.byKey(const Key('precise-ref-card-img2img-entry-1')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.tap(
      find.byKey(const Key('precise-ref-card-edit-entry-1')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.tap(
      find.byKey(const Key('precise-ref-card-delete-entry-1')),
      kind: PointerDeviceKind.mouse,
    );

    expect(sendCount, 1);
    expect(img2imgCount, 1);
    expect(editCount, 1);
    expect(deleteCount, 1);
  });

  testWidgets('桌面与触屏操作均可发送到智能体', (tester) async {
    var addCount = 0;
    await pumpCard(tester, onAddToAgent: () => addCount++);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(
      location: tester.getCenter(find.byType(PreciseRefCard)),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const Key('precise-ref-card-agent-entry-1')),
      kind: PointerDeviceKind.mouse,
    );
    expect(addCount, 1);

    await pumpCard(
      tester,
      initialPolicy: const InteractionPolicy(
        modality: InteractionModality.touch,
        touchAvailable: true,
        precisePointerAvailable: false,
      ),
      onAddToAgent: () => addCount++,
    );
    await tester.tap(
      find.byKey(const Key('precise-ref-card-more-entry-1')),
      kind: PointerDeviceKind.touch,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('发送到智能体'), kind: PointerDeviceKind.touch);
    expect(addCount, 2);
  });
}

final Uint8List _onePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);
