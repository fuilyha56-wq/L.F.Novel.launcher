import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/models/online_gallery/lfn_gallery.dart';
import 'package:lfn_launcher/data/services/account_manager_provider.dart';
import 'package:lfn_launcher/data/services/auth_provider.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/data/services/online_gallery/lfn_gallery_access.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/adaptive/interaction_policy.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_dependencies.dart';
import 'package:lfn_launcher/presentation/providers/online_gallery_provider.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/widgets/online_gallery_toolbar/lfn_gallery_controls.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar.dart';
import 'package:lfn_launcher/presentation/widgets/auth/lfn_auth_form.dart';
import 'package:lfn_launcher/presentation/widgets/common/menu_action_label.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../auth/auth_test_support.dart';

class _Session extends Fake implements LfnSession {}

class _Access extends Fake implements LfnGalleryAccess {
  _Access({this.policy = const LfnGalleryPolicy(), bool guest = false})
    : session = guest ? null : _Session();

  @override
  final LfnSession? session;
  @override
  LfnGalleryPolicy policy;
  @override
  bool get isCurrent => true;
  @override
  String get scope => '${identityHashCode(this)}:${policy.revision}';

  final calls = <({Set<String> next, bool confirmed, bool enableR17})>[];
  Completer<void>? pending;
  Exception? failure;

  @override
  Future<void> applyRatings(
    Set<String> next, {
    bool adultConfirmed = false,
    bool enableR17 = false,
  }) async {
    calls.add((
      next: {...next},
      confirmed: adultConfirmed,
      enableR17: enableR17,
    ));
    await pending?.future;
    if (failure case final error?) throw error;
    policy = policy.select(next).withServer({
      'signedIn': session != null,
      'restrictedAvailable': true,
      'showRestricted':
          policy.restricted ||
          adultConfirmed && (enableR17 || next.contains('r18')),
      'showR18G': policy.gore || adultConfirmed && next.contains('r18g'),
    });
  }
}

class _Gallery extends OnlineGalleryNotifier {
  @override
  OnlineGalleryState build() =>
      const OnlineGalleryState(sourceId: GallerySourceId.lfn);
}

class _SignedOut extends AuthNotifier {
  @override
  AuthState build() => const AuthState(status: AuthStatus.unauthenticated);
}

class _Accounts extends AccountManagerNotifier {
  @override
  AccountManagerState build() => const AccountManagerState();
}

final _button = find.byKey(const ValueKey('online-gallery-rating-filter'));
Finder _item(String value) => find.byWidgetPredicate(
  (w) => w is PopupMenuItem<String> && w.value == value,
);
Finder _label(String value) =>
    find.descendant(of: _item(value), matching: find.byType(MenuActionLabel));

