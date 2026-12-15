import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../../core/agent/resources/agent_chat_resource_reference_codec.dart';
import '../../../core/database/database_providers.dart';
import '../../../data/repositories/gallery_folder_repository.dart';
import '../../../data/services/lfn/artifacts/lfn_artifacts.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../../data/services/lfn/tiled/lfn_tiled_service.dart';
import '../../providers/lfn_generation_billing.dart';
import 'agent_attached_image.dart';
import 'agent_chat_image_codec.dart';
import 'agent_resource_resolver.dart';
import 'defined_agent_tool.dart';
import 'generation_workspace_path_resolver.dart';

const _sources = {'image_path', 'resource_ref', 'attachment_index'};
const _properties = <String, dynamic>{
  'resource_ref': AgentChatResourceReferenceCodec.jsonSchema,
  'image_path': {'type': 'string', 'minLength': 1},
  'attachment_index': {'type': 'integer', 'minimum': 1},
  'factor': {'type': 'integer', 'minimum': 2, 'maximum': 6},
  'model': {'type': 'string', 'enum': LfnTileParameters.models},
  'prompt': {'type': 'string'},
  'negative_prompt': {'type': 'string'},
  'steps': {'type': 'integer', 'minimum': 1, 'maximum': 50},
  'cfg': {'type': 'number', 'minimum': 0, 'maximum': 10},
  'strength': {'type': 'number', 'minimum': 0, 'maximum': 1},
  'seed': {
    'type': 'integer',
    'minimum': -9007199254740991,
    'maximum': 9007199254740991,
  },
  'sampler': {'type': 'string', 'enum': LfnTileParameters.samplers},
  'noise_schedule': {
    'type': 'string',
    'enum': ['native'],
  },
  'concurrency': {'type': 'integer', 'minimum': 1, 'maximum': 30},
};

/// One quote and one immutable original, never an account token or a server
/// job id. The permission controller releases it on every non-approval path.
final class TiledApproval {
  TiledApproval._(
    this._call,
    this._args,
    this._sessionId,
    this._service,
    this._source,
    this._plan,
    this._parameters,
    this._concurrency,
    this._root,
    this.quote,
    this.summary,
  );

  final String _call, _args, _sessionId, _root;
  final LfnTiledService _service;
  final LfnTileSource _source;
  final LfnTilePlan _plan;
  final Map<String, dynamic> _parameters;
  final int _concurrency;
  final LfnTileQuote quote;
  final Map<String, dynamic> summary;
  final _age = Stopwatch()..start();
  bool _approved = false;
}

/// The chat host is the only registry with a local approval surface. The
/// external registry never receives this instance or any awaiting grant.
final class TiledUpscaleToolbox {
  TiledUpscaleToolbox({
    required this.currentSession,
    required this.activeChat,
    required this.messages,
    required this.resolveImage,
    required this.workspace,
    required this.indexOriginal,
    required this.galleryRoot,
    this.createService = _service,
    this.refreshBilling,
  });

  factory TiledUpscaleToolbox.chat({
    required Ref ref,
    required String workspaceDir,
    required AgentResourceResolver resolver,
    required String Function() activeChat,
    required List<Message> Function() messages,
  }) => TiledUpscaleToolbox(
    currentSession: () => ref.mounted ? ref.read(lfnSessionProvider) : null,
    activeChat: () => ref.mounted ? activeChat() : '',
    messages: messages,
    resolveImage: (reference) async =>
        (await resolver.resolve(reference))?.bytes,
    workspace: GenerationWorkspacePathResolver(workspaceDir: workspaceDir),
    galleryRoot: GalleryFolderRepository.instance.getRootPath,
    refreshBilling: () {
      if (ref.mounted) ref.invalidate(lfnBillingProvider);
    },
    indexOriginal: (path) async {
      final source = (await ref.read(
        databaseManagerProvider.future,
      )).galleryDataSource;
      if (source == null || !ref.mounted) return null;
      final existing = await source.getImageIdByPath(path);
      if (existing != null) return existing;
      final stat = await File(path).stat();
      if (!ref.mounted || stat.type != FileSystemEntityType.file) return null;
      return source.upsertImage(
        filePath: path,
        fileName: p.basename(path),
        fileSize: stat.size,
        createdAt: stat.modified,
        modifiedAt: stat.modified,
      );
    },
  );

  static LfnTiledService _service(LfnSession session) =>
      LfnTiledService(session);
  static const name = 'tiled_upscale';
  final LfnSession? Function() currentSession;
  final String Function() activeChat;
  final List<Message> Function() messages;
  final Future<Uint8List?> Function(AgentChatResourceReference) resolveImage;
  final GenerationWorkspacePathResolver workspace;
  final Future<int?> Function(String) indexOriginal;
  final Future<String?> Function() galleryRoot;
  final LfnTiledService Function(LfnSession) createService;
  final void Function()? refreshBilling;
  TiledApproval? _pending;
  CancelToken? _active;

