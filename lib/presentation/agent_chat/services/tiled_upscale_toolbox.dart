import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/agent/agent_types.dart';
import '../../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../../core/agent/resources/agent_chat_resource_reference_codec.dart';
import '../../../core/constants/api_constants.dart';
import '../../../core/database/database_providers.dart';
import '../../../data/datasources/remote/nai_image_generation_api_service.dart';
import '../../../data/repositories/gallery_folder_repository.dart';
import '../../../data/services/auth_provider.dart';
import '../../../data/services/lfn/lfn_client.dart';
import '../../../data/services/lfn/tiled/lfn_tile_quote.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_backend.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_exception.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_plan.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_request.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_service.dart';
import '../../providers/image_generation_provider.dart';
import '../../providers/lfn_generation_billing.dart';
import '../../providers/subscription_provider.dart';
import 'agent_attached_image.dart';
import 'agent_chat_image_codec.dart';
import 'agent_resource_resolver.dart';
import 'defined_agent_tool.dart';
import 'generation_workspace_path_resolver.dart';

const _sources = {'image_path', 'resource_ref', 'attachment_index'};
const _samplers = <String>[
  Samplers.kEulerAncestral,
  Samplers.kEuler,
  Samplers.kDpmpp2sAncestral,
  Samplers.kDpmpp2m,
];
const _properties = <String, dynamic>{
  'resource_ref': AgentChatResourceReferenceCodec.jsonSchema,
  'image_path': {'type': 'string', 'minLength': 1},
  'attachment_index': {'type': 'integer', 'minimum': 1},
  'factor': {
    'type': 'integer',
    'minimum': TiledUpscalePlan.minScale,
    'maximum': TiledUpscalePlan.maxScale,
  },
  'model': {'type': 'string', 'minLength': 1},
  'prompt': {'type': 'string'},
  'negative_prompt': {'type': 'string'},
  'strength': {
    'type': 'number',
    'minimum': 0,
    'maximum': 1,
    'default': TiledUpscaleRequest.defaultStrength,
  },
  'steps': {
    'type': 'integer',
    'minimum': TiledUpscaleRequest.minSteps,
    'maximum': TiledUpscaleRequest.maxSteps,
    'default': TiledUpscaleRequest.defaultSteps,
  },
  'cfg': {
    'type': 'number',
    'minimum': TiledUpscaleRequest.minCfg,
    'maximum': TiledUpscaleRequest.maxCfg,
    'default': TiledUpscaleRequest.defaultCfg,
  },
  'sampler': {
    'type': 'string',
    'enum': _samplers,
    'default': TiledUpscaleRequest.defaultSampler,
  },
  'seed': {'type': 'integer', 'minimum': 0, 'maximum': 0xFFFFFFFF},
  'concurrency': {
    'type': 'integer',
    'minimum': TiledUpscaleRequest.minConcurrency,
    'maximum': TiledUpscaleRequest.maxLfnConcurrency,
  },
};

/// A one-use grant for a frozen input, backend, quote, and gallery destination.
final class TiledApproval {
  TiledApproval._({
    required String call,
    required String args,
    required String sessionId,
    required TiledUpscaleSource source,
    required TiledUpscalePlan plan,
    required TiledUpscaleRequest request,
    required TiledUpscaleTileBackend backend,
    required TiledUpscaleQuote quote,
    required String root,
    required this.summary,
  }) : _call = call,
       _args = args,
       _sessionId = sessionId,
       _source = source,
       _plan = plan,
       _request = request,
       _backend = backend,
       _quote = quote,
       _root = root;

  final String _call;
  final String _args;
  final String _sessionId;
  final TiledUpscaleSource _source;
  final TiledUpscalePlan _plan;
  final TiledUpscaleRequest _request;
  final TiledUpscaleTileBackend _backend;
  final TiledUpscaleQuote _quote;
  final String _root;
  final Map<String, dynamic> summary;
  final _age = Stopwatch()..start();
  bool _approved = false;

  TiledUpscaleQuote get quote => _quote;

