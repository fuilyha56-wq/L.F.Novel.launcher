import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../../core/agent/resources/agent_chat_resource_reference_codec.dart';
import '../../../core/database/database_providers.dart';
import '../../../core/lfn/tile_layout_v2.dart';
import '../../../data/repositories/gallery_folder_repository.dart';
import '../../../data/services/tiled/local_tile_service.dart';
import 'agent_attached_image.dart';
import 'agent_chat_image_codec.dart';
import 'agent_resource_resolver.dart';
import 'defined_agent_tool.dart';
import 'generation_workspace_path_resolver.dart';

const _sources = {'image_path', 'resource_ref', 'attachment_index'};
const _defaultStrength = 0.35;
const _properties = <String, dynamic>{
  'resource_ref': AgentChatResourceReferenceCodec.jsonSchema,
  'image_path': {'type': 'string', 'minLength': 1},
  'attachment_index': {'type': 'integer', 'minimum': 1},
  'factor': {'type': 'integer', 'minimum': 2, 'maximum': 6},
  'strength': {
    'type': 'number',
    'minimum': 0,
    'maximum': 1,
    'default': _defaultStrength,
  },
};

/// A one-use grant for a frozen input and a specific gallery destination.
final class TiledApproval {
  TiledApproval._(
    this._call,
    this._args,
    this._sessionId,
    this._source,
    this._plan,
    this._strength,
    this._root,
    this.summary,
  );

  final String _call, _args, _sessionId, _root;
  final LocalTileSource _source;
  final TileLayoutV2 _plan;
  final double _strength;
  final Map<String, dynamic> summary;
  final _age = Stopwatch()..start();
  bool _approved = false;

  bool _matches(Map<String, dynamic> args) {
    try {
      return _args == jsonEncode(args);
    } on JsonUnsupportedObjectError {
      return false;
    }
  }
}

/// Only the chat host has a local approval surface. The external registry
/// never receives this instance or any awaiting grant.
final class TiledUpscaleToolbox {
  TiledUpscaleToolbox({
    required this.activeChat,
    required this.messages,
    required this.resolveImage,
    required this.workspace,
    required this.indexOriginal,
    required this.galleryRoot,
  });

  factory TiledUpscaleToolbox.chat({
    required Ref ref,
    required String workspaceDir,
    required AgentResourceResolver resolver,
    required String Function() activeChat,
    required List<Message> Function() messages,
  }) => TiledUpscaleToolbox(
    activeChat: () => ref.mounted ? activeChat() : '',
    messages: messages,
    resolveImage: (reference) async =>
        (await resolver.resolve(reference))?.bytes,
    workspace: GenerationWorkspacePathResolver(workspaceDir: workspaceDir),
    galleryRoot: GalleryFolderRepository.instance.getRootPath,
    indexOriginal: (path) async {
      final source = (await ref.read(
        databaseManagerProvider.future,
      )).galleryDataSource;
      if (source == null || !ref.mounted) return null;
      return source.getImageIdByPath(path);
    },
  );

  static const name = 'tiled_upscale';
  final String Function() activeChat;
  final List<Message> Function() messages;
  final Future<Uint8List?> Function(AgentChatResourceReference) resolveImage;
  final GenerationWorkspacePathResolver workspace;
  final Future<int?> Function(String) indexOriginal;
  final Future<String?> Function() galleryRoot;
  final _images = AgentChatImageCache();
  String? _imageChat;
  TiledApproval? _pending;
  AbortController? _active;

