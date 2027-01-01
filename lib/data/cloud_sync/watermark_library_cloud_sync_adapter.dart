import 'dart:convert';
import 'dart:typed_data';

import '../../core/cloud_sync/change_review.dart';
import '../../core/storage/local_storage_service.dart';
import '../../core/watermark/watermark_logo_service.dart';
import '../models/watermark/watermark_library.dart';
import '../models/watermark/watermark_preset.dart';
import '../services/watermark/watermark_assets.dart';
import 'cloud_sync_data_adapter.dart';
import 'portable_sync_record.dart';
import 'review/record_review_section.dart';
import 'review/record_shape.dart';
import 'review/review_section.dart';
import 'review/silent_review_section.dart';

/// Syncs Watermark Library V2 presets, their content-addressed deduplicated
/// logo assets, and the generated-copy watermark preference while leaving V1
/// portable settings backward compatible.
class WatermarkLibraryCloudSyncAdapter extends ValidatingCloudSyncDataAdapter
    implements CloudSyncReviewableAdapter {
  WatermarkLibraryCloudSyncAdapter(this._storage, this._assets);

  static const _libraryRecordId = 'library';
  static const _saveGeneratedCopyRecordId = 'save-generated-copy';
  static const _assetRecordPrefix = 'asset:';

  final LocalStorageService _storage;
  final WatermarkAssets _assets;
  Map<String, Uint8List>? _preparedAssets;
  List<PortableSyncRecord>? _preparedRecords;

  @override
  String get id => 'watermark-library';

  @override
  Set<String> get allowedKinds => const {'library', 'asset', 'preference'};

  @override
  List<ReviewSection> get reviewSections => [
    SilentReviewSection(
      CloudSyncItemCategory.settings,
      belongs: (record) => record.kind == 'asset',
      returnsOnceRemoved: (_) => true,
    ),
    RecordReviewSection(
      CloudSyncItemCategory.settings,
      id,
      (record) => record.kind == 'preference'
          ? RecordShape(
              CloudSyncItemType.watermark,
              title: (_) => null,
              fields: const {
                'saveGeneratedCopy': RecordField(CloudSyncDetailField.enabled),
              },
              ignoredKeys: const {'version'},
            )
          : RecordShape(
              CloudSyncItemType.watermark,
              title: (_) => null,
              fields: const {
                'library': RecordField(
                  CloudSyncDetailField.other,
                  show: unreadable,
                ),
              },
              ignoredKeys: const {'version'},
            ),
    ),
  ];

  @override
  Stream<PortableSyncRecord> exportRecords() async* {
    final rawCopy = _storage.getSetting<Object?>(
      WatermarkLibraryV2.saveGeneratedCopyKey,
    );
    if (rawCopy is bool) {
      yield PortableSyncRecord(
        adapterId: id,
        id: _saveGeneratedCopyRecordId,
        kind: 'preference',
        data: {'version': 1, 'saveGeneratedCopy': rawCopy},
      );
    }

    final rawLibrary = _storage.getSetting<Object?>(WatermarkLibraryV2.key);
    if (rawLibrary is! String || rawLibrary.isEmpty) return;

    final WatermarkLibraryV2 library;
    try {
      library = WatermarkLibraryV2.decode(rawLibrary);
    } on FormatException {
      throw const CloudSyncPreflightException(
        'Watermark library V2 is corrupted and cannot be backed up',
      );
    }

    yield PortableSyncRecord(
      adapterId: id,
      id: _libraryRecordId,
      kind: 'library',
      data: {
        'version': 1,
        'library': jsonDecode(library.encode()) as Map<String, dynamic>,
      },
    );

    final assetIds = library.assetIds.toList()..sort();
    for (final assetId in assetIds) {
      if (!await _assets.exists(assetId)) continue;
      final Uint8List bytes;
      try {
        bytes = await _assets.read(assetId);
      } on WatermarkLogoException {
        continue;
      }
      yield PortableSyncRecord(
        adapterId: id,
        id: '$_assetRecordPrefix$assetId',
        kind: 'asset',
        data: {'version': 1, 'assetId': assetId},
        resource: PortableSyncResource(
          relativePath: 'watermark-assets/$assetId',
          mediaType: _mediaTypeFor(assetId),
          length: bytes.length,
          openRead: () => Stream.value(bytes),
        ),
      );
    }
  }

  @override
  Future<void> preflight(List<PortableSyncRecord> records) async {
    _preparedAssets = null;
    _preparedRecords = null;
    await super.preflight(records);
    _preparedAssets = await _readAndValidateAssets(records);
    _preparedRecords = records;
  }

  @override
  void validateRecord(PortableSyncRecord record) {
    switch (record.kind) {
      case 'library':
        _validateLibraryRecord(record);
      case 'preference':
        _validatePreferenceRecord(record);
      case 'asset':
        _validateAssetRecord(record);
    }
  }

  void _validateLibraryRecord(PortableSyncRecord record) {
    if (record.deleted) {
      if (record.id != _libraryRecordId ||
          record.resource != null ||
          record.data.isNotEmpty) {
        throw const CloudSyncPreflightException(
          'Invalid watermark library tombstone',
        );
      }
      return;
    }
    if (record.id != _libraryRecordId ||
        record.resource != null ||
        record.data.keys.toSet().difference(const {
          'version',
          'library',
        }).isNotEmpty ||
        record.data['version'] != 1 ||
        record.data['library'] is! Map) {
      throw const CloudSyncPreflightException(
        'Invalid watermark library backup',
      );
    }
    try {
      WatermarkLibraryV2.decode(jsonEncode(record.data['library']));
    } on FormatException {
      throw const CloudSyncPreflightException(
        'Watermark library payload failed schema validation',
      );
    }
  }

  void _validatePreferenceRecord(PortableSyncRecord record) {
    if (record.deleted) {
      if (record.id != _saveGeneratedCopyRecordId ||
          record.resource != null ||
          record.data.isNotEmpty) {
        throw const CloudSyncPreflightException(
          'Invalid watermark preference tombstone',
        );
      }
      return;
    }
    if (record.id != _saveGeneratedCopyRecordId ||
        record.resource != null ||
        record.data.keys.toSet().difference(const {
          'version',
          'saveGeneratedCopy',
        }).isNotEmpty ||
        record.data['version'] != 1 ||
        record.data['saveGeneratedCopy'] is! bool) {
      throw const CloudSyncPreflightException(
        'Invalid watermark preference backup',
      );
    }
  }

  void _validateAssetRecord(PortableSyncRecord record) {
    if (!record.id.startsWith(_assetRecordPrefix)) {
      throw const CloudSyncPreflightException(
        'Invalid watermark asset record id',
      );
    }
    final assetId = record.id.substring(_assetRecordPrefix.length);
    if (!WatermarkLayer.assetPattern.hasMatch(assetId)) {
      throw const CloudSyncPreflightException(
        'Invalid watermark asset identity',
      );
    }
    if (record.deleted) {
      if (record.resource != null || record.data.isNotEmpty) {
        throw const CloudSyncPreflightException(
          'Invalid watermark asset tombstone',
        );
      }
      return;
    }
    final resource = record.resource;
    if (record.data.keys.toSet().difference(const {
          'version',
          'assetId',
        }).isNotEmpty ||
        record.data['version'] != 1 ||
        record.data['assetId'] != assetId ||
        resource == null ||
        resource.relativePath != 'watermark-assets/$assetId' ||
        resource.mediaType != _mediaTypeFor(assetId) ||
        resource.length <= 0 ||
        resource.length > WatermarkAssets.maxFileBytes) {
      throw const CloudSyncPreflightException('Invalid watermark asset backup');
    }
  }

  @override
  Future<void> apply(List<PortableSyncRecord> records) async {
    if (records.isEmpty) return;
    final assetsById = identical(records, _preparedRecords)
        ? _preparedAssets!
        : await _readAndValidateAssets(records);
    _preparedAssets = null;
    _preparedRecords = null;

    final lease = _assets.retain(assetsById.keys);
    try {
      for (final entry in assetsById.entries) {
        await _assets.importBytes(
          entry.value,
          lease,
          expectedExtension: _extensionOf(entry.key),
        );
      }
      for (final record in records) {
        if (record.kind == 'library') {
          if (record.deleted) {
            await _assets.deleteLibrary();
          } else {
            final library = WatermarkLibraryV2.decode(
              jsonEncode(record.data['library']),
            );
            await _assets.commit(
              library,
              expected: _storage.getSetting<Object?>(WatermarkLibraryV2.key),
            );
          }
        } else if (record.kind == 'preference') {
          if (record.deleted) {
            await _storage.deleteSetting(
              WatermarkLibraryV2.saveGeneratedCopyKey,
            );
          } else {
            await _storage.setSetting(
              WatermarkLibraryV2.saveGeneratedCopyKey,
              record.data['saveGeneratedCopy']! as bool,
            );
          }
        }
      }
    } finally {
      await lease.close();
    }
  }

  Future<Map<String, Uint8List>> _readAndValidateAssets(
    List<PortableSyncRecord> records,
  ) async {
    final result = <String, Uint8List>{};
    for (final record in records) {
      if (record.kind != 'asset' || record.deleted) continue;
      final assetId = record.data['assetId']! as String;
      final resource = record.resource!;
      final bytes = await _readBounded(resource);
      if (WatermarkAssets.identify(bytes) != assetId) {
        throw CloudSyncPreflightException(
          'Watermark asset $assetId digest does not match its content',
        );
      }
      try {
        await _assets.logos.validate(
          bytes,
          expectedExtension: _extensionOf(assetId),
        );
      } on WatermarkLogoException catch (error) {
        throw CloudSyncPreflightException(
          'Watermark asset $assetId is invalid: ${error.message}',
        );
      }
      result[assetId] = bytes;
    }
    return result;
  }

  Future<Uint8List> _readBounded(PortableSyncResource resource) async {
    final builder = BytesBuilder(copy: false);
    var length = 0;
    await for (final chunk in resource.openRead()) {
      length += chunk.length;
      if (length > resource.length || length > WatermarkAssets.maxFileBytes) {
        throw const CloudSyncPreflightException(
          'Watermark asset length exceeds its declaration',
        );
      }
      builder.add(chunk);
    }
    if (length != resource.length) {
      throw const CloudSyncPreflightException(
        'Watermark asset length does not match its declaration',
      );
    }
    return builder.takeBytes();
  }

  static String _extensionOf(String assetId) => assetId.split('.').last;

  static String _mediaTypeFor(String assetId) => switch (_extensionOf(assetId)) {
    'png' => 'image/png',
    'jpg' => 'image/jpeg',
    'webp' => 'image/webp',
    _ => throw const CloudSyncPreflightException('Unsupported watermark asset'),
  };
}
