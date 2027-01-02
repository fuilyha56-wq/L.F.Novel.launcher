import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../../core/storage/local_storage_service.dart';
import '../../../core/watermark/watermark_logo_service.dart';
import '../../models/watermark/watermark_library.dart';
import '../../models/watermark/watermark_preset.dart';

/// V1 files are never moved or collected. V2 assets are named by content;
/// owning the file name is enough to reopen a resource after a path change.
class WatermarkAssets {
  WatermarkAssets(this.storage, this.logos, {this.baseDirectory})
    : _memoryFiles = null,
      _memoryReaders = null,
      _memoryRetired = null;

  /// In-memory V2 asset store for widget tests running under FakeAsync.
  @visibleForTesting
  WatermarkAssets.memory(this.storage, this.logos)
    : baseDirectory = null,
      _memoryFiles = <String, Uint8List>{},
      _memoryReaders = <String, int>{},
      _memoryRetired = <String>{};

  final LocalStorageService storage;
  final WatermarkLogoService logos;
  final Directory? baseDirectory;
  final Map<String, Uint8List>? _memoryFiles;
  final Map<String, int>? _memoryReaders;
  final Set<String>? _memoryRetired;
  Future<void>? _memoryTail;
  static const maxFileBytes = 32 * 1024 * 1024;
  static const maxSnapshotBytes = 128 * 1024 * 1024;

  // Share serialization and leases across provider invalidations (e.g. cloud restore).
  static Future<void>? _tail;
  static final _readers = <String, int>{};
  static final _retired = <String>{};

  Map<String, int> get _activeReaders => _memoryReaders ?? _readers;
  Set<String> get _activeRetired => _memoryRetired ?? _retired;

  Future<T> _serial<T>(Future<T> Function() action) {
    final currentTail = _memoryFiles != null ? _memoryTail : _tail;
    final next = (currentTail ?? Future<void>.value()).then<T>((_) => action());
    late final Future<void> tail;
    void finished() {
      if (_memoryFiles != null) {
        if (identical(tail, _memoryTail)) _memoryTail = null;
      } else {
        if (identical(tail, _tail)) _tail = null;
      }
    }

    tail = next.then<void>(
      (_) => finished(),
      onError: (Object _) => finished(),
    );
    if (_memoryFiles != null) {
      _memoryTail = tail;
    } else {
      _tail = tail;
    }
    return next;
  }

  Future<File> _file(String id) async {
    if (!WatermarkLayer.assetPattern.hasMatch(id)) {
      throw const WatermarkLogoException('Invalid asset id');
    }
    final root = baseDirectory ?? await getApplicationSupportDirectory();
    return File(p.join(root.path, 'watermark', 'assets-v2', id));
  }

  static String identify(Uint8List bytes) {
    final ext = switch (bytes.first) {
      0x89 => 'png',
      0xff => 'jpg',
      _ => 'webp',
    };
    return '${sha256.convert(bytes)}.$ext';
  }

  Future<bool> exists(String id) async {
    if (!WatermarkLayer.assetPattern.hasMatch(id)) {
      throw const WatermarkLogoException('Invalid asset id');
    }
    if (_memoryFiles case final memory?) return memory.containsKey(id);
    return (await _file(id)).exists();
  }

  Future<Uint8List> read(String id) async {
    if (!WatermarkLayer.assetPattern.hasMatch(id)) {
      throw const WatermarkLogoException('Invalid asset id');
    }
    if (_memoryFiles case final memory?) {
      final bytes = memory[id];
      if (bytes == null ||
          bytes.isEmpty ||
          bytes.length > maxFileBytes ||
          identify(bytes) != id) {
        throw const WatermarkLogoException('Missing or corrupted logo');
      }
      return bytes.asUnmodifiableView();
    }
    final file = await _file(id);
    if (await file.length() > maxFileBytes) {
      throw const WatermarkLogoException('Oversized logo');
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty || bytes.length > maxFileBytes || identify(bytes) != id) {
      throw const WatermarkLogoException('Missing or corrupted logo');
    }
    return bytes.asUnmodifiableView();
  }

  Future<Map<String, Uint8List>> snapshot(WatermarkPreset preset) async {
    final result = <String, Uint8List>{};
    var total = 0;
    for (final l in preset.visibleLogos) {
      final id = l.assetId;
      if (id == null) {
        throw const WatermarkLogoException('Unbound watermark logo');
      }
      if (result.containsKey(id)) continue;
      final bytes = await read(id);
      total += bytes.length;
      if (total > maxSnapshotBytes) {
        throw const WatermarkLogoException('Oversized logo set');
      }
      result[id] = bytes;
    }
    return Map.unmodifiable(result);
  }

  WatermarkAssetLease retain(Iterable<String> ids) =>
      WatermarkAssetLease._(this)..retain(ids);

  Future<String> importLogo(String path, WatermarkAssetLease lease) async {
    final bytes = await logos.readValidated(path);
    return _importValidatedBytes(bytes, lease);
  }

