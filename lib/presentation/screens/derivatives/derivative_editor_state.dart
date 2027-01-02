import 'package:flutter/foundation.dart';

import '../../../core/mosaic/mosaic_scene.dart';
import '../../../data/models/mosaic/mosaic_settings.dart';
import '../../../data/models/watermark/watermark_preset.dart';
import '../../../data/models/watermark/watermark_settings.dart';

enum DerivativeEditorTool { mosaic, watermark }

enum WatermarkEditableLayer { text, logo }

/// 只属于某一张图片的编辑；样式由整批图片共用。
@immutable
class DerivativeImageEdits {
  const DerivativeImageEdits({
    this.regions = const [],
    this.invertsMask = false,
    this.skipsWatermark = false,
  });

  final List<MosaicRegion> regions;

  /// 打码区域之外而不是之内；它和区域一起决定遮哪里，所以逐张记，不算共用样式。
  final bool invertsMask;
  final bool skipsWatermark;

  DerivativeImageEdits copyWith({
    List<MosaicRegion>? regions,
    bool? invertsMask,
    bool? skipsWatermark,
  }) => DerivativeImageEdits(
    regions: regions ?? this.regions,
    invertsMask: invertsMask ?? this.invertsMask,
    skipsWatermark: skipsWatermark ?? this.skipsWatermark,
  );
}

/// 编辑器的完整现场；撤销栈保存的就是它。
@immutable
class DerivativeEditorState {
  DerivativeEditorState({
    required MosaicSettings mosaic,
    WatermarkSettings? watermark,
    WatermarkPreset? watermarkPreset,
    String? selectedWatermarkLayerId,
    required this.addsWatermark,
    required this.preservesMetadata,
    required this.images,
    this.imageIndex = 0,
    this.selectedRegionId,
  }) : mosaic = _withMaskOf(images[imageIndex], mosaic),
       watermarkPreset =
           watermarkPreset ??
           WatermarkPreset.fromV1(watermark ?? const WatermarkSettings()),
       selectedWatermarkLayerId = _resolveSelectedLayerId(
         watermarkPreset ??
             WatermarkPreset.fromV1(watermark ?? const WatermarkSettings()),
         selectedWatermarkLayerId,
       );

  /// 整批共用的打码样式，其中的反转遮罩始终取自当前图片。
  final MosaicSettings mosaic;

  /// 整批共用的 V2 多图层水印预设。
  final WatermarkPreset watermarkPreset;

  /// 当前选中的水印图层 ID，始终存在于 [watermarkPreset.layers] 中。
  final String selectedWatermarkLayerId;

  final bool addsWatermark;
  final bool preservesMetadata;
  final List<DerivativeImageEdits> images;
  final int imageIndex;
  final String? selectedRegionId;

  static String _resolveSelectedLayerId(
    WatermarkPreset preset,
    String? candidate,
  ) {
    if (candidate != null && preset.layers.any((l) => l.id == candidate)) {
      return candidate;
    }
    return preset.layers.first.id;
  }

  WatermarkLayer get selectedWatermarkLayer =>
      watermarkPreset.layer(selectedWatermarkLayerId);

  WatermarkEditableLayer get selectedWatermarkLayerKind =>
      selectedWatermarkLayer.text != null
      ? WatermarkEditableLayer.text
      : WatermarkEditableLayer.logo;

  /// 兼容视图：投影当前选中图层的 V1 样式，仅用于兼容检查，不用于序列化或渲染。
  WatermarkSettings get watermark => watermarkPreset.project(
    WatermarkSettings(preserveMetadata: preservesMetadata),
    selected: selectedWatermarkLayer,
  );

  bool get isBatch => images.length > 1;

  DerivativeImageEdits get current => images[imageIndex];

  List<MosaicRegion> get regions => current.regions;

  /// 第 [index] 张图实际使用的打码样式。
  MosaicSettings mosaicFor(int index) => _withMaskOf(images[index], mosaic);

  static MosaicSettings _withMaskOf(
    DerivativeImageEdits image,
    MosaicSettings style,
  ) => style.invertMask == image.invertsMask
      ? style
      : style.copyWith(invertMask: image.invertsMask);

  MosaicRegion? get selectedRegion {
    for (final region in regions) {
      if (region.id == selectedRegionId) return region;
    }
    return null;
  }

  bool get showsWatermark => watermarksImage(imageIndex);

  bool redactsImage(int index) => MosaicScene.covers(images[index].regions);

  bool get redactsCurrent => redactsImage(imageIndex);

  bool watermarksImage(int index) =>
      addsWatermark && !images[index].skipsWatermark;

  bool changesImage(int index) => redactsImage(index) || watermarksImage(index);

  DerivativeEditorState copyWith({
    MosaicSettings? mosaic,
    WatermarkPreset? watermarkPreset,
    String? selectedWatermarkLayerId,
    bool? addsWatermark,
    bool? preservesMetadata,
    List<DerivativeImageEdits>? images,
    int? imageIndex,
  }) => DerivativeEditorState(
    mosaic: mosaic ?? this.mosaic,
    watermarkPreset: watermarkPreset ?? this.watermarkPreset,
    selectedWatermarkLayerId:
        selectedWatermarkLayerId ?? this.selectedWatermarkLayerId,
    addsWatermark: addsWatermark ?? this.addsWatermark,
    preservesMetadata: preservesMetadata ?? this.preservesMetadata,
    images: images ?? this.images,
    imageIndex: imageIndex ?? this.imageIndex,
    selectedRegionId: selectedRegionId,
  );

  DerivativeEditorState selecting(String? regionId) => DerivativeEditorState(
    mosaic: mosaic,
    watermarkPreset: watermarkPreset,
    selectedWatermarkLayerId: selectedWatermarkLayerId,
    addsWatermark: addsWatermark,
    preservesMetadata: preservesMetadata,
    images: images,
    imageIndex: imageIndex,
    selectedRegionId: regionId,
  );

  DerivativeEditorState selectingWatermarkLayer(String layerId) =>
      DerivativeEditorState(
        mosaic: mosaic,
        watermarkPreset: watermarkPreset,
        selectedWatermarkLayerId: layerId,
        addsWatermark: addsWatermark,
        preservesMetadata: preservesMetadata,
        images: images,
        imageIndex: imageIndex,
        selectedRegionId: selectedRegionId,
      );

  DerivativeEditorState withCurrent(DerivativeImageEdits edits) =>
      copyWith(images: List.of(images)..[imageIndex] = edits);

  DerivativeEditorState withRegions(List<MosaicRegion> regions) =>
      withCurrent(current.copyWith(regions: regions));
}
