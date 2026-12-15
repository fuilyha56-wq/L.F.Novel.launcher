import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

import 'local_clip_tokenizer.dart';
import 'local_onnx_graph.dart';
import 'local_redraw_options.dart';
import 'local_tile_sampler.dart';

/// CPU-only SD 1.5 img2img. No model discovery, downloading or RPC. One
/// instance owns the complete job in its worker isolate, not the UI isolate.
final class LocalTileDiffusion {
  LocalTileDiffusion._(this.options, this._arena);

  final LocalRedrawOptions options;
  final Arena _arena;
  static const _rgb = [1, 3, 512, 512];
  static const _latent = [1, 4, 64, 64];
  static const _embedding = [1, 77, 768];
  static const _factor = .18215;
  late final LocalOnnxGraph _encoder, _unet, _decoder;
  late final Float32List _positive, _negative;

  static Future<LocalTileDiffusion> open(
    LocalRedrawOptions options,
    Future<void> Function() checkpoint,
  ) async {
    if (!options.valid ||
        !await LocalRedrawOptions.hasModels(options.directory)) {
      throw const FormatException(
        'Invalid local SD 1.5 directory or parameters',
      );
    }
    final resources = Arena();
    try {
      resources.onReleaseAll(OrtEnv.instance.release);
      final instance = LocalTileDiffusion._(options, resources);
      await checkpoint();
      // CLIP is only used twice. Free it before loading the much larger UNet.
      await instance._encodePrompts(checkpoint);
      await checkpoint();
      instance._encoder = LocalOnnxGraph(
        resources,
        options.model('vae_encoder'),
        inputs: const {'sample': _rgb},
        output: _latent,
        preferredOutput: 'latent_sample',
      );
      await checkpoint();
      instance._unet = LocalOnnxGraph(
        resources,
        options.model('unet'),
        inputs: const {
          'sample': _latent,
          'timestep': [1],
          'encoder_hidden_states': _embedding,
        },
        output: _latent,
        preferredOutput: 'out_sample',
      );
      await checkpoint();
      instance._decoder = LocalOnnxGraph(
        resources,
        options.model('vae_decoder'),
        inputs: const {'latent_sample': _latent},
        output: _rgb,
        preferredOutput: 'sample',
      );
      return instance;
    } catch (_) {
      resources.releaseAll();
      rethrow;
    }
  }

  Future<void> _encodePrompts(Future<void> Function() checkpoint) async {
    final tokenizer = LocalClipTokenizer.open(options.tokenizer);
    final arena = Arena();
    try {
      final encoder = LocalOnnxGraph(
        arena,
        options.model('text_encoder'),
        inputs: const {
          'input_ids': [1, 77],
        },
        output: _embedding,
        preferredOutput: 'last_hidden_state',
      );
      await checkpoint();
      encoder.setTokens(tokenizer.encode(options.prompt));
      _positive = encoder.run();
      await checkpoint();
      encoder.setTokens(tokenizer.encode(options.negative));
      _negative = encoder.run();
    } finally {
      arena.releaseAll();
    }
  }

  Float32List _predict(Float32List sample, int timestep, bool positive) {
    _unet.setFloats('sample', sample);
    _unet.setTimestep(timestep);
    _unet.setFloats('encoder_hidden_states', positive ? _positive : _negative);
    return _unet.run();
  }

  Future<Uint8List> redraw(
    Float32List image,
    int left,
    int top,
    double strength,
    Future<void> Function() checkpoint,
  ) async {
    _encoder.setFloats('sample', image);
    final latent = _encoder.run(allowMoments: true);
    for (var i = 0; i < latent.length; i++) {
      latent[i] *= _factor;
    }
    final result = await sampleLocalTile(
      latent: latent,
      originX: left ~/ 8,
      originY: top ~/ 8,
      steps: options.steps,
      strength: strength,
      cfg: options.cfg,
      seed: options.seed,
      predict: _predict,
      checkpoint: checkpoint,
    );
    for (var i = 0; i < result.length; i++) {
      result[i] /= _factor;
    }
    _decoder.setFloats('latent_sample', result);
    final rgb = _decoder.run();
    const area = 512 * 512;
    final out = Uint8List(area * 3);
    for (var i = 0; i < area; i++) {
      for (var c = 0; c < 3; c++) {
        out[i * 3 + c] = ((rgb[i + c * area] + 1) * 127.5).round().clamp(
          0,
          255,
        );
      }
    }
    return out;
  }

  void close() => _arena.releaseAll();
}
