import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/platform/image_file_picker.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/repositories/gallery_folder_repository.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../../data/services/lfn/tiled/lfn_tiled_service.dart';
import '../../adaptive/adaptive_layout.dart';
import '../../providers/alias_resolver_service.dart';
import '../../providers/lfn_generation_billing.dart';
import '../../providers/lfn_models.dart';
import '../../themes/design_tokens.dart';
import '../../utils/clipboard_image.dart';
import '../../widgets/app_branch_visibility.dart';
import '../../widgets/common/themed_confirm_dialog.dart';
import 'tiled_editor.dart';
import 'tiled_media.dart';
import 'tiled_prompts.dart';
import 'tiled_task_panel.dart';

final tiledServiceProvider = Provider.autoDispose
    .family<LfnTiledService, LfnSession>(
      (ref, session) => LfnTiledService(session),
    );

class TiledUpscaleScreen extends ConsumerWidget {
  const TiledUpscaleScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(lfnSessionProvider);
    return Scaffold(
      body: SafeArea(
        child: session == null
            ? Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(DesignTokens.spacingMd),
                  child: Text(context.l10n.lfnTiledSignIn),
                ),
              )
            : _Workbench(
                key: ObjectKey(session),
                session: session,
                service: ref.watch(tiledServiceProvider(session)),
              ),
      ),
    );
  }
}

class _Workbench extends ConsumerStatefulWidget {
  const _Workbench({super.key, required this.session, required this.service});
  final LfnSession session;
  final LfnTiledService service;

  @override
  ConsumerState<_Workbench> createState() => _WorkbenchState();
}

