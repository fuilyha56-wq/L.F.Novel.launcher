import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:onnxruntime_v2/onnxruntime_v2.dart';
// ignore: implementation_imports
import 'package:onnxruntime_v2/src/bindings/onnxruntime_bindings_generated.dart'
    as bg;

import '../onnx_session_input_spec.dart';
import 'local_tile_onnx.dart';

typedef _Value = Pointer<bg.OrtValue>;
typedef _Name = Pointer<Char>;
typedef _Shape = Pointer<bg.OrtTensorTypeAndShapeInfo>;
typedef _Type = Pointer<bg.OrtTypeInfo>;
typedef _Session = Pointer<bg.OrtSession>;

/// One fixed-shape inference graph. Its inputs and names are allocated once in
/// the caller's arena. Only the chosen output is requested from the runtime.
final class LocalOnnxGraph {
  LocalOnnxGraph(
    Arena arena,
    String path, {
    required Map<String, List<int>> inputs,
    required List<int> output,
    String? preferredOutput,
  }) : _outputShape = output {
    final session = LocalTileOnnx.openSession(path, arena, large: true);
    _session = Pointer.fromAddress(session.address);
    if (session.inputCount != inputs.length || session.outputCount == 0) {
      throw const FormatException('Incompatible SD 1.5 graph');
    }
    _names = arena<_Name>(inputs.length);
    _values = arena<_Value>(inputs.length);
    _outputName = arena<_Name>();
    final target =
        preferredOutput != null && session.outputNames.contains(preferredOutput)
        ? preferredOutput
        : session.outputNames.first;
    _outputName.value = target.toNativeUtf8(allocator: arena).cast();
    for (var i = 0; i < session.inputCount; i++) {
      final name = session.inputNames[i];
      final key = inputs.length == 1 ? inputs.keys.single : name;
      final expected = inputs[key];
      if (expected == null) throw const FormatException('Unknown ONNX input');
      final actual = OnnxSessionInputSpec.read(session, i).dimensions;
      final dims = key == 'timestep' && actual.isEmpty
          ? const <int>[]
          : expected;
      if (actual.length != dims.length) {
        throw const FormatException('Wrong input rank');
      }
      for (var j = 0; j < dims.length; j++) {
        if (actual[j] != -1 && actual[j] != dims[j]) {
          throw const FormatException('Wrong input dimensions');
        }
      }
      _names[i] = name.toNativeUtf8(allocator: arena).cast();
      _buffers[key] = _allocate(arena, i, key, dims);
    }
  }

  static bg.OrtApi get _api => OrtEnv.instance.ortApiPtr.ref;
  late final _Session _session;
  late final Pointer<_Name> _names, _outputName;
  late final Pointer<_Value> _values;
  final List<int> _outputShape;
  final _buffers = <String, TypedData>{};

  int _type(int index) => using((a) {
    final api = _api;
    final info = a<_Type>();
    OrtStatus.checkOrtStatus(
      api.SessionGetInputTypeInfo.asFunction<
        bg.OrtStatusPtr Function(_Session, int, Pointer<_Type>)
      >()(_session, index, info),
    );
    final type = a.using(
      info.value,
      api.ReleaseTypeInfo.asFunction<void Function(_Type)>(),
    );
    final shape = a<_Shape>();
    OrtStatus.checkOrtStatus(
      api.CastTypeInfoToTensorInfo.asFunction<
        bg.OrtStatusPtr Function(_Type, Pointer<_Shape>)
      >()(type, shape),
    );
    if (shape.value == nullptr) {
      throw const FormatException('Expected tensor input');
    }
    final element = a<Int32>();
    OrtStatus.checkOrtStatus(
      api.GetTensorElementType.asFunction<
        bg.OrtStatusPtr Function(_Shape, Pointer<Int32>)
      >()(shape.value, element),
    );
    return element.value;
  });

