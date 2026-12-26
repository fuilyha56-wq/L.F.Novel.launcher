import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/derivatives/derivative_registry.dart';
import '../../../core/derivatives/derivative_render.dart';
import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/services/native_share_service.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/image_share_sanitizer.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/services/lfn/artifacts/lfn_clean_copy.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../../data/services/watermark/watermark_assets.dart';
import '../../../data/models/watermark/watermark_preset.dart';
import '../../../core/watermark/watermark_render_service.dart';
import '../../../core/watermark/watermark_scene.dart';
import '../../../core/watermark/watermark_source_analysis.dart';
import '../../../core/watermark/watermark_tone.dart';
import '../../adaptive/adaptive_layout.dart';
import '../../providers/share_image_settings_provider.dart';
import '../../providers/watermark_settings_provider.dart';
import '../../router/app_routes.dart';
import '../../themes/core/layered_surface_style.dart';
import '../../widgets/common/themed_confirm_dialog.dart';
import '../derivatives/derivative_copy_save_run.dart';
import '../derivatives/derivative_copy_saver.dart';
import 'watermark_draft.dart';
import 'watermark_layer_panel.dart';
import 'watermark_preset_panel.dart';
import 'watermark_editor_controls.dart';
import 'watermark_editor_preview.dart';

class WatermarkEditorSource {
  const WatermarkEditorSource({
    required this.bytes,
    required this.fileName,
    this.path,
  });

  final Uint8List bytes;
  final String fileName;
  final String? path;
}

class WatermarkEditorScreen extends ConsumerStatefulWidget {
  const WatermarkEditorScreen({
    super.key,
    required this.sourceBytes,
    required this.sourceFileName,
    required this.defaultsOnly,
    this.sourcePath,
    this.onChooseSource,
    this.decodePreview = WatermarkRenderService.decodePreview,
    this.renderCopy = WatermarkRenderService.render,
  });

  final Uint8List sourceBytes;
  final String sourceFileName;
  final String? sourcePath;
  final bool defaultsOnly;
  final Future<WatermarkEditorSource?> Function()? onChooseSource;
  final WatermarkPreviewDecoder decodePreview;
  final WatermarkRenderOperation renderCopy;

  @override
  ConsumerState<WatermarkEditorScreen> createState() =>
      _WatermarkEditorScreenState();
}

class _WatermarkEditorScreenState extends ConsumerState<WatermarkEditorScreen> {
  final _previewFocusNode = FocusNode(debugLabel: 'watermark preview');
  final _controlsKey = GlobalKey();
  final _controlsScroll = ScrollController();
  final _logos = <String, ui.Image>{};
  final _luminance = <String, WatermarkLogoLuminance?>{};
  Set<String> _requested = {};
  int _decodeGeneration = 0;
  Future<void> _decodes = Future.value();
  late final WatermarkAssets _assets;
  late final WatermarkAssetLease _lease;
  WatermarkDraft? _current;
  WatermarkDraft get _draft => _current!;
  WatermarkPreset get _preset => _draft.preset;
  WatermarkLayoutKind get _previewKind => _draft.previewKind;
  DerivativeCopySaveRun? _saveRun;
  late Uint8List _sourceBytes;
  late String _sourceFileName;
  String? _sourcePath;
  ui.Image? _sourceImage;
  WatermarkSourceAnalysis? _analysis;
  bool _analysisStarted = false;
  bool _analysisFailed = false;
  bool _loading = true;
  Object? _loadError;
  bool get _saving => _saveRun != null;

  @override
  void initState() {
    super.initState();
    _sourceBytes = widget.sourceBytes;
    _sourceFileName = widget.sourceFileName;
    _sourcePath = widget.sourcePath;
    _assets = ref.read(watermarkAssetsProvider);
    _lease = _assets.retain(const []);
    unawaited(_loadImages());
  }

