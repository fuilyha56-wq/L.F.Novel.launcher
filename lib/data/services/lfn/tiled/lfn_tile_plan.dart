import 'dart:convert';
import 'dart:typed_data';

import 'package:nai_launcher/core/lfn/tile_layout_v2.dart';
import 'package:nai_launcher/core/utils/decoded_image_size.dart';

import '../artifacts/lfn_artifacts.dart';
import '../lfn_session.dart';

/// Only plans the grid. LFN performs the actual crop, generation and signing.
final class LfnTilePlan {
  LfnTilePlan(this.width, this.height, this.scale)
    : layout = TileLayoutV2(width, height, scale);

  factory LfnTilePlan.fromBytes(Uint8List source, int scale) {
    final size = DecodedImageSize.readHeader(source);
    if (size == null) throw const LfnException('tiled_source');
    return LfnTilePlan(size.$1, size.$2, scale);
  }

  final int width, height, scale;
  final TileLayoutV2 layout;
  int get outputWidth => layout.outputWidth;
  int get outputHeight => layout.outputHeight;
  int get rows => layout.rows;
  int get columns => layout.columns;
  int get total => layout.count;

  /// The verification endpoint accepts 25 MiB. Do not sell an output on the
  /// assumption that its pixels will compress well. Allow scanlines, zlib and
  /// signature overhead; the actual byte length is checked again on download.
  bool get fitsDelivery =>
      outputHeight <=
      (LfnArtifacts.maxOriginalBytes - 1024 * 1024) ~/ (4 * outputWidth + 64);

  void validateDelivery() {
    if (!fitsDelivery) throw const LfnException('tiled_size', status: 413);
  }
}

abstract final class LfnTileParameters {
  static const samplers = [
    'k_euler_ancestral',
    'k_euler',
    'k_dpmpp_2s_ancestral',
    'k_dpmpp_2m',
  ];
  static const _fields = {
    'model',
    'prompt',
    'negative_prompt',
    'sampler',
    'noise_schedule',
    'strength',
    'scale',
    'steps',
    'seed',
  };
  static const suffix =
      ', preserve the source composition, subject identity, colors, and local geometry; continue details naturally across the crop edges';
  static final _models = RegExp(
    r'^nai-(?:v5-full-medium|v(?:5|4\.5)-(?:full|curated)(?:-limit)?|v4-(?:full|curated)|v3(?:-furry)?)$',
  );
  static bool supported(String model) => _models.hasMatch(model);
  static bool validSeed(Object? seed) =>
      seed == null ||
      (seed is int && seed >= -9007199254740991 && seed <= 9007199254740991);

  static Map<String, dynamic> normalize(Map<String, dynamic> raw) {
    final model = raw['model'] ?? 'nai-v5-full';
    final cfg = raw['scale'] ?? 5;
    final strength = raw['strength'] ?? .1;
    final prompt = raw['prompt'] ?? '';
    final negative = raw['negative_prompt'] ?? '';
    final sampler = raw['sampler'] ?? samplers.first;
    if (raw.keys.any((k) => !_fields.contains(k)) ||
        model is! String ||
        !supported(model) ||
        prompt is! String ||
        negative is! String ||
        cfg is! num ||
        !cfg.isFinite ||
        cfg < 0 ||
        cfg > 10 ||
        strength is! num ||
        !strength.isFinite ||
        strength < 0 ||
        strength > 1 ||
        !samplers.contains(sampler) ||
        (raw['noise_schedule'] ?? 'native') != 'native' ||
        !validSeed(raw['seed'])) {
      throw const LfnException('tiled_parameters');
    }
    final medium = model.endsWith('-medium');
    final steps = raw['steps'] ?? (medium ? 14 : 28);
    if (steps is! int ||
        steps < 1 ||
        steps > (model.endsWith('-limit') ? 28 : 50) ||
        (medium && (steps != 14 || sampler != samplers.first))) {
      throw const LfnException('tiled_parameters');
    }
    final prefix = prompt.trim().isEmpty
        ? 'high quality, detailed image'
        : prompt.trim();
    final body = <String, dynamic>{
      'operation': 'img2img',
      'editor_composite': true,
      'providerId': 'newapi',
      'model': model,
      'prompt': prefix.endsWith(suffix) ? prefix : '$prefix$suffix',
      'negative_prompt': negative,
      'steps': steps,
      'scale': cfg,
      'n': 1,
      'sampler': sampler,
      'noise_schedule': 'native',
      'strength': strength,
      if (raw['seed'] != null) 'seed': raw['seed'],
      'response_format': 'b64_json',
    };
    if (utf8.encode(jsonEncode(body)).length > 255 * 1024) {
      throw const LfnException('tiled_parameters');
    }
    return Map.unmodifiable(body);
  }

  static int capacity(
    Map<String, dynamic> response,
    Map<String, dynamic> params,
  ) {
    if (response['available'] == false) return 2;
    final model = params['model'] as String;
    final suffix = (params['steps'] as int) > 28 ? '_and_anlas' : '';
    final capacity = response['capacity'];
    if (capacity is! Map) throw const LfnException('tiled_capacity');
    final field = capacity['capabilityQueue'] == false || capacity['total'] == 0
        ? 'concurrency'
        : model.startsWith('nai-v5-')
        ? 'v5$suffix'
        : model.startsWith('nai-v4.5-')
        ? 'v45$suffix'
        : 'anlas';
    final value = capacity[field];
    if (value is! int || value < 1) throw const LfnException('tiled_capacity');
    return value.clamp(1, 30);
  }
}
