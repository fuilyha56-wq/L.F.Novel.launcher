import 'dart:convert';
import 'dart:typed_data';

import 'package:nai_launcher/core/lfn/tile_layout_v2.dart';
import 'package:nai_launcher/core/utils/decoded_image_size.dart';

import '../lfn_session.dart';

/// Only plans the grid. LFN performs the actual crop, generation and signing.
final class LfnTilePlan {
  LfnTilePlan(this.width, this.height, this.scale)
    : layout = TileLayoutV2(width, height, scale) {
    // The source endpoint prepares a 256px tiled TIFF. Even an otherwise
    // empty account cannot admit more blocks than this. Bound work for forged
    // image headers before per-request billing; never estimate output bytes.
    const edge = 256;
    const blockBytes = edge * edge * 4 + 1024;
    const blocks = (sourceBudgetBytes - _mib) ~/ blockBytes;
    final across = (width + edge - 1) ~/ edge;
    final down = (height + edge - 1) ~/ edge;
    if (width > (96 * _mib) ~/ (edge * 4) || across > blocks ~/ down) {
      throw const LfnException('tiled_source');
    }
  }

  static const _mib = 1024 * 1024;
  static const sourceBudgetBytes = 6 * 1024 * _mib;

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
  static const models = [
    'nai-v5-full',
    'nai-v5-full-medium',
    'nai-v5-curated',
    'nai-v4.5-full',
    'nai-v4.5-curated',
    'nai-v4-full',
    'nai-v4-curated',
    'nai-v3',
    'nai-v3-furry',
  ];
  static bool supported(String model) => models.contains(model);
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
        steps > 50 ||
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
