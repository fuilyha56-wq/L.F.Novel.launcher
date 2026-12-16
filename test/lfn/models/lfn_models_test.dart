import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/core/lfn/lfn_model_migration.dart';
import 'package:lfn_launcher/core/constants/api_constants.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/data/services/lfn/models/lfn_models.dart';
import 'package:lfn_launcher/presentation/providers/lfn_models.dart';

class _Session extends Mock implements LfnSession {}

LfnSession _session({String account = 'first', int epoch = 1}) {
  final session = _Session();
  when(() => session.accountId).thenReturn(account);
  when(() => session.origin).thenReturn('https://site.invalid');
  when(() => session.ownerId).thenReturn('123');
  when(() => session.epoch).thenReturn(epoch);
  return session;
}

void main() {
  const full = ImageModels.animeDiffusionV5Full;
  const medium = ImageModels.animeDiffusionV5FullMedium;
  const limited = '$full-limit';
  const v45 = ImageModels.animeDiffusionV45Curated;
  const offered = [
    'nai-v5-full',
    'nai-v5-full-medium',
    'nai-v5-full-limit',
    'nai-v5-inpaint',
  ];
  final unavailable = throwsA(
    isA<LfnException>().having((e) => e.code, 'code', 'model_unavailable'),
  );

  test(
    'only accepts distinct image IDs, not assistants or malformed entries',
    () {
      final models = parseLfnModels({
        'items': [
          null,
          {'kind': '助手模型', 'id': 'nai-v5-full'},
          for (final id in [
            'nai-v3',
            'nai-v3',
            'nai-v5-full-limit',
            'nai-v5-LiMiT-full',
            'LimitedVersion',
            ' na',
            '',
            'abc\n',
            'a\u0000b',
            'x' * 161,
            1,
          ])
            {'kind': '图像模型', 'id': id},
        ],
      });
      expect(models, ['nai-v3']);
      expect(() => models.add('extra'), throwsUnsupportedError);
      expect(() => parseLfnModels({}), throwsA(isA<LfnException>()));
    },
  );

  test('Effort groups are formed only from advertised variants', () {
    final session = _session();
    final catalog = bindLfnModels(session, offered);
    expect(catalog.groups, [full]);
    expect(catalog.variants(full), [full, medium]);
    expect(catalog.resolve(catalog.scope, medium), 'nai-v5-full-medium');
    expect(catalog.variants(limited), isEmpty);
    expect(generationModelLabel(limited), isEmpty);
    expect(catalog.resolve(catalog.scope, limited), isNull);
    final single = bindLfnModels(session, ['nai-v5-full-medium']);
    expect(single.groups, [medium]);
    expect(single.resolve(single.scope, full), isNull);
    expect(single.variants(medium), [medium]);
    expect(bindLfnModels(session, ['unknown']).groups, isEmpty);
  });

  test('scope rejects old account, old login, changed list and operation', () {
    final current = bindLfnModels(_session(), offered);
    for (final catalog in [
      bindLfnModels(_session(account: 'second'), offered),
      bindLfnModels(_session(epoch: 2), offered),
      bindLfnModels(_session(), ['nai-v5-full']),
      bindLfnModels(_session(), offered, infill: true),
    ]) {
      expect(catalog.resolve(catalog.scope, full), isNotNull);
      expect(catalog.resolve(current.scope, full), isNull);
    }
  });

  test('retired IDs and old draft flags cannot turn into a paid request', () {
    const draft = ImageParams(model: full);
    expect(resolveLfnModel(draft, [full]), full);
    expect(resolveLfnModel(draft, offered), 'nai-v5-full');
    expect(() => resolveLfnModel(draft, ['nai-v5-full-limit']), unavailable);
    expect(
      () => resolveLfnModel(draft.copyWith(model: medium), [full]),
      unavailable,
    );
    expect(
      ImageParams.fromJson({'model': full, 'lfnLimitTier': false}).model,
      full,
    );
    expect(ImageModels.supportedModels.any(isRetiredLfnModel), isFalse);
    for (final id in [limited, 'nai-LiMiT-v5', 'limited-$full']) {
      expect(visibleGenerationSnapshot({'model': id})['model'], isEmpty);
      expect(generationModelLabel(id), isEmpty);
      expect(() => lfnBillingModel(id), unavailable);
      expect(
        () => resolveLfnModel(draft.copyWith(model: id), [id, full]),
        unavailable,
      );
    }
    for (final json in [
      {'model': limited},
      {'model': full, 'lfnLimitTier': true},
      {'lfnLimitTier': true},
    ]) {
      final old = ImageParams.fromJson(visibleGenerationSnapshot(json));
      expect(old.model, isEmpty);
      expect(old.toJson(), isNot(contains('lfnLimitTier')));
      expect(ImageParams.fromJson(old.toJson()).model, isEmpty);
      expect(() => resolveLfnModel(old, offered), unavailable);
    }
  });

  test(
    'inpainting uses exactly the weight selected by the standard request',
    () {
      const draft = ImageParams(
        model: full,
        action: ImageGenerationAction.infill,
      );
      expect(resolveLfnModel(draft, offered), 'nai-v5-inpaint');
      expect(() => resolveLfnModel(draft, ['nai-v5-full']), unavailable);
      const ids = ['nai-v4.5-curated-inpaint'];
      const v5Curated = ImageModels.animeDiffusionV5Curated;
      expect(lfnVariants(ids, infill: true), {
        v45: ids.first,
        v5Curated: ids.first,
      });
      expect(lfnVariants(ids, infill: false), isEmpty);
      expect(
        resolveLfnModel(draft.copyWith(model: v5Curated), ids),
        ids.single,
      );
      expect(
        () => resolveLfnModel(draft.copyWith(model: v5Curated), offered),
        unavailable,
      );
      for (final (model, alias) in [
        (ImageModels.animeDiffusionV4Full, 'nai-v4-inpaint'),
        (ImageModels.animeDiffusionV4Curated, 'nai-v4-curated-inpaint'),
        (medium, 'nai-v5-inpaint-medium'),
      ]) {
        final params = draft.copyWith(model: model);
        expect(resolveLfnModel(params, [alias]), alias);
        expect(
          resolveLfnModel(params, [params.requestModel]),
          params.requestModel,
        );
        expect(lfnBillingModel(params.requestModel), alias);
        expect(() => resolveLfnModel(params, ['$alias-limit']), unavailable);
      }
    },
  );
}