class _WorkbenchState extends ConsumerState<_Workbench> {
  final _draft = TiledDraft();
  final _scroll = ScrollController();
  final _progress = ValueNotifier<TileProgress?>(null);
  final _actionKey = GlobalKey();
  final _editorKey = GlobalKey();
  final _promptKey = GlobalKey();
  final _sourceKey = GlobalKey();
  CancelToken? _token;
  TileJob? _pending;
  Object? _failure;
  String? _saved;
  bool _busy = false, _visible = false, _loaded = false;
  int _journalRead = 0;
  bool get _current => mounted && widget.session.isCurrent;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = AppBranchVisibility.of(context);
    if (visible == _visible) return;
    _visible = visible;
    widget.service.observing = visible;
    if (visible && !_busy) unawaited(_refresh());
  }

  @override
  void dispose() {
    // Leaving the page is an observer detach, not a paid job cancellation.
    widget.service.observing = false;
    _draft.dispose();
    _progress.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_busy || !_current) return;
    setState(() {
      _loaded = false;
      _failure = null;
    });
    if (await _readJournal() && _current) {
      setState(() {});
      if (_pending != null || _failure != null) _showAction();
    }
  }

  Future<bool> _readJournal() async {
    final request = ++_journalRead;
    try {
      final job = await widget.service.pending();
      if (!_current || request != _journalRead) return false;
      _pending = job;
      _loaded = true;
    } catch (e) {
      if (!_current || request != _journalRead) return false;
      _failure = e;
      _loaded = false;
    }
    return true;
  }

  void _showAction() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_current || !_visible) return;
      final target = _actionKey.currentContext;
      if (target != null) {
        unawaited(Scrollable.ensureVisible(target, alignment: .5));
      }
    });
  }

  Future<void> _operate(Future<void> Function(CancelToken token) work) async {
    if (!_current || _busy || !_visible || !_loaded) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final token = CancelToken();
    setState(() {
      _busy = true;
      _token = token;
      _failure = null;
      _progress.value = null;
    });
    try {
      await work(token);
    } catch (error) {
      if (_current &&
          !(error is LfnException && error.code == 'tiled_detached')) {
        _failure = error;
      }
    } finally {
      if (_current && (_progress.value != null || _pending != null)) {
        ref.invalidate(lfnBillingProvider);
      }
      if (_current) await _readJournal();
      if (_current) {
        setState(() {
          _token = null;
          _busy = false;
        });
        if (_failure != null || _pending != null || _saved != null) {
          _showAction();
        }
      }
    }
  }

  Future<void> _select({bool paste = false, Uint8List? dropped}) =>
      _operate((_) async {
        LfnTileSource source;
        try {
          if (dropped != null) {
            source = await LfnTileSource.fromBytes(dropped);
          } else if (paste) {
            final file = await ref.read(clipboardFileReaderProvider)(
              logTag: 'TiledUpscale',
            );
            if (file == null) throw const LfnException('tiled_source');
            source = await LfnTileSource.fromBytes(file.bytes);
          } else {
            final result = await pickImageFiles();
            if (result == null) return;
            final path = result.files.single.path;
            if (path == null) throw const LfnException('tiled_source');
            source = await LfnTileSource.fromFile(File(path));
          }
          source.plan(_draft.scale);
        } catch (_) {
          throw const LfnException('tiled_source');
        }
        if (!_current) return;
        _saved = null;
        _draft.edit(() => _draft.source = source);
      });

  void _report(TileProgress value) {
    if (!_current || !_visible) return;
    if (_progress.value == null) _showAction();
    _progress.value = value;
  }

  Future<void> _review(CancelToken token) async {
    final previous = _pending;
    final api = widget.service;
    final ids = ref.read(lfnModelsProvider).asData?.value ?? const <String>[];
    final model = previous == null
        ? _draft.model(ids)
        : previous.supportedModel;
    if (model == null) throw const LfnException('tiled_model');
    // Resolve editor-only aliases and disabled tags just once, before review.
    // Recoveries use the exact journaled request, never an edited library.
    final params =
        previous?.parameters ??
        _draft.freeze(
          model,
          resolve: ref
              .read(aliasResolverServiceProvider.notifier)
              .resolveAliases,
        );
    final source = _draft.source;
    final concurrency = _draft.concurrency;
    final plan = previous?.plan ?? _draft.plan!;
    final gallery = await GalleryFolderRepository.instance.getRootPath();
    if (!_current || !_visible) return;
    if (gallery == null || gallery.isEmpty) {
      throw const LfnException('artifact_gallery_missing');
    }
    final estimate = previous == null
        ? await api.estimate(plan: plan, parameters: params, cancelToken: token)
        : await api.estimateResume(previous, cancelToken: token);
    if (!mounted || !_current || !_visible) return;
    final ok = await confirmTileEstimate(
      context,
      estimate,
      plan,
      model,
      '${widget.session.displayName} · ${widget.session.origin}',
    );
    if (!_current || !_visible || !ok) return;
    if (gallery != await GalleryFolderRepository.instance.getRootPath()) {
      throw const LfnException('artifact_gallery_changed');
    }
    if (!_current || !_visible) return;
    _saved = null;
    final path = previous == null
        ? await api.runSource(
            source: source!,
            scale: plan.scale,
            parameters: params,
            concurrency: concurrency,
            approvedQuote: estimate,
            cancelToken: token,
            onStatus: _report,
          )
        : await api.resume(
            key: previous.key,
            approvedQuote: estimate,
            cancelToken: token,
            onStatus: _report,
          );
    if (_current) _saved = path;
  }

  Future<void> _forget(TileJob job) async {
    final t = context.l10n;
    final confirmed = await ThemedConfirmDialog.show(
      context: context,
      title: t.lfnTiledForget,
      content: t.lfnTiledForgetWarning,
      type: ThemedConfirmDialogType.warning,
      confirmText: t.lfnTiledForget,
    );
    if (_current && _visible && confirmed) {
      await _operate((_) => widget.service.forget(job.key));
    }
  }

  @override
  Widget build(BuildContext context) => AdaptiveSlotLayout(
    builder: (context, areas) {
      final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
      const gap = DesignTokens.spacingMd;
      final pane = (344 * textScale).clamp(344.0, double.infinity);
      final width = areas.workspaceContentMaxWidth;
      final columns = width >= pane * 3 + gap * 2
          ? 3
          : width >= pane * 2 + gap
          ? 2
          : 1;
      return SingleChildScrollView(
        controller: _scroll,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: EdgeInsets.symmetric(
          horizontal: areas.horizontalPadding,
          vertical: DesignTokens.spacingMd,
        ),
        child: AdaptiveContentBounds(
          maxWidth: columns > 1
              ? width
              : AdaptiveBreakpoints.readableContentMaxWidth,
          child: ListenableBuilder(
            listenable: _draft,
            builder: (context, _) => _content(context, columns),
          ),
        ),
      );
    },
  );

  Widget _content(BuildContext context, int columns) {
    final t = context.l10n;
    final locked = _busy || !_loaded || _pending != null;
    Widget editable(GlobalKey key, Widget child) => ExcludeFocus(
      key: key,
      excluding: locked,
      child: IgnorePointer(ignoring: locked, child: child),
    );
    final media = editable(
      _sourceKey,
      TiledSourcePanel(
        draft: _draft,
        pick: _select,
        paste: () => _select(paste: true),
        drop: (bytes) => _select(dropped: bytes),
        onError: () {
          if (_current && !_busy) {
            setState(() => _failure = const LfnException('tiled_source'));
          }
        },
      ),
    );
    final prompts = editable(_promptKey, TiledPrompts(draft: _draft));
    final parameters = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingSm,
      children: [
        editable(
          _editorKey,
          TiledEditor(draft: _draft, session: widget.session),
        ),
        // Only the draft is locked. Recovery and cancellation stay reachable,
        // directly below Advanced instead of below the tallest neighbouring pane.
        Consumer(builder: (context, ref, _) => _actions(context, ref)),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingMd,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                t.lfnTiledTitle,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
            ),
            IconButton(
              tooltip: t.common_refresh,
              onPressed: _busy
                  ? null
                  : () {
                      ref.invalidate(lfnModelsProvider);
                      unawaited(_refresh());
                    },
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        if (columns == 1) ...[
          media,
          prompts,
          parameters,
        ] else
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: DesignTokens.spacingMd,
            children: [
              Expanded(child: parameters),
              if (columns == 3) ...[
                Expanded(child: prompts),
                Expanded(child: media),
              ] else
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: DesignTokens.spacingSm,
                    children: [media, prompts],
                  ),
                ),
            ],
          ),
      ],
    );
  }

  Widget _actions(BuildContext context, WidgetRef ref) {
    final t = context.l10n;
    final job = _pending;
    final error = _failure;
    final models = ref.watch(lfnModelsProvider);
    final ready =
        _loaded &&
        _draft.source != null &&
        _draft.validSeed &&
        _draft.model(models.asData?.value ?? const []) != null &&
        !models.isLoading;
    return Column(
      key: _actionKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: DesignTokens.spacingSm,
      children: [
        if (error != null)
          Semantics(
            liveRegion: true,
            child: Text(
              tileFailure(context, error, pending: job),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (_busy || (!_loaded && error == null))
          ValueListenableBuilder(
            valueListenable: _progress,
            builder: (context, value, _) => TiledProgressView(
              progress: value,
              onCancel: _token?.isCancelled == false
                  ? () => setState(() => _token?.cancel())
                  : null,
            ),
          )
        else if (!_loaded)
          TextButton(onPressed: _refresh, child: Text(t.common_retry))
        else if (job != null)
          TiledRecovery(
            job: job,
            onReconnect: () => _operate((token) async {
              final path = await widget.service.reconnect(
                key: job.key,
                cancelToken: token,
                onStatus: _report,
              );
              if (_current) _saved = path;
            }),
            onCancel: () => _operate((_) async {
              final path = await widget.service.cancelPending(
                job.key,
                onStatus: _report,
              );
              if (_current && path != null) _saved = path;
            }),
            onResume: () => _operate(_review),
            onForget: () => _forget(job),
          )
        else
          FilledButton(
            key: const Key('lfn-tile-review'),
            onPressed: ready ? () => _operate(_review) : null,
            child: Text(t.lfnTiledReview),
          ),
        if (_saved != null && !_busy && job == null) TiledResult(path: _saved!),
      ],
    );
  }
}
