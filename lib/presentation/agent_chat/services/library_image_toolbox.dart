import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/harness/tools/image.dart';
import '../../../core/utils/async_work_pool.dart';
import '../../../core/utils/decoded_image_size.dart';
import '../../../core/utils/display_thumbnail_utils.dart';
import '../../../core/utils/exif_orientation.dart';
import '../../../core/utils/isolate_pool.dart';
import '../../../data/services/precise_ref_library_storage_service.dart';
import '../../../data/services/vibe_library_storage_service.dart';
import '../../providers/precise_ref_library_provider.dart';
import '../../providers/vibe_library_provider.dart';
import 'agent_resource_resolver.dart';
import 'defined_agent_tool.dart';
import 'generation_workspace_path_resolver.dart';
import 'toolbox_json.dart';

/// Image operations are separate from metadata edits. Never expose a library
/// path, raw Vibe encoding or an exception containing a local path to the model.
final class LibraryImageToolbox {
  LibraryImageToolbox(
    this._ref, {
    required AgentResourceResolver resourceResolver,
    required String workspaceDir,
    bool allowOutsideWorkspace = false,
    required this.readAttachedImage,
    required this.activeSessionId,
    required this.isMounted,
  }) : _resolver = resourceResolver,
       _paths = GenerationWorkspacePathResolver(
         workspaceDir: workspaceDir,
         allowOutsideWorkspace: allowOutsideWorkspace,
       );

  final Ref _ref;
  final AgentResourceResolver _resolver;
  final GenerationWorkspacePathResolver _paths;
  final FutureOr<Uint8List?> Function(int index) readAttachedImage;
  final String Function() activeSessionId;
  final bool Function() isMounted;

  // Serialize the entire read/modify/write cycle, even across registry rebuilds.
  static final _writes = AsyncWorkPool(1);

  List<AgentTool> tools() => [
    _tool('read_precise_reference_image', vibe: false, write: false),
    _tool('read_vibe_library_image', vibe: true, write: false),
    _tool('replace_precise_reference_image', vibe: false, write: true),
    _tool('replace_vibe_library_image', vibe: true, write: true),
  ];

  DefinedAgentTool _tool(
    String name, {
    required bool vibe,
    required bool write,
  }) {
    final library = vibe ? 'Vibe Library' : 'Precise Reference';
    return DefinedAgentTool(
      name: name,
      label: '${write ? 'Replace' : 'Read'} $library Image',
      description: write
          ? 'Replace one $library image, retaining ID and metadata. Supply '
                'one workspace image_path, permitted resource_ref or latest '
                'user attachment_index (1-based). Omit the source only to edit '
                'the original. Order: crop in pixels, clockwise rotate_degrees, '
                'resize (one dimension preserves aspect). Vibe replacements '
                'clear encodings, never spend Anlas and exclude bundles.'
          : 'Inspect a $library image privately with its dimensions and '
                'encoding status. A preview-only Vibe is marked as such.',
      parameters: toolboxObject(
        properties: {
          'entry_id': {'type': 'string', 'minLength': 1},
          if (write) ..._replaceProperties,
        },
        required: const ['entry_id'],
      ),
      executionModeOverride: write ? ToolExecutionMode.sequential : null,
      executeWithControl: (_, args, signal, _) =>
          _execute(args, signal, vibe: vibe, write: write),
    );
  }

  Future<AgentToolResult> _execute(
    Map<String, dynamic> args,
    AbortSignal? signal, {
    required bool vibe,
    required bool write,
  }) async {
    try {
      if (!isMounted() || !_ref.mounted) throw const _StaleSession();
      final session = activeSessionId();
      void check() {
        if (signal?.aborted == true ||
            !isMounted() ||
            !_ref.mounted ||
            activeSessionId() != session) {
          throw const _StaleSession();
        }
      }

      final id = args['entry_id'];
      if (id is! String || id.trim().isEmpty) {
        return agentToolError('invalid_entry_id', 'An entry_id is required.');
      }
      if (!write) {
        final original = await _original(id, vibe: vibe, forEdit: false);
        check();
        final result = await _inspect(id, original);
        check();
        return result;
      }
      final result = await _writes.run<AgentToolResult>(
        () => _replace(id, args, check, vibe: vibe),
      );
      return result!;
    } on _StaleSession {
      return agentToolError(
        'stale_session',
        'The operation is no longer active.',
      );
    } on _ImageIssue catch (error) {
      return agentToolError(error.code, error.message);
    } on FormatException {
      return agentToolError(
        'invalid_image',
        'Invalid image or transformation.',
      );
    } catch (_) {
      return agentToolError(
        write ? 'write_failed' : 'read_failed',
        'The library image operation failed.',
      );
    }
  }

