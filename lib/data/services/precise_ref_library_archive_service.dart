import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart' show ZipFileEncoder;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/enums/precise_ref_type.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/file_system_error_summary.dart';
import '../../core/utils/isolate_pool.dart';
import '../models/precise_ref/precise_ref_library_entry.dart';
import '../models/precise_ref/precise_ref_type_codec.dart';
import 'image_zip_archive.dart';
import 'precise_ref_library_storage_service.dart';

class PreciseRefLibraryArchiveService {
  const PreciseRefLibraryArchiveService(
    this._storage, {
    String? stagingRootPath,
  }) : _stagingRootPath = stagingRootPath;

  static const extension = 'naipreciseref';
  static const importExtensions = [extension, 'zip'];
  static const _format = 'nai-precise-reference-library';
  static const _version = 1;
  static const _manifestPath = 'manifest.json';
  static const _maxEntries = ImageZipArchive.maxImages;
  static const _maxManifestBytes = 2 * 1024 * 1024;
  static const _maxImageBytes = ImageZipArchive.maxImageBytes;

  final PreciseRefLibraryStorageService _storage;
  final String? _stagingRootPath;

  Future<void> exportToPath({
    required List<PreciseRefLibraryEntry> entries,
    required String outputPath,
  }) async {
    if (entries.isEmpty) {
      throw StateError('No precise references were selected');
    }

    final records = <Map<String, Object?>>[];
    final resources = <String, File>{};
    for (final entry in entries) {
      final source = File(entry.imagePath);
      if (!await source.exists()) {
        throw FileSystemException(
          'Precise reference image is missing',
          entry.imagePath,
        );
      }
      final length = await source.length();
      if (length <= 0 || length > _maxImageBytes) {
        throw FormatException(
          'Invalid precise reference image size: ${entry.id}',
        );
      }
      final resource = 'images/${entry.id}${p.extension(entry.imagePath)}';
      if (resources.containsKey(resource)) {
        throw FormatException(
          'Duplicate precise reference resource: $resource',
        );
      }
      final digest = await sha256.bind(source.openRead()).first;
      resources[resource] = source;
      records.add({
        'id': entry.id,
        'name': entry.name,
        ...encodePreciseRefType(
          entry.type,
          preferSameOutfit: entry.preferSameOutfit,
        ),
        'strength': entry.strength,
        'fidelity': entry.fidelity,
        'isFavorite': entry.isFavorite,
        'usedCount': entry.usedCount,
        'lastUsedAt': entry.lastUsedAt?.toUtc().toIso8601String(),
        'createdAt': entry.createdAt.toUtc().toIso8601String(),
        'resource': resource,
        'length': length,
        'sha256': digest.toString(),
      });
    }

    final output = File(outputPath);
    await output.parent.create(recursive: true);
    final suffix = DateTime.now().microsecondsSinceEpoch;
    final staging = File('${output.path}.$suffix.part');
    final manifestFile = File('${output.path}.$suffix.manifest');
    final manifest = jsonEncode({
      'format': _format,
      'version': _version,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'entries': records,
    });
    await manifestFile.writeAsString(manifest, encoding: utf8, flush: true);

    final encoder = ZipFileEncoder();
    var opened = false;
    try {
      encoder.create(staging.path);
      opened = true;
      await encoder.addFile(manifestFile, _manifestPath);
      for (final resource in resources.entries) {
        await encoder.addFile(resource.value, resource.key);
      }
      await encoder.close();
      opened = false;
      if (await output.exists()) await output.delete();
      await staging.rename(output.path);
    } finally {
      if (opened) {
        try {
          await encoder.close();
        } on Object {
          // Preserve the original export failure.
        }
      }
      if (await staging.exists()) await staging.delete();
      if (await manifestFile.exists()) await manifestFile.delete();
    }
  }

  Future<List<PreciseRefLibraryEntry>> importFromPath(
    String archivePath,
  ) async {
    final staging = await _createStagingDirectory();
    try {
      final staged = await ComputeGate().runCompute(
        _stageVerifiedResources,
        _ArchiveStagingRequest(
          archivePath: archivePath,
          stagingPath: staging.path,
        ),
        debugLabel: 'precise-ref-archive-import',
      );
      return await _importStaged(staged);
    } finally {
      await _deleteStagingDirectory(staging);
    }
  }

  Future<List<PreciseRefLibraryEntry>> _importStaged(
    List<_StagedResource> staged,
  ) async {
    final imported = <PreciseRefLibraryEntry>[];
    try {
      for (final resource in staged) {
        final record = resource.record;
        final entry = await _storage.importPortableEntryStream(
          File(resource.path).openRead(),
          expectedLength: record.length,
          id: const Uuid().v4(),
          name: record.name,
          type: record.type,
          preferSameOutfit: record.preferSameOutfit,
          strength: record.strength,
          fidelity: record.fidelity,
          isFavorite: record.isFavorite,
          usedCount: record.usedCount,
          lastUsedAt: record.lastUsedAt,
          createdAt: record.createdAt,
        );
        imported.add(entry);
      }
      return imported;
    } catch (_) {
      for (final entry in imported.reversed) {
        await _storage.deleteEntry(entry.id);
      }
      rethrow;
    }
  }

  Future<Directory> _createStagingDirectory() async {
    final rootPath = _stagingRootPath;
    final root = rootPath == null
        ? Directory.systemTemp
        : await Directory(rootPath).create(recursive: true);
    return root.createTemp('precise_ref_import_');
  }