Future<void Function(_Access)> _render(
  WidgetTester tester,
  _Access access, {
  Size size = const Size(840, 880),
  double scale = 1,
  double keyboard = 0,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  var current = access;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        onlineGalleryNotifierProvider.overrideWith(_Gallery.new),
        lfnGalleryAccessProvider.overrideWith((ref) => current),
        authNotifierProvider.overrideWith(_SignedOut.new),
        accountManagerNotifierProvider.overrideWith(_Accounts.new),
        lfnAuthClientFactoryProvider.overrideWithValue((_) => policyClient()),
      ],
      child: InteractionPolicyScope(
        initialPolicy: InteractionPolicy.touchFirst,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              viewInsets: EdgeInsets.only(bottom: keyboard),
              padding: const EdgeInsets.fromLTRB(8, 20, 8, 12),
            ),
            child: child!,
          ),
          home: Scaffold(
            resizeToAvoidBottomInset: false,
            body: SafeArea(
              child: Align(
                alignment: Alignment.topLeft,
                child: LfnRatingControl(
                  compact: size.width < 1100 || scale > 1.2,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final container = ProviderScope.containerOf(
    tester.element(_button),
    listen: false,
  );
  return (next) {
    current = next;
    container.invalidate(lfnGalleryAccessProvider);
  };
}

Future<void> _open(WidgetTester tester) async {
  await tester.tap(_button);
  await tester.pumpAndSettle();
  expect(_item('all'), findsOneWidget);
}

Future<void> _choose(WidgetTester tester, String value) async {
  await tester.ensureVisible(_label(value));
  await tester.tap(_label(value));
  await tester.pumpAndSettle();
  expect(_item('all'), findsNothing);
}

void main() {
  testWidgets(
    'shared quick menu checks local levels, button shows only effective ones',
    (tester) async {
      final access = _Access();
      await _render(tester, access);
      expect(find.byType(OnlineGalleryRatingDropdown), findsOneWidget);
      expect(find.text('G/R13'), findsOneWidget);
      await _open(tester);
      expect(find.textContaining('已满 18 岁'), findsOneWidget);
      expect(find.text('开启站点 R17'), findsOneWidget);
      expect(find.text('开启 R17/R18 · R18G'), findsOneWidget);
      final colors = <Color?>{};
      for (final level in LfnGalleryPolicy.levels) {
        final label = tester.widget<MenuActionLabel>(_label(level));
        final dot = (label.leading! as Container).decoration! as BoxDecoration;
        expect(dot.shape, BoxShape.circle);
        colors.add(dot.color);
        expect(
          label.trailing != null,
          LfnGalleryPolicy.defaults.contains(level),
        );
      }
      expect(colors, hasLength(5));
      expect(find.byIcon(Icons.check), findsNWidgets(3));
      await _choose(tester, 'enable-r17');
      final call = access.calls.single;
      expect(call.next, LfnGalleryPolicy.defaults);
      expect(call.confirmed && call.enableR17, isTrue);
      expect(find.text('G/R13/R17'), findsOneWidget);
      await _open(tester);
      expect(find.text('开启站点 R17'), findsNothing);
      await _choose(tester, 'r18');
      expect(access.calls.last.confirmed, isFalse);
      expect(access.policy.allows('r18'), isTrue);
      expect(access.policy.gore, isFalse);
    },
  );

  testWidgets(
    'removing R17 is local; selecting it again enables only its group',
    (tester) async {
      final access = _Access();
      await _render(tester, access);
      await _open(tester);
      await _choose(tester, 'r17');
      expect(access.calls.single.next, {'general', 'r13'});
      expect(access.calls.single.confirmed, isFalse);
      expect(access.calls.single.enableR17, isFalse);
      await _open(tester);
      expect(find.text('开启站点 R17'), findsNothing);
      await _choose(tester, 'r17');
      expect(access.calls.last.enableR17, isTrue);
      expect(access.calls.last.confirmed, isTrue);
      expect(access.policy.ratings, LfnGalleryPolicy.defaults);
    },
  );

  testWidgets('R18G never opens pending R17; R18 is separately confirmed', (
    tester,
  ) async {
    final access = _Access();
    await _render(tester, access);
    await _open(tester);
    await _choose(tester, 'r18g');
    expect(access.calls.single.confirmed, isTrue);
    expect(access.calls.single.enableR17, isFalse);
    expect(access.calls.single.next, {...LfnGalleryPolicy.defaults, 'r18g'});
    expect(find.text('G/R13/R18G'), findsOneWidget);
    await _open(tester);
    expect(find.textContaining('血腥'), findsNothing);
    await _choose(tester, 'r18');
    expect(access.calls.last.confirmed, isTrue);
    expect(access.calls.last.enableR17, isFalse);
    await _open(tester);
    expect(find.textContaining('已满 18 岁'), findsNothing);
    expect(find.textContaining('开启'), findsNothing);
    await _choose(tester, 'r18');
    expect(access.calls.last.confirmed, isFalse);
    expect(access.policy.allows('r18g'), isTrue);
    expect(access.policy.restricted, isTrue);
    await _open(tester);
    await _choose(tester, 'r18g');
    expect(access.calls.last.confirmed, isFalse);
    expect(access.policy.gore, isTrue);
    expect(access.policy.ratings, LfnGalleryPolicy.defaults);
  });

  testWidgets(
    'all explicitly enables R17; second click restores local defaults',
    (tester) async {
      final access = _Access();
      await _render(tester, access);
      await _open(tester);
      await _choose(tester, 'all');
      expect(access.calls.single.next, LfnGalleryPolicy.levels.toSet());
      expect(
        access.calls.single.confirmed && access.calls.single.enableR17,
        isTrue,
      );
      expect(find.text('全部'), findsOneWidget);
      await _open(tester);
      expect(find.byIcon(Icons.check), findsNWidgets(6));
      expect(find.textContaining('G/R13/R17'), findsOneWidget);
      await _choose(tester, 'all');
      expect(access.calls.last.confirmed, isFalse);
      expect(access.calls.last.enableR17, isFalse);
      expect(access.policy.ratings, LfnGalleryPolicy.defaults);
      expect(access.policy.restricted && access.policy.gore, isTrue);
    },
  );

  testWidgets('pending R17 alone falls back to the rating label, not all', (
    tester,
  ) async {
    final access = _Access(policy: const LfnGalleryPolicy(ratings: {'r17'}));
    await _render(tester, access);
    expect(find.text('分级'), findsOneWidget);
    await _open(tester);
    await _choose(tester, 'r17');
    expect(access.calls, isEmpty);
    await _open(tester);
    await _choose(tester, 'general');
    expect(access.calls.single.confirmed, isFalse);
    expect(find.text('G'), findsOneWidget);
  });

  testWidgets(
    'last visible rating cannot be cleared even with local R17 checked',
    (tester) async {
      final access = _Access();
      await _render(tester, access);
      await _open(tester);
      await _choose(tester, 'general');
      expect(access.calls.single.confirmed, isFalse);
      expect(access.calls.single.enableR17, isFalse);
      expect(access.policy.ratings, {'r13', 'r17'});
      await _open(tester);
      await _choose(tester, 'r13');
      expect(access.calls, hasLength(1));
      expect(find.text('R13'), findsOneWidget);
    },
  );

  testWidgets(
    'guest can filter locally; sign-in never replays a restricted selection',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final guest = _Access(guest: true);
      final switchTo = await _render(tester, guest);
      await _open(tester);
      expect(find.textContaining('已满 18 岁'), findsNothing);
      await _choose(tester, 'r13');
      expect(guest.calls.single.next, {'general', 'r17'});
      await _open(tester);
      await _choose(tester, 'r18g');
      final entry = find.byKey(const Key('lfn-account-entry'));
      expect(entry, findsOneWidget);
      final account = _Access();
      switchTo(account);
      await tester.pump();
      Navigator.of(tester.element(entry)).pop();
      await tester.pumpAndSettle();
      expect(guest.calls, hasLength(1));
      expect(account.calls, isEmpty);
    },
  );

  testWidgets('a menu opened on a previous account is ignored', (tester) async {
    final first = _Access();
    final second = _Access();
    final switchTo = await _render(tester, first);
    await _open(tester);
    switchTo(second);
    await tester.pumpAndSettle();
    await _choose(tester, 'all');
    expect(first.calls, isEmpty);
    expect(second.calls, isEmpty);
  });

  testWidgets('busy state belongs to its account and late errors stay there', (
    tester,
  ) async {
    final done = Completer<void>();
    final first = _Access()..pending = done;
    final switchTo = await _render(tester, first);
    await _open(tester);
    await tester.tap(_label('r18'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.widget<PopupMenuButton<String>>(_button).enabled, isFalse);
    final second = _Access();
    switchTo(second);
    await tester.pump();
    expect(tester.widget<PopupMenuButton<String>>(_button).enabled, isTrue);
    done.completeError(const LfnException('failed', status: 403));
    await tester.pumpAndSettle();
    expect(find.textContaining('尚未开放'), findsNothing);
    expect(second.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final (status, message) in [
    (401, '认证失败'),
    (403, '尚未开放'),
    (500, '分级设置未保存'),
  ]) {
    testWidgets(
      'failed $status save keeps the previous selection and shows feedback',
      (tester) async {
        final access = _Access()
          ..failure = LfnException('failed', status: status);
        await _render(tester, access);
        await _open(tester);
        await _choose(tester, 'r18');
        expect(find.textContaining(message), findsOneWidget);
        expect(find.text('G/R13'), findsOneWidget);
        expect(tester.widget<PopupMenuButton<String>>(_button).enabled, isTrue);
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();
      },
    );
  }

  for (final width in [320.0, 600.0, 700.0, 840.0, 1180.0, 1600.0]) {
    testWidgets('rating actions are readable and reachable at $width', (
      tester,
    ) async {
      final access = _Access();
      final size = Size(width, width == 700 ? 340 : 820);
      final keyboard = width == 700 ? 100.0 : 0.0;
      await _render(
        tester,
        access,
        size: size,
        scale: width <= 840 ? 3 : 1,
        keyboard: keyboard,
      );
      expect(tester.getSize(_button).height, greaterThanOrEqualTo(44));
      expect(tester.getRect(_button).right, lessThanOrEqualTo(width - 8));
      await _open(tester);
      for (final (value, title) in [
        ('all', '全部'),
        ('general', 'G 全年龄'),
        ('r13', 'R13'),
        ('r17', 'R17'),
        ('enable-r17', '开启站点 R17'),
        ('r18', 'R18'),
        ('r18g', 'R18G'),
      ]) {
        final text = find.descendant(
          of: _item(value),
          matching: find.text(title),
        );
        await tester.ensureVisible(text);
        await tester.pumpAndSettle();
        final rect = tester.getRect(text);
        expect(text.hitTestable(), findsOneWidget, reason: value);
        expect(rect.top, greaterThanOrEqualTo(20));
        expect(
          rect.bottom,
          lessThanOrEqualTo(size.height - keyboard),
          reason: value,
        );
        expect(tester.getSize(_item(value)).height, greaterThanOrEqualTo(44));
        expect(tester.widget<Text>(text).maxLines, isNull);
        expect(tester.takeException(), isNull);
      }
      await _choose(tester, 'r18g');
      expect(access.policy.allows('r18g'), isTrue);
      expect(tester.takeException(), isNull);
    });
  }
}
