import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/cache/online_gallery_prefetch_coordinator.dart';
import 'package:nai_launcher/core/shortcuts/shortcut_config.dart';
import 'package:nai_launcher/core/storage/local_storage_service.dart';
import 'package:nai_launcher/data/models/online_gallery/gallery_item.dart';
import 'package:nai_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:nai_launcher/data/models/online_gallery/lfn_gallery.dart';
import 'package:nai_launcher/data/services/danbooru_auth_service.dart';
import 'package:nai_launcher/data/services/gelbooru_auth_service.dart';
import 'package:nai_launcher/data/services/lfn/lfn_session.dart';
import 'package:nai_launcher/l10n/app_localizations.dart';
import 'package:nai_launcher/presentation/adaptive/interaction_policy.dart';
import 'package:nai_launcher/presentation/providers/online_gallery_provider.dart';
import 'package:nai_launcher/presentation/providers/shortcuts_provider.dart';
import 'package:nai_launcher/presentation/screens/online_gallery/online_gallery_grid.dart';
import 'package:nai_launcher/presentation/screens/online_gallery/online_gallery_screen.dart';
import 'package:nai_launcher/presentation/screens/online_gallery/online_gallery_screen_controller.dart';
import 'package:nai_launcher/presentation/screens/online_gallery/widgets/online_gallery_toolbar/lfn_gallery_controls.dart';
import 'package:nai_launcher/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar.dart';
import 'package:nai_launcher/presentation/widgets/common/lfn_select.dart';
import 'package:visibility_detector/visibility_detector.dart';

class _Storage extends LocalStorageService {
  final _values = <String, Object?>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (_values[key] ?? defaultValue) as T?;
  @override
  Future<void> setSetting<T>(String key, T value) async {
    _values[key] = value;
  }
}

class _Danbooru extends DanbooruAuth {
  @override
  DanbooruAuthState build() => const DanbooruAuthState();
  @override
  Future<void> ensureInitialized() async {}
}

class _Gelbooru extends GelbooruAuth {
  @override
  GelbooruAuthState build() =>
      const GelbooruAuthState(status: GelbooruAuthStatus.unconfigured);
  @override
  Future<void> ensureInitialized() async {}
}

class _Shortcuts extends ShortcutConfigNotifier {
  @override
  Future<ShortcutConfig> build() async => ShortcutConfig.createDefault();
}

const _live = LfnCampaign('c1', '春日插画展', '进行中');
const _activity = LfnActivity(
  campaigns: [_live, LfnCampaign('c2', '冬日特别展', '已结束')],
  campaign: _live,
  period: 'p1',
  periods: {'p1': '本周', 'p2': '上周'},
  boards: {'b1': '作品榜', 'b2': '人气榜'},
  boardId: 'b1',
  rewards: [300, 200],
  cutoff: '2026-04-01 12:00',
  frozen: 'frozen date',
  settled: 'settlement date',
  live: false,
  scoring: {'likes': 2, 'uses': 5},
  legacyMetric: 'likes',
  minimumScore: 7,
);

class _Gallery extends OnlineGalleryNotifier {
  _Gallery(this.mode, this.activity);
  final GalleryViewMode mode;
  final LfnActivity? activity;
  @override
  OnlineGalleryState build() => OnlineGalleryState(
    sourceId: GallerySourceId.lfn,
    favoritesSourceId: GallerySourceId.lfn,
    viewMode: mode,
    lfnActivity: activity,
  ).updateCurrentCache(const ModeCache(hasMore: false));
  @override
  Future<void> loadPosts({bool refresh = false}) async {}
}

Future<void> _render(
  WidgetTester tester,
  double width, {
  double height = 900,
  double scale = 1,
  double keyboard = 0,
  bool touch = false,
  LfnActivity? activity,
  GalleryViewMode mode = GalleryViewMode.search,
}) async {
  final oldInterval = VisibilityDetectorController.instance.updateInterval;
  VisibilityDetectorController.instance.updateInterval = Duration.zero;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, height);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    VisibilityDetectorController.instance.updateInterval = oldInterval;
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        lfnSessionProvider.overrideWithValue(null),
        localStorageServiceProvider.overrideWith((ref) => _Storage()),
        onlineGalleryNotifierProvider.overrideWith(
          () => _Gallery(mode, activity),
        ),
        shortcutConfigNotifierProvider.overrideWith(_Shortcuts.new),
        danbooruAuthProvider.overrideWith(_Danbooru.new),
        gelbooruAuthProvider.overrideWith(_Gelbooru.new),
      ],
      child: InteractionPolicyScope(
        initialPolicy: touch
            ? InteractionPolicy.touchFirst
            : InteractionPolicy.neutral,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              viewInsets: EdgeInsets.only(bottom: keyboard),
              padding: const EdgeInsets.only(top: 20, bottom: 12),
            ),
            child: child!,
          ),
          home: const SafeArea(child: OnlineGalleryScreen()),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 150));
}