  static Future<void> _deleteStagingDirectory(Directory staging) async {
    try {
      if (await staging.exists()) await staging.delete(recursive: true);
    } on FileSystemException catch (error) {
      // 暂存副本只是导入中转，清理失败不能改写已经确定的导入结果
      AppLogger.w(
        'Failed to delete precise reference import staging: ${fileSystemErrorSummary(error)}',
        'PreciseRefLibrary',
      );
    }
  }

  // 按路径在后台读取并落盘暂存，只回传清单与路径，整档字节不跨 isolate 复制
  static Future<List<_StagedResource>> _stageVerifiedResources(
    _ArchiveStagingRequest request,
  ) => ImageZipArchive.read(request.archivePath, (files) async {
    final directory = files.remove('images/');
    if (directory != null && directory.size != 0) {
      throw const FormatException('Invalid precise reference directory');
    }
    final records = await _manifestRecords(files.remove(_manifestPath));
    if (files.length != records.length) {
      throw const FormatException('Unexpected precise reference resources');
    }
    final staged = <_StagedResource>[];
    for (final record in records) {
      final file = files.remove(record.resource);
      if (file == null ||
          !_isSafeResource(record.resource) ||
          file.size != record.length) {
        throw const FormatException('Invalid precise reference resource');
      }
      final target = File(
        p.join(request.stagingPath, '${staged.length}.resource'),
      );
      final header = await file.stage(target);
      PreciseRefLibraryStorageService.detectImageExtension(header);
      final digest = await sha256.bind(target.openRead()).first;
      if (digest.toString() != record.sha256) {
        throw const FormatException('Precise reference checksum mismatch');
      }
      staged.add(_StagedResource(record: record, path: target.path));
    }
    return staged;
  });

  static Future<List<_ArchiveRecord>> _manifestRecords(
    ImageZipEntry? manifestFile,
  ) async {
    if (manifestFile == null || manifestFile.size > _maxManifestBytes) {
      throw const FormatException('Invalid precise reference manifest');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in manifestFile.verifiedChunks()) {
      bytes.add(chunk);
    }
    final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (decoded is! Map<String, dynamic> ||
        decoded['format'] != _format ||
        decoded['version'] != _version ||
        decoded['entries'] is! List) {
      throw const FormatException('Unsupported precise reference archive');
    }
    final rawEntries = decoded['entries']! as List;
    if (rawEntries.isEmpty || rawEntries.length > _maxEntries) {
      throw const FormatException('Invalid precise reference entry count');
    }
    return rawEntries.map(_ArchiveRecord.parse).toList();
  }

  static bool _isSafeResource(String value) => RegExp(
    r'^images/[0-9a-f-]+\.(png|jpe?g|webp|gif|bmp)$',
    caseSensitive: false,
  ).hasMatch(value);
}

class _ArchiveStagingRequest {
  const _ArchiveStagingRequest({
    required this.archivePath,
    required this.stagingPath,
  });

  final String archivePath;
  final String stagingPath;
}

class _StagedResource {
  const _StagedResource({required this.record, required this.path});

  final _ArchiveRecord record;
  final String path;
}

class _ArchiveRecord {
  const _ArchiveRecord({
    required this.name,
    required this.type,
    required this.preferSameOutfit,
    required this.strength,
    required this.fidelity,
    required this.isFavorite,
    required this.usedCount,
    required this.lastUsedAt,
    required this.createdAt,
    required this.resource,
    required this.length,
    required this.sha256,
  });

  final String name;
  final PreciseRefType type;
  final bool? preferSameOutfit;
  final double strength;
  final double fidelity;
  final bool isFavorite;
  final int usedCount;
  final DateTime? lastUsedAt;
  final DateTime createdAt;
  final String resource;
  final int length;
  final String sha256;

  factory _ArchiveRecord.parse(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Invalid precise reference entry');
    }
    final settings = decodePreciseRefType(value);
    final lastUsedAt = value['lastUsedAt'];
    final createdAt = value['createdAt'];
    final parsedCreatedAt = createdAt is String
        ? DateTime.tryParse(createdAt)?.toUtc()
        : null;
    final parsedLastUsedAt = lastUsedAt is String
        ? DateTime.tryParse(lastUsedAt)?.toUtc()
        : null;
    final sourceId = value['id'];
    final strength = value['strength'];
    final fidelity = value['fidelity'];
    final resource = value['resource'];
    if (sourceId is! String ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
          caseSensitive: false,
        ).hasMatch(sourceId) ||
        value['name'] is! String ||
        (value['name']! as String).trim().isEmpty ||
        strength is! num ||
        !strength.toDouble().isFinite ||
        fidelity is! num ||
        !fidelity.toDouble().isFinite ||
        value['isFavorite'] is! bool ||
        value['usedCount'] is! int ||
        (value['usedCount']! as int) < 0 ||
        (lastUsedAt != null && parsedLastUsedAt == null) ||
        parsedCreatedAt == null ||
        resource is! String ||
        p.basenameWithoutExtension(resource).toLowerCase() !=
            sourceId.toLowerCase() ||
        value['length'] is! int ||
        (value['length']! as int) <= 0 ||
        value['sha256'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(value['sha256']! as String)) {
      throw const FormatException('Invalid precise reference entry fields');
    }
    return _ArchiveRecord(
      name: (value['name']! as String).trim(),
      type: settings.type,
      preferSameOutfit: settings.preferSameOutfit,
      strength: (value['strength']! as num).toDouble(),
      fidelity: (value['fidelity']! as num).toDouble(),
      isFavorite: value['isFavorite']! as bool,
      usedCount: value['usedCount']! as int,
      lastUsedAt: parsedLastUsedAt,
      createdAt: parsedCreatedAt,
      resource: resource,
      length: value['length']! as int,
      sha256: value['sha256']! as String,
    );
  }
}
