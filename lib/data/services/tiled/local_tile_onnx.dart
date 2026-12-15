import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;
import 'package:onnxruntime_v2/onnxruntime_v2.dart';
// ignore: implementation_imports
import 'package:onnxruntime_v2/src/bindings/onnxruntime_bindings_generated.dart'
    as bg;

import '../onnx_session_input_spec.dart';

typedef _Session = Pointer<bg.OrtSession>;
typedef _Options = Pointer<bg.OrtSessionOptions>;
typedef _Value = Pointer<bg.OrtValue>;
typedef _Shape = Pointer<bg.OrtTensorTypeAndShapeInfo>;
typedef _Name = Pointer<Char>;

/// 单个后台 isolate 内复用的同步 CPU 推理会话。分块、边界和 alpha 由调用方处理。
final class LocalTileOnnx {
  LocalTileOnnx._(this._resources, OrtSession session, this.edge)
    : _session = Pointer.fromAddress(session.address) {
    _inputName = _name(session.inputNames.single);
    _outputName = _name(session.outputNames.single);
    _input = _resources<_Value>();
    final shape = _resources<Int64>(4);
    shape.asTypedList(4).setAll(0, [1, 3, edge, edge]);
    OrtStatus.checkOrtStatus(
      _api.CreateTensorAsOrtValue.asFunction<
        bg.OrtStatusPtr Function(
          Pointer<bg.OrtAllocator>,
          Pointer<Int64>,
          int,
          int,
          Pointer<_Value>,
        )
      >()(
        OrtAllocator.instance.ptr,
        shape,
        4,
        ONNXTensorElementDataType.float.value,
        _input,
      ),
    );
    _resources.using(
      _input.value,
      _api.ReleaseValue.asFunction<void Function(_Value)>(),
    );
    _planes = floatData(_resources, _input.value, 3 * edge * edge);
  }

  final int edge;
  final Arena _resources;
  final _Session _session;
  late final Pointer<_Name> _inputName;
  late final Pointer<_Name> _outputName;
  late final Pointer<_Value> _input;
  late final Float32List _planes;
  int? _outputEdge;
  bool _closed = false;

  static bg.OrtApi get _api => OrtEnv.instance.ortApiPtr.ref;

  static LocalTileOnnx open(String path) {
    if (path.trim().isEmpty || path.contains('\u0000')) {
      throw const FormatException('Invalid ONNX model path');
    }
    final resources = Arena();
    try {
      // This dedicated worker owns its ORT environment. Release the session
      // and tensors first, then the per-isolate environment on every exit.
      final env = OrtEnv.instance;
      resources.onReleaseAll(env.release);
      final session = openSession(path, resources);
      if (session.inputCount != 1 || session.outputCount != 1) {
        throw const FormatException('Expected one ONNX image input and output');
      }
      final spec = OnnxSessionInputSpec.read(session, 0);
      final dims = spec.dimensions;
      if (dims.length != 4 ||
          (dims[0] != 1 && dims[0] != -1) ||
          (dims[1] != 3 && dims[1] != -1)) {
        throw const FormatException('Expected a single RGB NCHW input');
      }
      final height = dims[2];
      final width = dims[3];
      final edge = height != -1 ? height : (width != -1 ? width : 128);
      if (edge < 64 || edge > 384 || (width != -1 && width != edge)) {
        throw const FormatException(
          'Expected a square ONNX tile of 64–384 pixels',
        );
      }
      return LocalTileOnnx._(resources, session, edge);
    } catch (error) {
      resources.releaseAll();
      if (error is FormatException || error is StateError) rethrow;
      throw StateError('Failed to open ONNX super-resolution model: $error');
    }
  }

