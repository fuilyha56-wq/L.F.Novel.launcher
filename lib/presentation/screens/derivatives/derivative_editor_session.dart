import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../core/watermark/watermark_auto_placement.dart';
import '../../../data/models/mosaic/mosaic_settings.dart';
import '../../../data/models/watermark/watermark_library.dart';
import '../../../data/models/watermark/watermark_preset.dart';
import '../../../data/models/watermark/watermark_settings.dart';
import 'derivative_editor_state.dart';
import 'mosaic_region_geometry.dart';

/// 一次修改怎样进撤销栈。
enum DerivativeEditStep {
  discrete,

  /// 整段拖动算一步，起点由 [DerivativeEditorSession.beginDrag] 记下。
  drag,

  /// 连续输入文字，到换做别的操作为止算一步。
  typing,
}

/// 编辑器的唯一状态来源：当前现场、V2 水印库、撤销重做，以及全部编辑操作。
class DerivativeEditorSession extends ChangeNotifier {
  DerivativeEditorSession(
    DerivativeEditorState initial, {
    DerivativeEditorTool tool = DerivativeEditorTool.mosaic,
    WatermarkLibraryV2? library,
  }) : _state = initial,
       _initial = initial,
       _tool = tool,
       _library =
           library ??
           WatermarkLibraryV2(
             revision: 0,
             activeId: initial.watermarkPreset.id,
             defaultId: initial.watermarkPreset.id,
             presets: [initial.watermarkPreset],
           );

  static const _maxUndo = 60;

  DerivativeEditorState _state;
  DerivativeEditorState _initial;
  DerivativeEditorTool _tool;
  WatermarkLibraryV2 _library;
  final _undo = <DerivativeEditorState>[];
  final _redo = <DerivativeEditorState>[];
  DerivativeEditorState? _dragOrigin;
  WatermarkMirror? _dragMirror;
  bool _typing = false;
  int _regionSequence = 0;

  DerivativeEditorState get state => _state;
  DerivativeEditorTool get tool => _tool;
  WatermarkLibraryV2 get library => _library;
  WatermarkPreset get watermarkPreset => _state.watermarkPreset;
  WatermarkLayer get selectedWatermarkLayer => _state.selectedWatermarkLayer;
  String get selectedWatermarkLayerId => _state.selectedWatermarkLayerId;
  WatermarkEditableLayer get layer => _state.selectedWatermarkLayerKind;
  WatermarkMirror? get dragMirror => _dragMirror;
  bool get isPresetDirty {
    final current = _state.watermarkPreset;
    final saved = _library.presets
        .where((preset) => preset.id == current.id)
        .firstOrNull;
    if (saved == null) return true;
    if (identical(saved, current)) return false;
    return jsonEncode(saved.toJson()) != jsonEncode(current.toJson());
  }
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  /// 当前现场相比打开或上次保存默认样式后仍有未落盘/未导出的改动。
  bool get hasUnsavedChanges {
    if (_state.mosaic != _initial.mosaic ||
        _state.addsWatermark != _initial.addsWatermark ||
        _state.preservesMetadata != _initial.preservesMetadata ||
        jsonEncode(_state.watermarkPreset.toJson()) !=
            jsonEncode(_initial.watermarkPreset.toJson()) ||
        _state.images.length != _initial.images.length) {
      return true;
    }
    for (var i = 0; i < _state.images.length; i++) {
      final a = _state.images[i];
      final b = _initial.images[i];
      if (a.invertsMask != b.invertsMask ||
          a.skipsWatermark != b.skipsWatermark ||
          a.regions.length != b.regions.length) {
        return true;
      }
      for (var j = 0; j < a.regions.length; j++) {
        if (a.regions[j] != b.regions[j]) return true;
      }
    }
    return false;
  }

  String get watermarkAnchorLayerId =>
      watermarkPreset.groupFor(selectedWatermarkLayerId)?.anchorLayerId ??
      selectedWatermarkLayerId;

  WatermarkLayoutKind effectiveLayoutKind(WatermarkLayoutKind kind) =>
      watermarkPreset.direction(kind);

  void selectTool(DerivativeEditorTool value) {
    if (_tool == value) return;
    _tool = value;
    _typing = false;
    _dragMirror = null;
    notifyListeners();
  }

