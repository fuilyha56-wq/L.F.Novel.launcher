import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../data/models/mosaic/mosaic_settings.dart';
import '../../data/models/watermark/watermark_preset.dart';
import '../../data/models/watermark/watermark_settings.dart';
import '../lfn/lfn_image_carrier.dart';
import '../mosaic/mosaic_scene.dart';
import '../utils/decoded_image_size.dart';
import '../utils/image_file_signature.dart';
import '../utils/image_share_sanitizer.dart';
import '../watermark/watermark_scene.dart';
import '../watermark/watermark_source_analysis.dart';
import '../watermark/watermark_tone.dart';
import 'derivative_kind.dart';
import 'derivative_metadata_transfer.dart';
import 'derivative_render.dart';
import 'derivative_source_decoder.dart';

class DerivativeMosaicLayer {
  const DerivativeMosaicLayer({required this.settings, required this.regions});

  final MosaicSettings settings;
  final List<MosaicRegion> regions;
}

class DerivativeWatermarkLayer {
  const DerivativeWatermarkLayer({
    this.settings = const WatermarkSettings(),
    this.logoBytes,
    this.preset,
    this.assets = const {},
  });

  final WatermarkSettings settings;
  final Uint8List? logoBytes;
  final WatermarkPreset? preset;
  final Map<String, Uint8List> assets;

  WatermarkPreset resolvePreset() =>
      preset ?? WatermarkPreset.fromV1(settings, assetId: 'logo');

  Map<String, Uint8List> resolveAssets() => preset == null
      ? <String, Uint8List>{'logo': ?logoBytes}
      : assets;
}

class DerivativeRenderRequest {
  const DerivativeRenderRequest({
    required this.sourceBytes,
    required this.preserveMetadata,
    this.mosaic,
    this.watermark,
    this.sourceFileName = 'image.png',
    this.sourceKinds = const {},
    this.stripImage,
    this.signExport,
  });

  final Uint8List sourceBytes;
  final bool preserveMetadata;
  final DerivativeMosaicLayer? mosaic;
  final DerivativeWatermarkLayer? watermark;
  final String sourceFileName;

  /// 来源自身就是副本时已带的处理；文件名可能被改过，不能只靠后缀判断。
  final Set<DerivativeKind> sourceKinds;

  /// 登录 LFN 且不保留元数据时，通过服务端清理元数据并重新写入有效 LFN 签名。
  final Future<Uint8List> Function(Uint8List)? stripImage;

  /// 登录 LFN 且保留元数据时，在搬运元数据后由服务端无损重写有效 LFN 签名。
  final Future<Uint8List> Function(Uint8List)? signExport;
}

typedef DerivativeRenderOperation =
    Future<DerivativeRenderedCopy> Function(
      DerivativeRenderRequest request, {
      DerivativeRenderCancellationToken? cancellationToken,
    });

/// 打码与水印共用的原尺寸渲染：解码一次、按序叠加、编码一次。
class DerivativeCopyRenderer {
  const DerivativeCopyRenderer._();