  AgentTool tool() => DefinedAgentTool(
    name: name,
    label: 'Local Tiled Upscale',
    description:
        'Upscale one image locally by enhancing pixels in tiles. Set factor '
        'to an integer from 2 to 6 and optional strength to 0–1 (default 0.35). '
        'Choose one input: a local gallery or generation history resource_ref, '
        'a workspace image_path, or a 1-based attachment_index. Index inline '
        'images in user message order; for reference-only messages, prefer '
        'the exact resource_ref. A clear text follow-up can use the sole '
        'attachment of the preceding user message if no other image intervened. '
        'The launcher asks once per call before saving a new PNG in the local '
        'gallery. Never automatically resubmit.',
    parameters: {
      'type': 'object', 'additionalProperties': false,
      'required': const ['factor'],
      // Some text providers reject a root-level oneOf. Enforce it in prepare.
      'properties': _properties,
    },
    executionModeOverride: ToolExecutionMode.sequential,
    executeWithControl: _run,
  );

  // Invalidate preparation and grants awaiting an asynchronous gallery check.
  int _grantEpoch = 0;

  bool revokePending() {
    _grantEpoch++;
    if (_pending == null) return false;
    _clearPending();
    return true;
  }

  void cancel() {
    revokePending();
    _active?.abort();
    _images.clear();
    _imageChat = null;
  }

  AbortSignal? _pendingSignal;
  void _discardOnAbort(String? _) => _clearPending();

  void _clearPending() {
    _pendingSignal?.removeListener(_discardOnAbort);
    _pendingSignal = null;
    _pending = null;
  }

  bool _current(String chat) => chat.isNotEmpty && activeChat() == chat;

  void _guard(String chat, AbortController token) {
    if (token.signal.aborted) throw const LocalTileException('tiled_cancelled');
    if (!_current(chat)) throw const LocalTileException('session_changed');
  }

  Future<(Uint8List, String)> _loadReference(
    AgentChatResourceReference reference,
  ) async {
    final local =
        reference.kind == AgentChatResourceKind.localGalleryImage &&
        reference.source == 'local_gallery' &&
        (int.tryParse(reference.resourceId) ?? 0) > 0;
    final generated =
        reference.kind == AgentChatResourceKind.generatedImage &&
        reference.source == 'generation_history';
    if (!local && !generated) {
      throw const LocalTileException('tiled_resource_unavailable');
    }
    final Uint8List? bytes;
    try {
      bytes = await resolveImage(reference);
    } on FileSystemException {
      throw const LocalTileException('tiled_resource_unavailable');
    }
    if (bytes == null || bytes.isEmpty) {
      throw const LocalTileException('tiled_resource_unavailable');
    }
    return (bytes, '${reference.source} · ${reference.resourceId}');
  }

  Future<(Uint8List, String)> _loadAttachment(
    Object? index,
    List<Message> turnMessages,
    String chat,
  ) async {
    const missing = LocalTileException('tiled_attachment_missing');
    if (index is! int || index < 1) throw missing;
    final selected = tiledChatAttachment(turnMessages, index);
    if (selected == null) throw missing;
    var label = '#$index';
    if (selected.previousTimestamp case final timestamp?) {
      final sent = DateTime.fromMillisecondsSinceEpoch(timestamp);
      label = 'History · ${sent.toIso8601String()} · $label';
    }
    if (selected.reference case final reference?) {
      final (bytes, name) = await _loadReference(reference);
      return (bytes, '$label · $name');
    }
    final source = selected.inline!;
    final data = source.base64Data;
    if (data == null || data.isEmpty) throw missing;
    if (data.length > ((LocalTileSource.maxBytes + 2) ~/ 3) * 4) {
      throw const LocalTileException('tiled_size');
    }
    if (_imageChat != chat) {
      _images.clear();
      _imageChat = chat;
    }
    final bytes = await _images.resolve(source);
    if (bytes == null || bytes.isEmpty) {
      throw const LocalTileException('tiled_source');
    }
    return (bytes, label);
  }

