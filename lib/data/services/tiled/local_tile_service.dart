import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../core/database/database_manager.dart';
import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/lfn/tile_layout_v2.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/decoded_image_size.dart';
import '../../../core/utils/exif_orientation.dart';
import '../../../core/utils/isolate_pool.dart';
import 'local_png_writer.dart';
import 'local_redraw_options.dart';
import 'local_tile_diffusion.dart';
import 'local_tile_onnx.dart';
import 'local_tile_renderer.dart';

final class LocalTileException implements Exception {
  const LocalTileException(this.code);
  final String code;
  @override
  String toString() => code;
}

bool _localPath(String path) =>
    p.isAbsolute(path) &&
    !path.replaceAll('\\', '/').startsWith('//') &&
    !path.contains('\x00');

/// The bytes inspected for the preview and approved by the user are the only
/// bytes the worker can decode. Never reopen a mutable source path on start.
final class LocalTileSource {
  const LocalTileSource._(
    this.previewBytes,
    this.size,
    this.digest,
    this._carrier,
  );

  // Raw payload in the approved snapshot, never proof of the rendered pixels.
  final Uint8List? _carrier;

  static const maxBytes = 128 * 1024 * 1024;
  static const _maxPixels = 32 * 1024 * 1024;
  final Uint8List previewBytes;
  final (int, int) size;
  final String digest;

  TileLayoutV2 plan(int scale, {bool redraw = false}) => redraw
      ? TileLayoutV2.redraw(size.$1, size.$2, scale)
      : TileLayoutV2(size.$1, size.$2, scale);

  static Future<LocalTileSource> fromBytes(Uint8List input) {
    _checkLength(input.length);
    return ComputeGate().runCompute(
      _inspect,
      Uint8List.fromList(input),
      debugLabel: 'tile-source',
    );
  }

  static Future<LocalTileSource> fromFile(File file) =>
      ComputeGate().runCompute(_readFile, file.path, debugLabel: 'tile-file');

  static void _checkLength(int length) {
    if (length < 1) throw const LocalTileException('tiled_source');
    if (length > maxBytes) throw const LocalTileException('tiled_size');
  }

  static LocalTileSource _readFile(String path) {
    if (!_localPath(path)) throw const LocalTileException('tiled_source');
    try {
      final handle = File(path).openSync();
      try {
        final length = handle.lengthSync();
        _checkLength(length);
        final data = handle.readSync(length);
        if (data.length != length || handle.lengthSync() != length) {
          throw const LocalTileException('tiled_source');
        }
        return _inspect(data);
      } finally {
        handle.closeSync();
      }
    } on FileSystemException {
      throw const LocalTileException('tiled_source');
    }
  }

  static LocalTileSource _inspect(Uint8List bytes) {
    Uint8List? carrier;
    final container = LfnImageContainer.inspect(
      bytes,
      onCarrier: (start, end) {
        carrier = Uint8List.sublistView(bytes, start, end).asUnmodifiableView();
      },
    );
    if (container == LfnImageContainer.suspect) {
      throw const LocalTileException('tiled_protected');
    }
    final size = DecodedImageSize.readHeader(bytes);
    if (container == LfnImageContainer.unknown || size == null) {
      throw const LocalTileException('tiled_source');
    }
    // Bound decoded source memory before starting any full-resolution codec.
    // The much larger destination is written in strips, not held as an Image.
    if (size.$1 > 16384 || size.$2 > 16384 || size.$1 > _maxPixels ~/ size.$2) {
      throw const LocalTileException('tiled_size');
    }
    try {
      final info = img.findDecoderForData(bytes)?.startDecode(bytes);
      if (info == null ||
          info.numFrames > 1 ||
          info.width * info.height != size.$1 * size.$2) {
        throw const LocalTileException('tiled_source');
      }
    } on Object {
      throw const LocalTileException('tiled_source');
    }
    return LocalTileSource._(
      bytes.asUnmodifiableView(),
      size,
      sha256.convert(bytes).toString(),
      carrier,
    );
  }
}

typedef _RenderRequest = ({
  LocalTileSource source,
  TileLayoutV2 layout,
  double strength,
  String? modelPath,
  LocalRedrawOptions? redraw,
  String output,
  SendPort events,
});

/// The page and chat share a single local compute slot. The host owns the
/// final rename, so cancellation before commit never exposes a partial PNG.
abstract final class LocalTileService {
  static bool _busy = false;