  // 与项目 SAM 后端一致，Windows 传 UTF-16 路径。直接从文件创建会话，避免
  // fromBuffer 在加载失败时遗留整份模型的原生副本，也支持外部权重文件。
  static OrtSession openSession(
    String path,
    Arena resources, {
    bool large = false,
  }) => using((arena) {
    final api = _api;
    final options = arena<_Options>();
    OrtStatus.checkOrtStatus(
      api.CreateSessionOptions.asFunction<
        bg.OrtStatusPtr Function(Pointer<_Options>)
      >()(options),
    );
    final opts = arena.using(
      options.value,
      api.ReleaseSessionOptions.asFunction<void Function(_Options)>(),
    );
    OrtStatus.checkOrtStatus(
      api.SetInterOpNumThreads.asFunction<
        bg.OrtStatusPtr Function(_Options, int)
      >()(opts, 1),
    );
    OrtStatus.checkOrtStatus(
      api.SetIntraOpNumThreads.asFunction<
        bg.OrtStatusPtr Function(_Options, int)
      >()(opts, 2),
    );
    OrtStatus.checkOrtStatus(
      api.SetSessionGraphOptimizationLevel.asFunction<
        bg.OrtStatusPtr Function(_Options, int)
      >()(
        opts,
        (large
                ? GraphOptimizationLevel.ortEnableBasic
                : GraphOptimizationLevel.ortEnableAll)
            .value,
      ),
    );
    if (large) {
      OrtStatus.checkOrtStatus(
        api.DisableCpuMemArena.asFunction<bg.OrtStatusPtr Function(_Options)>()(
          opts,
        ),
      );
      OrtStatus.checkOrtStatus(
        api.DisableMemPattern.asFunction<bg.OrtStatusPtr Function(_Options)>()(
          opts,
        ),
      );
    }
    final file = File(path).absolute.path;
    final nativePath = Platform.isWindows
        ? file.toNativeUtf16(allocator: arena).cast<Char>()
        : file.toNativeUtf8(allocator: arena).cast<Char>();
    final result = arena<_Session>();
    OrtStatus.checkOrtStatus(
      api.CreateSession.asFunction<
        bg.OrtStatusPtr Function(
          Pointer<bg.OrtEnv>,
          _Name,
          _Options,
          Pointer<_Session>,
        )
      >()(OrtEnv.instance.ptr, nativePath, opts, result),
    );
    // 从不使用 runAsync，无附属 isolate。先登记同步释放，再读取图元数据。
    resources.using(
      result.value,
      api.ReleaseSession.asFunction<void Function(_Session)>(),
    );
    return OrtSession.fromAddress(result.value.address);
  });

  Pointer<_Name> _name(String value) {
    final name = _resources<_Name>();
    name.value = value.toNativeUtf8(allocator: _resources).cast<Char>();
    return name;
  }

  img.Image predict(img.Image input) {
    if (_closed) throw StateError('ONNX tile session is closed');
    if (input.width != edge ||
        input.height != edge ||
        input.hasPalette ||
        input.numChannels != 4 ||
        input.format != img.Format.uint8) {
      throw FormatException('Expected a $edge × $edge RGBA8 tile');
    }
    final rgba = input.toUint8List();
    final pixels = edge * edge;
    for (var i = 0; i < pixels; i++) {
      _planes[i] = rgba[4 * i] / 255;
      _planes[i + pixels] = rgba[4 * i + 1] / 255;
      _planes[i + 2 * pixels] = rgba[4 * i + 2] / 255;
    }
    try {
      return using(_run);
    } on FormatException {
      rethrow;
    } on Exception catch (error) {
      throw StateError('ONNX FP32 tile inference failed: $error');
    }
  }

