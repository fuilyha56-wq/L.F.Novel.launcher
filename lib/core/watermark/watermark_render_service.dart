import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../data/models/watermark/watermark_preset.dart';
import '../../data/models/watermark/watermark_settings.dart';
import '../derivatives/derivative_kind.dart';
import '../derivatives/derivative_metadata_transfer.dart';
import '../derivatives/derivative_render.dart';
import '../lfn/lfn_image_carrier.dart';
import '../utils/decoded_image_size.dart';
import '../utils/image_file_signature.dart';
import '../utils/image_share_sanitizer.dart';
import 'watermark_scene.dart';
import 'watermark_source_analysis.dart';
import 'watermark_tone.dart';

class WatermarkRenderException implements Exception {
  const WatermarkRenderException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

class WatermarkRenderRequest {
  const WatermarkRenderRequest({
    required this.sourceBytes,
    required this.settings,
    required this.preserveMetadata,
    this.logoBytes,
    this.preset,
    this.assets = const {},
    this.sourceFileName = 'image.png',
    this.stripImage,
    this.signExport,
    this.stripHandledByShare = false,
  });

  /// Copy/drag strips the input locally or signs/strips the final image via its own callback.
  final bool stripHandledByShare;

  /// Session-bound metadata-strip + signing callback used when [preserveMetadata] is false.
  final Future<Uint8List> Function(Uint8List)? stripImage;

  /// Session-bound lossless signing callback used LAST when [preserveMetadata] is true.
  final Future<Uint8List> Function(Uint8List)? signExport;
  final Uint8List sourceBytes;
  final Uint8List? logoBytes;
  final WatermarkPreset? preset;
  final Map<String, Uint8List> assets;
  final WatermarkSettings settings;
  final bool preserveMetadata;
  final String sourceFileName;
}

class WatermarkRenderResult extends DerivativeRenderedCopy {
  const WatermarkRenderResult({
    required super.bytes,
    required super.fileName,
    required super.width,
    required super.height,
    required super.metadataPreserved,
    super.kinds = const {DerivativeKind.watermark},
  });
}

typedef WatermarkRenderOperation =
    Future<WatermarkRenderResult> Function(
      WatermarkRenderRequest request, {
      DerivativeRenderCancellationToken? cancellationToken,
    });

typedef WatermarkPreviewDecoder =
    Future<ui.Image> Function(Uint8List bytes, {bool requireStatic});

class WatermarkRenderService {
  WatermarkRenderService._();

  static const int _maxSourcePixels = 64000000;
  static const int _maxSourceDimension = 32768;
  static const int _previewEdgeLimit = 2048;