  AgentTool tool() => DefinedAgentTool(
    name: name,
    label: 'Tiled Upscale',
    description:
        'Redraw a single local image in tiles with LFN, factor 2–6. '
        'Use one latest user attachment_index (1-based), a local gallery or '
        'generation history resource_ref, or a workspace image_path. The '
        'launcher must confirm the upload and total charges. Saves a verified '
        'original to the local gallery. Never automatically resubmit.',
    parameters: {
      'type': 'object', 'additionalProperties': false,
      'required': const ['factor'],
      // Some text providers reject a root-level oneOf. Enforce it in prepare.
      'properties': _properties,
    },
    executionModeOverride: ToolExecutionMode.sequential,
    executeWithControl: _run,
  );

  // Also invalidate quotes in preparation and grants consumed just before
  // an asynchronous gallery check. Never cancel an already launched job.
  int _grantEpoch = 0;

  bool revokePending() {
    _grantEpoch++;
    if (_pending == null) return false;
    _clearPending();
    return true;
  }

  void cancel() {
    _clearPending();
    _active?.cancel();
  }

  AbortSignal? _pendingSignal;
  void _discardOnAbort(String? _) => _clearPending();

  void _clearPending() {
    _pendingSignal?.removeListener(_discardOnAbort);
    _pendingSignal = null;
    _pending = null;
  }

  bool _current(LfnSession session, String chat) =>
      chat.isNotEmpty &&
      session.isCurrent &&
      identical(currentSession(), session) &&
      activeChat() == chat;

  void _guard(LfnSession session, String chat, CancelToken token) {
    if (token.isCancelled) throw const LfnException('tiled_cancelled');
    if (!_current(session, chat)) throw const LfnException('session_changed');
    session.checkCurrent();
  }

  Future<(Uint8List, String)> _load(Map<String, dynamic> args) async {
    const invalid = LfnException('tiled_source');
    const limit = LfnArtifacts.maxOriginalBytes;
    final Uint8List? bytes;
    final String label;
    if (args.containsKey('attachment_index')) {
      final index = args['attachment_index'];
      if (index is! int || index < 1) throw invalid;
      final source = agentAttachedImageSource(messages(), index);
      if (source == null ||
          (source.base64Data?.length ?? 0) > ((limit + 2) ~/ 3) * 4) {
        throw invalid;
      }
      bytes = await AgentChatImageCache().resolve(source);
      label = '#$index';
    } else if (args.containsKey('resource_ref')) {
      final raw = args['resource_ref'];
      if (raw is! Map) throw invalid;
      final reference = AgentChatResourceReferenceCodec.decodeJsonMap(
        Map<String, dynamic>.from(raw),
      );
      final local =
          reference.kind == AgentChatResourceKind.localGalleryImage &&
          reference.source == 'local_gallery' &&
          (int.tryParse(reference.resourceId) ?? 0) > 0;
      final generated =
          reference.kind == AgentChatResourceKind.generatedImage &&
          reference.source == 'generation_history';
      if (!local && !generated) throw invalid;
      bytes = await resolveImage(reference);
      label = '${reference.source} · ${reference.resourceId}';
    } else {
      final raw = args['image_path'];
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
      if (stat.type != FileSystemEntityType.file ||
          stat.size <= 0 ||
          stat.size > limit) {
        throw invalid;
      }
      final handle = await file.open();
      try {
        bytes = await handle.read(stat.size);
        if (bytes.length != stat.size) throw invalid;
      } finally {
        await handle.close();
      }
      label = path;
    }
    if (bytes == null || bytes.isEmpty || bytes.length > limit) throw invalid;
    return (bytes, label);
  }

