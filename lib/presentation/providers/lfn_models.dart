import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/api_constants.dart';
import '../../core/lfn/active_model_catalog.dart';
import '../../core/lfn/lfn_model_migration.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../../data/services/lfn/models/lfn_models.dart';

final lfnModelsProvider = FutureProvider<List<String>>((ref) async {
  final session = ref.watch(lfnSessionProvider);
  return session == null ? const <String>[] : loadLfnModels(session);
}, retry: (_, _) => null);

/// A refresh can carry data from a previous account. Never offer it for use.
List<String>? currentLfnModelIds(AsyncValue<List<String>> models) =>
    models.isLoading || models.hasError ? null : models.asData?.value;

String generationModelLabel(String id) => isRetiredLfnModel(id)
    ? ''
    : ImageModels.modelDisplayNames[id] ?? id;

ActiveModelCatalog bindLfnModels(
  LfnSession session,
  List<String> ids, {
  bool infill = false,
}) {
  final variants = lfnVariants(ids, infill: infill);
  final scope = (
    accountId: session.accountId,
    origin: session.origin,
    bindingId: session.ownerId,
    operation: infill ? 'infill' : 'generate',
    epoch: session.epoch,
    revision: Object.hashAll(ids),
  );
  return ActiveModelCatalog(
    scope: scope,
    supportedIds: variants.keys.toSet(),
    available: variants.keys.map(
      (id) => (
        scope: scope,
        id: id,
        group: variants.containsKey(ImageModels.selectorModel(id))
            ? ImageModels.selectorModel(id)
            : id,
        wireId: variants[id]!,
      ),
    ),
  );
}