  void selectWatermarkLayer(String id) {
    if (id == _state.selectedWatermarkLayerId) return;
    if (!_state.watermarkPreset.layers.any((layer) => layer.id == id)) return;
    _typing = false;
    _state = _state.selectingWatermarkLayer(id);
    notifyListeners();
  }

  void selectLayer(WatermarkEditableLayer value) {
    final target = _state.watermarkPreset.layers
        .where(
          (layer) => value == WatermarkEditableLayer.text
              ? layer.text != null
              : layer.logo != null,
        )
        .firstOrNull;
    if (target != null) selectWatermarkLayer(target.id);
  }

  void showImage(int index) {
    if (index == _state.imageIndex ||
        index < 0 ||
        index >= _state.images.length) {
      return;
    }
    _typing = false;
    _dragOrigin = null;
    _dragMirror = null;
    _state = _state.copyWith(imageIndex: index).selecting(null);
    notifyListeners();
  }

  void selectRegion(String? id) {
    if (_state.selectedRegionId == id) return;
    _state = _state.selecting(id);
    notifyListeners();
  }

  void beginDrag({WatermarkMirror? mirror}) {
    _dragOrigin = _state;
    _dragMirror = mirror;
  }

  void endDrag() {
    if (_dragMirror != null || _dragOrigin != null) {
      _dragOrigin = null;
      _dragMirror = null;
      notifyListeners();
    }
  }

  void undo() => _travel(from: _undo, to: _redo);

  void redo() => _travel(from: _redo, to: _undo);

  /// 撤销与重做都回到那一步所在的图片，改动不会发生在看不见的地方。
  void _travel({
    required List<DerivativeEditorState> from,
    required List<DerivativeEditorState> to,
  }) {
    if (from.isEmpty) return;
    final target = from.removeLast();
    to.add(_state.copyWith(imageIndex: target.imageIndex));
    _typing = false;
    _dragOrigin = null;
    _dragMirror = null;
    _state = target;
    notifyListeners();
  }

  /// 回到打开时的样子；仍可撤销。
  void reset() => _commit(
    _initial.copyWith(imageIndex: _state.imageIndex),
    DerivativeEditStep.discrete,
  );

  /// 用当前默认模板替换正在编辑的水印预设；仍可撤销。
  void resetWatermarkToTemplate() {
    final template = _library.template;
    final current = _state.watermarkPreset;
    final replaced = template.id == current.id
        ? template
        : template.duplicate(current.name).copyWith(id: current.id);
    editWatermarkPreset((_) => replaced);
  }

  /// 同步异步打开完成的 V2 水印库；若用户尚未改动水印，则同时对齐初始基准。
  void syncInitialLibrary(
    WatermarkLibraryV2 value, {
    required bool replaceWatermark,
  }) {
    _library = value;
    if (replaceWatermark) {
      final active = value.active;
      _state = _state.copyWith(
        watermarkPreset: active,
        selectedWatermarkLayerId: active.layers.first.id,
      );
      _initial = _initial.copyWith(
        watermarkPreset: active,
        selectedWatermarkLayerId: active.layers.first.id,
      );
    }
    notifyListeners();
  }

  /// 保存预设后更新库快照，保留当前撤销栈。
  void rebaseLibrary(WatermarkLibraryV2 value) {
    _library = value;
    notifyListeners();
  }

  /// 切换到库中的另一份预设；保留打码区域并作为一次可撤销步骤。
  void switchPreset(WatermarkLibraryV2 value, String presetId) {
    final next = value.byId(presetId);
    final previous = _state.selectedWatermarkLayerId;
    _library = value;
    _dragMirror = null;
    _commit(
      _state.copyWith(
        watermarkPreset: next,
        selectedWatermarkLayerId: next.layers.any((l) => l.id == previous)
            ? previous
            : next.layers.first.id,
      ),
      DerivativeEditStep.discrete,
    );
  }

  /// 当前样式已存为默认，之后的重置以它为准。
  void markDefaultsSaved(
    Set<DerivativeEditorTool> tools, {
    WatermarkLibraryV2? library,
  }) {
    if (library != null) _library = library;
    final savesMosaic = tools.contains(DerivativeEditorTool.mosaic);
    final savesWatermark = tools.contains(DerivativeEditorTool.watermark);
    _initial = _initial.copyWith(
      mosaic: savesMosaic ? _state.mosaic : null,
      watermarkPreset: savesWatermark ? _state.watermarkPreset : null,
      selectedWatermarkLayerId: savesWatermark
          ? _state.selectedWatermarkLayerId
          : null,
      preservesMetadata: _state.preservesMetadata,
      images: savesMosaic
          ? [
              for (final image in _initial.images)
                image.copyWith(invertsMask: _state.mosaic.invertMask),
            ]
          : null,
    );
    notifyListeners();
  }

