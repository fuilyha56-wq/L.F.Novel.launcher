import 'dart:io';

import 'package:path/path.dart' as p;

/// Snapshot of a user-selected, local Diffusers/Optimum SD 1.5 export.
/// No model, prompt or directory is stored in the account or synced.
final class LocalRedrawOptions {
  const LocalRedrawOptions({
    required this.directory,
    required this.prompt,
    required this.negative,
    required this.steps,
    required this.cfg,
    required this.seed,
  });

  final String directory, prompt, negative;
  final int steps, seed;
  final double cfg;
  static const _components = [
    'text_encoder',
    'unet',
    'vae_encoder',
    'vae_decoder',
  ];
  String model(String component) => p.join(directory, component, 'model.onnx');
  String get tokenizer => p.join(directory, 'tokenizer');

  bool get valid =>
      steps >= 1 &&
      steps <= 50 &&
      cfg.isFinite &&
      cfg >= 0 &&
      cfg <= 15 &&
      prompt.length <= 16384 &&
      negative.length <= 16384;

  static Future<bool> hasModels(String directory) async {
    if (!p.isAbsolute(directory) ||
        directory.replaceAll('\\', '/').startsWith('//') ||
        directory.contains('\x00')) {
      return false;
    }
    for (final name in [
      for (final component in _components) p.join(component, 'model.onnx'),
      p.join('tokenizer', 'vocab.json'),
      p.join('tokenizer', 'merges.txt'),
    ]) {
      final file = File(p.join(directory, name));
      if (!await file.exists()) return false;
      final size = await file.length();
      if (size <= 0 || (!name.endsWith('.onnx') && size > 16 * 1024 * 1024)) {
        return false;
      }
    }
    return true;
  }
}
