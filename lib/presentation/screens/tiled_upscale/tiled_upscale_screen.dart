import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;

import '../../../core/platform/image_file_picker.dart';
import '../../../core/services/android_foreground_task_service.dart';
import '../../../core/services/file_export_service.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/datasources/remote/nai_image_generation_api_service.dart';
import '../../../data/services/auth_provider.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_backend.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_exception.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_request.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_service.dart';
import '../../adaptive/adaptive_layout.dart';
import '../../providers/alias_resolver_service.dart';
import '../../providers/lfn_generation_billing.dart';
import '../../providers/subscription_provider.dart';
import '../../router/app_routes.dart';
import '../../themes/design_tokens.dart';
import '../../utils/clipboard_image.dart';
import '../../widgets/app_branch_visibility.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/themed_confirm_dialog.dart';
import 'tiled_editor.dart';
import 'tiled_media.dart';
import 'tiled_prompts.dart';
import 'tiled_task_panel.dart';

/// Shared service provider for tiled upscale execution (overridable in tests).
final tiledUpscaleServiceProvider = Provider<TiledUpscaleService>(
  (ref) => TiledUpscaleService(),
);

/// Resolves the active tiled upscale backend from the current auth state:
/// - LFN session active -> [LfnTiledUpscaleBackend]
/// - Official NAI authenticated -> [NaiTiledUpscaleBackend]
/// - Signed out -> `null`
final tiledUpscaleBackendProvider =
    Provider.autoDispose<TiledUpscaleTileBackend?>((ref) {
      final auth = ref.watch(authNotifierProvider);
      final lfnSession = auth.lfnSession;
      if (lfnSession != null && lfnSession.isCurrent) {
        return LfnTiledUpscaleBackend(lfnSession);
      }
      if (auth.isAuthenticated) {
        final billing = ref.watch(subscriptionBillingViewProvider);
        return NaiTiledUpscaleBackend(
          ref.watch(naiImageGenerationApiServiceProvider),
          isOpus: billing.isOpus,
          opusQuotaExhausted: billing.opusQuotaExhausted,
        );
      }
      return null;
    });

class TiledUpscaleScreen extends ConsumerStatefulWidget {
  const TiledUpscaleScreen({super.key});

  @override
  ConsumerState<TiledUpscaleScreen> createState() => _TiledUpscaleScreenState();
}

class _TiledUpscaleScreenState extends ConsumerState<TiledUpscaleScreen> {
  final _draft = TiledDraft();
  final _scroll = ScrollController();
  final _progress = ValueNotifier<TiledUpscaleProgress?>(null);
  final _retryCountdown = ValueNotifier<int?>(null);
  final _actionKey = GlobalKey();
  final _sourceKey = GlobalKey();

  TiledUpscaleTileBackend? _activeBackend;
  List<TiledUpscaleModelOption> _availableModels = const [];
  bool _modelsLoading = false;
  CancelToken? _modelsCancelToken;

  Object? _lastQuoteKey;
  Timer? _quoteDebounce;
  CancelToken? _quoteCancelToken;
  TiledUpscaleQuote? _quote;
  bool _quoteLoading = false;
  Object? _quoteError;

  int _concurrencyLimit = TiledUpscaleRequest.defaultFallbackConcurrency;
  TiledUpscaleSessionCache? _sessionCache;
  List<int> _failedTileIndices = const [];

  CancelToken? _runCancelToken;
  Timer? _retryCountdownTimer;
  Object? _failure;
  TiledUpscaleRunResult? _result;
  bool _busy = false;
  bool _cancelled = false;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _draft.addListener(_onDraftChanged);
    _draft.prompt.promptController.addListener(_onPromptTextChanged);
    _draft.prompt.negativeController.addListener(_onPromptTextChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = AppBranchVisibility.of(context);
  }

