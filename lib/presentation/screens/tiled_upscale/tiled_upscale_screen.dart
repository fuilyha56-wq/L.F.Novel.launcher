import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/platform/directory_picker.dart';
import '../../../core/platform/image_file_picker.dart';
import '../../../core/platform/platform_capabilities.dart';
import '../../../core/services/android_foreground_task_service.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/repositories/gallery_folder_repository.dart';
import '../../../data/services/tiled/local_redraw_options.dart';
import '../../../data/services/tiled/local_tile_service.dart';
import '../../adaptive/adaptive_layout.dart';
import '../../providers/alias_resolver_service.dart';
import '../../themes/design_tokens.dart';
import '../../utils/clipboard_image.dart';
import '../../widgets/app_branch_visibility.dart';
import 'tiled_editor.dart';
import 'tiled_media.dart';
import 'tiled_prompts.dart';
import 'tiled_task_panel.dart';

class TiledUpscaleScreen extends ConsumerStatefulWidget {
  const TiledUpscaleScreen({super.key});

  @override
  ConsumerState<TiledUpscaleScreen> createState() => _TiledUpscaleScreenState();
}

class _TiledUpscaleScreenState extends ConsumerState<TiledUpscaleScreen> {
  final _draft = TiledDraft();
  final _scroll = ScrollController();
  final _progress = ValueNotifier<(int, int)?>(null);
  final _actionKey = GlobalKey();
  final _sourceKey = GlobalKey();
  final _editorKey = GlobalKey();
  Object? _failure;
  String? _saved;
  int? _savedSeed;
  bool _busy = false, _cancelled = false, _visible = false;

  @override
  void initState() {
    super.initState();
    _draft.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = AppBranchVisibility.of(context);
  }

  void _changed() {
    _failure = null;
    _saved = null;
  }