  void _commit(DerivativeEditorState next, DerivativeEditStep step) {
    switch (step) {
      case DerivativeEditStep.discrete:
        _pushUndo(_state);
      case DerivativeEditStep.drag:
        final origin = _dragOrigin;
        if (origin != null) _pushUndo(origin);
      case DerivativeEditStep.typing:
        if (!_typing) _pushUndo(_state);
    }
    _typing = step == DerivativeEditStep.typing;
    _dragOrigin = null;
    _state = next;
    notifyListeners();
  }

  void _pushUndo(DerivativeEditorState value) {
    _undo.add(value);
    if (_undo.length > _maxUndo) _undo.removeAt(0);
    _redo.clear();
  }

  void editMosaic(
    MosaicSettings Function(MosaicSettings settings) change, {
    DerivativeEditStep step = DerivativeEditStep.discrete,
  }) => _commit(_state.copyWith(mosaic: change(_state.mosaic)), step);

  void editWatermarkPreset(
    WatermarkPreset Function(WatermarkPreset preset) change, {
    String? selectLayerId,
    DerivativeEditStep step = DerivativeEditStep.discrete,
  }) {
    final nextPreset = change(_state.watermarkPreset);
    _commit(
      _state.copyWith(
        watermarkPreset: nextPreset,
        selectedWatermarkLayerId:
            selectLayerId ?? _state.selectedWatermarkLayerId,
      ),
      step,
    );
  }

  void addWatermarkLayer(WatermarkLayerKind kind, {WatermarkLayer? source}) {
    final next = _state.watermarkPreset.add(kind, source: source);
    editWatermarkPreset((_) => next, selectLayerId: next.layers.last.id);
  }

  void removeSelectedWatermarkLayer() {
    if (_state.watermarkPreset.layers.length < 2) return;
    editWatermarkPreset(
      (preset) => preset.remove(_state.selectedWatermarkLayerId),
    );
  }

  void toggleWatermarkLayerVisibility(String id) {
    final preset = _state.watermarkPreset;
    if (!preset.layers.any((layer) => layer.id == id)) return;
    editWatermarkPreset(
      (current) => current.replace(current.layer(id).toggle()),
      selectLayerId: id,
    );
  }

  void moveWatermarkLayer(
    WatermarkLayoutKind kind,
    int from,
    int to, {
    String? selectLayerId,
  }) => editWatermarkPreset(
    (preset) => preset.move(kind, from, to),
    selectLayerId: selectLayerId,
  );

  void bringSelectedWatermarkLayerForward(WatermarkLayoutKind kind) {
    final ordered = _state.watermarkPreset.ordered(kind);
    final from = ordered.indexWhere(
      (layer) => layer.id == _state.selectedWatermarkLayerId,
    );
    if (from < 0 || from == ordered.length - 1) return;
    moveWatermarkLayer(kind, from, ordered.length - 1);
  }

  void groupWatermarkLayers(
    String anchorLayerId,
    List<String> memberIds,
    WatermarkComposition composition,
  ) => editWatermarkPreset(
    (preset) => preset.group(anchorLayerId, memberIds, composition),
  );

  void ungroupSelectedWatermarkLayer() => editWatermarkPreset(
    (preset) => preset.group(
      _state.selectedWatermarkLayerId,
      const [],
      const WatermarkComposition(),
    ),
  );

  void editSelectedTextLayer(
    WatermarkTextStyle Function(WatermarkTextStyle style) change, {
    DerivativeEditStep step = DerivativeEditStep.discrete,
  }) {
    final current = selectedWatermarkLayer;
    final style = current.text;
    if (style == null) return;
    editWatermarkPreset(
      (preset) => preset.replace(current.copyWith(text: change(style))),
      step: step,
    );
  }

  void editSelectedLogoLayer(
    WatermarkLogoStyle Function(WatermarkLogoStyle style) change, {
    String? assetId,
    DerivativeEditStep step = DerivativeEditStep.discrete,
  }) {
    final current = selectedWatermarkLayer;
    final style = current.logo;
    if (style == null) return;
    editWatermarkPreset(
      (preset) => preset.replace(
        current.copyWith(logo: change(style), assetId: assetId),
      ),
      step: step,
    );
  }

