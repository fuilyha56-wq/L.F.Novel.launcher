import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/lfn/active_model_catalog.dart';

void main() {
  ModelScope scope({
    String account = 'a',
    String binding = 'primary',
    String operation = 'tile',
    int epoch = 1,
    int revision = 1,
  }) => (
    accountId: account,
    bindingId: binding,
    origin: 'https://example.invalid',
    operation: operation,
    epoch: epoch,
    revision: revision,
  );
  BoundModel row(ModelScope owner, String id, String wire) =>
      (scope: owner, id: id, group: 'base', wireId: wire);

  test('only the exact account, task, binding and revision are visible', () {
    final active = scope();
    final stale = [
      scope(account: 'b'),
      scope(epoch: 2),
      scope(binding: 'other'),
      scope(operation: 'generate'),
      scope(revision: 2),
    ];
    final catalog = ActiveModelCatalog(
      scope: active,
      available: [
        for (final s in stale) row(s, 'high', 'elsewhere'),
        row(active, 'medium', 'allowed'),
        row(active, 'medium', 'allowed'),
        row(active, 'unknown', 'unsupported'),
      ],
      supportedIds: {'medium', 'high'},
    );
    expect(catalog.groups, ['base']);
    expect(catalog.variants('base'), ['medium']);
    expect(catalog.groupFor('high'), isNull);
    expect(catalog.resolve(active, 'high'), isNull);
    expect(catalog.resolve(active, 'medium'), 'allowed');
    for (final captured in stale) {
      expect(catalog.resolve(captured, 'medium'), isNull);
    }
  });

  test('excluded IDs, families and wire aliases never enter the catalog', () {
    final active = scope();
    final catalog = ActiveModelCatalog(
      scope: active,
      available: [
        row(active, 'a-limit', 'a'),
        row(active, 'b', 'b-LiMiT-medium'),
        (scope: active, id: 'c', group: 'limited', wireId: 'c'),
      ],
      supportedIds: {'a-limit', 'b', 'c'},
    );
    expect(catalog.groups, isEmpty);
    expect(catalog.resolve(active, 'a-limit'), isNull);
    expect(catalog.resolve(active, 'b'), isNull);
    expect(catalog.resolve(active, 'c'), isNull);
  });

  test('missing binding yields no options and conflicting aliases fail', () {
    final missing = scope(binding: '');
    final catalog = ActiveModelCatalog(
      scope: missing,
      available: [row(missing, 'medium', 'x')],
      supportedIds: {'medium'},
    );
    expect(catalog.groups, isEmpty);
    expect(
      () => ActiveModelCatalog(
        scope: scope(),
        available: [row(scope(), 'high', 'x'), row(scope(), 'high', 'y')],
        supportedIds: {'high'},
      ),
      throwsStateError,
    );
  });
}
