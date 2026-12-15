import 'dart:math' as math;
import 'dart:typed_data';

const _side = 64;
const _plane = _side * _side;
const _length = 4 * _plane;
const _mask32 = 0xffffffff;

/// SD1.5 epsilon DDIM (eta=0, no clipping) on an already scaled NCHW latent.
/// Input/output retain the VAE's 0.18215 scale; [latent] is never modified.
Future<Float32List> sampleLocalTile({
  required Float32List latent,
  required int originX,
  required int originY,
  required int steps,
  required double strength,
  required double cfg,
  required int seed,
  required Float32List Function(Float32List sample, int timestep, bool positive)
  predict,
  required Future<void> Function() checkpoint,
}) async {
  if (latent.length != _length) {
    throw ArgumentError.value(
      latent.length,
      'latent.length',
      'Expected $_length',
    );
  }
  if (steps < 1 || steps > 50) {
    throw RangeError.range(steps, 1, 50, 'steps');
  }
  if (!strength.isFinite || strength < 0 || strength > 1) {
    throw RangeError.value(strength, 'strength', 'Expected 0..1');
  }
  if (!cfg.isFinite || cfg < 0 || cfg > 15) {
    throw RangeError.value(cfg, 'cfg', 'Expected 0..15');
  }
  if (strength == 0) return latent;

  await checkpoint();
  final alphas = Float64List(1000);
  final betaStart = math.sqrt(0.00085);
  final betaEnd = math.sqrt(0.012);
  var product = 1.0;
  for (var i = 0; i < alphas.length; i++) {
    final rootBeta = betaStart + (betaEnd - betaStart) * i / 999;
    alphas[i] = product *= 1 - rootBeta * rootBeta;
  }

  // Leading spacing with steps_offset=1; positive strength always runs a step.
  final stride = 1000 ~/ steps;
  final count = math.max(1, (steps * strength).floor());
  var timestep = (count - 1) * stride + 1;
  final signal = math.sqrt(alphas[timestep]);
  final noise = math.sqrt(1 - alphas[timestep]);
  final sample = Float32List(_length);
  final seedHash = _fold(seed);
  for (var channel = 0; channel < 4; channel++) {
    await checkpoint();
    final channelHash = _mix(seedHash ^ ((channel + 1) * 0x9e3779b9));
    for (var y = 0; y < _side; y++) {
      final rowHash = _mix(channelHash ^ _fold(originY + y));
      for (var x = 0; x < _side; x++) {
        final index = channel * _plane + y * _side + x;
        final key = _mix(rowHash ^ _fold(originX + x));
        sample[index] = signal * latent[index] + noise * _normal(key);
      }
    }
  }

  for (var step = 0; step < count; step++, timestep -= stride) {
    await checkpoint();
    final negative = predict(sample, timestep, false);
    _checkPrediction(negative);
    await checkpoint();
    final positive = predict(sample, timestep, true);
    _checkPrediction(positive);
    await checkpoint();

    final alpha = alphas[timestep];
    final previous = timestep - stride;
    // set_alpha_to_one=false: the final destination uses alpha_cumprod[0].
    final previousAlpha = alphas[previous < 0 ? 0 : previous];
    final inverseSignal = 1 / math.sqrt(alpha);
    final currentNoise = math.sqrt(1 - alpha);
    final previousSignal = math.sqrt(previousAlpha);
    final previousNoise = math.sqrt(1 - previousAlpha);
    for (var i = 0; i < _length; i++) {
      final epsilon = negative[i] + cfg * (positive[i] - negative[i]);
      final clean = (sample[i] - currentNoise * epsilon) * inverseSignal;
      sample[i] = previousSignal * clean + previousNoise * epsilon;
    }
  }
  await checkpoint();
  return sample;
}

void _checkPrediction(Float32List epsilon) {
  if (epsilon.length != _length) {
    throw ArgumentError.value(
      epsilon.length,
      'predict.length',
      'Expected $_length epsilon values',
    );
  }
}

// Fold both halves of signed Dart coordinates/seeds; tile-local indices never
// enter the noise key, so overlapping tiles share exactly the same noise.
int _fold(int value) => _mix((value & _mask32) ^ _mix((value >> 32) & _mask32));

int _mix(int value) {
  value &= _mask32;
  value = ((value ^ (value >>> 16)) * 0x7feb352d) & _mask32;
  value = ((value ^ (value >>> 15)) * 0x846ca68b) & _mask32;
  return (value ^ (value >>> 16)) & _mask32;
}

double _normal(int key) {
  // Open-interval uniforms avoid log(0); stateless Box-Muller is N(0, 1).
  final u = (_mix(key ^ 0xa511e9b3) + 0.5) / 4294967296.0;
  final v = (_mix(key ^ 0x63d83595) + 0.5) / 4294967296.0;
  return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v);
}