  Future<(Uint8List, String)> _load(
    Map<String, dynamic> args,
    String chat,
    List<Message>? turnMessages,
  ) async {
    const invalid = LocalTileException('tiled_source');
    if (args.containsKey('attachment_index')) {
      return _loadAttachment(
        args['attachment_index'],
        turnMessages ?? messages(),
        chat,
      );
    }
    if (args.containsKey('resource_ref')) {
      final raw = args['resource_ref'];
      if (raw is! Map) throw invalid;
      try {
        return await _loadReference(
          AgentChatResourceReferenceCodec.decodeJsonMap(
            Map<String, dynamic>.from(raw),
          ),
        );
      } on FormatException {
        throw invalid;
      }
    }
    return _loadPath(args['image_path']);
  }

  Future<(Uint8List, String)> _loadPath(Object? raw) async {
    const invalid = LocalTileException('tiled_source');
    const limit = LocalTileSource.maxBytes;
    if (raw is! String ||
        raw.trim().isEmpty ||
        raw.contains('\x00') ||
        raw.replaceAll('\\', '/').startsWith('//') ||
        (Uri.tryParse(raw)?.hasScheme == true && !p.isAbsolute(raw))) {
      throw invalid;
    }
    final path = await workspace.readPathForExistingFile(raw);
    if (path == null) throw invalid;
    final file = File(await workspace.resolveLocalImagePath(path));
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) throw invalid;
    if (stat.size > limit) throw const LocalTileException('tiled_size');
    final handle = await file.open();
    try {
      final bytes = await handle.read(stat.size);
      if (bytes.length != stat.size) throw invalid;
      return (bytes, path);
    } finally {
      await handle.close();
    }
  }

  Future<TiledApproval> prepare(
    String id,
    Map<String, dynamic> args,
    AbortSignal? signal, {
    List<Message>? turnMessages,
  }) async {
    if (_pending case final item? when !_valid(item)) _clearPending();
    if (_active != null || _pending != null) {
      throw const LocalTileException('tiled_busy');
    }
    final factor = args['factor'];
    final strength = args['strength'] ?? _defaultStrength;
    if (id.isEmpty ||
        factor is! int ||
        factor < 2 ||
        factor > 6 ||
        strength is! num ||
        !strength.isFinite ||
        strength < 0 ||
        strength > 1 ||
        args.entries.any(
          (e) => !_properties.containsKey(e.key) || e.value == null,
        ) ||
        _sources.where(args.containsKey).length != 1) {
      throw const LocalTileException('tiled_parameters');
    }
    final frozen = jsonEncode(args);
    final epoch = _grantEpoch;
    final chat = activeChat();
    final token = _active = AbortController();
    signal?.addListener(token.abort);
    try {
      _guard(chat, token);
      final (bytes, label) = await _load(args, chat, turnMessages);
      _guard(chat, token);
      final source = await LocalTileSource.fromBytes(bytes);
      _guard(chat, token);
      final plan = source.plan(factor);
      final root = await galleryRoot();
      _guard(chat, token);
      if (root == null || root.trim().isEmpty) {
        throw const LocalTileException('artifact_gallery_missing');
      }
      if (epoch != _grantEpoch) {
        throw const LocalTileException('tiled_approval');
      }
      final item = TiledApproval._(
        id,
        frozen,
        chat,
        source,
        plan,
        strength.toDouble(),
        root,
        Map.unmodifiable({
          'source': _plain(label),
          'sha256': source.digest,
          'gallery': _plain(p.basename(root)),
          'input': '${source.size.$1}×${source.size.$2}',
          'factor': factor,
          'strength': strength.toDouble(),
          'output': '${plan.outputWidth}×${plan.outputHeight}',
          'grid': '${plan.columns}×${plan.rows}',
          'tiles': plan.count,
        }),
      );
      _pending = item;
      _pendingSignal = signal;
      signal?.addListener(_discardOnAbort);
      return item;
    } finally {
      signal?.removeListener(token.abort);
      _active = null;
    }
  }

  static String _plain(String value) {
    final text = value.replaceAll(
      RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'),
      ' ',
    );
    return text.length > 160 ? '…${text.substring(text.length - 159)}' : text;
  }

  bool _valid(TiledApproval item) =>
      item._age.elapsed < const Duration(minutes: 3) &&
      _current(item._sessionId);

  bool isPending(TiledApproval item) =>
      identical(_pending, item) && _valid(item);

  bool resolve(TiledApproval item, bool allow) {
    if (!identical(item, _pending)) return false;
    if (!allow || !_valid(item)) {
      _clearPending();
      return false;
    }
    if (item._approved) return false;
    item._approved = true;
    return true;
  }

  Future<AgentToolResult> _run(
    String id,
    Map<String, dynamic> args,
    AbortSignal? signal,
    AgentToolUpdateCallback? onUpdate,
  ) async {
    final item = _pending;
    _clearPending(); // Consume before the first await, including mismatches.
    if (item == null ||
        !item._approved ||
        item._call != id ||
        !_valid(item) ||
        _active != null ||
        !item._matches(args)) {
      return agentToolError(
        'tiled_approval',
        'A new confirmation is required to save a local PNG.',
      );
    }
    final token = _active = AbortController();
    signal?.addListener(token.abort);
    final chat = item._sessionId;
    final plan = item._plan;
    final epoch = _grantEpoch;
    bool cancelled() => token.signal.aborted || !_current(chat);
    try {
      final root = await galleryRoot();
      _guard(chat, token);
      if (root != item._root || epoch != _grantEpoch || !_valid(item)) {
        throw const LocalTileException('tiled_approval');
      }
      final timer = Stopwatch()..start();
      var last = -1;
      final path = await LocalTileService.run(
        source: item._source,
        scale: plan.scale,
        strength: item._strength,
        root: item._root,
        cancelled: cancelled,
        onProgress: (completed, total) {
          if (cancelled() ||
              completed == last ||
              (last >= 0 &&
                  completed != total &&
                  timer.elapsedMilliseconds < 200)) {
            return;
          }
          last = completed;
          timer.reset();
          onUpdate?.call(agentToolTextResult('$completed / $total'));
        },
      );
      _guard(chat, token);
      if (path.isEmpty ||
          !p.isWithin(item._root, path) ||
          !await File(path).exists()) {
        throw const LocalTileException('tiled_output');
      }
      _guard(chat, token);
      int? galleryId;
      try {
        galleryId = await indexOriginal(path);
      } on Object {
        // A completed save must never be repeated because of an index miss.
      }
      _guard(chat, token);
      final result = <String, dynamic>{
        'ok': true,
        'delivery': 'saved_local_png',
        'width': plan.outputWidth,
        'height': plan.outputHeight,
        'tiles': plan.count,
        if (galleryId != null && galleryId > 0)
          'resource_ref': AgentChatResourceReferenceCodec.encodeJsonMap(
            AgentChatResourceReference(
              kind: AgentChatResourceKind.localGalleryImage,
              source: 'local_gallery',
              resourceId: '$galleryId',
            ),
          )
        else
          'index_pending': true,
      };
      return AgentToolResult(
        content: [ToolResultTextContent(jsonEncode(result))],
        details: {
          ...result,
          'files': [path],
        },
      );
    } on Object catch (error) {
      return agentToolError(
        tiledFailureCode(error),
        'Local upscale was not confirmed. Check the gallery before retrying.',
      );
    } finally {
      signal?.removeListener(token.abort);
      _active = null;
    }
  }
}

String tiledFailureCode(Object error) {
  const publicCodes = {
    'tiled_approval',
    'tiled_busy',
    'tiled_cancelled',
    'tiled_attachment_missing',
    'tiled_resource_unavailable',
    'tiled_source',
    'tiled_protected',
    'tiled_parameters',
    'tiled_geometry',
    'tiled_size',
    'tiled_capacity',
    'tiled_output',
    'tiled_save',
    'session_changed',
    'artifact_gallery_missing',
  };
  return error is LocalTileException && publicCodes.contains(error.code)
      ? error.code
      : 'tiled_failed';
}
