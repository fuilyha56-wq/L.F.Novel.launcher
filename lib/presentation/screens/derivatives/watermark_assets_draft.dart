import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/utils/app_logger.dart';
import '../../../core/watermark/watermark_tone.dart';
import '../../../data/models/watermark/watermark_library.dart';
import '../../../data/models/watermark/watermark_preset.dart';
import '../../../data/services/watermark/watermark_assets.dart';
import 'derivative_preview_images.dart';

/// 编辑器内多图层水印的 V2 Logo 资产管理：按内容哈希租约持有、解码预览并生成导出快照。
class WatermarkAssetsDraft extends ChangeNotifier {
  WatermarkAssetsDraft({
    required WatermarkAssets assets,
    required DerivativePreviewDecoder decode,
  }) : _assets = assets,
       _decode = decode,
       _lease = assets.retain(const []);

  static const _logTag = 'WatermarkAssetsDraft';
  static const _maxPreviewPixels = 32000000;

  final WatermarkAssets _assets;
  final DerivativePreviewDecoder _decode;
  final WatermarkAssetLease _lease;

  final _bytes = <String, Uint8List>{};
  final _images = <String, ui.Image>{};
  final _luminance = <String, WatermarkLogoLuminance?>{};
  final _unsavedImports = <String>{};

  Set<String> _requested = {};
  int _generation = 0;
  int _version = 0;
  Future<void> _pendingLoads = Future.value();
  bool _disposed = false;

  /// 版本号在任意预览图或亮度更新时递增，供自动判定缓存失效。
  int get version => _version;

  /// 本次编辑中新导入但尚未写入水印库的 Logo 资产。
  bool get hasUnsavedPick => _unsavedImports.isNotEmpty;

  Map<String, ui.Image> get images => Map.unmodifiable(_images);
  Map<String, WatermarkLogoLuminance?> get luminance =>
      Map.unmodifiable(_luminance);
  Set<String> get availableAssetIds => _images.keys.toSet();

  bool isAvailable(String? assetId) =>
      assetId != null && _images.containsKey(assetId);

  void retain(Iterable<String> assetIds) {
    if (_disposed) return;
    _lease.retain(assetIds);
  }

  /// 同步当前预设可见 Logo 所需的预览资源；未引用的预览图会被释放，但租约保留到编辑器关闭。
  void syncNeeded(Iterable<String> assetIds) {
    if (_disposed) return;
    final needed = assetIds.toSet();
    _lease.retain(needed);
    if (needed.length == _requested.length && _requested.containsAll(needed)) {
      return;
    }
    _requested = needed;
    final generation = ++_generation;
    _pendingLoads = _pendingLoads.then((_) => _loadAssets(generation, needed));
  }

  /// 强制重新检查缺失资产（例如重新导入损坏或丢失的同哈希文件后）。
  void refresh(Iterable<String> assetIds) {
    if (_disposed) return;
    final needed = assetIds.toSet();
    _requested = needed;
    final generation = ++_generation;
    _pendingLoads = _pendingLoads.then((_) => _loadAssets(generation, needed));
  }

  Future<void> _loadAssets(int generation, Set<String> needed) async {
    if (_disposed || generation != _generation) return;
    var changed = false;
    for (final id in _images.keys.toList()) {
      if (needed.contains(id)) continue;
      _images.remove(id)?.dispose();
      _bytes.remove(id);
      _luminance.remove(id);
      changed = true;
    }
    var pixels = _images.values.fold<int>(
      0,
      (sum, image) => sum + image.width * image.height,
    );
    for (final id in needed) {
      if (_disposed || generation != _generation) return;
      if (_images.containsKey(id)) continue;
      ui.Image? pending;
      try {
        final bytes = await _assets.read(id);
        if (_disposed || generation != _generation) return;
        pending = await _decode(bytes, requireStatic: true);
        if (_disposed || generation != _generation) {
          pending.dispose();
          return;
        }
        if (pixels + pending.width * pending.height > _maxPreviewPixels) {
          pending.dispose();
          pending = null;
          continue;
        }
        pixels += pending.width * pending.height;
        _bytes[id] = bytes;
        _images[id] = pending;
        _luminance.remove(id);
        pending = null;
        changed = true;
        unawaited(_measureLuminance(id, bytes));
      } on Object catch (error) {
        AppLogger.w('Watermark logo asset $id is unavailable: $error', _logTag);
      } finally {
        pending?.dispose();
      }
    }
    if (changed && !_disposed && generation == _generation) {
      _bumpAndNotify();
    }
  }

  /// 选择并导入一张 Logo 到 V2 内容寻址资产库；用户取消时返回 null。
  Future<String?> pickAndImport(String dialogTitle) async {
    final path = await _assets.logos.pickSource(dialogTitle: dialogTitle);
    if (path == null || _disposed) return null;
    // 导入期间可能关闭编辑器，使用独立临时租约避免写入阶段撞上已释放的会话租约。
    final importLease = _assets.retain(const []);
    try {
      final id = await _assets.importLogo(path, importLease);
      if (_disposed) return null;
      final bytes = await _assets.read(id);
      if (_disposed) return null;
      final image = await _decode(bytes, requireStatic: true);
      if (_disposed) {
        image.dispose();
        return null;
      }
      _lease.retain([id]);
      _images.remove(id)?.dispose();
      _bytes[id] = bytes;
      _images[id] = image;
      _luminance.remove(id);
      _requested = {..._requested, id};
      _unsavedImports.add(id);
      _bumpAndNotify();
      unawaited(_measureLuminance(id, bytes));
      return id;
    } finally {
      await importLease.close();
    }
  }

  /// 为当前预设构造不可变字节快照，提交保存或批量队列后即使编辑器关闭也可安全渲染。
  Map<String, Uint8List> snapshotLoaded(WatermarkPreset preset) {
    final result = <String, Uint8List>{};
    for (final layer in preset.visibleLogos) {
      final id = layer.assetId;
      if (id == null) continue;
      final bytes = _bytes[id];
      if (bytes != null) result[id] = bytes;
    }
    return Map.unmodifiable(result);
  }

  /// 已保存到水印库的资产不再算作未保存的草稿导入。
  void markLibrarySaved(WatermarkLibraryV2 library) {
    if (_disposed || _unsavedImports.isEmpty) return;
    final before = _unsavedImports.length;
    _unsavedImports.removeAll(library.assetIds);
    if (_unsavedImports.length != before) {
      notifyListeners();
    }
  }

  void clearUnsavedMark() {
    if (_disposed || _unsavedImports.isEmpty) return;
    _unsavedImports.clear();
    notifyListeners();
  }

  Future<void> _measureLuminance(String id, Uint8List bytes) async {
    try {
      final luminance = await WatermarkLogoLuminance.fromEncoded(bytes);
      if (_disposed || !identical(_bytes[id], bytes)) return;
      _luminance[id] = luminance;
      _bumpAndNotify();
    } on Object catch (error, stackTrace) {
      AppLogger.e(
        'Failed to measure watermark logo luminance',
        error,
        stackTrace,
        _logTag,
      );
    }
  }

  void _bumpAndNotify() {
    _version++;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    _bytes.clear();
    _luminance.clear();
    unawaited(_pendingLoads.whenComplete(_lease.close));
    super.dispose();
  }
}
