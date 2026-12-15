import '../../../../core/constants/api_constants.dart';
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
  ImageModels.animeDiffusionV3: 'nai-v3',
  ImageModels.animeDiffusionV3Inpainting: 'nai-v3-inpaint',
  ImageModels.furryDiffusionV3: 'nai-v3-furry',
  ImageModels.furryDiffusionV3Inpainting: 'nai-v3-furry-inpaint',
};

const _limited = {
  'nai-v5-full',
  'nai-v5-curated',
  'nai-v5-inpaint',
  'nai-v4.5-full',
  'nai-v4.5-curated',
  'nai-v4.5-inpaint',
};

String lfnBillingModel(String native, {bool limited = false}) {
  final alias = _aliases[native];
  if (alias == null || (limited && !_limited.contains(alias))) {
    throw const LfnException('model_unavailable');
  }
  return limited ? '$alias-limit' : alias;
}

Map<String, String> lfnVariants(Iterable<String> ids, {required bool infill}) {
  final available = ids.toSet();
  final variants = <String, String>{};
  for (final native in ImageModels.supportedModels) {
    final request = infill
        ? ImageModels.resolveInpaintingModel(native)
        : native;
    final alias = _aliases[request];
    // Never expose an implicit cross-family substitution (e.g. V5 Curated
    // being silently downgraded to V4.5 Curated on an inpaint request).
    if (alias == null ||
        ImageModels.resolveBaseModel(request) != native ||
        infill != ImageModels.isInpaintingModel(request)) {
      continue;
    }
    if (available.contains(alias)) {
      variants[native] = alias;
    } else if (available.contains(request)) {
      variants[native] = request;
    }
    if (_limited.contains(alias) && available.contains('$alias-limit')) {
      variants['$native-limit'] = '$alias-limit';
    }
  }
  return variants;
}

String resolveLfnModel(ImageParams params, Iterable<String> ids) {
  final key = params.lfnLimitTier ? '${params.model}-limit' : params.model;
  final wire = lfnVariants(
    ids,
    infill: params.action == ImageGenerationAction.infill,
  )[key];
  if (wire == null) throw const LfnException('model_unavailable');
  return wire;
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
        !RegExp(r'[\x00-\x1f\x7f]').hasMatch(id)) {
      ids.add(id);
    }
  }
  return List.unmodifiable(ids);
}