  Future<void> _loadImages() async {
    try {
      final library = await ref
          .read(watermarkSettingsProvider.notifier)
          .openLibrary();
      if (!mounted) return;
      _lease.retain(library.assetIds);
      final source = await widget.decodePreview(
        _sourceBytes,
        requireStatic: true,
      );
      if (!mounted) {
        source.dispose();
        return;
      }
      _sourceImage = source;
      _current?.dispose();
      _current = WatermarkDraft(library)..addListener(_onDraft);
      if (!widget.defaultsOnly) {
        _draft.previewKind = WatermarkScene.classify(_sourceSize);
      }
      _loading = false;
      _onDraft();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = error;
        _loading = false;
      });
    }
  }

  void _onDraft() {
    if (!mounted) return;
    _lease.retain(_draft.library.assetIds);
    final ids = <String>{
      for (final l in _preset.visibleLogos)
        if (l.assetId case final id?) id,
    };
    if (ids.length != _requested.length || !_requested.containsAll(ids)) {
      _requested = ids;
      final generation = ++_decodeGeneration;
      _decodes = _decodes.then((_) => _loadLogos(generation, ids));
    }
    if (!_analysisStarted && _preset.usesSourceAnalysis) {
      _analysisStarted = true;
      unawaited(_analyzeSource(_sourceBytes));
    }
    setState(() {});
  }

  Future<void> _loadLogos(int generation, Set<String> ids) async {
    if (!mounted || generation != _decodeGeneration) return;
    for (final id in _logos.keys.toList()) {
      if (ids.contains(id)) continue;
      _logos.remove(id)?.dispose();
      _luminance.remove(id);
    }
    var pixels = _logos.values.fold<int>(
      0,
      (sum, image) => sum + image.width * image.height,
    );
    for (final id in ids) {
      if (!mounted || generation != _decodeGeneration) return;
      if (_logos.containsKey(id)) continue;
      ui.Image? pending;
      try {
        final bytes = await _assets.read(id);
        if (!mounted || generation != _decodeGeneration) return;
        pending = await widget.decodePreview(bytes, requireStatic: true);
        if (pixels + pending.width * pending.height > 32000000) continue;
        final luminance = await WatermarkLogoLuminance.fromImage(pending);
        if (!mounted || generation != _decodeGeneration) return;
        pixels += pending.width * pending.height;
        _logos[id] = pending;
        _luminance[id] = luminance;
        pending = null;
      } on Object {
        // The exact offending layer stays visible in the list for rebinding.
      } finally {
        pending?.dispose();
      }
    }
    if (mounted && generation == _decodeGeneration) setState(() {});
  }

  Future<void> _analyzeSource(Uint8List bytes) async {
    try {
      final analysis = await WatermarkSourceAnalysis.fromEncoded(bytes);
      if (!mounted || !identical(bytes, _sourceBytes)) return;
      setState(() => _analysis = analysis);
    } on Object catch (error, stackTrace) {
      AppLogger.e(
        'Failed to analyze watermark source image',
        error,
        stackTrace,
        'WatermarkEditor',
      );
      if (!mounted || !identical(bytes, _sourceBytes)) return;
      setState(() => _analysisFailed = true);
    }
  }

  Size get _sourceSize =>
      _analysis?.sourceSize ??
      Size(_sourceImage!.width.toDouble(), _sourceImage!.height.toDouble());

  WatermarkAutoDecision get _autoDecision {
    final analysis = _analysis;
    if (analysis == null) return WatermarkAutoDecision.none;
    return WatermarkScene.decidePreset(
      canvasSize: _decisionCanvasSize(_sourceSize),
      preset: _preset,
      direction: _previewKind,
      analysis: analysis,
      logos: _logos,
      luminance: _luminance,
      fixedMirror: _draft.dragMirror,
    );
  }

  // 默认方案的竖图/方图/横图预览把示例图拉伸到该比例，判定画布保持原图短边、换成预览比例
  Size _decisionCanvasSize(Size sourceSize) {
    if (!widget.defaultsOnly || _previewKind == WatermarkLayoutKind.universal) {
      return sourceSize;
    }
    final aspect = _previewAspect;
    final shortEdge = math.min(sourceSize.width, sourceSize.height);
    return aspect >= 1
        ? Size(shortEdge * aspect, shortEdge)
        : Size(shortEdge, shortEdge / aspect);
  }

  double get _previewAspect {
    final source = _sourceImage!;
    final originalAspect = source.width / source.height;
    if (!widget.defaultsOnly) return originalAspect;
    return switch (_previewKind) {
      WatermarkLayoutKind.portrait => 9 / 16,
      WatermarkLayoutKind.square => 1.0,
      WatermarkLayoutKind.landscape => 16 / 9,
      WatermarkLayoutKind.universal => originalAspect,
    };
  }

  @override
  void dispose() {
    _saveRun?.close();
    _previewFocusNode.dispose();
    _sourceImage?.dispose();
    _controlsScroll.dispose();
    _current?.dispose();
    ++_decodeGeneration;
    for (final image in _logos.values) {
      image.dispose();
    }
    final lease = _lease;
    unawaited(_decodes.whenComplete(lease.close));
    super.dispose();
  }

  Future<void> _chooseLogo() async {
    final selected = _draft.selected;
    final preset = _preset;
    try {
      final path = await _assets.logos.pickSource(
        dialogTitle: context.l10n.watermark_chooseLogo,
      );
      if (path == null || !mounted) return;
      final id = await _assets.importLogo(path, _lease);
      if (!mounted || preset != _preset) return;
      _requested.remove(id);
      _draft.change(
        preset.replace(
          selected.copyWith(
            assetId: id,
            logo: selected.logo!.copyWith(enabled: true),
          ),
        ),
      );
    } on Object {
      if (mounted) _showError(context.l10n.watermark_logoImportFailed);
    }
  }

  Future<void> _saveCopy() async {
    if (_saving) return;
    final preset = _preset;
    if (!preset.layers.any((l) => l.visible)) {
      _showError(context.l10n.watermark_noLayer);
      return;
    }
    for (final l in preset.visibleLogos) {
      if (!_logos.containsKey(l.assetId)) {
        _draft.select(l.id);
        _showError(context.l10n.watermark_logoMissing);
        return;
      }
    }
    final l10n = context.l10n;
    final run = DerivativeCopySaveRun(
      saver: ref.read(derivativeCopySaverProvider(DerivativeKind.watermark)),
      notices: DerivativeCopySaveNotices.capture(
        context,
        saved: l10n.watermark_saved,
        failed: l10n.watermark_failedGeneric,
        systemGalleryFailed: l10n.watermark_systemGalleryExportFailed,
        galleryIndexFailed: l10n.watermark_galleryRefreshFailed,
      ),
    );
    final globals = ref.read(watermarkSettingsProvider).configuration;
    final render = widget.renderCopy;
    final source = _sourceBytes;
    final name = _sourceFileName;
    final clean = !globals.preserveMetadata ||
        LfnImageContainer.inspect(source).hasMarker;
    final session = clean ? ref.read(lfnSessionProvider) : null;
    void checkSession() {
      if (!clean) return;
      if (!mounted || run.isClosed) {
        throw const DerivativeRenderCancelledException();
      }
      if (!identical(ref.read(lfnSessionProvider), session) ||
          session?.isCurrent == false) {
        throw const LfnException('session_changed');
      }
    }

    final lease = _assets.retain(preset.visibleLogos.map((l) => l.assetId!));
    setState(() => _saveRun = run);
    final outcome = await run.save(
      render: (cancellationToken) async {
        final WatermarkRenderResult result;
        try {
          final snapshot = await _assets.snapshot(preset);
          cancellationToken.throwIfCancelled();
          result = await render(
            WatermarkRenderRequest(
              sourceBytes: source,
              sourceFileName: name,
              settings: preset.project(globals),
              preserveMetadata: globals.preserveMetadata,
              preset: preset,
              assets: snapshot,
              stripImage: clean
                  ? (bytes) {
                      checkSession();
                      return LfnCleanCopy.create(bytes, session: session);
                    }
                  : null,
            ),
            cancellationToken: cancellationToken,
          );
        } finally {
          await lease.close();
        }
        checkSession();
        return result;
      },
      sourceBytes: source,
      sourcePath: _sourcePath,
    );
    if (outcome case DerivativeCopyFailed(:final error, :final stackTrace)) {
      AppLogger.e(
        'Failed to create watermarked copy',
        error,
        stackTrace,
        'WatermarkEditor',
      );
    }
    if (run.isClosed || !mounted) return;
    setState(() => _saveRun = null);
    switch (outcome) {
      case DerivativeCopySaved(:final copy, :final outputPath):
        await _showSaved(
          copy,
          outputPath,
          alreadyStripped: !globals.preserveMetadata,
        );
        if (mounted) Navigator.of(context).pop(outputPath);
      case DerivativeCopyCancelled():
        return;
      case DerivativeCopyFailed():
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.l10n.watermark_failedGeneric),
            behavior: SnackBarBehavior.floating,
          ),
        );
    }
  }

  Future<void> _showSaved(
    DerivativeRenderedCopy result,
    String output, {
    required bool alreadyStripped,
  }) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.l10n.watermark_saved),
        content: SelectableText(output),
        actions: [
          TextButton.icon(
            onPressed: () async {
              final uri = output.contains('://')
                  ? Uri.parse(output)
                  : Uri.file(output);
              await launchUrl(uri, mode: LaunchMode.externalApplication);
            },
            icon: const Icon(Icons.open_in_new),
            label: Text(context.l10n.watermark_open),
          ),
          TextButton.icon(
            onPressed: () => _share(result, alreadyStripped: alreadyStripped),
            icon: const Icon(Icons.share_outlined),
            label: Text(context.l10n.watermark_share),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(context.l10n.common_close),
          ),
        ],
      ),
    );
  }

  Future<void> _share(
    DerivativeRenderedCopy result, {
    required bool alreadyStripped,
  }) async {
    final stripMetadata =
        !alreadyStripped &&
        ref.read(shareImageSettingsProvider).effectiveStripMetadataForCopyAndDrag;
    final session = stripMetadata ? ref.read(lfnSessionProvider) : null;
    try {
      final prepared =
          await ImageShareSanitizer.prepareForCopyOrDragInBackground(
            result.bytes,
            fileName: result.fileName,
            stripMetadata: stripMetadata,
            stripImage: (bytes) => LfnCleanCopy.create(bytes, session: session),
          );
      if (!mounted) return;
      if (stripMetadata &&
          (!identical(ref.read(lfnSessionProvider), session) ||
              session?.isCurrent == false)) {
        throw const LfnException('session_changed');
      }
      await NativeShareService.shareImage(
        bytes: prepared.bytes,
        fileName: prepared.fileName,
        mimeType: prepared.mimeType,
      );
    } on Object {
      if (mounted) _showError(context.l10n.watermark_failedGeneric);
    }
  }

  void _openMetadataSettings() {
    context.go('${AppRoutes.settings}?section=privacy');
  }

  Future<void> _retryLoad() async {
    _sourceImage?.dispose();
    _sourceImage = null;
    _analysisStarted = false;
    setState(() {
      _analysis = null;
      _analysisFailed = false;
      _loadError = null;
      _loading = true;
    });
    await _loadImages();
  }

  Future<void> _chooseSource() async {
    final choose = widget.onChooseSource;
    if (choose == null) return;
    final selected = await choose();
    if (selected == null || !mounted) return;
    _sourceBytes = selected.bytes;
    _sourceFileName = selected.fileName;
    _sourcePath = selected.path;
    await _retryLoad();
  }

  void _showError(Object error) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.l10n.watermark_failed(error.toString())),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _saveRun?.close();
      },
      child: Material(
        color: Theme.of(context).colorScheme.surface,
        child: SafeArea(
          child: Column(
            children: [
              if (keyboardInset == 0) _buildHeader(),
              Expanded(child: _buildBody()),
              _buildActions(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
    child: Row(
      children: [
        Expanded(
          child: Text(
            context.l10n.watermark_editorTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleLarge,
          ),
        ),
        IconButton(
          tooltip: context.l10n.common_close,
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(Icons.close),
        ),
      ],
    ),
  );

  Widget _buildBody() {
    if (_loading) {
      return Center(
        child: CircularProgressIndicator(
          value: MediaQuery.disableAnimationsOf(context) ? 0.72 : null,
        ),
      );
    }
    if (_loadError != null || _sourceImage == null) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.broken_image_outlined,
                  size: 40,
                  color: Theme.of(context).colorScheme.error,
                ),
                const SizedBox(height: 12),
                Text(
                  context.l10n.watermark_sourceLoadFailed,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(context.l10n.common_close),
                    ),
                    if (widget.onChooseSource != null)
                      FilledButton.icon(
                        onPressed: _chooseSource,
                        icon: const Icon(Icons.image_search_outlined),
                        label: Text(context.l10n.watermark_chooseOriginal),
                      )
                    else
                      FilledButton.icon(
                        onPressed: _retryLoad,
                        icon: const Icon(Icons.refresh),
                        label: Text(context.l10n.common_retry),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }
    final globals = ref.watch(watermarkSettingsProvider).configuration;
    return LayoutBuilder(
      builder: (context, constraints) {
        final preview = _buildPreview();
        final selected = _draft.selected;
        final controls = WatermarkEditorControls(
          key: _controlsKey,
          controller: _controlsScroll,
          layerId: selected.id,
          panels: [
            WatermarkPresetPanel(draft: _draft),
            WatermarkLayerPanel(draft: _draft, available: _logos.keys.toSet()),
          ],
          settings: _preset.project(globals, selected: selected),
          layout: _draft.layout,
          selectedLayer: selected.text != null
              ? WatermarkEditableLayer.text
              : WatermarkEditableLayer.logo,
          logoAvailable: _logos.containsKey(selected.assetId),
          preserveMetadata: globals.preserveMetadata,
          onOpenMetadataSettings: _openMetadataSettings,
          onSettingsChanged: _draft.editStyle,
          onLayoutChanged: _draft.editLayout,
          onSelectedLayerChanged: (_) {},
          onChooseLogo: _chooseLogo,
        );
        if (constraints.maxHeight < 180) return controls;
        if (AdaptiveBreakpoints.classifyWidth(
          constraints.maxWidth,
        ).isExpandedOrWider) {
          return Row(
            children: [
              Expanded(child: preview),
              const VerticalDivider(width: 1),
              SizedBox(width: 390, child: controls),
            ],
          );
        }
        final controlsHeight = math.min(330.0, constraints.maxHeight * 0.44);
        return Column(
          children: [
            Expanded(child: preview),
            const Divider(height: 1),
            SizedBox(height: controlsHeight, child: controls),
          ],
        );
      },
    );
  }

  Widget _buildPreview() {
    final decision = _autoDecision;
    return WatermarkEditorPreview(
      source: _sourceImage!,
      aspectRatio: _previewAspect,
      sceneSize: _decisionCanvasSize(_sourceSize),
      preset: _preset,
      decision: decision,
      analysis: _analysisFailed
          ? WatermarkPreviewAnalysis.failed
          : _analysis == null
          ? WatermarkPreviewAnalysis.pending
          : WatermarkPreviewAnalysis.ready,
      logos: _logos,
      selectedLayer: _draft.selected.id,
      layoutKind: _previewKind,
      focusNode: _previewFocusNode,
      onMove: (delta) => _draft.move(delta, decision.mirror),
      onSelect: _draft.select,
      onDragStart: () => _draft.startDrag(decision.mirror),
      onDragEnd: _draft.endDrag,
      onLayoutKindChanged: widget.defaultsOnly
          ? (value) => setState(() => _draft.previewKind = value)
          : null,
    );
  }

  Future<void> _resetDraft() async {
    final preset = _draft.preset;
    final l = context.l10n;
    final confirmed = await ThemedConfirmDialog.show(
      context: context,
      title: l.watermark_reset,
      content: l.lfnPresetsResetDraft,
      confirmText: l.common_reset,
      icon: Icons.restart_alt,
      type: ThemedConfirmDialogType.danger,
    );
    if (confirmed && mounted && !_saving && _draft.preset == preset) {
      _draft.reset();
    }
  }

  Widget _buildActions() {
    final ready =
        _sourceImage != null && !_loading && _loadError == null && !_saving;
    final l10n = context.l10n;
    return Material(
      color: sectionSurfaceColor(Theme.of(context).colorScheme),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: LayoutBuilder(
          builder: (context, box) {
            final compact =
                box.maxWidth < 500 ||
                MediaQuery.textScalerOf(context).scale(14) > 21;
            return Row(
              children: [
                IconButton(
                  tooltip: l10n.watermark_undo,
                  onPressed: ready && _draft.canUndo ? _draft.undo : null,
                  icon: const Icon(Icons.undo),
                ),
                IconButton(
                  tooltip: l10n.lfnPresetsRedo,
                  onPressed: ready && _draft.canRedo ? _draft.redo : null,
                  icon: const Icon(Icons.redo),
                ),
                const SizedBox(height: 24, child: VerticalDivider(width: 24)),
                IconButton(
                  key: const ValueKey('watermark-draft-reset'),
                  tooltip: l10n.watermark_reset,
                  onPressed: ready ? _resetDraft : null,
                  icon: const Icon(Icons.restart_alt),
                ),
                const Spacer(),
                if (!widget.defaultsOnly)
                  if (compact)
                    IconButton.filled(
                      tooltip: _saving
                          ? l10n.watermark_saving
                          : l10n.watermark_saveCopy,
                      onPressed: ready ? _saveCopy : null,
                      icon: const Icon(Icons.save_alt),
                    )
                  else
                    Flexible(
                      flex: 3,
                      child: FilledButton.icon(
                        onPressed: ready ? _saveCopy : null,
                        icon: const Icon(Icons.save_alt),
                        label: Text(
                          _saving
                              ? l10n.watermark_saving
                              : l10n.watermark_saveCopy,
                        ),
                      ),
                    ),
              ],
            );
          },
        ),
      ),
    );
  }
}