  /// 编辑器预览用的缩小解码；保存时由 [render] 按原尺寸重新解码。
  static Future<ui.Image> decodePreview(
    Uint8List bytes, {
    bool requireStatic = false,
  }) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final longestEdge = math.max(descriptor.width, descriptor.height);
      final scale = longestEdge > _previewEdgeLimit
          ? _previewEdgeLimit / longestEdge
          : 1.0;
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (descriptor.width * scale).round()),
        targetHeight: math.max(1, (descriptor.height * scale).round()),
      );
      if (requireStatic && codec.frameCount != 1) {
        throw const WatermarkRenderException(
          'Choose a static source image. Animated images are not supported.',
        );
      }
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  static Future<WatermarkRenderResult> render(
    WatermarkRenderRequest request, {
    DerivativeRenderCancellationToken? cancellationToken,
  }) async {
    final token = cancellationToken ?? DerivativeRenderCancellationToken();
    token.throwIfCancelled();
    final preset =
        request.preset ??
        WatermarkPreset.fromV1(request.settings, assetId: 'logo');
    if (!preset.layers.any((l) => l.visible)) {
      throw const WatermarkRenderException(
        'Enable at least one watermark layer before saving.',
      );
    }
    final assets = request.preset == null
        ? <String, Uint8List>{
            'logo': ?request.logoBytes,
          }
        : Map<String, Uint8List>.unmodifiable(request.assets);
    ui.ImmutableBuffer? sourceBuffer;
    ui.ImageDescriptor? sourceDescriptor;
    ui.Codec? sourceCodec;
    final logos = <String, ui.Image>{};
    ui.Image? sourceImage;
    ui.Image? outputImage;
    try {
      sourceBuffer = await ui.ImmutableBuffer.fromUint8List(
        request.sourceBytes,
      );
      sourceDescriptor = await ui.ImageDescriptor.encoded(sourceBuffer);
      if (sourceDescriptor.width <= 0 ||
          sourceDescriptor.height <= 0 ||
          sourceDescriptor.width > _maxSourceDimension ||
          sourceDescriptor.height > _maxSourceDimension ||
          sourceDescriptor.width * sourceDescriptor.height > _maxSourcePixels) {
        throw const WatermarkRenderException(
          'The source image dimensions exceed the safe full-resolution rendering limit.',
        );
      }
      sourceDescriptor.dispose();
      sourceDescriptor = null;
      sourceBuffer.dispose();
      sourceBuffer = null;
      sourceCodec = await ui.instantiateImageCodec(request.sourceBytes);
      if (sourceCodec.frameCount != 1) {
        throw const WatermarkRenderException(
          'Choose a static source image. Animated images are not supported.',
        );
      }
      sourceImage = (await sourceCodec.getNextFrame()).image;
      token.throwIfCancelled();

      final luminance = <String, WatermarkLogoLuminance?>{};
      var pixelsLeft = 32000000;
      for (final layer in preset.visibleLogos) {
        final id = layer.assetId;
        final bytes = assets[id];
        if (id == null || bytes == null || bytes.isEmpty) {
          throw const WatermarkRenderException(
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
      final width = sourceImage.width;
      final height = sourceImage.height;
      if (width <= 0 || height <= 0) {
        throw const WatermarkRenderException(
          'The source image size is invalid.',
        );
      }
      final canvasSize = ui.Size(width.toDouble(), height.toDouble());
      final decision = preset.usesSourceAnalysis
          ? WatermarkScene.decidePreset(
              canvasSize: canvasSize,
              preset: preset,
              logos: logos,
              luminance: luminance,
              analysis: await WatermarkSourceAnalysis.fromEncoded(
                request.sourceBytes,
              ),
            )
          : WatermarkAutoDecision.none;
      token.throwIfCancelled();
      final recorder = ui.PictureRecorder();
      try {
        final canvas = ui.Canvas(recorder);
        canvas.drawImage(sourceImage, ui.Offset.zero, ui.Paint());
        WatermarkScene.paintPreset(
          canvas: canvas,
          canvasSize: canvasSize,
          preset: preset,
          logos: logos,
          decision: decision,
        );
        final picture = recorder.endRecording();
        try {
          token.throwIfCancelled();
          outputImage = await picture.toImage(width, height);
        } finally {
          picture.dispose();
        }
      } finally {
        if (recorder.isRecording) recorder.endRecording().dispose();
      }
      sourceImage.dispose();
      sourceImage = null;
      for (final image in logos.values) {
        image.dispose();
      }
      logos.clear();
      sourceCodec.dispose();
      sourceCodec = null;
      token.throwIfCancelled();
      final byteData = await outputImage.toByteData(
        format: ui.ImageByteFormat.png,
      );
      outputImage.dispose();
      outputImage = null;
      if (byteData == null) {
        throw const WatermarkRenderException('PNG encoding failed.');
      }
      // Do not start local cleanup or an explicit export after cancellation.
      token.throwIfCancelled();
      final rendered = Uint8List.sublistView(byteData);
      var outputBytes = rendered;
      var metadataPreserved = false;
      if (request.preserveMetadata) {
        if (!request.stripHandledByShare) {
          final scrubbed =
              await ImageShareSanitizer.prepareForCopyOrDragInBackground(
                rendered,
                fileName: 'watermarked.png',
                stripMetadata: true,
              );
          token.throwIfCancelled();
          outputBytes = scrubbed.bytes;
        }
        final transfer = await _preserveMetadata(
          request.sourceBytes,
          outputBytes,
        );
        outputBytes = transfer.bytes;
        metadataPreserved = transfer.preserved;
        token.throwIfCancelled();
        if (!request.stripHandledByShare && request.signExport != null) {
          final signed = await request.signExport!(outputBytes);
          token.throwIfCancelled();
          if (detectImageExtensionFromHeader(signed) != '.png' ||
              DecodedImageSize.readHeader(signed) != (width, height)) {
            throw const WatermarkRenderException('Invalid signed PNG.');
          }
          outputBytes = signed;
        }
      } else {
        // A preheat also sets stripHandledByShare. Only the explicit share
        // pipeline can defer an ambiguous carrier to its final strip callback.
        final deferCarrier = request.stripHandledByShare &&
            ImageShareSanitizer.deferAmbiguousCarrier(
              request.sourceBytes,
              (width, height),
            );
        final useRemoteStrip =
            !request.stripHandledByShare && request.stripImage != null;
        outputBytes = deferCarrier || useRemoteStrip
            ? rendered
            : LfnImageCarrier.preserve(request.sourceBytes, rendered);
        if (!request.stripHandledByShare) {
          final cleaned =
              await ImageShareSanitizer.prepareForCopyOrDragInBackground(
                outputBytes,
                fileName: 'watermarked.png',
                stripMetadata: true,
                stripImage: request.stripImage,
              );
          token.throwIfCancelled();
          if (cleaned.mimeType != 'image/png' ||
              DecodedImageSize.readHeader(cleaned.bytes) != (width, height)) {
            throw const WatermarkRenderException('Invalid rendered PNG.');
          }
          outputBytes = cleaned.bytes;
        }
      }
      token.throwIfCancelled();

      return WatermarkRenderResult(
        bytes: outputBytes,
        fileName: DerivativeFileName.forOutput(
          request.sourceFileName,
          const {DerivativeKind.watermark},
        ),
        width: width,
        height: height,
        metadataPreserved: metadataPreserved,
      );
    } on DerivativeRenderCancelledException {
      rethrow;
    } on WatermarkRenderException {
      rethrow;
    } on Object catch (error) {
      throw WatermarkRenderException(
        'The image or logo could not be decoded and rendered.',
        error,
      );
    } finally {
      outputImage?.dispose();
      for (final image in logos.values) {
        image.dispose();
      }
      sourceImage?.dispose();
      sourceCodec?.dispose();
      sourceDescriptor?.dispose();
      sourceBuffer?.dispose();
    }
  }

  static Future<ui.Image> _decodeLogo(Uint8List bytes, int pixelsLeft) async {
    if (bytes.length > 32 * 1024 * 1024) {
      throw const WatermarkRenderException('The logo is too large.');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width > 8192 ||
          descriptor.height > 8192 ||
          descriptor.width * descriptor.height > pixelsLeft) {
        throw const WatermarkRenderException(
          'The combined logo size exceeds the rendering limit.',
        );
      }
      codec = await descriptor.instantiateCodec();
      if (codec.frameCount != 1) {
        throw const WatermarkRenderException(
          'Animated logos are not supported.',
        );
      }
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  static Future<DerivativeMetadataTransfer> _preserveMetadata(
    Uint8List source,
    Uint8List targetPng,
  ) async {
    try {
      return await DerivativeMetadataTransfer.preserveInBackground(
        source: source,
        targetPng: targetPng,
      );
    } on DerivativeMetadataException catch (error, stackTrace) {
      Error.throwWithStackTrace(
        WatermarkRenderException(error.message, error.cause),
        stackTrace,
      );
    }
  }
}