  void setSelectedLogoAsset(String assetId) {
    final current = selectedWatermarkLayer;
    if (current.logo != null) {
      editSelectedLogoLayer(
        (style) => style.copyWith(enabled: true),
        assetId: assetId,
      );
      return;
    }
    final existingLogo = _state.watermarkPreset.layers
        .where((layer) => layer.logo != null)
        .firstOrNull;
    if (existingLogo != null) {
      editWatermarkPreset(
        (preset) => preset.replace(
          existingLogo.copyWith(
            assetId: assetId,
            logo: existingLogo.logo!.copyWith(enabled: true),
          ),
        ),
        selectLayerId: existingLogo.id,
      );
    } else {
      final added = _state.watermarkPreset.add(WatermarkLayerKind.logo);
      final target = added.layers.last;
      editWatermarkPreset(
        (_) => added.replace(
          target.copyWith(
            assetId: assetId,
            logo: target.logo!.copyWith(enabled: true),
          ),
        ),
        selectLayerId: target.id,
      );
    }
  }

  /// 兼容修改入口：把 V1 风格的修改投影回当前 V2 预设。
  void editWatermark(
    WatermarkSettings Function(WatermarkSettings settings) change, {
    DerivativeEditStep step = DerivativeEditStep.discrete,
  }) {
    final before = _state.watermark;
    final after = change(before);
    var preset = _state.watermarkPreset.copyWith(
      autoPlacement: after.autoPlacement,
      rememberLayoutsByOrientation: after.rememberLayoutsByOrientation,
    );
    final selected = preset.layer(_state.selectedWatermarkLayerId);
    final textLayer = selected.text != null
        ? selected
        : preset.layers.where((l) => l.text != null).firstOrNull;
    final logoLayer = selected.logo != null
        ? selected
        : preset.layers.where((l) => l.logo != null).firstOrNull;

    if (textLayer != null && after.textStyle != before.textStyle) {
      preset = preset.replace(textLayer.copyWith(text: after.textStyle));
    }
    if (logoLayer != null && after.logoStyle != before.logoStyle) {
      preset = preset.replace(logoLayer.copyWith(logo: after.logoStyle));
    }
    if (after.composition != before.composition) {
      final currentGroup = preset.groupFor(selected.id);
      if (after.composition.arrangement ==
          WatermarkLayerArrangement.independent) {
        if (currentGroup != null) {
          preset = preset.group(
            currentGroup.anchorLayerId,
            const [],
            const WatermarkComposition(),
          );
        }
      } else if (currentGroup != null) {
        preset = preset.group(
          currentGroup.anchorLayerId,
          currentGroup.members,
          after.composition,
        );
      } else if (textLayer != null && logoLayer != null) {
        preset = preset.group(textLayer.id, [
          textLayer.id,
          logoLayer.id,
        ], after.composition);
      }
    }
    final beforeLayouts = {
      WatermarkLayoutKind.universal: before.universalLayout,
      WatermarkLayoutKind.portrait: before.portraitLayout,
      WatermarkLayoutKind.square: before.squareLayout,
      WatermarkLayoutKind.landscape: before.landscapeLayout,
    };
    final afterLayouts = {
      WatermarkLayoutKind.universal: after.universalLayout,
      WatermarkLayoutKind.portrait: after.portraitLayout,
      WatermarkLayoutKind.square: after.squareLayout,
      WatermarkLayoutKind.landscape: after.landscapeLayout,
    };
    for (final kind in WatermarkLayoutKind.values) {
      final prev = beforeLayouts[kind]!;
      final next = afterLayouts[kind]!;
      if (textLayer != null && next.textPlacement != prev.textPlacement) {
        final current = preset.layer(textLayer.id);
        preset = preset.replace(
          current.copyWith(
            placements: {...current.placements, kind: next.textPlacement},
          ),
        );
      }
      if (logoLayer != null && next.logoPlacement != prev.logoPlacement) {
        final current = preset.layer(logoLayer.id);
        preset = preset.replace(
          current.copyWith(
            placements: {...current.placements, kind: next.logoPlacement},
          ),
        );
      }
    }
    editWatermarkPreset((_) => preset, step: step);
  }