  TypedData _allocate(Arena arena, int index, String key, List<int> dims) {
    final type = _type(index);
    final integer =
        type == ONNXTensorElementDataType.int32.value ||
        type == ONNXTensorElementDataType.int64.value;
    final valid = switch (key) {
      'input_ids' => integer,
      'timestep' =>
        integer ||
            type == ONNXTensorElementDataType.float.value ||
            type == ONNXTensorElementDataType.double.value,
      _ => type == ONNXTensorElementDataType.float.value,
    };
    if (!valid) throw const FormatException('Expected FP32 SD 1.5 inputs');
    final count = dims.fold<int>(1, (n, d) => n * d);
    final shape = arena<Int64>(dims.isEmpty ? 1 : dims.length);
    for (var i = 0; i < dims.length; i++) {
      shape[i] = dims[i];
    }
    final ptr = arena<_Value>();
    OrtStatus.checkOrtStatus(
      _api.CreateTensorAsOrtValue.asFunction<
        bg.OrtStatusPtr Function(
          Pointer<bg.OrtAllocator>,
          Pointer<Int64>,
          int,
          int,
          Pointer<_Value>,
        )
      >()(OrtAllocator.instance.ptr, shape, dims.length, type, ptr),
    );
    _values[index] = arena.using(
      ptr.value,
      _api.ReleaseValue.asFunction<void Function(_Value)>(),
    );
    final data = arena<Pointer<Void>>();
    OrtStatus.checkOrtStatus(
      _api.GetTensorMutableData.asFunction<
        bg.OrtStatusPtr Function(_Value, Pointer<Pointer<Void>>)
      >()(ptr.value, data),
    );
    if (data.value == nullptr) throw StateError('Missing input storage');
    if (type == ONNXTensorElementDataType.int32.value) {
      return data.value.cast<Int32>().asTypedList(count);
    }
    if (type == ONNXTensorElementDataType.int64.value) {
      return data.value.cast<Int64>().asTypedList(count);
    }
    if (type == ONNXTensorElementDataType.double.value) {
      return data.value.cast<Double>().asTypedList(count);
    }
    return data.value.cast<Float>().asTypedList(count);
  }

  void setFloats(String key, Float32List data) {
    final buffer = _buffers[key] as Float32List;
    if (data.length != buffer.length) {
      throw const FormatException('Wrong float input length');
    }
    buffer.setAll(0, data);
  }

  void setTokens(Int32List ids) {
    final buffer = _buffers['input_ids'] as List<int>;
    if (ids.length != buffer.length) {
      throw const FormatException('Wrong token count');
    }
    buffer.setAll(0, ids);
  }

  void setTimestep(int value) {
    final buffer = _buffers['timestep'];
    if (buffer is Int64List) {
      buffer[0] = value;
    } else if (buffer is Int32List) {
      buffer[0] = value;
    } else {
      (buffer as List<double>)[0] = value.toDouble();
    }
  }

  Float32List run({bool allowMoments = false}) => using((a) {
    final api = _api;
    final result = a<_Value>();
    a.onReleaseAll(() {
      if (result.value != nullptr) {
        api.ReleaseValue.asFunction<void Function(_Value)>()(result.value);
      }
    });
    OrtStatus.checkOrtStatus(
      api.Run.asFunction<
        bg.OrtStatusPtr Function(
          _Session,
          Pointer<bg.OrtRunOptions>,
          Pointer<_Name>,
          Pointer<_Value>,
          int,
          Pointer<_Name>,
          int,
          Pointer<_Value>,
        )
      >()(
        _session,
        nullptr,
        _names,
        _values,
        _buffers.length,
        _outputName,
        1,
        result,
      ),
    );
    if (result.value == nullptr) throw StateError('Missing SD 1.5 output');
    final dims = LocalTileOnnx.outputShape(
      a,
      result.value,
      _outputShape.length,
    );
    var length = 1;
    for (var i = 0; i < dims.length; i++) {
      // Some VAE exports emit mean and log variance; use the mean, not a
      // second unseeded sample, so neighbouring tiles share their input.
      final moments =
          allowMoments && i == 1 && dims[i] == 8 && _outputShape[i] == 4;
      if (!moments && dims[i] != _outputShape[i]) {
        throw const FormatException('Wrong SD 1.5 output dimensions');
      }
      length *= _outputShape[i];
    }
    final values = LocalTileOnnx.floatData(a, result.value, length);
    if (values.any((x) => !x.isFinite)) {
      throw const FormatException('Non-finite model output');
    }
    return Float32List.fromList(values);
  });
}