  /// Imports already-loaded logo bytes after validating format, size and pixels.
  Future<String> importBytes(
    Uint8List bytes,
    WatermarkAssetLease lease, {
    String? expectedExtension,
  }) async {
    await logos.validate(bytes, expectedExtension: expectedExtension);
    return _importValidatedBytes(bytes, lease);
  }

  Future<String> _importValidatedBytes(
    Uint8List bytes,
    WatermarkAssetLease lease,
  ) {
    final id = identify(bytes);
    return _serial(() async {
      lease.retain([id]);
      if (_memoryFiles case final memory?) {
        memory[id] = Uint8List.fromList(bytes);
        _activeRetired.add(id); // Cancelled drafts are reclaimed on release.
        return id;
      }
      final target = await _file(id);
      if (await target.exists()) {
        try {
          await read(id);
          return id;
        } on WatermarkLogoException {
          // The user re-selected or restored the asset; atomically repair it.
        }
      }
      await target.parent.create(recursive: true);
      final temp = File('${target.path}.${const Uuid().v4()}.importing');
      try {
        await temp.writeAsBytes(bytes, flush: true);
        if (identify(await temp.readAsBytes()) != id) {
          throw const WatermarkLogoException('Logo write failed');
        }
        await temp.rename(target.path);
        _activeRetired.add(id); // Cancelled drafts are reclaimed on release.
        return id;
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    });
  }

  /// Deletes the stored V2 library and collects any unreferenced logo assets.
  Future<void> deleteLibrary() => _serial(() async {
    const key = WatermarkLibraryV2.key;
    final previous = storage.getSetting<Object?>(key);
    if (previous is String) {
      try {
        _activeRetired.addAll(WatermarkLibraryV2.decode(previous).assetIds);
      } on FormatException {
        // Keep damaged library's assets untouched on disk.
      }
    }
    await storage.deleteSetting(key);
    await _collect();
  });

  /// Compare-and-set the exact stored revision and check the canonical encoding
  /// both before and after the write. Never overwrite a newer active preset.
  Future<void> commit(
    WatermarkLibraryV2 library, {
    required Object? expected,
    bool repair = false,
  }) => _serial(() async {
    const key = WatermarkLibraryV2.key;
    final previous = storage.getSetting<Object?>(key);
    if (previous != expected) throw StateError('Stale watermark library');
    final encoded = library.encode();
    if (WatermarkLibraryV2.decode(encoded).encode() != encoded) {
      throw const FormatException('Invalid watermark library');
    }
    final priorIds = !repair && previous is String
        ? WatermarkLibraryV2.decode(previous).assetIds
        : <String>{};
    if (repair && previous != null) {
      await storage.setSetting('${key}_recovery', previous);
    }
    await storage.setSetting(key, encoded);
    if (storage.getSetting<Object?>(key) != encoded) {
      throw StateError('Watermark library read-back failed');
    }
    _activeRetired.addAll(priorIds.difference(library.assetIds));
    _activeRetired.removeAll(library.assetIds);
    await _collect();
  });

  Future<void> _collect() async {
    final retired = _activeRetired;
    if (retired.isEmpty) return;
    final raw = storage.getSetting<Object?>(WatermarkLibraryV2.key);
    if (raw != null && raw is! String) return;
    try {
      if (raw is String) {
        retired.removeAll(WatermarkLibraryV2.decode(raw).assetIds);
      }
    } on FormatException {
      return; // Keep all assets of a damaged library for recovery.
    }
    final readers = _activeReaders;
    if (_memoryFiles case final memory?) {
      for (final id in retired.toList()) {
        if (readers.containsKey(id)) continue;
        memory.remove(id);
        retired.remove(id);
      }
      return;
    }
    for (final id in retired.toList()) {
      if (readers.containsKey(id)) continue;
      try {
        final target = await _file(id);
        final exists = await target.exists();
        if (readers.containsKey(id)) continue;
        if (exists) await target.delete();
        retired.remove(id);
      } on Exception {
        // Directory lookup and deletion can fail after persistence has already
        // succeeded. Keep this asset for a later collection attempt.
      }
    }
  }
}

/// An editor holds a lease for its entire lifetime, including undo/redo, any
/// pending decode, and export. Owners of saved copies take independent leases.
class WatermarkAssetLease {
  WatermarkAssetLease._(this._owner);
  final WatermarkAssets _owner;
  final _ids = <String>{};
  bool _closed = false;
  void retain(Iterable<String> ids) {
    if (_closed) throw StateError('Watermark editor closed');
    final readers = _owner._activeReaders;
    for (final id in ids) {
      if (_ids.add(id)) readers[id] = (readers[id] ?? 0) + 1;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final readers = _owner._activeReaders;
    for (final id in _ids) {
      final count = readers[id]!;
      if (count == 1) {
        readers.remove(id);
      } else {
        readers[id] = count - 1;
      }
    }
    if (_ids.isNotEmpty) await _owner._serial(_owner._collect);
  }
}