  static Future<DerivativeRenderedCopy> render(
    DerivativeRenderRequest request, {
    DerivativeRenderCancellationToken? cancellationToken,
  }) async {
    final token = cancellationToken ?? DerivativeRenderCancellationToken();
    token.throwIfCancelled();
    _rejectEmptyLayers(request);
    try {
      final raster = await _rasterize(request, token);
      // 下一步要排 ComputeGate，已取消就不再占槽位
      token.throwIfCancelled();
      final Uint8List bytes;
      var metadataPreserved = false;
      if (request.preserveMetadata) {
        final sanitized =
            await ImageShareSanitizer.prepareForCopyOrDragInBackground(
              raster.png,
              fileName: 'derivative.png',
              stripMetadata: true,
            );
        token.throwIfCancelled();
        final transfer = await DerivativeMetadataTransfer.preserveInBackground(
          source: request.sourceBytes,
          targetPng: sanitized.bytes,
        );
        metadataPreserved = transfer.preserved;
        token.throwIfCancelled();
        if (request.signExport != null) {
          final signed = await request.signExport!(transfer.bytes);
          token.throwIfCancelled();
          if (detectImageExtensionFromHeader(signed) != '.png' ||
              DecodedImageSize.readHeader(signed) !=
                  (raster.width, raster.height)) {
            throw const DerivativeRenderException('Invalid signed PNG.');
          }
          bytes = signed;
        } else {
          bytes = transfer.bytes;
        }
      } else {
        final sanitized =
            await ImageShareSanitizer.prepareForCopyOrDragInBackground(
              request.stripImage != null
                  ? raster.png
                  : LfnImageCarrier.preserve(request.sourceBytes, raster.png),
              fileName: 'derivative.png',
              stripMetadata: true,
              stripImage: request.stripImage,
            );
        token.throwIfCancelled();
        if (sanitized.mimeType != 'image/png' ||
            DecodedImageSize.readHeader(sanitized.bytes) !=
                (raster.width, raster.height)) {
          throw const DerivativeRenderException('Invalid rendered PNG.');
        }
        bytes = sanitized.bytes;
      }
      final kinds = {
        ...DerivativeFileName.parse(request.sourceFileName).kinds,
        ...request.sourceKinds,
        if (request.mosaic != null) DerivativeKind.mosaic,
        if (request.watermark != null) DerivativeKind.watermark,
      };
      return DerivativeRenderedCopy(
        bytes: bytes,
        fileName: DerivativeFileName.forOutput(request.sourceFileName, kinds),
        kinds: kinds,
        width: raster.width,
        height: raster.height,
        metadataPreserved: metadataPreserved,
      );
    } on DerivativeRenderCancelledException {
      rethrow;
    } on DerivativeRenderException {
      rethrow;
    } on DerivativeMetadataException catch (error, stackTrace) {
      Error.throwWithStackTrace(
        DerivativeRenderException(error.message, error.cause),
        stackTrace,
      );
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(
        DerivativeRenderException(
          'The image could not be decoded and rendered.',
          error,
        ),
        stackTrace,
      );
    }
  }

  static void _rejectEmptyLayers(DerivativeRenderRequest request) {
    final mosaic = request.mosaic;
    final watermark = request.watermark;
    if (mosaic == null && watermark == null) {
      throw const DerivativeRenderException(
        'Add a redaction region or a watermark before saving.',
      );
    }
    if (mosaic != null && !MosaicScene.covers(mosaic.regions)) {
      throw const DerivativeRenderException(
        'Add at least one enabled redaction region before saving.',
      );
    }
    if (watermark != null &&
        !watermark.resolvePreset().layers.any((layer) => layer.visible)) {
      throw const DerivativeRenderException(
        'Enable at least one watermark layer before saving.',
      );
    }
  }