  @override
  void dispose() {
    _cancelled = true;
    _runCancelToken?.cancel('TiledUpscaleScreen disposed');
    _modelsCancelToken?.cancel('TiledUpscaleScreen disposed');
    _quoteCancelToken?.cancel('TiledUpscaleScreen disposed');
    _quoteDebounce?.cancel();
    _retryCountdownTimer?.cancel();
    _draft.prompt.promptController.removeListener(_onPromptTextChanged);
    _draft.prompt.negativeController.removeListener(_onPromptTextChanged);
    _disposeSessionCache();
    _draft.dispose();
    _progress.dispose();
    _retryCountdown.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _disposeSessionCache() {
    final cache = _sessionCache;
    _sessionCache = null;
    _failedTileIndices = const [];
    if (cache != null) {
      unawaited(cache.dispose());
    }
  }

  void _onPromptTextChanged() {
    if (!mounted) return;
    if (_sessionCache != null || _failedTileIndices.isNotEmpty) {
      setState(_disposeSessionCache);
    }
  }

  void _onDraftChanged() {
    if (!mounted) return;
    _failure = null;
    _result = null;
    _disposeSessionCache();
    final nextQuoteKey = _draft.quoteSignature;
    if (nextQuoteKey != _lastQuoteKey) {
      _scheduleQuoteRefresh();
    }
  }

  void _syncBackend(TiledUpscaleTileBackend? backend) {
    if (identical(backend, _activeBackend)) return;
    _activeBackend = backend;
    _modelsCancelToken?.cancel('backend changed');
    _modelsCancelToken = null;
    _quoteCancelToken?.cancel('backend changed');
    _quoteCancelToken = null;
    _quoteDebounce?.cancel();
    _disposeSessionCache();
    _quote = null;
    _quoteError = null;
    _quoteLoading = false;
    _lastQuoteKey = null;
    _failure = null;
    _availableModels = const [];
    _concurrencyLimit = backend?.kind == TiledUpscaleBackendKind.nai
        ? TiledUpscaleRequest.naiFixedConcurrency
        : TiledUpscaleRequest.defaultFallbackConcurrency;

    if (backend != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(_activeBackend, backend)) {
          unawaited(_loadModels(backend));
        }
      });
    }
  }

  Future<void> _loadModels(TiledUpscaleTileBackend backend) async {
    _modelsCancelToken?.cancel();
    final token = CancelToken();
    _modelsCancelToken = token;
    if (mounted) {
      setState(() => _modelsLoading = true);
    }
    try {
      final models = await backend.loadAvailableModels(cancelToken: token);
      if (!mounted || token.isCancelled || !identical(_activeBackend, backend)) {
        return;
      }
      final needsModelUpdate =
          models.isNotEmpty &&
          !models.any((m) => m.nativeModelId == _draft.model);
      setState(() {
        _availableModels = models;
        _modelsLoading = false;
      });
      if (needsModelUpdate) {
        _draft.edit(() => _draft.model = models.first.nativeModelId);
      } else {
        _scheduleQuoteRefresh(immediate: true);
      }
    } on Object {
      if (!mounted || token.isCancelled || !identical(_activeBackend, backend)) {
        return;
      }
      setState(() {
        _availableModels = const [];
        _modelsLoading = false;
      });
    }
  }

  void _scheduleQuoteRefresh({bool immediate = false}) {
    _quoteDebounce?.cancel();
    _quoteCancelToken?.cancel();
    _quoteCancelToken = null;

    final backend = _activeBackend;
    final plan = _draft.plan;
    final quoteKey = _draft.quoteSignature;
    if (backend == null ||
        plan == null ||
        quoteKey == null ||
        _availableModels.isEmpty) {
      if (_quote != null || _quoteLoading || _quoteError != null) {
        setState(() {
          _lastQuoteKey = quoteKey;
          _quote = null;
          _quoteLoading = false;
          _quoteError = null;
        });
      }
      return;
    }

    _lastQuoteKey = quoteKey;
    if (immediate) {
      unawaited(_fetchQuote(backend, quoteKey));
      return;
    }
    _quoteDebounce = Timer(const Duration(milliseconds: 150), () {
      if (mounted && identical(_activeBackend, backend)) {
        unawaited(_fetchQuote(backend, quoteKey));
      }
    });
  }

  Future<TiledUpscaleQuote?> _fetchQuote(
    TiledUpscaleTileBackend backend,
    Object quoteKey,
  ) async {
    final plan = _draft.plan;
    if (plan == null) return null;
    _quoteCancelToken?.cancel();
    final token = CancelToken();
    _quoteCancelToken = token;
    if (mounted) {
      setState(() {
        _quoteLoading = true;
        _quoteError = null;
      });
    }
    try {
      final request = _draft.buildRequest();
      final quote = await backend.quote(
        plan: plan,
        request: request,
        cancelToken: token,
      );
      if (!mounted ||
          token.isCancelled ||
          !identical(_activeBackend, backend) ||
          _draft.quoteSignature != quoteKey) {
        return null;
      }
      setState(() {
        _quote = quote;
        _quoteLoading = false;
        _quoteError = null;
        _concurrencyLimit = quote.concurrencyLimit;
      });
      return quote;
    } on Object catch (error) {
      if (!mounted ||
          token.isCancelled ||
          !identical(_activeBackend, backend) ||
          _draft.quoteSignature != quoteKey) {
        return null;
      }
      setState(() {
        _quote = null;
        _quoteLoading = false;
        _quoteError = error;
      });
      return null;
    }
  }

  void _showAction() => _showPanel(_actionKey);

  void _showPanel(GlobalKey key) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_visible) return;
      final target = key.currentContext;
      if (target != null) {
        unawaited(Scrollable.ensureVisible(target));
      }
    });
  }

  void _startRetryCountdown(int? seconds) {
    _retryCountdownTimer?.cancel();
    _retryCountdownTimer = null;
    if (seconds == null || seconds <= 0) {
      _retryCountdown.value = null;
      return;
    }
    _retryCountdown.value = seconds;
    _retryCountdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _cancelled) {
        timer.cancel();
        return;
      }
      final current = _retryCountdown.value;
      if (current == null || current <= 1) {
        timer.cancel();
        _retryCountdown.value = null;
      } else {
        _retryCountdown.value = current - 1;
      }
    });
  }

  Future<void> _select({bool paste = false, Uint8List? dropped}) async {
    if (!mounted || _busy || !_visible) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _busy = true;
      _cancelled = false;
      _failure = null;
      _progress.value = null;
    });
    try {
      final TiledUpscaleSource source;
      if (dropped != null) {
        source = await TiledUpscaleSource.fromBytes(dropped);
      } else if (paste) {
        final file = await ref.read(clipboardFileReaderProvider)(
          logTag: 'TiledUpscale',
        );
        if (!mounted || _cancelled) return;
        if (file == null) {
          throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
        }
        source = await TiledUpscaleSource.fromBytes(file.bytes);
      } else {
        final result = await pickImageFiles();
        if (!mounted || _cancelled || result == null || result.files.isEmpty) {
          return;
        }
        final file = result.files.single;
        if (file.path case final path?) {
          source = await TiledUpscaleSource.fromFile(File(path));
        } else if (file.bytes case final bytes?) {
          source = await TiledUpscaleSource.fromBytes(bytes);
        } else {
          throw const TiledUpscaleException(TiledUpscaleException.invalidSource);
        }
      }
      if (mounted && !_cancelled) {
        _disposeSessionCache();
        _draft.edit(() => _draft.source = source);
        _showPanel(_sourceKey);
      }
    } on TiledUpscaleException catch (e) {
      _failure = e;
    } on Object {
      _failure = const TiledUpscaleException(
        TiledUpscaleException.invalidSource,
      );
    } finally {
      if (mounted) {
        setState(() {
          if (_cancelled) {
            _failure = const TiledUpscaleException(
              TiledUpscaleException.cancelled,
            );
          }
          _busy = false;
        });
        if (_failure != null) _showAction();
      }
    }
  }

  Future<void> _start({bool retryFailed = false}) async {
    if (!mounted || _busy || !_visible) return;
    final backend = _activeBackend;
    final source = _draft.source;
    final plan = _draft.plan;
    if (backend == null ||
        source == null ||
        plan == null ||
        !_draft.validSeed ||
        _availableModels.isEmpty) {
      return;
    }

    FocusManager.instance.primaryFocus?.unfocus();

    // Capture handles before async gaps for Riverpod lifecycle safety.
    final service = ref.read(tiledUpscaleServiceProvider);
    final activityNotifier = ref.read(tiledUpscaleActivityProvider.notifier);
    final foreground = ref.read(androidForegroundTaskServiceProvider);
    final aliasResolver =
        ref.read(aliasResolverServiceProvider.notifier).resolveAliases;
    final activeLfnSession =
        backend is LfnTiledUpscaleBackend ? backend.session : null;
    final subscriptionNotifier = backend is NaiTiledUpscaleBackend
        ? ref.read(subscriptionNotifierProvider.notifier)
        : null;

    final request = _draft.buildRequest(
      resolveAliases: aliasResolver,
      maxConcurrency: _concurrencyLimit,
    );

    if (!retryFailed) {
      // Check source guard before confirmation dialog.
      try {
        backend.guardSource(source.bytes);
      } on TiledUpscaleException catch (error) {
        setState(() => _failure = error);
        _showAction();
        return;
      }

      final quoteKey = _draft.quoteSignature;
      final quote =
          _quote ?? (quoteKey == null ? null : await _fetchQuote(backend, quoteKey));
      if (!mounted || !identical(_activeBackend, backend)) return;
      if (quote == null) {
        setState(
          () => _failure =
              _quoteError ??
              const TiledUpscaleException(
                TiledUpscaleException.pricingUnavailable,
              ),
        );
        _showAction();
        return;
      }
      if (quote.insufficientBalance) {
        setState(
          () => _failure = const TiledUpscaleException(
            TiledUpscaleException.insufficientCredits,
            status: 402,
          ),
        );
        _showAction();
        return;
      }
      if (!quote.isFree) {
        final t = context.l10n;
        final modelLabel = _availableModels
                .where((m) => m.nativeModelId == request.nativeModelId)
                .firstOrNull
                ?.label ??
            request.nativeModelId;
        final confirmed = await ThemedConfirmDialog.show(
          context: context,
          title: t.lfnTiledConfirmTitle,
          content: t.lfnTiledConfirmBody(
            plan.outputWidth,
            plan.outputHeight,
            plan.columns,
            plan.rows,
            plan.tileCount,
            modelLabel,
            request.strength.toStringAsFixed(2),
            formatTiledUpscaleCost(context, quote),
          ),
          confirmText: t.lfnTiledStart,
          cancelText: t.common_cancel,
          icon: Icons.grid_view_rounded,
        );
        if (!confirmed || !mounted || !identical(_activeBackend, backend)) {
          return;
        }
      }
    }

    final runToken = CancelToken();
    _runCancelToken = runToken;
    setState(() {
      _busy = true;
      _cancelled = false;
      _failure = null;
      _result = null;
      _progress.value = TiledUpscaleProgress(
        stage: TiledUpscaleStage.preparing,
        completedTiles: retryFailed ? (_sessionCache?.completedIndices.length ?? 0) : 0,
        totalTiles: plan.tileCount,
      );
      _retryCountdown.value = null;
    });
    _showAction();

    activityNotifier.beginRun();
    final releaseForeground = await foreground.tryAcquire(
      context: 'TiledUpscale',
    );
    try {
      if (!mounted || _cancelled || runToken.isCancelled) {
        throw const TiledUpscaleException(TiledUpscaleException.cancelled);
      }

      final TiledUpscaleSessionCache cache;
      if (retryFailed &&
          _sessionCache != null &&
          !_sessionCache!.isDisposed) {
        cache = _sessionCache!;
      } else {
        _disposeSessionCache();
        cache = await service.createSessionCache(
          source: source,
          request: request,
          backend: backend,
        );
        _sessionCache = cache;
      }

      final runResult = await service.run(
        source: source,
        request: request,
        backend: backend,
        cancelToken: runToken,
        isCancelled: () => _cancelled || !mounted,
        sessionCache: cache,
        onProgress: (progress) {
          if (!mounted || _cancelled) return;
          _progress.value = progress;
          _startRetryCountdown(progress.retryingAfterSeconds);
          unawaited(
            foreground.updateProgress(
              progress: progress.completedTiles,
              max: progress.totalTiles,
              text: '${progress.completedTiles} / ${progress.totalTiles}',
            ),
          );
        },
      );

      if (mounted) {
        _sessionCache = null;
        _failedTileIndices = const [];
        _result = runResult;
        _cancelled = false;
      }
    } on TiledUpscaleException catch (error) {
      _failure = error;
      if (error.isPartialFailure && error.failedTileIndices.isNotEmpty) {
        _failedTileIndices = error.failedTileIndices;
      } else {
        _disposeSessionCache();
      }
    } on Object {
      _failure = const TiledUpscaleException(TiledUpscaleException.failed);
      _disposeSessionCache();
    } finally {
      _retryCountdownTimer?.cancel();
      _retryCountdownTimer = null;
      _retryCountdown.value = null;
      if (identical(_runCancelToken, runToken)) {
        _runCancelToken = null;
      }
      activityNotifier.endRun();
      await releaseForeground();
      if (mounted) {
        if (activeLfnSession != null && activeLfnSession.isCurrent) {
          ref.invalidate(lfnBillingProvider(activeLfnSession));
        } else if (subscriptionNotifier != null) {
          subscriptionNotifier.schedulePostBillingRefresh();
        }
        setState(() {
          if (_cancelled && _result == null) {
            _failure = const TiledUpscaleException(
              TiledUpscaleException.cancelled,
            );
          }
          _busy = false;
        });
        _showAction();
      }
    }
  }

  Future<void> _saveAs() async {
    final saved = _result;
    if (saved == null || !mounted) return;
    final t = context.l10n;
    try {
      final exported = await FileExportService.saveFileFromPath(
        sourcePath: saved.savedPath,
        fileName: p.basename(saved.savedPath),
        dialogTitle: t.lfnTiledSaveAs,
        mimeType: 'image/png',
        allowedExtensions: const ['png'],
      );
      if (mounted && exported != null) {
        AppToast.success(context, t.lfnTiledSaved);
      }
    } on Object {
      if (mounted) {
        AppToast.error(context, t.lfnTiledSaveError);
      }
    }
  }

  void _cancelRun() {
    if (_cancelled) return;
    setState(() => _cancelled = true);
    _runCancelToken?.cancel('Cancelled by user');
  }

  bool get _canStart =>
      _activeBackend != null &&
      _draft.source != null &&
      _draft.plan != null &&
      _draft.validSeed &&
      _availableModels.isNotEmpty &&
      !_modelsLoading &&
      _quote?.insufficientBalance != true;

  bool get _canRetryFailed =>
      !_busy &&
      _activeBackend != null &&
      _draft.source != null &&
      _draft.plan != null &&
      _sessionCache != null &&
      !_sessionCache!.isDisposed &&
      _failedTileIndices.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final backend = ref.watch(tiledUpscaleBackendProvider);
    _syncBackend(backend);

    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final pane = (344 * textScale).clamp(344.0, double.infinity);
    // Reuse panels when only viewport height changes during IME animation.
    final source = _sourcePanel();
    final settings = _settingsPanel();
    return Scaffold(
      body: SafeArea(
        child: AdaptiveSlotLayout(
          builder: (context, areas) =>
              _workspace(context, areas, pane, source, settings),
        ),
      ),
    );
  }

  Widget _sourcePanel() => _locked(
    _sourceKey,
    ListenableBuilder(
      listenable: _draft,
      builder: (_, _) => TiledSourcePanel(
        draft: _draft,
        pick: _select,
        paste: () => _select(paste: true),
        drop: (bytes) => _select(dropped: bytes),
        onClear: () {
          _disposeSessionCache();
          _draft.edit(() => _draft.source = null);
        },
        onError: () {
          if (mounted && !_busy) {
            setState(
              () => _failure = const TiledUpscaleException(
                TiledUpscaleException.invalidSource,
              ),
            );
            _showAction();
          }
        },
      ),
    ),
  );

  Widget _settingsPanel() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: DesignTokens.spacingMd,
    children: [
      _locked(
        null,
        ListenableBuilder(
          listenable: _draft,
          builder: (_, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: DesignTokens.spacingMd,
            children: [
              TiledEditor(
                draft: _draft,
                availableModels: _availableModels,
                modelsLoading: _modelsLoading,
                signedIn: _activeBackend != null,
                onSignIn: () => context.push(AppRoutes.login),
                onRetryModels: _activeBackend == null
                    ? null
                    : () => unawaited(_loadModels(_activeBackend!)),
              ),
              TiledPrompts(draft: _draft),
              TiledAdvancedSection(
                draft: _draft,
                isNaiBackend:
                    _activeBackend?.kind == TiledUpscaleBackendKind.nai,
                concurrencyLimit: _concurrencyLimit,
              ),
            ],
          ),
        ),
      ),
      ListenableBuilder(
        listenable: _draft,
        builder: (context, _) => _actions(context),
      ),
    ],
  );

  Widget _workspace(
    BuildContext context,
    AdaptiveSlotAreas areas,
    double pane,
    Widget source,
    Widget settings,
  ) {
    const gap = DesignTokens.spacingMd;
    final wide = areas.workspaceContentMaxWidth >= pane * 2 + gap;
    return SingleChildScrollView(
      controller: _scroll,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.symmetric(
        horizontal: areas.horizontalPadding,
        vertical: gap,
      ),
      child: AdaptiveContentBounds(
        maxWidth: wide
            ? areas.workspaceContentMaxWidth
            : AdaptiveBreakpoints.readableContentMaxWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: gap,
          children: [
            Text(
              context.l10n.lfnTiledTitle,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            if (wide)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: gap,
                children: [
                  Expanded(child: source),
                  Expanded(child: settings),
                ],
              )
            else ...[
              source,
              settings,
            ],
          ],
        ),
      ),
    );
  }

  Widget _locked(Key? key, Widget child) => ExcludeFocus(
    key: key,
    excluding: _busy,
    child: IgnorePointer(ignoring: _busy, child: child),
  );

  Widget _actions(BuildContext context) {
    final t = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final quote = _quote;

    return Column(
      key: _actionKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingSm,
      children: [
        if (_failure case final error?)
          Semantics(
            liveRegion: true,
            child: Text(
              tileFailure(context, error),
              key: const Key('tiled-upscale-error'),
              style: theme.textTheme.bodyMedium?.copyWith(
                color:
                    error is TiledUpscaleException && error.isCancelled
                    ? colors.onSurfaceVariant
                    : colors.error,
              ),
            ),
          ),
        if (_busy)
          ValueListenableBuilder<TiledUpscaleProgress?>(
            valueListenable: _progress,
            builder: (_, progress, _) => ValueListenableBuilder<int?>(
              valueListenable: _retryCountdown,
              builder: (_, retrySeconds, _) => TiledProgressView(
                progress: progress,
                retryCountdownSeconds: retrySeconds,
                onCancel: _cancelled ? null : _cancelRun,
              ),
            ),
          )
        else ...[
          if (_quoteLoading)
            Row(
              spacing: DesignTokens.spacingXs,
              children: [
                SizedBox.square(
                  dimension: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    semanticsLabel: t.common_loading,
                  ),
                ),
                Expanded(
                  child: Text(
                    t.common_loading,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            )
          else if (quote != null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: DesignTokens.spacingXxs,
              children: [
                Text(
                  quote.isFree
                      ? t.lfnTiledQuoteFree
                      : t.lfnTiledQuoteCost(
                          formatTiledUpscaleCost(context, quote),
                        ),
                  key: const Key('tiled-quote-summary'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: quote.insufficientBalance
                        ? colors.error
                        : colors.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                if (quote.insufficientBalance)
                  Text(
                    t.lfnTiledBalanceError,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.error,
                    ),
                  ),
              ],
            )
          else if (_quoteError != null)
            Text(
              tileFailure(context, _quoteError!),
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          if (_canRetryFailed)
            FilledButton.tonalIcon(
              key: const Key('tiled-upscale-retry-failed'),
              onPressed: () => _start(retryFailed: true),
              style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
              icon: const Icon(Icons.replay_rounded),
              label: Text(
                t.lfnTiledRetryFailed(_failedTileIndices.length),
                textAlign: TextAlign.center,
              ),
            ),
          FilledButton.icon(
            key: const Key('tiled-upscale-start'),
            onPressed: _canStart ? () => _start(retryFailed: false) : null,
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            icon: const Icon(Icons.auto_fix_high_rounded),
            label: Text(t.lfnTiledStart, textAlign: TextAlign.center),
          ),
          if (_result case final result?)
            Semantics(
              liveRegion: true,
              child: TiledResult(
                result: result,
                onOpenGallery: () => context.go(AppRoutes.localGallery),
                onSaveAs: _saveAs,
                onClear: () => setState(() => _result = null),
              ),
            ),
        ],
      ],
    );
  }
}