  /// Authoritative Anlas estimate for direct NovelAI accounts; `null` for LFN
  /// accounts where [summary]`['cost']` carries the AFF / NewAPI quote.
  int? get estimatedAnlas =>
      _quote.backend == TiledUpscaleBackendKind.nai ? _quote.anlasCost : null;

  /// Cost value evaluated against the permission gate and high-cost threshold.
  ///
  /// Returns `0` when free, a positive known charge for paid NAI or LFN quotes,
  /// or `null` when LFN settlement pricing is unknown (`automatic` / missing
  /// NewAPI price) so Autopilot still asks for confirmation.
  int? get chargeEstimate {
    if (_quote.isFree) return 0;
    if (_quote.backend == TiledUpscaleBackendKind.nai) {
      return _quote.anlasCost;
    }
    final settlement = _quote.settlement;
    if (settlement == null || settlement == LfnSettlement.automatic) {
      return null;
    }
    if (settlement == LfnSettlement.newApi && _quote.newApiUsd == null) {
      return null;
    }
    final affCost = (_quote.totalAff ?? 0).ceil();
    return math.max(1, math.max(_quote.anlasCost, affCost));
  }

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
    required GenerationWorkspacePathResolver workspace,
    required this.indexOriginal,
    required this.galleryRoot,
    required this.resolveBackend,
    TiledUpscaleService? service,
    this.defaultModel,
    this.onRunStart,
    this.onRunEnd,
    this.onBillingDirty,
  }) : _workspace = workspace,
       _service = service ?? TiledUpscaleService();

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
    defaultModel: () =>
        ref.mounted ? ref.read(generationParamsNotifierProvider).model : null,
    resolveBackend: () {
      if (!ref.mounted) return null;
      final auth = ref.read(authNotifierProvider);
      final lfnSession = auth.lfnSession;
      if (lfnSession != null && lfnSession.isCurrent) {
        return LfnTiledUpscaleBackend(lfnSession);
      }
      if (auth.isAuthenticated) {
        final billing = ref.read(subscriptionBillingViewProvider);
        return NaiTiledUpscaleBackend(
          ref.read(naiImageGenerationApiServiceProvider),
          isOpus: billing.isOpus,
          opusQuotaExhausted: billing.opusQuotaExhausted,
        );
      }
      return null;
    },
    onRunStart: () {
      if (ref.mounted) {
        ref.read(tiledUpscaleActivityProvider.notifier).beginRun();
      }
    },
    onRunEnd: () {
      if (ref.mounted) {
        ref.read(tiledUpscaleActivityProvider.notifier).endRun();
      }
    },
    onBillingDirty: (lfnSession) {
      if (!ref.mounted) return;
      if (lfnSession != null) {
        if (lfnSession.isCurrent) {
          ref.invalidate(lfnBillingProvider(lfnSession));
        }
      } else {
        ref
            .read(subscriptionNotifierProvider.notifier)
            .schedulePostBillingRefresh();
      }
    },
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
  GenerationWorkspacePathResolver _workspace;
  final Future<int?> Function(String) indexOriginal;
  final Future<String?> Function() galleryRoot;
  final TiledUpscaleTileBackend? Function() resolveBackend;
  final String? Function()? defaultModel;
  final void Function()? onRunStart;
  final void Function()? onRunEnd;
  final void Function(LfnSession? lfnSession)? onBillingDirty;
  final TiledUpscaleService _service;
  final _images = AgentChatImageCache();
  String? _imageChat;
  TiledApproval? _pending;
  AbortController? _active;

  GenerationWorkspacePathResolver get workspace => _workspace;

  void configureFileAccess({
    required String workspaceDir,
    required bool allowOutsideWorkspace,
  }) {
    _workspace = GenerationWorkspacePathResolver(
      workspaceDir: workspaceDir,
      allowOutsideWorkspace: allowOutsideWorkspace,
    );
  }

  AgentTool tool() => DefinedAgentTool(
    name: name,
    label: 'Tiled Upscale',
    description:
        'Upscale and redraw one image in overlapping 1024×1024 tiles via the '
        'active LFN or NovelAI account, stitch seamlessly, and save a new PNG '
        'in the local gallery. Set integer factor 2–6 and optional low '
        'strength 0–1 (default 0.10), plus optional model, prompt, '
        'negative_prompt, steps (1–50, default 28; V5 Medium fixed at 14), '
        'cfg (0–10, default 5.0), sampler, seed, and concurrency. Choose one '
        'input: a local gallery or generation history resource_ref, a '
        'workspace image_path, or a 1-based attachment_index. The launcher '
        'computes a real-time quote and applies the active permission mode '
        '(confirming before running in Ask and Full Access, or running '
        'automatically in Autopilot below the high-cost threshold). '
        'Never automatically resubmit.',
    parameters: {
      'type': 'object',
      'additionalProperties': false,
      'required': const ['factor'],
      // Some text providers reject a root-level oneOf. Enforce it in prepare.
      'properties': _properties,
    },
    executionModeOverride: ToolExecutionMode.sequential,
    executeWithControl: _run,
  );

  // Invalidate preparation and grants awaiting an asynchronous check.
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
    if (token.signal.aborted) {
      throw const TiledUpscaleException(TiledUpscaleException.cancelled);
    }
    if (!_current(chat)) {
      throw const TiledUpscaleException(TiledUpscaleException.sessionChanged);
    }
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
      throw const TiledUpscaleException('tiled_resource_unavailable');
    }
    final Uint8List? bytes;
    try {
      bytes = await resolveImage(reference);
    } on FileSystemException {
      throw const TiledUpscaleException('tiled_resource_unavailable');
    }
    if (bytes == null || bytes.isEmpty) {
      throw const TiledUpscaleException('tiled_resource_unavailable');
    }
    return (bytes, '${reference.source} · ${reference.resourceId}');
  }

  Future<(Uint8List, String)> _loadAttachment(
    Object? index,
    List<Message> turnMessages,
    String chat,
  ) async {
    const missing = TiledUpscaleException('tiled_attachment_missing');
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
    if (data.length > ((TiledUpscaleSource.maxBytes + 2) ~/ 3) * 4) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSize);
    }
    if (_imageChat != chat) {
      _images.clear();
      _imageChat = chat;
    }
    final bytes = await _images.resolve(source);
    if (bytes == null || bytes.isEmpty) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
    }
    return (bytes, label);
  }

  Future<(Uint8List, String)> _load(
    Map<String, dynamic> args,
    String chat,
    List<Message>? turnMessages,
  ) async {
    const invalid = TiledUpscaleException(TiledUpscaleException.invalidSource);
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
    const invalid = TiledUpscaleException(TiledUpscaleException.invalidSource);
    const limit = TiledUpscaleSource.maxBytes;
    if (raw is! String) throw invalid;
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.contains('\x00') ||
        trimmed.replaceAll('\\', '/').startsWith('//') ||
        (Uri.tryParse(trimmed)?.hasScheme == true && !p.isAbsolute(trimmed))) {
      throw invalid;
    }
    final String resolved;
    try {
      resolved = await workspace.resolveLocalImagePath(trimmed);
    } on Object {
      throw invalid;
    }
    final file = File(resolved);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) throw invalid;
    if (stat.size > limit) {
      throw const TiledUpscaleException(TiledUpscaleException.invalidSize);
    }
    final label =
        await workspace.readPathForExistingFile(trimmed) ??
        p.basename(resolved);
    final handle = await file.open();
    try {
      final bytes = await handle.read(stat.size);
      if (bytes.length != stat.size) throw invalid;
      return (bytes, label);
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
      throw const TiledUpscaleException(TiledUpscaleException.busy);
    }
    final parsed = _validateArgs(id, args);
    final frozen = jsonEncode(args);
    final epoch = _grantEpoch;
    final chat = activeChat();
    final token = _active = AbortController();
    final dioCancel = CancelToken();
    void onTokenAbort(String? _) {
      if (!dioCancel.isCancelled) dioCancel.cancel('aborted');
    }

    token.signal.addListener(onTokenAbort);
    signal?.addListener(token.abort);
    try {
      _guard(chat, token);
      final backend = resolveBackend();
      if (backend == null) {
        throw const TiledUpscaleException(TiledUpscaleException.authRequired);
      }

      final (bytes, label) = await _load(args, chat, turnMessages);
      _guard(chat, token);
      final source = await TiledUpscaleSource.fromBytes(bytes);
      _guard(chat, token);
      backend.guardSource(source.bytes);

      final plan = source.plan(parsed.factor);
      final models = await backend.loadAvailableModels(cancelToken: dioCancel);
      _guard(chat, token);
      if (models.isEmpty) {
        throw const TiledUpscaleException(
          TiledUpscaleException.modelUnavailable,
        );
      }
      final modelOption = _selectModel(models, parsed.model);
      final request = TiledUpscaleRequest(
        scale: parsed.factor,
        model: modelOption.nativeModelId,
        prompt: parsed.prompt,
        negativePrompt: parsed.negativePrompt,
        strength: parsed.strength,
        steps: parsed.steps,
        cfg: parsed.cfg,
        sampler: parsed.sampler,
        seed: parsed.seed,
        concurrency: parsed.concurrency,
      );
      request.validate();

      final quote = await backend.quote(
        plan: plan,
        request: request,
        cancelToken: dioCancel,
      );
      _guard(chat, token);
      if (quote.insufficientBalance) {
        throw const TiledUpscaleException(
          TiledUpscaleException.insufficientCredits,
          status: 402,
        );
      }

      final root = await galleryRoot();
      _guard(chat, token);
      if (root == null || root.trim().isEmpty) {
        throw const TiledUpscaleException('artifact_gallery_missing');
      }
      if (epoch != _grantEpoch) {
        throw const TiledUpscaleException('tiled_approval');
      }

      final item = TiledApproval._(
        call: id,
        args: frozen,
        sessionId: chat,
        source: source,
        plan: plan,
        request: request,
        backend: backend,
        quote: quote,
        root: root,
        summary: Map.unmodifiable(<String, dynamic>{
          'source': _plain(label),
          'sha256': source.digest,
          'gallery': _plain(p.basename(root)),
          'backend': backend.kind.name,
          'model': modelOption.label,
          'model_id': modelOption.nativeModelId,
          'input': '${source.width}×${source.height}',
          'factor': parsed.factor,
          'output': '${plan.outputWidth}×${plan.outputHeight}',
          'grid': '${plan.columns}×${plan.rows}',
          'tiles': plan.tileCount,
          'strength': request.strength,
          'steps': request.effectiveSteps,
          'cfg': request.cfg,
          'sampler': request.effectiveSampler,
          if (request.seed != null) 'seed': request.seed,
          if (request.concurrency != null) 'concurrency': request.concurrency,
          if (request.prompt.trim().isNotEmpty)
            'prompt': _plain(request.prompt.trim()),
          if (request.negativePrompt.trim().isNotEmpty)
            'negative_prompt': _plain(request.negativePrompt.trim()),
          'cost': _formatQuoteCost(quote),
          'is_free': quote.isFree,
        }),
      );
      _pending = item;
      _pendingSignal = signal;
      signal?.addListener(_discardOnAbort);
      return item;
    } finally {
      token.signal.removeListener(onTokenAbort);
      signal?.removeListener(token.abort);
      _active = null;
    }
  }

  TiledUpscaleModelOption _selectModel(
    List<TiledUpscaleModelOption> models,
    String? requestedModel,
  ) {
    if (requestedModel != null) {
      final trimmed = requestedModel.trim();
      final native = tryResolveTiledUpscaleNativeModel(trimmed);
      for (final option in models) {
        if (option.nativeModelId == native ||
            option.nativeModelId.toLowerCase() == trimmed.toLowerCase() ||
            option.wireId?.toLowerCase() == trimmed.toLowerCase()) {
          return option;
        }
      }
      throw const TiledUpscaleException(TiledUpscaleException.modelUnavailable);
    }

    final preferred = defaultModel?.call();
    if (preferred != null && preferred.trim().isNotEmpty) {
      final native = tryResolveTiledUpscaleNativeModel(preferred);
      for (final option in models) {
        if (option.nativeModelId == native) return option;
      }
    }
    return models.first;
  }

  static _ParsedTiledArgs _validateArgs(String id, Map<String, dynamic> args) {
    const invalid = TiledUpscaleException(
      TiledUpscaleException.invalidParameters,
    );
    if (id.isEmpty ||
        args.entries.any(
          (e) => !_properties.containsKey(e.key) || e.value == null,
        ) ||
        _sources.where(args.containsKey).length != 1) {
      throw invalid;
    }

    final factor = args['factor'];
    if (factor is! int ||
        factor < TiledUpscalePlan.minScale ||
        factor > TiledUpscalePlan.maxScale) {
      throw invalid;
    }

    final rawStrength = args['strength'] ?? TiledUpscaleRequest.defaultStrength;
    if (rawStrength is! num ||
        !rawStrength.isFinite ||
        rawStrength < 0 ||
        rawStrength > 1) {
      throw invalid;
    }

    final rawSteps = args['steps'] ?? TiledUpscaleRequest.defaultSteps;
    if (rawSteps is! int ||
        rawSteps < TiledUpscaleRequest.minSteps ||
        rawSteps > TiledUpscaleRequest.maxSteps) {
      throw invalid;
    }

    final rawCfg = args['cfg'] ?? TiledUpscaleRequest.defaultCfg;
    if (rawCfg is! num ||
        !rawCfg.isFinite ||
        rawCfg < TiledUpscaleRequest.minCfg ||
        rawCfg > TiledUpscaleRequest.maxCfg) {
      throw invalid;
    }

    final rawSampler = args['sampler'] ?? TiledUpscaleRequest.defaultSampler;
    if (rawSampler is! String || !_samplers.contains(rawSampler)) {
      throw invalid;
    }

    final rawModel = args['model'];
    if (rawModel != null && (rawModel is! String || rawModel.trim().isEmpty)) {
      throw invalid;
    }

    final rawPrompt = args['prompt'] ?? '';
    if (rawPrompt is! String) throw invalid;

    final rawNegative = args['negative_prompt'] ?? '';
    if (rawNegative is! String) throw invalid;

    final rawSeed = args['seed'];
    if (rawSeed != null &&
        (rawSeed is! int || rawSeed < 0 || rawSeed > 0xFFFFFFFF)) {
      throw invalid;
    }

    final rawConcurrency = args['concurrency'];
    if (rawConcurrency != null &&
        (rawConcurrency is! int ||
            rawConcurrency < TiledUpscaleRequest.minConcurrency ||
            rawConcurrency > TiledUpscaleRequest.maxLfnConcurrency)) {
      throw invalid;
    }

    return _ParsedTiledArgs(
      factor: factor,
      model: rawModel as String?,
      prompt: rawPrompt,
      negativePrompt: rawNegative,
      strength: rawStrength.toDouble(),
      steps: rawSteps,
      cfg: rawCfg.toDouble(),
      sampler: rawSampler,
      seed: rawSeed as int?,
      concurrency: rawConcurrency as int?,
    );
  }

  static String _formatQuoteCost(TiledUpscaleQuote quote) {
    if (quote.isFree) return '0 (free)';
    if (quote.backend == TiledUpscaleBackendKind.lfn) {
      if (quote.lfnQuote case final lfnQuote?) {
        return formatLfnQuote(lfnQuote);
      }
      if (quote.totalAff case final aff?) {
        return formatLfnAff(aff);
      }
    }
    return '${quote.anlasCost} Anlas';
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

  bool _sameBackend(TiledUpscaleTileBackend expected) {
    final current = resolveBackend();
    if (current == null || current.kind != expected.kind) return false;
    if (expected is LfnTiledUpscaleBackend &&
        current is LfnTiledUpscaleBackend) {
      return identical(expected.session, current.session) &&
          expected.session.isCurrent;
    }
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
        'A new confirmation is required to run tiled upscale.',
      );
    }
    final token = _active = AbortController();
    final dioCancel = CancelToken();
    void onTokenAbort(String? _) {
      if (!dioCancel.isCancelled) dioCancel.cancel('aborted');
    }

    token.signal.addListener(onTokenAbort);
    signal?.addListener(token.abort);
    final chat = item._sessionId;
    final plan = item._plan;
    final epoch = _grantEpoch;
    final activeLfnSession = item._backend is LfnTiledUpscaleBackend
        ? item._backend.session
        : null;
    bool cancelled() => token.signal.aborted || !_current(chat);
    var runStarted = false;
    try {
      final root = await galleryRoot();
      _guard(chat, token);
      if (root != item._root || epoch != _grantEpoch || !_valid(item)) {
        throw const TiledUpscaleException('tiled_approval');
      }
      if (!_sameBackend(item._backend)) {
        throw const TiledUpscaleException(TiledUpscaleException.sessionChanged);
      }

      onRunStart?.call();
      runStarted = true;

      final timer = Stopwatch()..start();
      var lastCompleted = -1;
      TiledUpscaleStage? lastStage;
      final runResult = await _service.run(
        source: item._source,
        request: item._request,
        backend: item._backend,
        cancelToken: dioCancel,
        isCancelled: cancelled,
        outputDirectory: item._root,
        onProgress: (progress) {
          if (cancelled()) return;
          final changed =
              progress.stage != lastStage ||
              progress.completedTiles != lastCompleted;
          if (!changed) return;
          if (lastCompleted >= 0 &&
              progress.stage == lastStage &&
              progress.completedTiles != progress.totalTiles &&
              timer.elapsedMilliseconds < 200) {
            return;
          }
          lastStage = progress.stage;
          lastCompleted = progress.completedTiles;
          timer.reset();
          onUpdate?.call(
            agentToolTextResult(
              '${progress.stage.name}: ${progress.completedTiles} / ${progress.totalTiles}',
            ),
          );
        },
      );
      _guard(chat, token);
      final path = runResult.savedPath;
      if (path.isEmpty ||
          !p.isWithin(item._root, path) ||
          !await File(path).exists()) {
        throw const TiledUpscaleException('tiled_output');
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
        'width': runResult.width,
        'height': runResult.height,
        'tiles': plan.tileCount,
        'seed': runResult.seed,
        'model': item._request.nativeModelId,
        'watermark_signed': runResult.watermarkSigned,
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
        'Tiled upscale did not complete. Check the gallery before retrying.',
      );
    } finally {
      if (runStarted) {
        onRunEnd?.call();
        onBillingDirty?.call(activeLfnSession);
      }
      token.signal.removeListener(onTokenAbort);
      signal?.removeListener(token.abort);
      _active = null;
    }
  }
}

