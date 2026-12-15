import '../constants/api_constants.dart';

/// The account coordinator owns this key. Views only select a model.
typedef ModelScope = ({
  String accountId,
  String origin,
  String bindingId,
  String operation,
  int epoch,
  int revision,
});

/// [id] is the exact model variant, [group] its display family, and
/// [wireId] the server ID. Populate from an explicit alias table.
typedef BoundModel = ({
  ModelScope scope,
  String id,
  String group,
  String wireId,
});

final class ActiveModelCatalog {
  ActiveModelCatalog._(this.scope, this._models);

  factory ActiveModelCatalog({
    required ModelScope scope,
    required Iterable<BoundModel> available,
    required Set<String> supportedIds,
  }) {
    final models = <String, BoundModel>{};
    if (scope.accountId.isEmpty ||
        scope.origin.isEmpty ||
        scope.bindingId.isEmpty ||
        scope.operation.isEmpty) {
      return ActiveModelCatalog._(scope, const {});
    }
    // Filter exact variants before collapsing Effort siblings. A remembered
    // selection must never expand the list of supported models.
    for (final option in available) {
      if (option.scope != scope ||
          option.id.isEmpty ||
          option.group.isEmpty ||
          option.wireId.isEmpty ||
          !supportedIds.contains(option.id) ||
          ImageModels.isExcludedModel(option.id) ||
          ImageModels.isExcludedModel(option.group) ||
          ImageModels.isExcludedModel(option.wireId)) {
        continue;
      }
      final previous = models[option.id];
      if (previous != null && previous != option) {
        throw StateError('Ambiguous active model binding');
      }
      models[option.id] = option;
    }
    return ActiveModelCatalog._(scope, Map.unmodifiable(models));
  }

  final ModelScope scope;
  final Map<String, BoundModel> _models;

  List<String> get groups =>
      List.unmodifiable(_models.values.map((option) => option.group).toSet());

  List<String> variants(String group) => List.unmodifiable(
    _models.values.where((m) => m.group == group).map((m) => m.id),
  );

  String? groupFor(String? id) => id == null ? null : _models[id]?.group;

  /// Call on the *current* catalog with the scope captured by the draft.
  /// A stale selection never silently falls back to a new account or model.
  String? resolve(ModelScope captured, String id) =>
      captured == scope ? _models[id]?.wireId : null;
}
