import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/cache/online_gallery_prefetch_coordinator.dart';
import 'package:lfn_launcher/data/models/online_gallery/danbooru_post.dart';
import 'package:lfn_launcher/data/services/online_gallery/lfn_gallery_access.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_dependencies.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_provider.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/online_gallery_grid.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/online_gallery_screen_controller.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_action.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_card_action_region.dart';
import 'package:lfn_launcher/presentation/widgets/danbooru_post_card.dart';
import 'package:lfn_launcher/presentation/widgets/online_gallery/coordinated_gallery_image.dart';
import 'package:lfn_launcher/presentation/widgets/online_gallery/lfn_gallery_image.dart';

const _item = GalleryItem(
  id: 12,
  sourceId: GallerySourceId.lfn,
  rating: 'general',
  cover: GalleryMedia(
    id: 'thumbnail',
    previewUrl: 'https://example.invalid/private.png',
    mediaType: 'image',
  ),
  rawSourceMetadata: {
    'favoriteScope': 'owner',
    'accessScope': 'active',
    'publicationVersion': 'a',
  },
);

class _Gallery extends OnlineGalleryNotifier {
  @override
  OnlineGalleryState build() => const OnlineGalleryState(
    sourceId: GallerySourceId.lfn,
    lfnScope: 'active',
  );
}

class _Access extends Fake implements LfnGalleryAccess {
  @override
  String scope = 'active';
  final requests = <Completer<Uint8List>>[];
  int releases = 0;

  @override
  bool allows(GalleryItem item) =>
      item.rawSourceMetadata['accessScope'] == scope;

  @override
  LfnPreviewLease acquire(GalleryItem item, {required bool large}) {
    expect(large, isFalse);
    final request = Completer<Uint8List>();
    requests.add(request);
    return LfnPreviewLease(request.future, () => releases++);
  }
}

Widget _host(_Access access, Widget child) => ProviderScope(
  overrides: [
    lfnGalleryAccessProvider.overrideWith((_) => access),
    onlineGalleryNotifierProvider.overrideWith(_Gallery.new),
  ],
  child: MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: SizedBox(width: 224, child: child)),
  ),
);

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(Colors.blue, ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(1201, 317);
  picture.dispose();
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return bytes!.buffer.asUint8List();
}