Finder _key(String key) => find.byKey(ValueKey(key));

void main() {
  for (final width in [600.0, 700.0, 840.0, 1180.0, 1600.0]) {
    testWidgets('LFN keeps all shared controls on the primary row at $width', (
      tester,
    ) async {
      await _render(tester, width, activity: width >= 1100 ? _activity : null);
      expect(find.byType(LfnSelect<GallerySourceId>), findsOneWidget);
      expect(tester.takeException(), isNull);
      final primary = tester.getRect(
        _key('online-gallery-toolbar-primary-row'),
      );
      for (final id in [
        'source-selector',
        'mode-search',
        'mode-popular',
        'mode-favorites',
        'rating-filter',
        'primary-search',
        'blacklist',
        'output-filter',
        'random-toggle',
        'refresh',
        'multi-select',
        'account-avatar',
      ]) {
        final control = _key('online-gallery-$id');
        expect(control, findsOneWidget);
        expect(
          tester.getCenter(control).dy,
          closeTo(primary.center.dy, 0.99),
          reason: '$id at $width',
        );
      }
      final query = tester.getRect(_key('online-gallery-primary-search'));
      expect(query.width, greaterThanOrEqualTo(280));
      expect(
        tester.getRect(_key('online-gallery-blacklist')).left - query.right,
        closeTo(8, 0.1),
      );
      expect(
        tester
            .widget<TextButton>(_key('online-gallery-random-toggle'))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OnlineGalleryModeButton>(
              _key('online-gallery-mode-popular'),
            )
            .onTap,
        isNull,
      );
      expect(
        tester
            .widget<OnlineGallerySourceDropdown>(
              find.byType(OnlineGallerySourceDropdown),
            )
            .sources
            .keys,
        unorderedEquals(GallerySourceId.values),
      );
      if (width < 1100) {
        await tester.tap(_key('online-gallery-source-filters'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(_key('online-gallery-mobile-blacklist-filter'), findsNothing);
        expect(_key('online-gallery-mobile-output-filter'), findsNothing);
      } else {
        final secondary = tester.getRect(
          _key('online-gallery-toolbar-secondary-row'),
        );
        var previous = tester.getRect(_key('lfn-board-toggle'));
        expect(previous.center.dy, closeTo(secondary.center.dy, 0.99));
        for (final id in ['campaign', 'period', 'board']) {
          final select = _key('lfn-activity-$id');
          expect(tester.widget(select), isA<LfnSelect<String>>());
          final rect = tester.getRect(select);
          expect(rect.center.dy, closeTo(secondary.center.dy, 0.99));
          expect(rect.left - previous.right, greaterThanOrEqualTo(8));
          expect(
            rect.height,
            tester.getSize(_key('online-gallery-source-selector')).height,
          );
          previous = rect;
        }
        final summary = find.descendant(
          of: find.byType(LfnActivityHeader),
          matching: find.byType(Text),
        );
        expect(
          tester.widget<Text>(summary).data,
          '春日插画展   ·   截止 2026-04-01 12:00',
        );
      }
      expect(_key('lfn-board-toggle'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'compact touch, 3x text and safe insets keep event controls reachable',
    (tester) async {
      await _render(tester, 320, scale: 3, touch: true, activity: _activity);
      for (final id in [
        'source-selector',
        'mobile-mode-selector',
        'rating-filter',
        'account-avatar',
        'mobile-filter',
      ]) {
        final size = tester.getSize(_key('online-gallery-$id'));
        expect(size.width, greaterThanOrEqualTo(44), reason: id);
        expect(size.height, greaterThanOrEqualTo(44), reason: id);
      }
      expect(_key('online-gallery-mobile-more'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(_key('online-gallery-mobile-filter'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final board = _key('lfn-board-toggle');
      expect(_key('online-gallery-mobile-blacklist-filter'), findsNothing);
      expect(_key('online-gallery-mobile-output-filter'), findsNothing);
      final panel = _key('online-gallery-source-filters-list');
      final scrollable = find
          .descendant(of: panel, matching: find.byType(Scrollable))
          .first;
      await tester.scrollUntilVisible(
        board,
        150,
        scrollable: scrollable,
        maxScrolls: 12,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(board.hitTestable(), findsOneWidget);
      expect(tester.getSize(board).height, greaterThanOrEqualTo(44));
      final controls = [
        _key('lfn-activity-campaign'),
        _key('lfn-activity-period'),
        _key('lfn-activity-board'),
      ];
      final bounds = tester.getRect(board);
      var bottom = bounds.bottom;
      for (final choice in controls) {
        final rect = tester.getRect(choice);
        expect(rect.left, bounds.left);
        expect(rect.right, bounds.right);
        expect(rect.top, greaterThan(bottom));
        expect(rect.height, greaterThanOrEqualTo(44));
        bottom = rect.bottom;
      }
      for (final choice in controls.reversed) {
        await tester.ensureVisible(choice);
        await tester.pump(const Duration(milliseconds: 400));
        expect(choice.hitTestable(), findsOneWidget);
      }
      await tester.tap(controls.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final options = find.byType(PopupMenuItem<String>);
      expect(options, findsNWidgets(2));
      expect(
        tester.widget<PopupMenuItem<String>>(options.last).enabled,
        isFalse,
      );
      expect(
        tester.getRect(options.first).bottom,
        lessThanOrEqualTo(tester.getRect(options.last).top),
      );
      expect(find.text('冬日特别展 · 已结束'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('one-line activity header tracks grid anchors at 1x and 3x', (
    tester,
  ) async {
    final controller = OnlineGalleryScreenController(
      prefetchCoordinator: OnlineGalleryPrefetchCoordinator(
        preloader: (_) =>
            GalleryImagePreloadOperation.fromFuture(Future<void>.value()),
      ),
    );
    addTearDown(controller.dispose);
    final posts = List.generate(
      32,
      (i) =>
          GalleryItem(id: i, workId: 'lfn-$i', sourceId: GallerySourceId.lfn),
    );
    final state = const OnlineGalleryState(
      sourceId: GallerySourceId.lfn,
      lfnActivity: _activity,
    ).updateCurrentCache(ModeCache(posts: posts, hasMore: false));
    Widget grid(double scale) => MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: Scaffold(
          body: SizedBox(
            width: 320,
            height: 450,
            child: OnlineGalleryGrid(
              state: state,
              controller: controller,
              itemBuilder: (_, index, _, _) =>
                  SizedBox.expand(key: ValueKey('card-$index')),
            ),
          ),
        ),
      ),
    );
    final banner = find.byType(LfnActivityHeader);
    final first = _key('card-0');
    void recordAnchor() {
      controller.viewportTracker.recordVisibleItem(
        index: 0,
        item: posts.first,
        itemWidth: tester.getSize(first).width,
        leadingScrollOffset: controller.activityHeaderHeight + 12,
        viewportGeneration: controller.viewportGeneration,
        tokenSequence: 1,
      );
    }

    await tester.pumpWidget(grid(1));
    final normalHeight = tester.getSize(banner).height;
    expect(normalHeight, lessThan(60));
    expect(controller.activityHeaderHeight, normalHeight);
    expect(tester.getTopLeft(first).dy, closeTo(normalHeight + 12, 0.1));
    recordAnchor();
    await tester.pumpWidget(grid(3));
    final largeHeight = tester.getSize(banner).height;
    expect(largeHeight, greaterThan(normalHeight));
    expect(controller.activityHeaderHeight, largeHeight);
    expect(controller.scrollController.offset, 0);
    expect(tester.getTopLeft(first).dy, closeTo(largeHeight + 12, 0.1));
    controller.scrollController.jumpTo(largeHeight + 12 + 24);
    await tester.pump();
    recordAnchor();
    await tester.pumpWidget(grid(1));
    expect(
      controller.scrollController.offset,
      closeTo(normalHeight + 12 + 24, 0.1),
    );
    expect(tester.getTopLeft(first).dy, closeTo(-24, 0.1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('short landscape with IME leaves search usable', (tester) async {
    await _render(tester, 840, height: 360, keyboard: 140, touch: true);
    expect(_key('online-gallery-primary-search'), findsOneWidget);
    expect(_key('online-gallery-source-filters').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'favorites selector retains LFN but never offers the activity board',
    (tester) async {
      await _render(tester, 1600, mode: GalleryViewMode.favorites);
      final selector = tester.widget<OnlineGallerySourceDropdown>(
        find.byType(OnlineGallerySourceDropdown),
      );
      expect(selector.selected, GallerySourceId.lfn);
      expect(selector.sources.containsKey(GallerySourceId.lfn), isTrue);
      expect(_key('lfn-board-toggle'), findsNothing);
      expect(find.textContaining('本地收藏'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
}