  static Future<({Uint8List png, int width, int height})> _rasterize(
    DerivativeRenderRequest request,
    DerivativeRenderCancellationToken token,
  ) async {
    ui.Image? output;
    try {
      output = await _composite(request, token);
      token.throwIfCancelled();
      final data = await output.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) {
        throw const DerivativeRenderException('PNG encoding failed.');
      }
      return (
        png: data.buffer.asUint8List(),
        width: output.width,
        height: output.height,
      );
    } finally {
      output?.dispose();
    }
  }

  static Future<ui.Image> _composite(
    DerivativeRenderRequest request,
    DerivativeRenderCancellationToken token,
  ) async {
    final mosaic = request.mosaic;
    final watermark = request.watermark;
    ui.Image? source;
    ui.Image? processed;
    final logos = <String, ui.Image>{};
    try {
      source = await DerivativeSourceDecoder.decodeFull(request.sourceBytes);
      token.throwIfCancelled();
      final canvasSize = ui.Size(
        source.width.toDouble(),
        source.height.toDouble(),
      );
      if (mosaic != null) {
        processed = await MosaicScene.buildProcessedImage(
          source,
          mosaic.settings,
        );
        token.throwIfCancelled();
      }
      WatermarkPreset? preset;
      var decision = WatermarkAutoDecision.none;
      if (watermark != null) {
        preset = watermark.resolvePreset();
        final assets = watermark.resolveAssets();
        final luminance = <String, WatermarkLogoLuminance?>{};
        await _decodeLogos(
          preset,
          assets,
          logos: logos,
          luminance: luminance,
          token: token,
        );
        decision = await _decideAutoAdjust(
          request,
          preset,
          canvasSize: canvasSize,
          logos: logos,
          luminance: luminance,
        );
        token.throwIfCancelled();
      }

      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder)
        ..drawImage(source, ui.Offset.zero, ui.Paint());
      if (mosaic != null) {
        MosaicScene.paint(
          canvas: canvas,
          canvasSize: canvasSize,
          settings: mosaic.settings,
          regions: mosaic.regions,
          processed: processed,
        );
      }
      if (preset != null) {
        WatermarkScene.paintPreset(
          canvas: canvas,
          canvasSize: canvasSize,
          preset: preset,
          logos: logos,
          decision: decision,
        );
      }
      final picture = recorder.endRecording();
      try {
        return await picture.toImage(source.width, source.height);
      } finally {
        picture.dispose();
      }
    } finally {
      for (final image in logos.values) {
        image.dispose();
      }
      processed?.dispose();
      source?.dispose();
    }
  }

  static Future<void> _decodeLogos(
    WatermarkPreset preset,
    Map<String, Uint8List> assets, {
    required Map<String, ui.Image> logos,
    required Map<String, WatermarkLogoLuminance?> luminance,
    required DerivativeRenderCancellationToken token,
  }) async {
    var pixelsLeft = 32000000;
    for (final layer in preset.visibleLogos) {
      final id = layer.assetId;
      final bytes = id == null ? null : assets[id];
      if (id == null || bytes == null || bytes.isEmpty) {
        throw const DerivativeRenderException(
          'The selected logo is missing. Choose the logo again.',
        );
      }
      if (!logos.containsKey(id)) {
        final logo = await _decodeLogo(bytes, pixelsLeft);
        logos[id] = logo;
        pixelsLeft -= logo.width * logo.height;
        token.throwIfCancelled();
      }
      if (layer.autoTone && !luminance.containsKey(id)) {
        luminance[id] = await WatermarkLogoLuminance.fromImage(logos[id]!);
        token.throwIfCancelled();
      }
    }
  }

  static Future<ui.Image> _decodeLogo(Uint8List bytes, int pixelsLeft) async {
    if (bytes.length > 32 * 1024 * 1024) {
      throw const DerivativeRenderException('The logo is too large.');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width > 8192 ||
          descriptor.height > 8192 ||
          descriptor.width * descriptor.height > pixelsLeft) {
        throw const DerivativeRenderException(
          'The combined logo size exceeds the rendering limit.',
        );
      }
      codec = await descriptor.instantiateCodec();
      if (codec.frameCount != 1) {
        throw const DerivativeRenderException(
          'Animated logos are not supported. Choose a static image.',
        );
      }
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  static Future<WatermarkAutoDecision> _decideAutoAdjust(
    DerivativeRenderRequest request,
    WatermarkPreset preset, {
    required ui.Size canvasSize,
    required Map<String, ui.Image> logos,
    required Map<String, WatermarkLogoLuminance?> luminance,
  }) async {
    if (!preset.usesSourceAnalysis) return WatermarkAutoDecision.none;
    final mosaic = request.mosaic;
    final analysis = await WatermarkSourceAnalysis.fromEncoded(
      request.sourceBytes,
      // 水印落在打码之上，选位与灰阶要看打码后的画面
      compose: mosaic == null
          ? null
          : (image) =>
                MosaicScene.flatten(image, mosaic.settings, mosaic.regions),
    );
    return WatermarkScene.decidePreset(
      canvasSize: canvasSize,
      preset: preset,
      analysis: analysis,
      logos: logos,
      luminance: luminance,
    );
  }
}
