import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/widgets/common/image_output_actions.dart';

void main() {
  testWidgets('ordered output actions invoke only the chosen callback', (
    tester,
  ) async {
    final calls = <String>[];
    final outputs = ImageOutputActions(
      copy: () => calls.add('copy'),
      saveClean: () => calls.add('clean'),
      publishLfn: () => calls.add('publish'),
      shareToDiscord: () => calls.add('discord'),
      shareToX: () => calls.add('x'),
    );
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(body: Builder(builder: (c) => outputs.button(c))),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('image-output-menu')));
    await tester.pumpAndSettle();
    final copy = find.byKey(const ValueKey('image-copy'));
    final clean = find.text('创建无元数据副本');
    final publish = find.text('上传到 LFN 画廊');
    final discord = find.text('分享到 Discord');
    final shareX = find.text('分享到 X');
    expect(tester.getCenter(copy).dy, lessThan(tester.getCenter(clean).dy));
    expect(tester.getCenter(clean).dy, lessThan(tester.getCenter(publish).dy));
    expect(tester.getCenter(publish).dy, lessThan(tester.getCenter(discord).dy));
    expect(tester.getCenter(discord).dy, lessThan(tester.getCenter(shareX).dy));
    await tester.tap(shareX);
    await tester.pumpAndSettle();
    expect(calls, ['x']);
    expect(shareX, findsNothing);
  });
}
