import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lfn_launcher/core/platform/platform_capabilities.dart';
import 'package:lfn_launcher/core/storage/local_storage_service.dart';
import 'package:lfn_launcher/data/models/character/character_prompt.dart';
import 'package:lfn_launcher/data/models/online_gallery/danbooru_post.dart';
import 'package:lfn_launcher/data/models/queue/replication_task.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/adaptive/interaction_policy.dart';
import 'package:lfn_launcher/presentation/providers/character_prompt_provider.dart';
import 'package:lfn_launcher/presentation/providers/image_generation_provider.dart';
import 'package:lfn_launcher/presentation/providers/replication_queue_provider.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_action_region.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_actions.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_frame.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_hover_motion.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_hover_preview.dart';
import 'package:lfn_launcher/presentation/widgets/danbooru_post_card.dart';

void main() {
  setUp(() {
    PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
      TargetPlatform.windows,
    );
  });

  tearDown(() {
    PlatformCapabilities.debugOverride = null;
  });

  const assetUrl =
      'https://raw.githubusercontent.com/2786886095/'
      'novelai-reference-assets/main/assets/sample.png';
  const asset = GalleryItem(
    id: 51,
    sourceId: GallerySourceId.characterAssets,
    fileSize: 92,
    cover: GalleryMedia(
      id: '51:precise',
      mediaType: 'image',
      width: 480,
      height: 180,
      previewUrl: assetUrl,
      displayUrl: assetUrl,
      downloadUrl: assetUrl,
    ),
  );
  const moreKey = ValueKey('online-gallery-card-more');
  final l10n = lookupAppLocalizations(const Locale('en'));
  Widget menuCard(GalleryItem post, {bool touch = false, double scale = 1}) {
    return ProviderScope(
      child: InteractionPolicyScope(
        initialPolicy: touch
            ? InteractionPolicy.touchFirst
            : const InteractionPolicy(
                modality: InteractionModality.pointer,
                touchAvailable: false,
                precisePointerAvailable: true,
              ),
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: true,
            ),
            child: child!,
          ),
          home: Scaffold(
            body: Center(
              child: DanbooruPostCard(
                post: post,
                itemWidth: 160,
                isFavorited: false,
                loadMedia: false,
                onTap: () => fail('Menu must not open the detail'),
                onTagTap: (_) {},
                onFavoriteToggle: () {},
              ),
            ),
          ),
        ),
      ),
    );
  }

  for (final platform in [
    TargetPlatform.windows,
    TargetPlatform.macOS,
    TargetPlatform.android,
  ]) {
    testWidgets('$platform: character download sits directly left of More', (
      tester,
    ) async {
      PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
        platform,
      );
      final touch = platform == TargetPlatform.android;
      await tester.pumpWidget(menuCard(asset, touch: touch));
      final frame = find.byType(ImageCardFrame);
      final rect = tester.getRect(frame);
      final pointer = await tester.createGesture(
        kind: touch ? PointerDeviceKind.touch : PointerDeviceKind.mouse,
      );
      addTearDown(pointer.removePointer);
      if (!touch) {
        await pointer.addPointer(location: Offset.zero);
        await pointer.moveTo(rect.center);
        await tester.pump();
      }
      final download = find.byTooltip(l10n.onlineGallery_downloadOriginal);
      final more = find.byKey(moreKey);
      expect(download, findsOneWidget);
      expect(more, findsOneWidget);
      final left = tester.getRect(download);
      final right = tester.getRect(more);
      expect(left.center.dy, closeTo(right.center.dy, 0.01));
      expect(left.right, lessThan(right.left));
      expect(rect.contains(left.center), isTrue);
      expect(rect.contains(right.center), isTrue);
      if (touch) expect(left.width, greaterThanOrEqualTo(48));
      await pointer.down(right.center);
      await pointer.up();
      await tester.pumpAndSettle();
      expect(find.text(l10n.galleryAddToPreciseLibrary), findsOneWidget);
      expect(find.text(l10n.galleryAddToVibeLibrary), findsOneWidget);
      expect(find.text(l10n.onlineGallery_downloadOriginal), findsOneWidget);
      expect(find.text(l10n.onlineGallery_addToQueue), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('all public sources share two unique library actions', (
    tester,
  ) async {
    for (final source in GallerySourceId.values) {
      if (source == GallerySourceId.lfn) continue;
      final post = source == GallerySourceId.characterAssets
          ? asset
          : GalleryItem(
              id: 52,
              sourceId: source,
              fileUrl: 'https://example.invalid/original.png',
            );
      await tester.pumpWidget(menuCard(post, touch: true));
      final actions = tester
          .widget<ImageCardActionRegion>(find.byType(ImageCardActionRegion))
          .actions;
      final ids = actions.map((action) => action.id).toList();
      expect(ids.toSet(), hasLength(ids.length), reason: source.name);
      expect(ids, contains(ImageCardActionId.saveToPreciseRefLibrary));
      expect(ids, contains(ImageCardActionId.saveToVibeLibrary));
    }
  });

  testWidgets('short character cards never overflow at 3x type', (
    tester,
  ) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final short = asset.copyWith(cover: asset.cover.copyWith(height: 24));
    for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
      await tester.binding.setSurfaceSize(Size(width, 320));
      await tester.pumpWidget(menuCard(short, touch: true, scale: 3));
      final rect = tester.getRect(find.byType(ImageCardFrame));
      final download = tester.getCenter(find.byIcon(Icons.download));
      final more = tester.getCenter(find.byKey(moreKey));
      expect(download.dx, lessThan(more.dx));
      expect(rect.contains(download), isTrue);
      expect(rect.contains(more), isTrue);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('right click opens library actions even without a hover rail', (
    tester,
  ) async {
    await tester.pumpWidget(menuCard(asset));
    final pointer = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    addTearDown(pointer.removePointer);
    await pointer.down(tester.getCenter(find.byType(ImageCardFrame)));
    await pointer.up();
    await tester.pumpAndSettle();
    expect(find.text(l10n.galleryAddToPreciseLibrary), findsOneWidget);
    expect(find.text(l10n.galleryAddToVibeLibrary), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hover actions expose the Agent reference callback', (
    tester,
  ) async {
    var addCount = 0;
    const post = DanbooruPost(
      id: 120,
      width: 600,
      height: 900,
      previewFileUrl: 'https://example.com/portrait.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: _pointerPolicy(
          MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ImageCardActionScope(
                onAddToAgent: () => addCount++,
                child: DanbooruPostCard(
                  post: post,
                  itemWidth: 200,
                  isFavorited: false,
                  onTap: () {},
                  onTagTap: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.byType(DanbooruPostCard)));
    await tester.pump();
    await tester.tap(find.byTooltip('发送到智能体'));
    expect(addCount, 1);
  });

  testWidgets('portrait hover actions use at most two balanced columns', (
    tester,
  ) async {
    const post = DanbooruPost(
      id: 134,
      width: 600,
      height: 900,
      previewFileUrl: 'https://example.com/portrait.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: _pointerPolicy(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ImageCardActionScope(
                  onAddToAgent: () {},
                  child: DanbooruPostCard(
                    post: post,
                    itemWidth: 220,
                    isFavorited: false,
                    onFavoriteToggle: () {},
                    onTap: () {},
                    onTagTap: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final cardFinder = find.byKey(const ValueKey('online-gallery-card-layout'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(cardFinder));
    await tester.pump();

    final actionsFinder = find.descendant(
      of: find.byKey(const ValueKey('online-gallery-card-action-buttons')),
      matching: find.byType(IconButton),
    );
    final actionRects = [
      for (var index = 0; index < actionsFinder.evaluate().length; index++)
        tester.getRect(actionsFinder.at(index)),
    ];

    expect(actionRects, hasLength(8));
    expect(actionRects.take(4).map((rect) => rect.left).toSet(), hasLength(1));
    expect(actionRects.skip(4).map((rect) => rect.left).toSet(), hasLength(1));
    expect(actionRects[4].left - actionRects[0].right, closeTo(4, 0.01));
    expect(actionRects[4].top, actionRects[0].top);
    expect(tester.takeException(), isNull);
  });

  testWidgets('active touch keeps action menu clear of rating badge', (
    tester,
  ) async {
    var addCount = 0;
    const post = DanbooruPost(
      id: 121,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: 'https://example.com/portrait.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: InteractionPolicyScope(
          initialPolicy: const InteractionPolicy(
            modality: InteractionModality.touch,
            touchAvailable: true,
            precisePointerAvailable: true,
          ),
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ImageCardActionScope(
                  onAddToAgent: () => addCount++,
                  child: DanbooruPostCard(
                    post: post,
                    itemWidth: 150,
                    isFavorited: false,
                    onTap: () {},
                    onTagTap: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final actions = tester.getRect(
      find.byKey(const ValueKey('online-gallery-card-action-buttons')),
    );
    final rating = tester.getRect(
      find.byKey(const ValueKey('online-gallery-card-rating-badge')),
    );

    expect(actions.overlaps(rating), isFalse);
    expect(rating.right, lessThanOrEqualTo(actions.left));
    expect(tester.takeException(), isNull);

    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send to Agent'));
    expect(addCount, 1);
  });

  testWidgets('QuickTagCloud codex badges stay at the top-left', (
    tester,
  ) async {
    for (final badgeLabel in const ['常规', '角色', '超长法典分类标签用于验证']) {
      final post = GalleryItem(
        id: badgeLabel.hashCode,
        sourceId: GallerySourceId.quickTagCloud,
        width: 600,
        height: 900,
        title: '社区精选 006',
        author: '梦神',
        previewFileUrl: 'https://example.com/codex.jpg',
        tagString: 'test_tag',
      );

      await tester.pumpWidget(
        ProviderScope(
          child: InteractionPolicyScope(
            initialPolicy: const InteractionPolicy(
              modality: InteractionModality.touch,
              touchAvailable: true,
              precisePointerAvailable: false,
            ),
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: DanbooruPostCard(
                    post: post,
                    itemWidth: 180,
                    badgeLabel: badgeLabel,
                    isFavorited: false,
                    onTap: () {},
                    onTagTap: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final card = tester.getRect(
        find.byKey(const ValueKey('online-gallery-card-layout')),
      );
      final badge = tester.getRect(
        find.byKey(const ValueKey('online-gallery-card-source-badge')),
      );
      final actions = tester.getRect(
        find.byKey(const ValueKey('online-gallery-card-action-buttons')),
      );
      final title = tester.getRect(find.text('社区精选 006'));
      final author = tester.getRect(find.text('梦神'));

      expect(badge.left, closeTo(card.left + 4, 0.01));
      expect(badge.top, closeTo(card.top + 4, 0.01));
      expect(badge.overlaps(actions), isFalse);
      expect(badge.bottom, lessThanOrEqualTo(title.top));
      expect(badge.bottom, lessThanOrEqualTo(author.top));
      expect(tester.takeException(), isNull, reason: badgeLabel);
    }
  });

  testWidgets('rating and video badges do not overlap at text scale 3', (
    tester,
  ) async {
    const post = DanbooruPost(
      id: 130,
      width: 600,
      height: 900,
      rating: 'g',
      fileExt: 'mp4',
      fileUrl: 'https://example.com/video.mp4',
      previewFileUrl: 'https://example.com/video.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(3)),
            child: child!,
          ),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: DanbooruPostCard(
                post: post,
                itemWidth: 200,
                isFavorited: false,
                onTap: () {},
                onTagTap: (_) {},
              ),
            ),
          ),
        ),
      ),
    );

    final rating = tester.getRect(
      find.byKey(const ValueKey('online-gallery-card-rating-badge')),
    );
    final mediaType = tester.getRect(
      find.byKey(const ValueKey('online-gallery-card-media-type-badge')),
    );

    expect(rating.overlaps(mediaType), isFalse);
    expect(rating.bottom, lessThanOrEqualTo(mediaType.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'sending a card updates the collapsed generation prompt state immediately',
    (tester) async {
      const post = DanbooruPost(
        id: 129,
        width: 600,
        height: 900,
        rating: 'g',
        previewFileUrl: 'https://example.com/portrait.jpg',
        tagString: 'blue_archive 1girl',
      );
      final container = ProviderContainer(
        overrides: [
          localStorageServiceProvider.overrideWithValue(_MemoryStorage()),
          characterPromptNotifierProvider.overrideWith(
            _TestCharacterPromptNotifier.new,
          ),
        ],
      );
      addTearDown(container.dispose);
      final router = GoRouter(
        initialLocation: '/gallery',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(body: Text('Home')),
          ),
          GoRoute(
            path: '/gallery',
            builder: (_, _) => Scaffold(
              body: DanbooruPostCard(
                post: post,
                itemWidth: 400,
                isFavorited: false,
                onTap: () {},
                onTagTap: (_) {},
              ),
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            builder: (context, child) => _pointerPolicy(child!),
            routerConfig: router,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      final card = find.byType(DanbooruPostCard);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: tester.getCenter(card));
      await mouse.moveTo(tester.getCenter(card));
      await tester.pump();
      await tester.tap(find.byTooltip('Send to Text to Image'));
      await tester.pump(const Duration(milliseconds: 500));

      expect(
        container.read(generationParamsNotifierProvider).prompt,
        'blue_archive, 1girl',
      );
      expect(router.routeInformationProvider.value.uri.path, '/');
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets('layoutAspectRatio keeps masonry card geometry stable', (
    tester,
  ) async {
    const post = DanbooruPost(
      id: 122,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: 'https://example.com/portrait.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: DanbooruPostCard(
                post: post,
                itemWidth: 200,
                layoutAspectRatio: 1,
                isFavorited: false,
                onTap: () {},
                onTagTap: (_) {},
              ),
            ),
          ),
        ),
      ),
    );

    expect(
      tester
          .getSize(find.byKey(const ValueKey('online-gallery-card-layout')))
          .height,
      200,
    );
  });

  testWidgets(
    'offscreen cards defer image creation without changing geometry',
    (tester) async {
      const post = DanbooruPost(
        id: 124,
        previewFileUrl: 'https://example.com/pending.jpg',
        tagString: 'test_tag',
      );

      Widget app(bool loadMedia) => ProviderScope(
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: DanbooruPostCard(
                post: post,
                itemWidth: 200,
                layoutAspectRatio: 1,
                loadMedia: loadMedia,
                isFavorited: false,
                onTap: () {},
                onTagTap: (_) {},
              ),
            ),
          ),
        ),
      );

      await tester.pumpWidget(app(false));

      expect(find.byType(CachedNetworkImage), findsNothing);
      expect(
        tester
            .getSize(find.byKey(const ValueKey('online-gallery-card-layout')))
            .height,
        200,
      );

      await tester.pumpWidget(app(true));

      expect(find.byType(CachedNetworkImage), findsOneWidget);
      expect(
        tester
            .getSize(find.byKey(const ValueKey('online-gallery-card-layout')))
            .height,
        200,
      );
    },
  );

  testWidgets('online gallery cards use the shared hover scale', (
    tester,
  ) async {
    const post = DanbooruPost(
      id: 123,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: 'https://example.com/portrait.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => _pointerPolicy(child!),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DanbooruPostCard(
              post: post,
              itemWidth: 200,
              isFavorited: false,
              onTap: () {},
              onTagTap: (_) {},
            ),
          ),
        ),
      ),
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.byType(DanbooruPostCard)));
    await tester.pump();

    final motion = find.byType(ImageCardHoverMotion);
    expect(tester.widget<ImageCardHoverMotion>(motion.first).hovered, isTrue);
    expect(
      tester
          .widget<AnimatedScale>(
            find
                .descendant(
                  of: motion.first,
                  matching: find.byType(AnimatedScale),
                )
                .first,
          )
          .scale,
      ImageCardHoverMotion.hoverScale,
    );

    await mouse.moveTo(Offset.zero);
    await tester.pump();
  });

  testWidgets('landscape cards keep every hover action inside the image', (
    tester,
  ) async {
    const post = DanbooruPost(
      id: 131,
      width: 900,
      height: 600,
      rating: 'g',
      previewFileUrl: 'https://example.com/landscape.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => _pointerPolicy(child!),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 240,
                child: DanbooruPostCard(
                  post: post,
                  itemWidth: 240,
                  isFavorited: false,
                  onFavoriteToggle: () {},
                  onTap: () {},
                  onTagTap: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final cardFinder = find.byKey(const ValueKey('online-gallery-card-layout'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(cardFinder));
    await tester.pump();

    final cardRect = tester.getRect(cardFinder);
    final actionsFinder = find.descendant(
      of: find.byKey(const ValueKey('online-gallery-card-action-buttons')),
      matching: find.byType(IconButton),
    );
    final actionRects = [
      for (var index = 0; index < actionsFinder.evaluate().length; index++)
        tester.getRect(actionsFinder.at(index)),
    ];

    expect(actionRects, hasLength(7));
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('online-gallery-card-action-buttons')),
        matching: find.byIcon(Icons.copy),
      ),
      findsOneWidget,
    );
    for (final rect in actionRects) {
      expect(cardRect.contains(rect.topLeft), isTrue);
      expect(cardRect.contains(rect.bottomRight), isTrue);
    }
    for (var index = 0; index < actionRects.length; index++) {
      for (final other in actionRects.skip(index + 1)) {
        expect(actionRects[index].overlaps(other), isFalse);
      }
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('passes Gelbooru image headers and cache key to preview image', (
    tester,
  ) async {
    const previewUrl =
        'https://img4.gelbooru.com/thumbnails/51/d1/thumbnail_image.jpg';

    const post = DanbooruPost(
      id: 123,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: previewUrl,
      tagString: 'test_tag',
      site: 'gelbooru',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DanbooruPostCard(
              post: post,
              itemWidth: 200,
              isFavorited: false,
              selectionMode: true,
              isSelected: false,
              canSelect: true,
              onTap: () {},
              onTagTap: (_) {},
              onFavoriteToggle: () {},
            ),
          ),
        ),
      ),
    );

    final image = tester.widget<CachedNetworkImage>(
      find.byType(CachedNetworkImage).first,
    );

    expect(image.imageUrl, previewUrl);
    expect(image.httpHeaders?['Referer'], 'https://gelbooru.com/');
    expect(image.cacheKey, 'gelbooru-image-v2:$previewUrl');
  });

  testWidgets('Gelbooru search cards hide favorite actions', (tester) async {
    const post = DanbooruPost(
      id: 124,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: 'https://img4.gelbooru.com/thumbnail.jpg',
      tagString: 'test_tag',
      site: 'gelbooru',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DanbooruPostCard(
              post: post,
              itemWidth: 200,
              isFavorited: false,
              showFavoriteAction: false,
              onTap: () {},
              onTagTap: (_) {},
            ),
          ),
        ),
      ),
    );

    final card = find.byType(DanbooruPostCard);
    await tester.sendEventToBinding(
      PointerHoverEvent(position: tester.getCenter(card)),
    );
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byTooltip('Favorite'), findsNothing);
    expect(find.byTooltip('Unfavorite'), findsNothing);
  });

  testWidgets('queue does not apply an omitted negative prompt', (
    tester,
  ) async {
    const post = DanbooruPost(
      id: 125,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: 'https://example.com/thumbnail.jpg',
      tagString: 'solo',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          replicationQueueNotifierProvider.overrideWith(
            _TestReplicationQueueNotifier.new,
          ),
        ],
        child: MaterialApp(
          builder: (context, child) => _pointerPolicy(child!),
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DanbooruPostCard(
              post: post,
              itemWidth: 200,
              isFavorited: false,
              promptOverride: 'solo',
              negativePromptOverride: '',
              onTap: () {},
              onTagTap: (_) {},
            ),
          ),
        ),
      ),
    );

    final card = find.byType(DanbooruPostCard);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: tester.getCenter(card));
    await mouse.moveTo(tester.getCenter(card));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 301));
    await tester.tap(find.byTooltip('Add to Queue'));
    await tester.pump();

    final container = ProviderScope.containerOf(tester.element(card));
    final task = container.read(replicationQueueNotifierProvider).tasks.single;
    expect(task.negativePrompt, isEmpty);
    expect(task.applyNegativePrompt, isFalse);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('hover preview remains inside a small app viewport', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(500, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const post = DanbooruPost(
      id: 126,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: 'https://example.com/thumbnail.jpg',
      tagString: 'test_tag',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => _pointerPolicy(child!),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Stack(
              children: [
                Positioned(
                  right: 2,
                  bottom: 2,
                  child: SizedBox(
                    width: 150,
                    child: DanbooruPostCard(
                      post: post,
                      itemWidth: 150,
                      isFavorited: false,
                      onTap: () {},
                      onTagTap: (_) {},
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final card = find.byType(DanbooruPostCard);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await tester.pump();
    await mouse.moveTo(tester.getCenter(card));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 301));

    final preview = find.byKey(const ValueKey('online-gallery-hover-preview'));
    expect(preview, findsOneWidget);
    expect(find.byType(ImageHoverPreviewSurface), findsOneWidget);
    final rect = tester.getRect(preview);
    expect(rect.left, greaterThanOrEqualTo(10));
    expect(rect.top, greaterThanOrEqualTo(10));
    expect(rect.right, lessThanOrEqualTo(490));
    expect(rect.bottom, lessThanOrEqualTo(350));
    for (var frame = 0; frame < 8; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        tester.getTopLeft(preview).dy,
        closeTo(rect.top, 0.01),
        reason: 'bottom-clamped hover previews must not shift between frames',
      );
    }

    final media = find.byKey(const ValueKey('online-gallery-hover-media'));
    final hoverImage = tester.widget<CachedNetworkImage>(
      find
          .descendant(of: media, matching: find.byType(CachedNetworkImage))
          .first,
    );
    expect(hoverImage.fit, BoxFit.cover);
    expect(hoverImage.alignment, Alignment.topCenter);
  });

  testWidgets('hover preview metadata does not reserve blank footer space', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const post = DanbooruPost(
      id: 129,
      width: 1500,
      height: 2100,
      rating: 'g',
      score: 1,
      favCount: 1,
      previewFileUrl: 'https://example.com/portrait.jpg',
      tagStringArtist: 'tou_kokoro_no_neko',
      tagStringCharacter: 'lin_nianpian the_weeping_swan',
      tagStringCopyright: 'ten_days_of_the_citys_fall',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => _pointerPolicy(child!),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 150,
                child: DanbooruPostCard(
                  post: post,
                  itemWidth: 150,
                  isFavorited: false,
                  onTap: () {},
                  onTagTap: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await tester.pump();
    await mouse.moveTo(tester.getCenter(find.byType(DanbooruPostCard)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 301));

    final metadata = find.byKey(
      const ValueKey('online-gallery-hover-metadata'),
    );
    final content = find.byKey(
      const ValueKey('online-gallery-hover-metadata-content'),
    );
    expect(metadata, findsOneWidget);
    expect(content, findsOneWidget);
    expect(
      tester.getSize(metadata).height,
      lessThanOrEqualTo(tester.getSize(content).height + 0.01),
    );
  });

  testWidgets('hover preview preserves landscape ratio and wide-image floor', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Future<void> verify({
      required DanbooruPost post,
      required double expectedHeight,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            builder: (context, child) => _pointerPolicy(child!),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 150,
                  child: DanbooruPostCard(
                    post: post,
                    itemWidth: 150,
                    isFavorited: false,
                    onTap: () {},
                    onTagTap: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final card = find.byType(DanbooruPostCard);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(card));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 301));
      await tester.pump();

      final media = find.byKey(const ValueKey('online-gallery-hover-media'));
      expect(media, findsOneWidget);
      expect(tester.getSize(media).height, closeTo(expectedHeight, 0.1));
      final hoverImage = tester.widget<CachedNetworkImage>(
        find
            .descendant(of: media, matching: find.byType(CachedNetworkImage))
            .first,
      );
      expect(hoverImage.fit, BoxFit.cover);
      expect(hoverImage.alignment, Alignment.center);
      await mouse.removePointer();
    }

    await verify(
      post: const DanbooruPost(
        id: 127,
        width: 6000,
        height: 4000,
        rating: 'g',
        previewFileUrl: 'https://example.com/landscape.jpg',
        tagString: 'test_tag',
      ),
      expectedHeight: 320 / 1.5,
    );
    await verify(
      post: const DanbooruPost(
        id: 128,
        width: 4000,
        height: 1000,
        rating: 'g',
        previewFileUrl: 'https://example.com/wide.jpg',
        tagString: 'test_tag',
      ),
      expectedHeight: 150,
    );
  });

  testWidgets('all sources keep intrinsic geometry and the same footer', (
    tester,
  ) async {
    for (final source in GallerySourceId.values) {
      for (final (width, height) in [(3, 2), (2, 3), (20, 1), (1, 12)]) {
        final post = GalleryItem(
          id: 77,
          sourceId: source,
          width: width,
          height: height,
          title: 'Title',
          author: 'Artist',
          score: 37,
          favCount: 123456789,
          viewCount: 987654321,
          rank: 2,
        );
        await tester.pumpWidget(
          ProviderScope(
            child: InteractionPolicyScope(
              initialPolicy: InteractionPolicy.touchFirst,
              child: MaterialApp(
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: Scaffold(
                  body: SingleChildScrollView(
                    child: SizedBox(
                      width: 160,
                      child: DanbooruPostCard(
                        key: ValueKey((source, width, height)),
                        post: post,
                        itemWidth: 160,
                        loadMedia: false,
                        isFavorited: false,
                        onFavoriteToggle: () {},
                        onTap: () {},
                        onTagTap: (_) {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final frame = find.byType(ImageCardFrame);
        expect(
          tester.getSize(frame).height,
          closeTo(160 * height / width, 0.001),
        );
        final footer = find.byKey(const ValueKey('online-gallery-card-footer'));
        expect(find.descendant(of: frame, matching: footer), findsOneWidget);
        for (final text in [
          'Title',
          'Artist',
          '37',
          '123456789',
          '987654321',
        ]) {
          expect(
            find.descendant(of: footer, matching: find.text(text)),
            findsOneWidget,
          );
        }
        expect(find.text('#2'), findsOneWidget);
        expect(find.byIcon(Icons.more_vert_rounded), findsOneWidget);
        expect(
          tester.takeException(),
          isNull,
          reason: '$source $width:$height',
        );
      }
    }
  });

  testWidgets(
    'private cards share favorite, selection and detail interaction',
    (tester) async {
      const post = GalleryItem(
        id: 78,
        sourceId: GallerySourceId.lfn,
        title: 'Private title',
        author: 'Artist',
        previewFileUrl: 'https://example.invalid/not-public.png',
        rawSourceMetadata: {'score': 1.25, 'likes': 42},
      );
      var details = 0;
      var favorites = 0;
      var longPresses = 0;
      var selections = 0;
      Widget subject({bool selection = false, bool loading = false}) =>
          ProviderScope(
            child: _pointerPolicy(
              MaterialApp(
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: Scaffold(
                  body: SizedBox(
                    width: 200,
                    child: ImageCardActionScope(
                      onAddToAgent: () => fail('No private Agent references'),
                      child: DanbooruPostCard(
                        post: post,
                        itemWidth: 200,
                        mediaRequestActive: false,
                        selectionMode: selection,
                        isSelected: selection,
                        isFavorited: false,
                        isFavoriteLoading: loading,
                        onFavoriteToggle: () => favorites++,
                        onTap: () => details++,
                        onLongPress: () => longPresses++,
                        onSelectionToggle: () => selections++,
                        onTagTap: (_) {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
      await tester.pumpWidget(subject());
      expect(find.byType(CachedNetworkImage), findsNothing);
      expect(find.text('1.25'), findsOneWidget);
      expect(find.text('42'), findsOneWidget);
      final region = tester.widget<ImageCardActionRegion>(
        find.byType(ImageCardActionRegion),
      );
      expect(region.actions.map((a) => a.id), [
        ImageCardActionId.viewDetail,
        ImageCardActionId.select,
        ImageCardActionId.favorite,
      ]);
      final card = find.byType(DanbooruPostCard);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: const Offset(450, 450));
      await mouse.moveTo(tester.getCenter(card));
      await tester.pump();
      final favorite = tester.getCenter(find.byIcon(Icons.favorite_border));
      await mouse.moveTo(favorite);
      await mouse.down(favorite);
      await mouse.up();
      await tester.pump();
      expect(favorites, 1);
      await tester.pumpWidget(subject(loading: true));
      expect(
        tester.widget<IconButton>(find.byType(IconButton).first).onPressed,
        isNull,
      );
      expect(
        find.byKey(const ValueKey('online-gallery-card-more')),
        findsOneWidget,
      );
      await mouse.moveTo(const Offset(450, 450));
      await tester.pumpWidget(subject());
      await tester.tap(card);
      await tester.longPress(card);
      await tester.pumpAndSettle();
      expect((details, longPresses), (1, 0));
      await tester.tap(find.byIcon(Icons.check_circle_outline));
      await tester.pumpAndSettle();
      expect((details, longPresses), (1, 1));
      await tester.pumpWidget(subject(selection: true));
      expect(
        tester.widget<ImageCardFrame>(find.byType(ImageCardFrame)).selected,
        isTrue,
      );
      expect(find.byIcon(Icons.check), findsOneWidget);
      expect(
        find.byKey(const ValueKey('online-gallery-card-footer')),
        findsNothing,
      );
      await tester.tap(card);
      expect((details, favorites, selections), (1, 1, 1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Gelbooru favorite cards show a static read-only marker', (
    tester,
  ) async {
    const post = DanbooruPost(
      id: 125,
      width: 600,
      height: 900,
      rating: 'g',
      previewFileUrl: 'https://img4.gelbooru.com/thumbnail.jpg',
      tagString: 'test_tag',
      site: 'gelbooru',
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: DanbooruPostCard(
              post: post,
              itemWidth: 200,
              isFavorited: true,
              showFavoriteAction: true,
              favoriteReadOnly: true,
              onTap: () {},
              onTagTap: (_) {},
            ),
          ),
        ),
      ),
    );

    expect(find.byTooltip('Read-only favorites'), findsOneWidget);
    expect(find.byTooltip('Unfavorite'), findsNothing);
  });
}

Widget _pointerPolicy(Widget child) {
  return InteractionPolicyScope(
    initialPolicy: const InteractionPolicy(
      modality: InteractionModality.pointer,
      touchAvailable: false,
      precisePointerAvailable: true,
    ),
    child: child,
  );
}

class _TestCharacterPromptNotifier extends CharacterPromptNotifier {
  @override
  CharacterPromptConfig build() => const CharacterPromptConfig();

  @override
  void replaceAll(List<CharacterPrompt> characters) {
    state = CharacterPromptConfig(characters: characters);
  }
}

class _MemoryStorage extends LocalStorageService {
  final Map<String, Object?> _values = {};

  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (_values[key] ?? defaultValue) as T?;

  @override
  Future<void> setSetting<T>(String key, T value) async {
    _values[key] = value;
  }

  @override
  Future<void> setSettings(Map<String, Object?> values) async {
    _values.addAll(values);
  }

  @override
  Future<void> deleteSetting(String key) async {
    _values.remove(key);
  }
}

class _TestReplicationQueueNotifier extends ReplicationQueueNotifier {
  @override
  ReplicationQueueState build() =>
      const ReplicationQueueState(isLoading: false);

  @override
  Future<EnqueueResult> add(ReplicationTask task) async {
    state = state.copyWith(tasks: [...state.tasks, task]);
    return EnqueueResult.saved([task.id]);
  }
}