  /// 反转决定遮住哪里，和区域一样只属于当前图片；要整批一致时用 [applyRegionsToAllImages]。
  void setInvertsMask(bool value) => _commit(
    _state.withCurrent(_state.current.copyWith(invertsMask: value)),
    DerivativeEditStep.discrete,
  );

  void setAddsWatermark(bool value) => _commit(
    _state.copyWith(addsWatermark: value),
    DerivativeEditStep.discrete,
  );

  void setSkipsWatermark(bool value) => _commit(
    _state.withCurrent(_state.current.copyWith(skipsWatermark: value)),
    DerivativeEditStep.discrete,
  );

  void setPreservesMetadata(bool value) => _commit(
    _state.copyWith(preservesMetadata: value),
    DerivativeEditStep.discrete,
  );

  /// 面板里正在编辑的图层位置；组合内成员共享锚点图层的定位与边距，各自保留大小。
  WatermarkPlacement placementFor(WatermarkLayoutKind kind) {
    final k = effectiveLayoutKind(kind);
    final selected = selectedWatermarkLayer.placements[k]!;
    final anchor = watermarkPreset.layer(watermarkAnchorLayerId).placements[k]!;
    return selected.copyWith(
      anchor: anchor.anchor,
      marginRatio: anchor.marginRatio,
      offsetXRatio: anchor.offsetXRatio,
      offsetYRatio: anchor.offsetYRatio,
    );
  }

  void editPlacement(
    WatermarkLayoutKind kind,
    WatermarkPlacement Function(WatermarkPlacement placement) change, {
    DerivativeEditStep step = DerivativeEditStep.discrete,
  }) {
    final before = placementFor(kind);
    final after = change(before);
    final k = effectiveLayoutKind(kind);
    final anchorId = watermarkAnchorLayerId;
    final selectedId = selectedWatermarkLayerId;
    editWatermarkPreset((preset) {
      final anchorPlacement = preset.layer(anchorId).placements[k]!;
      var updated = preset.place(
        anchorId,
        k,
        anchorPlacement.copyWith(
          anchor: after.anchor,
          marginRatio: after.marginRatio,
          offsetXRatio: after.offsetXRatio,
          offsetYRatio: after.offsetYRatio,
        ),
      );
      final selectedPlacement = updated.layer(selectedId).placements[k]!;
      updated = updated.place(
        selectedId,
        k,
        selectedPlacement.copyWith(
          sizeRatio: after.sizeRatio,
          zIndex: after.zIndex,
        ),
      );
      return updated;
    }, step: step);
  }

  /// 画布上可移动的位置；组合排列时整组以组合锚点图层的位置为准。
  Offset watermarkOffset(WatermarkLayoutKind kind) {
    final k = effectiveLayoutKind(kind);
    final placement = watermarkPreset
        .layer(watermarkAnchorLayerId)
        .placements[k]!;
    return Offset(placement.offsetXRatio, placement.offsetYRatio);
  }

  /// [snaps] 让拖动靠近锚点时归位；方向键微调不能吸附，否则一步也走不出去。
  void moveWatermark(
    WatermarkLayoutKind kind,
    Offset offset, {
    required bool snaps,
  }) {
    double settle(double value) =>
        snaps && value.abs() < 0.012 ? 0 : value.clamp(-0.5, 0.5);
    final k = effectiveLayoutKind(kind);
    final anchorId = watermarkAnchorLayerId;
    editWatermarkPreset((preset) {
      final current = preset.layer(anchorId).placements[k]!;
      return preset.place(
        anchorId,
        k,
        current.copyWith(
          offsetXRatio: settle(offset.dx),
          offsetYRatio: settle(offset.dy),
        ),
      );
    }, step: DerivativeEditStep.drag);
  }

  String _nextRegionId() =>
      'redaction_${DateTime.now().microsecondsSinceEpoch}_${_regionSequence++}';

  void _addRegion(MosaicRegion region, {bool? invertsMask}) => _commit(
    _state
        .withCurrent(
          _state.current.copyWith(
            regions: [..._state.regions, region],
            invertsMask: invertsMask,
          ),
        )
        .selecting(region.id),
    DerivativeEditStep.discrete,
  );