// Native codec completions enter the test isolate outside the fake clock.
Future<void> _finishDecode(WidgetTester tester, _Access access) async {
  for (var i = 0; i < 100 && access.releases == 0; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(access.releases, 1);
  await tester.pump();
}

void main() {
  testWidgets('LFN card actions stop when the captured account changes', (
    tester,
  ) async {
    final access = _Access();
    final post = _item.copyWith(
      rawSourceMetadata: {
        ..._item.rawSourceMetadata,
        'status': 'approved',
        'promptMode': 'full',
        // A summary never grants access to the original by itself.
        'approvedDetail': false,
        'hasOriginal': false,
      },
    );
    await tester.pumpWidget(
      _host(
        access,
        DanbooruPostCard(
          post: post,
          itemWidth: 224,
          loadMedia: false,
          isFavorited: false,
          onTap: () {},
          onTagTap: (_) {},
        ),
      ),
    );
    final actions = tester
        .widget<ImageCardActionRegion>(find.byType(ImageCardActionRegion))
        .actions;
    final ids = actions.map((action) => action.id).toList();
    expect(ids.toSet(), hasLength(ids.length));
    expect(
      ids,
      containsAll([
        ImageCardActionId.copyPrompt,
        ImageCardActionId.sendToGeneration,
        ImageCardActionId.addToQueue,
        ImageCardActionId.export,
        ImageCardActionId.reversePrompt,
        ImageCardActionId.saveToPreciseRefLibrary,
        ImageCardActionId.saveToVibeLibrary,
      ]),
    );
    expect(access.requests, isEmpty);
    access.scope = 'revoked';
    for (final action in actions) {
      if (action.id != ImageCardActionId.viewDetail) await action.invoke();
    }
    expect(access.requests, isEmpty);
    expect(find.byType(CachedNetworkImage), findsNothing);
    expect(find.byType(CoordinatedGalleryImage), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('one authenticated decode supplies full dimensions to the grid', (
    tester,
  ) async {
    final access = _Access();
    final controller = OnlineGalleryScreenController(
      prefetchCoordinator: OnlineGalleryPrefetchCoordinator(
        preloader: (_) => throw StateError('Unexpected public preload'),
      ),
    );
    addTearDown(controller.dispose);
    final state = const OnlineGalleryState(
      sourceId: GallerySourceId.lfn,
      lfnScope: 'active',
    ).updateCurrentCache(const ModeCache(posts: [_item], hasMore: false));
    final grid = GlobalKey<OnlineGalleryGridState>();
    final sizes = <Size>[];
    await tester.pumpWidget(
      _host(
        access,
        OnlineGalleryGrid(
          key: grid,
          state: state,
          controller: controller,
          itemBuilder: (_, index, width, _) {
            final geometry = grid.currentState!;
            final report = geometry.sizeReporterFor(index);
            return DanbooruPostCard(
              post: _item,
              itemWidth: width,
              imageCoordinator: controller.prefetchCoordinator,
              layoutAspectRatio: geometry.aspectRatioFor(_item),
              onDecodedSize: (size) {
                sizes.add(size);
                report?.call(size);
              },
              isFavorited: false,
              onTap: () {},
              onTagTap: (_) {},
            );
          },
        ),
      ),
    );
    final card = find.byType(DanbooruPostCard);
    expect(tester.getSize(card), const Size.square(200));
    expect(find.byType(LfnGalleryImage), findsOneWidget);
    expect(sizes, isEmpty);
    final bytes = await tester.runAsync(_png);
    access.requests.single.complete(bytes!);
    await tester.pump();
    await _finishDecode(tester, access);
    await tester.pump(const Duration(milliseconds: 500));
    expect(sizes, const [Size(1201, 317)]);
    expect(tester.getSize(card).height, closeTo(200 * 317 / 1201, 0.001));
    final raw = tester.widget<RawImage>(find.byType(RawImage));
    expect(raw.image!.width, lessThan(1201));
    expect(raw.fit, BoxFit.contain);
    expect(find.byType(CachedNetworkImage), findsNothing);
    expect(find.byType(CoordinatedGalleryImage), findsNothing);
    expect(access.requests, hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'hidden or superseded frames release their leases and never report',
    (tester) async {
      final access = _Access();
      final sizes = <Size>[];
      Widget card(GalleryItem post, {bool active = true}) => _host(
        access,
        DanbooruPostCard(
          post: post,
          itemWidth: 224,
          mediaRequestActive: active,
          onDecodedSize: sizes.add,
          isFavorited: false,
          onTap: () {},
          onTagTap: (_) {},
        ),
      );
      await tester.pumpWidget(card(_item));
      await tester.pumpWidget(card(_item, active: false));
      expect(access.releases, 1);
      expect(find.byType(LfnGalleryImage), findsNothing);
      await tester.pumpWidget(card(_item));
      final updated = _item.copyWith(
        rawSourceMetadata: {
          ..._item.rawSourceMetadata,
          'publicationVersion': 'b',
        },
      );
      await tester.pumpWidget(card(updated));
      expect(access.requests, hasLength(3));
      expect(access.releases, 2);
      access.scope = 'revoked';
      for (final request in access.requests) {
        request.complete(Uint8List(0));
      }
      await tester.pump();
      await tester.pumpWidget(card(updated));
      expect(access.releases, 3);
      expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);
      expect(find.byType(RawImage), findsNothing);
      expect(find.byType(CachedNetworkImage), findsNothing);
      expect(sizes, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('failed decode never publishes dimensions and supports retry', (
    tester,
  ) async {
    final access = _Access();
    final sizes = <Size>[];
    await tester.pumpWidget(
      _host(access, LfnGalleryImage(item: _item, onDecodedSize: sizes.add)),
    );
    access.requests.single.complete(Uint8List.fromList([0, 1, 2]));
    await tester.pump();
    await _finishDecode(tester, access);
    expect(sizes, isEmpty);
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pump();
    expect(access.requests, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(access.releases, 2);
  });
}