  Future<_Original> _original(
    String id, {
    required bool vibe,
    required bool forEdit,
  }) async {
    if (vibe) {
      final storage = _ref.read(vibeLibraryStorageServiceProvider);
      final entry = await storage.getEntry(id);
      if (entry == null) throw _missing;
      if (forEdit && entry.isBundle) throw _bundle;
      final raw = entry.rawImageData;
      final hasOriginal = raw != null && raw.isNotEmpty;
      final bytes = hasOriginal ? raw : entry.thumbnail ?? entry.vibeThumbnail;
      if (bytes == null || bytes.isEmpty || (forEdit && !hasOriginal)) {
        throw _unavailable;
      }
      return (
        bytes: bytes,
        encoded: entry.vibeEncoding.isNotEmpty,
        previewOnly: !hasOriginal,
      );
    }
    final storage = _ref.read(preciseRefLibraryStorageServiceProvider);
    final length = await storage.getImageLength(id);
    if (length == null) throw _missing;
    _checkLength(length);
    final bytes = await storage.readImageBytes(id);
    if (bytes == null) throw _unavailable;
    return (bytes: bytes, encoded: false, previewOnly: false);
  }

  Future<AgentToolResult> _inspect(String id, _Original original) async {
    final bytes = original.bytes;
    final (width, height) = _dimensions(bytes);
    final thumbnail = await DisplayThumbnailUtils.normalize(bytes);
    if (thumbnail == null) throw _unavailable;
    final mime = detectSupportedImageMimeType(thumbnail);
    if (mime == null) throw _unavailable;
    final details = <String, dynamic>{
      'ok': true,
      'entry_id': id,
      'width': width,
      'height': height,
      'encoded': original.encoded,
      'preview_only': original.previewOnly,
      'media_presentation': 'model_only',
      'user_visible': false,
    };
    return AgentToolResult(
      content: [
        ToolResultTextContent(jsonEncode(details)),
        ToolResultImageContent(
          ImageContent(
            source: ImageSource.base64(
              mimeType: mime,
              base64Data: base64Encode(thumbnail),
            ),
          ),
        ),
      ],
      details: details,
    );
  }

  Future<AgentToolResult> _replace(
    String id,
    Map<String, dynamic> args,
    void Function() check, {
    required bool vibe,
  }) async {
    check();
    final sources = _sourceKeys.where(args.containsKey).toList();
    final edits = {
      for (final key in _editKeys)
        if (args.containsKey(key)) key: args[key],
    };
    if (sources.length > 1 || (sources.isEmpty && edits.isEmpty)) {
      return agentToolError(
        'invalid_source',
        'Supply one source, or a transformation of the original.',
      );
    }
    if (vibe) {
      final entry = await _ref
          .read(vibeLibraryStorageServiceProvider)
          .getEntry(id);
      if (entry == null) throw _missing;
      if (entry.isBundle) throw _bundle;
    } else if (await _ref
            .read(preciseRefLibraryStorageServiceProvider)
            .getImageLength(id) ==
        null) {
      throw _missing;
    }
    check();
    final source = sources.isEmpty
        ? (await _original(id, vibe: vibe, forEdit: true)).bytes
        : await _loadSource(sources.single, args[sources.single], check);
    check();
    _checkLength(source.length);
    final bytes = edits.isEmpty
        ? source
        : await ComputeGate().runCompute(_transform, (
            bytes: source,
            edits: edits,
          ), debugLabel: 'library-image-transform');
    final (width, height) = _dimensions(bytes);
    check();
    if (vibe) {
      final updated = await _ref
          .read(vibeLibraryStorageServiceProvider)
          .replaceRawImage(id, bytes, ensureCurrent: check);
      if (updated == null) throw _missing;
      check();
      await _ref
          .read(vibeLibraryNotifierProvider.notifier)
          .reload(showLoading: true);
    } else {
      final updated = await _ref
          .read(preciseRefLibraryStorageServiceProvider)
          .replaceImage(id, bytes, ensureCurrent: check);
      if (updated == null) throw _missing;
      check();
      await _ref
          .read(preciseRefLibraryNotifierProvider.notifier)
          .reload(showLoading: true);
    }
    check();
    return agentToolJsonResult({
      'ok': true,
      'entry_id': id,
      'width': width,
      'height': height,
      'encoded': false,
      if (vibe) 'needs_encoding': true,
    });
  }

