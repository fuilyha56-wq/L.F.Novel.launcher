import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/data/services/lfn/models/lfn_models.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/generation_settings_service.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_params_notifier.dart';
import 'package:lfn_launcher/presentation/providers/lfn_models.dart';

import '../tiled/tile_fixtures.dart' show TestSession, code;

final _service = Provider<GenerationSettingsService>(
  GenerationSettingsService.new,
);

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
  test(
    'LFN uses native aliases and efforts even during a catalog refresh; only dispatch needs an exact live ID',
    () async {
      final session = TestSession();
      final container = ProviderContainer(
        overrides: [
          lfnSessionProvider.overrideWithValue(session),
          lfnModelsProvider.overrideWith((_) async => ['nai-v4.5-full']),
          generationParamsNotifierProvider.overrideWith(_Params.new),
        ],
      );
      addTearDown(container.dispose);
      final service = container.read(_service);
      final list = service.settingsJson()['available_models'] as List;
      expect(list.map((e) => e['id']), ImageModels.allModels);
      for (final (alias, expected) in [
        ('v5', ImageModels.animeDiffusionV5Full),
        ('v5 medium', ImageModels.animeDiffusionV5FullMedium),
        ('v5 curated', ImageModels.animeDiffusionV5Curated),
        ('v4.5 full', ImageModels.animeDiffusionV45Full),
        ('v4 curated', ImageModels.animeDiffusionV4Curated),
        ('v3', ImageModels.animeDiffusionV3),
      ]) {
        final result = await service.updateSettings({'model': alias});
        expect(result.isError, isFalse);
        final params = container.read(generationParamsNotifierProvider);
        expect(params.model, expected);
        final ids = await container.read(lfnModelsProvider.future);
        if (expected == ImageModels.animeDiffusionV45Full) {
          expect(resolveLfnModel(params, ids), ids.single);
        } else {
          expect(
            () => resolveLfnModel(params, ids),
            throwsA(code('model_unavailable')),
          );
        }
      }
      final medium = await service.updateSettings({
        'model': 'v5',
        'effort': 'medium',
      });
      expect(medium.details['current']['steps'], 14);
      expect(
        (await service.updateSettings({'model': 'nai-v5-full-limit'})).isError,
        isTrue,
      );
      expect(
        service.settingsJson()['model'],
        ImageModels.animeDiffusionV5FullMedium,
      );
    },
  );
}
