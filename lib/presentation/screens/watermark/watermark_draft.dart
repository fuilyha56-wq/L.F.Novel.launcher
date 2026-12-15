import 'package:flutter/material.dart';

import '../../../core/watermark/watermark_auto_placement.dart';
import '../../../data/models/watermark/watermark_library.dart';
import '../../../data/models/watermark/watermark_preset.dart';
import '../../../data/models/watermark/watermark_settings.dart';

typedef _Step = ({WatermarkPreset preset, String selected});

/// Neither selecting a preset nor exporting a copy changes activeId/defaultId.
class WatermarkDraft extends ChangeNotifier {
  WatermarkDraft(this.library) {
    _current = (
      preset: library.active,
      selected: library.active.layers.first.id,
    );
  }

  WatermarkLibraryV2 library;
  late _Step _current;
  final _undo = <_Step>[];
  final _redo = <_Step>[];
  _Step? _dragOrigin;
  WatermarkMirror? dragMirror;
  WatermarkPreset get preset => _current.preset;
  WatermarkLayer get selected => preset.layer(_current.selected);
  bool get dirty => !library.presets.contains(preset);
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  WatermarkLayoutKind previewKind = WatermarkLayoutKind.universal;
  WatermarkLayoutKind get kind => preset.direction(previewKind);
  String get anchor =>
      preset.groupFor(selected.id)?.anchorLayerId ?? selected.id;

  WatermarkLayout get layout {
    final placement = selected.placements[kind]!;
    final group = preset.layer(anchor).placements[kind]!;
    final projected = placement.copyWith(
      anchor: group.anchor,
      marginRatio: group.marginRatio,
      offsetXRatio: group.offsetXRatio,
      offsetYRatio: group.offsetYRatio,
    );
    return WatermarkLayout(textPlacement: projected, logoPlacement: projected);
  }

  void rebase(WatermarkLibraryV2 value) {
    library = value;
    notifyListeners();
  }

  void switchTo(WatermarkLibraryV2 value, String id) {
    final next = value.byId(id);
    final previous = _current.selected;
    library = value;
    _current = (
      preset: next,
      selected: next.layers.any((l) => l.id == previous)
          ? previous
          : next.layers.first.id,
    );
    _undo.clear();
    _redo.clear();
    _dragOrigin = null;
    dragMirror = null;
    notifyListeners();
  }

  void select(String id) {
    if (id == selected.id) return;
    _current = (preset: preset, selected: id);
    notifyListeners();
  }

  void _record(_Step value) {
    _undo.add(value);
    if (_undo.length > 50) _undo.removeAt(0);
    _redo.clear();
  }

  void change(WatermarkPreset value, {String? select}) {
    if (_dragOrigin == null) _record(_current);
    final target = select ?? selected.id;
    _current = (
      preset: value,
      selected: value.layers.any((l) => l.id == target)
          ? target
          : value.layers.first.id,
    );
    notifyListeners();
  }

  void undo() {
    if (!canUndo) return;
    _redo.add(_current);
    _current = _undo.removeLast();
    notifyListeners();
  }

  void redo() {
    if (!canRedo) return;
    _undo.add(_current);
    _current = _redo.removeLast();
    notifyListeners();
  }

  void reset() {
    final template = library.template;
    change(
      template.id == preset.id
          ? template
          : template.duplicate(preset.name).copyWith(id: preset.id),
    );
  }

  void add(WatermarkLayerKind kind, {WatermarkLayer? source}) {
    final next = preset.add(kind, source: source);
    change(next, select: next.layers.last.id);
  }

  void editStyle(WatermarkSettings value) {
    final layer = selected.text != null
        ? selected.copyWith(text: value.textStyle)
        : selected.copyWith(logo: value.logoStyle);
    change(
      preset
          .replace(layer)
          .copyWith(
            autoPlacement: value.autoPlacement,
            rememberLayoutsByOrientation: value.rememberLayoutsByOrientation,
          ),
    );
  }

  void editLayout(WatermarkLayout value) {
    final placement = selected.text != null
        ? value.textPlacement
        : value.logoPlacement;
    final group = preset.layer(anchor).placements[kind]!;
    final updated = preset.place(
      anchor,
      kind,
      group.copyWith(
        anchor: placement.anchor,
        marginRatio: placement.marginRatio,
        offsetXRatio: placement.offsetXRatio,
        offsetYRatio: placement.offsetYRatio,
      ),
    );
    change(
      updated.place(
        selected.id,
        kind,
        updated
            .layer(selected.id)
            .placements[kind]!
            .copyWith(sizeRatio: placement.sizeRatio),
      ),
    );
  }

  void startDrag(WatermarkMirror mirror) {
    _dragOrigin = _current;
    dragMirror = mirror;
  }

  void endDrag() {
    if (_dragOrigin case final before? when before.preset != preset) {
      _record(before);
    }
    _dragOrigin = null;
    dragMirror = null;
    notifyListeners();
  }

  void move(Offset delta, WatermarkMirror mirror) {
    final ratioDelta = (dragMirror ?? mirror).delta(delta);
    final placement = preset.layer(anchor).placements[kind]!;
    change(
      preset.place(
        anchor,
        kind,
        placement.copyWith(
          offsetXRatio: (placement.offsetXRatio + ratioDelta.dx).clamp(
            -0.5,
            0.5,
          ),
          offsetYRatio: (placement.offsetYRatio + ratioDelta.dy).clamp(
            -0.5,
            0.5,
          ),
        ),
      ),
    );
  }
}