  Future<Uint8List> _loadSource(
    String key,
    Object? value,
    void Function() check,
  ) async {
    if (key == 'attachment_index') {
      if (value is! int || value < 1) {
        throw const _ImageIssue('invalid_source', 'Invalid attachment index.');
      }
      return await readAttachedImage(value) ?? (throw _unavailable);
    }
    if (key == 'image_path') {
      if (value is! String || value.trim().isEmpty) throw _unavailable;
      final String path;
      try {
        path = await _paths.resolveLocalImagePath(value.trim());
        final stat = await File(path).stat();
        if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
          throw _unavailable;
        }
      } catch (_) {
        throw const _ImageIssue(
          'image_path_not_permitted',
          'Select an existing image in this workspace.',
        );
      }
      check();
      final file = File(path);
      _checkLength(await file.length());
      return file.readAsBytes();
    }
    try {
      final reference = _resolver.decode(value);
      await _resolver.validateImageResource(reference);
      check();
      final resource = await _resolver.resolve(reference);
      return resource?.bytes ?? (throw _unavailable);
    } on _StaleSession {
      rethrow;
    } catch (_) {
      throw const _ImageIssue(
        'resource_unavailable',
        'Image resource unavailable.',
      );
    }
  }
}

typedef _Original = ({Uint8List bytes, bool encoded, bool previewOnly});

class _StaleSession implements Exception {
  const _StaleSession();
}

class _ImageIssue implements Exception {
  const _ImageIssue(this.code, this.message);
  final String code;
  final String message;
}

const _missing = _ImageIssue('not_found', 'Library entry not found.');
const _unavailable = _ImageIssue('image_unavailable', 'Image is unavailable.');
const _bundle = _ImageIssue('unsupported_entry', 'Choose a single-image Vibe.');
const _sourceKeys = {'image_path', 'resource_ref', 'attachment_index'};
const _editKeys = {'crop', 'rotate_degrees', 'width', 'height'};
const _side = {'type': 'integer', 'minimum': 1, 'maximum': 8192};
final _replaceProperties = <String, dynamic>{
  'image_path': {'type': 'string', 'minLength': 1},
  'resource_ref': {'type': 'object'},
  'attachment_index': {'type': 'integer', 'minimum': 1},
  'crop': toolboxObject(
    properties: {
      'x': {'type': 'integer', 'minimum': 0},
      'y': {'type': 'integer', 'minimum': 0},
      'width': _side,
      'height': _side,
    },
    required: const ['x', 'y', 'width', 'height'],
  ),
  'rotate_degrees': {
    'type': 'integer',
    'enum': [90, 180, 270],
  },
  'width': _side,
  'height': _side,
};

void _checkLength(int bytes) {
  if (bytes <= 0 || bytes > 128 * 1024 * 1024) {
    throw const FormatException('Invalid image length');
  }
}

void _checkSize(int width, int height) {
  if (width < 1 ||
      height < 1 ||
      width > 8192 ||
      height > 8192 ||
      width * height > 16777216) {
    throw const FormatException('Invalid image dimensions');
  }
}

(int, int) _dimensions(Uint8List bytes) {
  _checkLength(bytes.length);
  final size = DecodedImageSize.readDeclaredSize(bytes);
  if (size == null || detectSupportedImageMimeType(bytes) == null) {
    throw const FormatException('Unsupported image');
  }
  _checkSize(size.$1, size.$2);
  return size;
}

Uint8List _transform(({Uint8List bytes, Map<String, dynamic> edits}) request) {
  final args = request.edits;
  _dimensions(request.bytes);
  var image = ExifOrientation.decodeUpright(request.bytes);
  if (image == null) throw const FormatException('Invalid source');
  if (args.containsKey('crop')) {
    final crop = args['crop'];
    if (crop is! Map) throw const FormatException('Invalid crop');
    final x = crop['x'];
    final y = crop['y'];
    final w = crop['width'];
    final h = crop['height'];
    if (x is! int ||
        y is! int ||
        w is! int ||
        h is! int ||
        x < 0 ||
        y < 0 ||
        w < 1 ||
        h < 1 ||
        x > image.width - w ||
        y > image.height - h) {
      throw const FormatException('Invalid crop bounds');
    }
    image = img.copyCrop(image, x: x, y: y, width: w, height: h);
  }
  if (args.containsKey('rotate_degrees')) {
    final angle = args['rotate_degrees'];
    if (angle is! int || !const [90, 180, 270].contains(angle)) {
      throw const FormatException('Invalid rotation');
    }
    image = img.copyRotate(image, angle: angle);
  }
  if (args.containsKey('width') || args.containsKey('height')) {
    for (final key in ['width', 'height']) {
      final side = args[key];
      if (args.containsKey(key) && (side is! int || side < 1 || side > 8192)) {
        throw const FormatException('Invalid size');
      }
    }
    final w = args['width'] as int?;
    final h = args['height'] as int?;
    final width = w ?? math.max(1, (image.width * h! / image.height).round());
    final height = h ?? math.max(1, (image.height * w! / image.width).round());
    _checkSize(width, height);
    image = img.copyResize(
      image,
      width: width,
      height: height,
      interpolation: img.Interpolation.linear,
    );
  }
  return ExifOrientation.encodeUpload(image);
}
