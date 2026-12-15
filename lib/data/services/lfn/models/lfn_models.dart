import '../../../../core/constants/api_constants.dart';
import '../../../../core/lfn/lfn_model_migration.dart';
import '../../../models/image/image_params.dart';
import '../lfn_client.dart';

/// Explicit aliases from nai-native-request.ts. The UI keeps the launcher's
/// native capability key; the request uses an exact advertised billing ID.
const _aliases = <String, String>{
  ImageModels.animeDiffusionV5Full: 'nai-v5-full',
  ImageModels.animeDiffusionV5Curated: 'nai-v5-curated',
  ImageModels.animeDiffusionV5FullMedium: 'nai-v5-full-medium',
  ImageModels.animeDiffusionV5FullInpainting: 'nai-v5-inpaint',
  ImageModels.animeDiffusionV5FullMediumInpainting: 'nai-v5-inpaint-medium',
  ImageModels.animeDiffusionV45Full: 'nai-v4.5-full',
  ImageModels.animeDiffusionV45Curated: 'nai-v4.5-curated',
  ImageModels.animeDiffusionV45FullInpainting: 'nai-v4.5-inpaint',
  ImageModels.animeDiffusionV45CuratedInpainting: 'nai-v4.5-curated-inpaint',
  ImageModels.animeDiffusionV4Full: 'nai-v4-full',
  ImageModels.animeDiffusionV4Curated: 'nai-v4-curated',
  ImageModels.animeDiffusionV4FullInpainting: 'nai-v4-inpaint',
  ImageModels.animeDiffusionV4CuratedInpainting: 'nai-v4-curated-inpaint',
  ImageModels.animeDiffusionV3: 'nai-v3',
  ImageModels.animeDiffusionV3Inpainting: 'nai-v3-inpaint',
  ImageModels.furryDiffusionV3: 'nai-v3-furry',
  ImageModels.furryDiffusionV3Inpainting: 'nai-v3-furry-inpaint',
};

bool isLfnBillingModel(String id) => _aliases.containsValue(id);

String lfnBillingModel(String native) =>
    _aliases[native] ?? (throw const LfnException('model_unavailable'));

String? _availableId(String request, Iterable<String> ids) {
  final alias = _aliases[request];
  if (alias == null) return null;
  if (ids.contains(alias)) return alias;
  return ids.contains(request) ? request : null;
}

Map<String, String> lfnVariants(Iterable<String> ids, {required bool infill}) {
  final available = ids.toSet();
  final variants = <String, String>{};
  for (final native in ImageModels.supportedModels) {
    if (!_aliases.containsKey(native)) continue;
    final request = infill
        ? ImageModels.resolveInpaintingModel(native)
        : native;
    final wireId = _availableId(request, available);
    if (wireId != null) variants[native] = wireId;
  }
  return variants;
}

String resolveLfnModel(ImageParams params, Iterable<String> ids) {
  if (!ImageModels.supportedModels.contains(params.model) ||
      !_aliases.containsKey(params.model)) {
    throw const LfnException('model_unavailable');
  }
  return _availableId(params.requestModel, ids) ??
      (throw const LfnException('model_unavailable'));
}

/// The server determines availability for the current account; do not infer it
/// from pricing, recently used choices, or assistant models in the same list.
Future<List<String>> loadLfnModels(LfnSession session) async {
  session.checkCurrent();
  final result = await session.client.get('/api/models');
  session.checkCurrent();
  return parseLfnModels(result);
}

List<String> parseLfnModels(Map<String, dynamic> data) {
  final items = data['items'];
  if (items is! List) throw const LfnException('invalid_models');
  final ids = <String>{};
  for (final entry in items) {
    if (entry is! Map || entry['kind'] != '图像模型') continue;
    final id = entry['id'];
    if (id is String &&
        id.isNotEmpty &&
        id.trim() == id &&
        id.length <= 160 &&
        !isRetiredLfnModel(id) &&
        !RegExp(r'[\x00-\x1f\x7f]').hasMatch(id)) {
      ids.add(id);
    }
  }
  return List.unmodifiable(ids);
}