  /// 画布上刚画完的形状，坐标为图片上的 0–1 比例。
  void addDrawnRegion(Rect bounds, {List<MosaicPoint> points = const []}) {
    final mosaic = _state.mosaic;
    _addRegion(
      MosaicRegion(
        id: _nextRegionId(),
        left: bounds.left,
        top: bounds.top,
        width: bounds.width,
        height: bounds.height,
        shape: mosaic.defaultShape,
        points: points,
        brushSizeRatio: mosaic.brushSizeRatio,
      ).normalized(),
    );
  }

  void addCenteredRegion() {
    final mosaic = _state.mosaic;
    _addRegion(
      mosaic.defaultShape == MosaicShape.brush
          ? createCenteredBrushMosaicRegion(
              id: _nextRegionId(),
              brushSizeRatio: mosaic.brushSizeRatio,
            )
          : createCenteredMosaicRegion(id: _nextRegionId(), settings: mosaic),
    );
  }

  void addFullImageRegion() => _addRegion(
    createFullImageMosaicRegion(
      id: _nextRegionId(),
      brushSizeRatio: _state.mosaic.brushSizeRatio,
    ),
    // 反转蒙版下整图区域等于什么都不打
    invertsMask: false,
  );

  void updateRegion(
    MosaicRegion region, {
    DerivativeEditStep step = DerivativeEditStep.discrete,
  }) {
    final index = _state.regions.indexWhere((item) => item.id == region.id);
    if (index < 0) return;
    _commit(
      _state.withRegions(
        List.of(_state.regions)..[index] = region.normalized(),
      ),
      step,
    );
  }

  void deleteSelectedRegion() {
    final selected = _state.selectedRegion;
    if (selected == null) return;
    final index = _state.regions.indexOf(selected);
    final next = List.of(_state.regions)..removeAt(index);
    _commit(
      _state
          .withRegions(next)
          .selecting(
            next.isEmpty ? null : next[math.min(index, next.length - 1)].id,
          ),
      DerivativeEditStep.discrete,
    );
  }

  void duplicateSelectedRegion() {
    final selected = _state.selectedRegion;
    if (selected == null) return;
    _addRegion(duplicateMosaicRegion(selected: selected, id: _nextRegionId()));
  }

  void clearRegions() {
    if (_state.regions.isEmpty) return;
    _commit(
      _state.withRegions(const []).selecting(null),
      DerivativeEditStep.discrete,
    );
  }

  void changeSelectedShape(MosaicShape shape) {
    final selected = _state.selectedRegion;
    if (selected == null || selected.locked || selected.shape == shape) return;
    updateRegion(
      changeMosaicRegionShape(
        selected: selected,
        shape: shape,
        defaultBrushSizeRatio: _state.mosaic.brushSizeRatio,
      ),
    );
  }

  /// 画笔粗细同时作用于新笔画和选中的画笔区域。
  void changeBrushSize(double value) {
    final selected = _state.selectedRegion;
    final next = _state.copyWith(
      mosaic: _state.mosaic.copyWith(brushSizeRatio: value),
    );
    _commit(
      selected == null || selected.shape != MosaicShape.brush || selected.locked
          ? next
          : _withResizedBrush(next, selected, value),
      DerivativeEditStep.drag,
    );
  }

  void resizeSelectedBrush(double value) {
    final selected = _state.selectedRegion;
    if (selected == null || selected.shape != MosaicShape.brush) return;
    _commit(
      _withResizedBrush(_state, selected, value),
      DerivativeEditStep.drag,
    );
  }

  static DerivativeEditorState _withResizedBrush(
    DerivativeEditorState state,
    MosaicRegion selected,
    double value,
  ) => state.withRegions([
    for (final region in state.regions)
      region.id == selected.id
          ? resizeMosaicBrushRegion(
              selected: region,
              brushSizeRatio: value,
            ).normalized()
          : region,
  ]);

  void nudgeSelectedRegion(Offset delta) {
    final selected = _state.selectedRegion;
    if (selected == null || selected.locked) return;
    final moved = moveMosaicRegion(selected: selected, delta: delta);
    if (moved != null) updateRegion(moved, step: DerivativeEditStep.drag);
  }

  /// 用当前图片的区域覆盖其他图片的区域，遮里还是遮外也一并带过去。
  void applyRegionsToAllImages() {
    final DerivativeImageEdits(:regions, :invertsMask) = _state.current;
    _commit(
      _state.copyWith(
        images: [
          for (final image in _state.images)
            image.copyWith(regions: regions, invertsMask: invertsMask),
        ],
      ),
      DerivativeEditStep.discrete,
    );
  }
}