  @override
  void dispose() {
    _cancelled = true;
    _draft.dispose();
    _progress.dispose();
    _scroll.dispose();
    super.dispose();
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

  Future<void> _operate(
    Future<void> Function() work, {
    String failure = 'tiled_source',
  }) async {
    if (!mounted || _busy || !_visible) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _busy = true;
      _cancelled = false;
      _failure = null;
      _progress.value = null;
    });
    _showAction();
    try {
      await work();
    } on LocalTileException catch (e) {
      _failure = e;
    } on Object {
      _failure = LocalTileException(failure);
    } finally {
      if (mounted) {
        setState(() {
          if (_cancelled) {
            _failure = const LocalTileException('tiled_cancelled');
          }
          _busy = false;
        });
        if (_failure != null || _progress.value != null) _showAction();
      }
    }
  }

  Future<void> _select({bool paste = false, Uint8List? dropped}) => _operate(
    () async {
      final LocalTileSource source;
      if (dropped != null) {
        source = await LocalTileSource.fromBytes(dropped);
      } else if (paste) {
        final file = await ref.read(clipboardFileReaderProvider)(
          logTag: 'TiledUpscale',
        );
        if (!mounted || _cancelled) return;
        if (file == null) throw const LocalTileException('tiled_source');
        source = await LocalTileSource.fromBytes(file.bytes);
      } else {
        final result = await pickImageFiles();
        if (!mounted || _cancelled || result == null || result.files.isEmpty) {
          return;
        }
        final file = result.files.single;
        if (file.path case final path?) {
          source = await LocalTileSource.fromFile(File(path));
        } else if (file.bytes case final bytes?) {
          source = await LocalTileSource.fromBytes(bytes);
        } else {
          throw const LocalTileException('tiled_source');
        }
      }
      if (mounted && !_cancelled) {
        _draft.edit(() => _draft.source = source);
        _showPanel(_sourceKey);
      }
    },
  );

  Future<void> _pickModel() => _operate(() async {
    // Mobile document providers may not know an ONNX MIME type.
    final filter = PlatformCapabilities.current.isDesktop;
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: context.l10n.localTileChooseModel,
      type: filter ? FileType.custom : FileType.any,
      allowedExtensions: filter ? const ['onnx'] : null,
      withData: false,
      allowMultiple: false,
    );
    if (!mounted || _cancelled || result == null || result.files.isEmpty) {
      return;
    }
    final path = result.files.single.path;
    if (path == null || p.extension(path).toLowerCase() != '.onnx') {
      throw const LocalTileException('tiled_model');
    }
    _draft.edit(() => _draft.modelPath = path);
    _showPanel(_editorKey);
  }, failure: 'tiled_model');

  Future<void> _pickRedraw() => _operate(() async {
    final folder = await pickDirectoryPath(
      dialogTitle: context.l10n.localTileRedrawPick,
    );
    if (!mounted || _cancelled || folder == null) return;
    if (!await LocalRedrawOptions.hasModels(folder)) {
      throw const LocalTileException('tiled_redraw');
    }
    if (!mounted || _cancelled) return;
    _draft.edit(() => _draft.redrawDirectory = folder);
    _showPanel(_editorKey);
  }, failure: 'tiled_redraw');

  Future<void> _start() => _operate(() async {
    if (!_draft.ready) return;
    final source = _draft.source!;
    final scale = _draft.scale;
    final model = _draft.redraw ? null : _draft.modelPath;
    final strength = _draft.redraw ? _draft.denoise : _draft.strength;
    final redraw = _draft.redraw
        ? _draft.freeze(
            ref.read(aliasResolverServiceProvider.notifier).resolveAliases,
            _draft.parsedSeed ?? math.Random.secure().nextInt(0x100000000),
          )
        : null;
    _saved = null;
    _savedSeed = null;
    _progress.value = (0, _draft.plan!.count);
    final root = await GalleryFolderRepository.instance.getRootPath();
    if (!mounted || _cancelled) return;
    if (root == null || root.isEmpty) {
      throw const LocalTileException('tiled_save');
    }
    final foreground = ref.read(androidForegroundTaskServiceProvider);
    final releaseForeground = await foreground.tryAcquire(
      context: 'TiledUpscale',
    );
    try {
      if (!mounted || _cancelled) return;
      final path = await LocalTileService.run(
        source: source,
        scale: scale,
        strength: strength,
        root: root,
        modelPath: model,
        redraw: redraw,
        cancelled: () => _cancelled || !mounted,
        onProgress: (done, total) {
          if (!mounted || _cancelled) return;
          _progress.value = (done, total);
          unawaited(
            foreground.updateProgress(
              progress: done,
              max: total,
              text: '$done / $total',
            ),
          );
        },
      );
      if (mounted) {
        _saved = path;
        _savedSeed = redraw?.seed;
        // A committed PNG remains a success if cancel arrived during indexing.
        _cancelled = false;
      }
    } finally {
      await releaseForeground();
    }
  }, failure: 'tiled_failed');

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final pane = (344 * textScale).clamp(344.0, double.infinity);
    // Reuse the panels when only viewport height changes during IME animation.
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
        onError: () {
          if (mounted && !_busy) {
            setState(() => _failure = const LocalTileException('tiled_source'));
            _showAction();
          }
        },
      ),
    ),
  );

  Widget _settingsPanel() => Column(
    key: _editorKey,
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
                pickModel: _pickModel,
                pickRedraw: _pickRedraw,
              ),
              if (_draft.redraw) TiledPrompts(draft: _draft),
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
              style: TextStyle(
                color:
                    error is LocalTileException &&
                        error.code == 'tiled_cancelled'
                    ? Theme.of(context).colorScheme.onSurfaceVariant
                    : Theme.of(context).colorScheme.error,
              ),
            ),
          ),
        if (_busy)
          ValueListenableBuilder(
            valueListenable: _progress,
            builder: (_, value, _) => TiledProgressView(
              progress: value,
              redraw: _draft.redraw,
              onCancel: _cancelled
                  ? null
                  : () => setState(() => _cancelled = true),
            ),
          )
        else ...[
          FilledButton.icon(
            key: const Key('local-tile-start'),
            onPressed: _draft.ready ? _start : null,
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            icon: const Icon(Icons.play_arrow_rounded),
            label: Text(
              _draft.redraw ? t.localTileRedrawStart : t.localTileStart,
              textAlign: TextAlign.center,
            ),
          ),
          if (_saved case final path?)
            Semantics(
              liveRegion: true,
              child: TiledResult(path: path, seed: _savedSeed),
            ),
        ],
      ],
    );
  }
}
