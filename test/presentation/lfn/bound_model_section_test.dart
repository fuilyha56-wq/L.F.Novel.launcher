import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_params_notifier.dart';
import 'package:lfn_launcher/presentation/screens/generation/widgets/generation_param_sections.dart';
import 'package:lfn_launcher/presentation/widgets/common/themed_dropdown.dart';
import '../../lfn/tiled/tile_fixtures.dart' show TestSession;

class _Params extends GenerationParamsNotifier {
  @override
  ImageParams build() => const ImageParams();
  @override
  void updateModel(
    String model, {
    bool persist = true,
    bool followDefaults = true,
  }) {
    state = state.copyWith(model: model);
  }
}

void main() {
  testWidgets('LFN account uses native model list and effort control at 3x', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        lfnSessionProvider.overrideWithValue(TestSession()),
        generationParamsNotifierProvider.overrideWith(_Params.new),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(3),
              viewInsets: const EdgeInsets.only(bottom: 96),
            ),
            child: child!,
          ),
          home: const Scaffold(
            body: SafeArea(child: SingleChildScrollView(child: ModelSection())),
          ),
        ),
      ),
    );
    for (final width in [320.0, 600.0, 840.0, 1180.0, 1600.0]) {
      await tester.binding.setSurfaceSize(Size(width, 360));
      await tester.pumpAndSettle();
      final picker = tester.widget<ThemedDropdown<String>>(
        find.byType(ThemedDropdown<String>),
      );
      expect(picker.items.map((item) => item.value), ImageModels.allModels);
      for (final label in ['节约', '标准']) {
        final target = find.text(label);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
        expect(
          container.read(generationParamsNotifierProvider).model,
          label == '节约'
              ? ImageModels.animeDiffusionV5FullMedium
              : ImageModels.animeDiffusionV5Full,
        );
      }
      expect(tester.takeException(), isNull);
    }
  });
}