  Future<TiledApproval> prepare(
    String id,
    Map<String, dynamic> args,
    AbortSignal? signal,
  ) async {
    const invalid = LfnException('tiled_parameters');
    if (_pending case final item? when !_valid(item)) _clearPending();
    if (_active != null || _pending != null) {
      throw const LfnException('tiled_busy');
    }
    final factor = args['factor'];
    final concurrency = args['concurrency'] ?? 2;
    if (id.isEmpty ||
        factor is! int ||
        factor < 2 ||
        factor > 6 ||
        concurrency is! int ||
        concurrency < 1 ||
        concurrency > 30 ||
        args.entries.any(
          (e) => !_properties.containsKey(e.key) || e.value == null,
        ) ||
        _sources.where(args.containsKey).length != 1) {
      throw invalid;
    }
    final parameters = Map<String, dynamic>.unmodifiable({
      for (final entry in args.entries)
        if (!_sources.contains(entry.key) &&
            entry.key != 'factor' &&
            entry.key != 'concurrency')
          (entry.key == 'cfg' ? 'scale' : entry.key): entry.value,
    });
    final normalized = LfnTiledService.normalizeParameters(parameters);
    final frozen = jsonEncode(args);
    final epoch = _grantEpoch;
    final session = currentSession();
    if (session == null) throw const LfnException('session_changed');
    final chat = activeChat();
    final token = _active = CancelToken();
    void abort(String? _) => token.cancel();
    signal?.addListener(abort);
    try {
      _guard(session, chat, token);
      final (bytes, label) = await _load(args);
      _guard(session, chat, token);
      final source = await LfnTileSource.fromBytes(bytes);
      final plan = source.plan(factor);
      final root = await galleryRoot();
      if (root == null || root.isEmpty) {
        throw const LfnException('artifact_gallery_missing');
      }
      _guard(session, chat, token);
      final service = createService(session);
      if (await service.pending() != null) {
        throw const LfnException('tiled_pending');
      }
      _guard(session, chat, token);
      final quote = await service.estimate(
        plan: plan,
        parameters: parameters,
        cancelToken: token,
      );
      _guard(session, chat, token);
      if (!quote.personalAff.isFinite ||
          !quote.packageAff.isFinite ||
          !(quote.personalAff + quote.packageAff).isFinite ||
          quote.personalAff < 0 ||
          quote.packageAff < 0 ||
          quote.anlas < 0 ||
          quote.requests != plan.total) {
        throw const LfnException('tiled_pricing');
      }
      if (epoch != _grantEpoch) throw const LfnException('tiled_approval');
      final item = TiledApproval._(
        id,
        frozen,
        chat,
        service,
        source,
        plan,
        parameters,
        concurrency,
        root,
        quote,
        Map.unmodifiable({
          'account': _plain(session.displayName),
          'origin': session.origin,
          'source': _plain(label),
          'sha256': source.digest,
          'gallery': _plain(p.basename(root)),
          'input': '${plan.width}×${plan.height}',
          'factor': factor,
          'output': '${plan.outputWidth}×${plan.outputHeight}',
          'grid': '${plan.columns}×${plan.rows}',
          'concurrency': concurrency,
          for (final key in [
            'model',
            'prompt',
            'negative_prompt',
            'steps',
            'strength',
            'sampler',
            'noise_schedule',
            'seed',
          ])
            if (normalized.containsKey(key)) key: normalized[key],
          'cfg': normalized['scale'],
        }),
      );
      _pending = item;
      _pendingSignal = signal;
      signal?.addListener(_discardOnAbort);
      return item;
    } finally {
      signal?.removeListener(abort);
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
      _current(item._service.session, item._sessionId);

  bool isPending(TiledApproval item) =>
      identical(_pending, item) && _valid(item);

  bool resolve(TiledApproval item, bool allow) {
    if (!identical(item, _pending)) return false;
    if (!allow || !_valid(item)) {
      _clearPending();
      return false;
    }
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
        item._args != jsonEncode(args)) {
      return agentToolError(
        'tiled_approval',
        'A new upload and price approval is required.',
      );
    }
    final token = _active = CancelToken();
    void abort(String? _) => token.cancel();
    signal?.addListener(abort);
    final session = item._service.session;
    final chat = item._sessionId;
    final plan = item._plan;
    final epoch = _grantEpoch;
    var started = false;
    try {
      if (await galleryRoot() != item._root ||
          epoch != _grantEpoch ||
          !_valid(item)) {
        throw const LfnException('tiled_approval');
      }
      _guard(session, chat, token);
      final timer = Stopwatch()..start();
      TileStage? stage;
      var last = -1;
      started = true;
      final path = await item._service.runSource(
        source: item._source,
        scale: plan.scale,
        parameters: item._parameters,
        concurrency: item._concurrency,
        approvedQuote: item.quote,
        cancelToken: token,
        onStatus: (progress) {
          if (token.isCancelled || !_current(session, chat)) return;
          if (stage == progress.stage &&
              (last == progress.completed ||
                  (progress.completed != progress.total &&
                      timer.elapsedMilliseconds < 200))) {
            return;
          }
          stage = progress.stage;
          last = progress.completed;
          timer.reset();
          onUpdate?.call(
            agentToolTextResult(
              '$last / ${progress.total} · ${progress.stage.name}',
            ),
          );
        },
      );
      _guard(session, chat, token);
      if (path.isEmpty || !await File(path).exists()) {
        throw const LfnException('tiled_original');
      }
      _guard(session, chat, token);
      int? galleryId;
      try {
        galleryId = await indexOriginal(path);
      } on Object {
        // A delivered, verified file must never be resubmitted for an index miss.
      }
      _guard(session, chat, token);
      final result = <String, dynamic>{
        'ok': true,
        'verified': true,
        'delivery': 'saved_original',
        'width': plan.outputWidth,
        'height': plan.outputHeight,
        'tiles': plan.total,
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
        'Delivery was not confirmed. Check the Tiled Upscale page before retrying.',
      );
    } finally {
      signal?.removeListener(abort);
      _active = null;
      if (started) refreshBilling?.call();
    }
  }
}

String tiledFailureCode(Object error) {
  const publicCodes = {
    'tiled_approval',
    'tiled_cancelled',
    'tiled_pending',
    'tiled_busy',
    'tiled_source',
    'tiled_parameters',
    'tiled_pricing',
    'tiled_size',
    'tiled_balance',
    'tiled_price_changed',
    'tiled_model',
    'tiled_capacity',
    'tiled_original',
    'session_changed',
    'artifact_gallery_missing',
    'ambiguous_billing',
  };
  return error is LfnException && publicCodes.contains(error.code)
      ? error.code
      : 'tiled_failed';
}