  // 同步 Run 使用默认运行参数。避免每块重复分配名称和将浮点输出装箱成四层 List。
  img.Image _run(Arena arena) {
    final api = _api;
    final output = arena<_Value>();
    arena.onReleaseAll(() {
      if (output.value != nullptr) {
        api.ReleaseValue.asFunction<void Function(_Value)>()(output.value);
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
      >()(_session, nullptr, _inputName, _input, 1, _outputName, 1, output),
    );
    if (output.value == nullptr) throw StateError('Missing ONNX output');
    final side = _readOutputEdge(arena, output.value);
    final pixels = side * side;
    final planes = floatData(arena, output.value, pixels * 3);
    final image = img.Image(width: side, height: side, numChannels: 3);
    final rgb = image.toUint8List();
    for (var i = 0; i < pixels; i++) {
      rgb[3 * i] = _byte(planes[i]);
      rgb[3 * i + 1] = _byte(planes[i + pixels]);
      rgb[3 * i + 2] = _byte(planes[i + 2 * pixels]);
    }
    _outputEdge = side;
    return image;
  }

  static Int64List outputShape(
    Arena arena,
    Pointer<bg.OrtValue> output,
    int expectedRank,
  ) {
    final api = _api;
    final tensor = arena<Int>();
    OrtStatus.checkOrtStatus(
      api.IsTensor.asFunction<bg.OrtStatusPtr Function(_Value, Pointer<Int>)>()(
        output,
        tensor,
      ),
    );
    if (tensor.value != 1) {
      throw const FormatException('Expected an ONNX tensor');
    }
    final info = arena<_Shape>();
    OrtStatus.checkOrtStatus(
      api.GetTensorTypeAndShape.asFunction<
        bg.OrtStatusPtr Function(_Value, Pointer<_Shape>)
      >()(output, info),
    );
    final shape = arena.using(
      info.value,
      api.ReleaseTensorTypeAndShapeInfo.asFunction<void Function(_Shape)>(),
    );
    final type = arena<Int32>();
    final rank = arena<Size>();
    OrtStatus.checkOrtStatus(
      api.GetTensorElementType.asFunction<
        bg.OrtStatusPtr Function(_Shape, Pointer<Int32>)
      >()(shape, type),
    );
    OrtStatus.checkOrtStatus(
      api.GetDimensionsCount.asFunction<
        bg.OrtStatusPtr Function(_Shape, Pointer<Size>)
      >()(shape, rank),
    );
    if (type.value != ONNXTensorElementDataType.float.value ||
        rank.value != expectedRank) {
      throw const FormatException(
        'Expected an FP32 tensor of the requested rank',
      );
    }
    final dims = arena<Int64>(expectedRank);
    OrtStatus.checkOrtStatus(
      api.GetDimensions.asFunction<
        bg.OrtStatusPtr Function(_Shape, Pointer<Int64>, int)
      >()(shape, dims, expectedRank),
    );
    return dims.asTypedList(expectedRank);
  }

  int _readOutputEdge(Arena arena, _Value output) {
    final dims = outputShape(arena, output, 4);
    final side = dims[2];
    if (dims[0] != 1 ||
        dims[1] != 3 ||
        dims[3] != side ||
        side < edge ||
        side > edge * 6 ||
        side % edge != 0 ||
        (_outputEdge != null && side != _outputEdge)) {
      throw const FormatException(
        'Expected square RGB output at a constant integer scale of 1–6',
      );
    }
    return side;
  }

  // 只借用 ORT 持有的内存；所有输出在本次 Run 的 arena 释放前复制到独立 RGB 图。
  static Float32List floatData(
    Arena arena,
    Pointer<bg.OrtValue> tensor,
    int length,
  ) {
    final data = arena<Pointer<Void>>();
    OrtStatus.checkOrtStatus(
      _api.GetTensorMutableData.asFunction<
        bg.OrtStatusPtr Function(_Value, Pointer<Pointer<Void>>)
      >()(tensor, data),
    );
    if (data.value == nullptr) throw StateError('Missing ONNX tensor data');
    return data.value.cast<Float>().asTypedList(length);
  }

  static int _byte(double value) {
    if (!value.isFinite) throw const FormatException('Non-finite ONNX pixel');
    if (value <= 0) return 0;
    if (value >= 1) return 255;
    return (value * 255).round();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _resources.releaseAll();
  }
}