final class _ParsedTiledArgs {
  const _ParsedTiledArgs({
    required this.factor,
    required this.model,
    required this.prompt,
    required this.negativePrompt,
    required this.strength,
    required this.steps,
    required this.cfg,
    required this.sampler,
    required this.seed,
    required this.concurrency,
  });

  final int factor;
  final String? model;
  final String prompt;
  final String negativePrompt;
  final double strength;
  final int steps;
  final double cfg;
  final String sampler;
  final int? seed;
  final int? concurrency;
}

String tiledFailureCode(Object error) {
  const publicCodes = <String>{
    'tiled_approval',
    'tiled_busy',
    'tiled_cancelled',
    'tiled_attachment_missing',
    'tiled_resource_unavailable',
    'tiled_source',
    'tiled_protected_source',
    'tiled_parameters',
    'tiled_size',
    'tiled_auth_required',
    'tiled_model_unavailable',
    'tiled_insufficient_credits',
    'tiled_rate_limit',
    'tiled_partial_failure',
    'tiled_api_unavailable',
    'tiled_pricing',
    'tiled_save_failed',
    'tiled_output',
    'tiled_session_changed',
    'session_changed',
    'artifact_gallery_missing',
  };
  if (error is TiledUpscaleException) {
    if (error.code == TiledUpscaleException.sessionChanged) {
      return 'session_changed';
    }
    if (publicCodes.contains(error.code)) {
      return error.code;
    }
  }
  return 'tiled_failed';
}