  static Future<String> run({
    required LocalTileSource source,
    required int scale,
    required double strength,
    required String root,
    required bool Function() cancelled,
    required void Function(int completed, int total) onProgress,
    String? modelPath,
    LocalRedrawOptions? redraw,
  }) async {
    if (_busy) throw const LocalTileException('tiled_busy');
    if (!strength.isFinite ||
        strength < 0 ||
        strength > 1 ||
        scale < 2 ||
        scale > 6) {
      throw const LocalTileException('tiled_parameters');
    }
    if (!_localPath(root)) throw const LocalTileException('tiled_save');
    if (modelPath != null &&
        (!_localPath(modelPath) ||
            p.extension(modelPath).toLowerCase() != '.onnx')) {
      throw const LocalTileException('tiled_model');
    }
    if (redraw != null &&
        (modelPath != null ||
            !_localPath(redraw.directory) ||
            !redraw.valid ||
            strength == 0)) {
      throw const LocalTileException('tiled_redraw');
    }
    final layout = source.plan(scale, redraw: redraw != null);
    final id = const Uuid().v4();
    final directory = Directory(p.join(root, 'Upscale'));
    final part = File(p.join(directory.path, '.$id.part'));
    final path = p.join(directory.path, 'local_${scale}x_$id.png');
    var ownsPart = false;
    _busy = true;
    try {
      if (cancelled()) throw const LocalTileException('tiled_cancelled');
      await directory.create(recursive: true);
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const LocalTileException('tiled_save');
      }
      if (cancelled()) throw const LocalTileException('tiled_cancelled');
      await part.create(exclusive: true);
      ownsPart = true;
      onProgress(0, layout.count);
      await _render(
        source,
        layout,
        strength,
        modelPath,
        redraw,
        part.path,
        cancelled,
        onProgress,
      );
      if (cancelled()) throw const LocalTileException('tiled_cancelled');
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const LocalTileException('tiled_save');
      }
      part.renameSync(path);
      ownsPart = false;
      await _index(path, layout);
      return path;
    } on FileSystemException {
      throw const LocalTileException('tiled_save');
    } finally {
      try {
        if (ownsPart && await part.exists()) await part.delete();
      } finally {
        _busy = false;
      }
    }
  }

  static Future<void> _render(
    LocalTileSource source,
    TileLayoutV2 layout,
    double strength,
    String? modelPath,
    LocalRedrawOptions? redraw,
    String output,
    bool Function() cancelled,
    void Function(int, int) onProgress,
  ) async {
    final events = ReceivePort();
    SendPort? control;
    var sentCancel = false;
    void checkCancel() {
      if (!sentCancel && control != null && cancelled()) {
        sentCancel = true;
        control!.send(true);
      }
    }

    var completed = 0;
    events.listen((event) {
      if (event is SendPort) {
        control = event;
        checkCancel();
      } else if (event is int && !cancelled() && event > completed) {
        completed = event;
        onProgress(event, layout.count);
      }
    });
    final timer = Timer.periodic(
      const Duration(milliseconds: 80),
      (_) => checkCancel(),
    );
    try {
      await ComputeGate().runCompute(_worker, (
        source: source,
        layout: layout,
        strength: strength,
        modelPath: modelPath,
        redraw: redraw,
        output: output,
        events: events.sendPort,
      ), debugLabel: 'local-tiled-upscale');
      if (completed < layout.count && !cancelled()) {
        onProgress(layout.count, layout.count);
      }
    } finally {
      timer.cancel();
      events.close();
    }
  }

  static Future<void> _index(String path, TileLayoutV2 layout) async {
    try {
      final ds = (await DatabaseManager.initialize()).galleryDataSource;
      if (ds == null) return;
      final stat = await File(path).stat();
      await ds.upsertImage(
        filePath: path,
        fileName: p.basename(path),
        fileSize: stat.size,
        createdAt: stat.modified,
        modifiedAt: stat.modified,
        width: layout.outputWidth,
        height: layout.outputHeight,
        aspectRatio: layout.outputWidth / layout.outputHeight,
      );
    } on Object catch (e) {
      // The PNG is already committed. A gallery rescan can index it later.
      AppLogger.w(
        'Local PNG saved; gallery index pending (${e.runtimeType})',
        'TiledUpscale',
      );
    }
  }
}

img.Image _decode(LocalTileSource source) {
  try {
    final image = ExifOrientation.decodeUpright(source.previewBytes);
    if (image == null ||
        image.numFrames != 1 ||
        (image.width, image.height) != source.size) {
      throw const LocalTileException('tiled_source');
    }
    if (!image.hasPalette &&
        image.format == img.Format.uint8 &&
        image.numChannels == 4) {
      return image;
    }
    return image.convert(format: img.Format.uint8, numChannels: 4);
  } on Object {
    throw const LocalTileException('tiled_source');
  }
}

Future<void> _worker(_RenderRequest request) async {
  final commands = ReceivePort();
  var cancelled = false;
  commands.listen((_) => cancelled = true);
  request.events.send(commands.sendPort);
  final slice = Stopwatch()..start();
  Future<void> checkpoint() async {
    if (slice.elapsedMilliseconds >= 32) {
      await Future<void>.delayed(Duration.zero);
      slice.reset();
    }
    if (cancelled) throw const LocalTileException('tiled_cancelled');
  }

  LocalTileOnnx? model;
  LocalTileDiffusion? diffusion;
  LocalPngWriter? writer;
  try {
    final image = _decode(request.source);
    await checkpoint();
    if (request.modelPath case final path? when request.strength > 0) {
      try {
        model = LocalTileOnnx.open(path);
      } on Object {
        throw const LocalTileException('tiled_model');
      }
    }
    if (request.redraw case final options?) {
      try {
        diffusion = await LocalTileDiffusion.open(options, checkpoint);
      } on LocalTileException {
        rethrow;
      } on Object {
        throw const LocalTileException('tiled_redraw');
      }
    }
    final layout = request.layout;
    writer = LocalPngWriter(
      File(request.output),
      layout.outputWidth,
      layout.outputHeight,
      carrier: request.source._carrier,
    );
    await renderLocalTiles(
      image: image,
      layout: layout,
      strength: request.strength,
      model: model,
      redraw: diffusion,
      scratch: File('${request.output}.tiles.part'),
      writeRow: writer.writeRow,
      onTile: request.events.send,
      checkpoint: checkpoint,
    );
    await checkpoint();
    writer.finish();
  } on LocalTileException {
    rethrow;
  } on FileSystemException {
    throw const LocalTileException('tiled_save');
  } on Object {
    if (diffusion != null) throw const LocalTileException('tiled_redraw');
    throw LocalTileException(model == null ? 'tiled_failed' : 'tiled_model');
  } finally {
    commands.close();
    try {
      writer?.abort();
    } finally {
      diffusion?.close();
      await model?.close();
    }
  }
}
