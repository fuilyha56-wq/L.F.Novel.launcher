import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/platform/directory_picker.dart';
import '../../../core/platform/image_file_picker.dart';
import '../../../core/services/file_export_service.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/services/auth_provider.dart';
import '../../../data/services/lfn/artifacts/lfn_artifacts.dart';
import '../../../data/services/lfn/artifacts/lfn_clean_copy.dart';
import '../../../data/services/lfn/lfn_client.dart';
import '../../../data/services/metadata/image_metadata_editor_service.dart';
import '../../adaptive/window_size_class.dart';
import '../../providers/local_gallery_provider.dart';
import '../../providers/share_image_settings_provider.dart';
import '../../services/image_metadata_import_workflow.dart';
import '../../themes/core/layered_surface_style.dart';
import '../../utils/clipboard_image.dart';
import '../../utils/dropped_file_reader.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/themed_confirm_dialog.dart';

enum _InspectorTab { inspect, edit, strip }

enum _EditMode { form, raw }

class _RawChunkRow {
  _RawChunkRow({
    required this.keyController,
    required this.valueController,
    this.originalKey,
    this.isLocked = false,
  });

  final TextEditingController keyController;
  final TextEditingController valueController;
  final String? originalKey;
  final bool isLocked;
  bool markedDeleted = false;

  void dispose() {
    keyController.dispose();
    valueController.dispose();
  }
}

/// 独立「图片解析与元数据工具」页面。
///
/// 不改动既有 [MetadataImportDialog] 快捷导入流程，提供：
/// 1. 完整元数据与隐写载体解析
/// 2. 修改原图数据（常用字段表单 + 原始 PNG 文本块 + 可选同步 Stealth 隐写）
/// 3. 抹去原图数据（单图与多图批量去信息，自动保留受保护的 LFN 溯源载体）
class MetadataInspectorScreen extends ConsumerStatefulWidget {
  const MetadataInspectorScreen({super.key});

  @override
  ConsumerState<MetadataInspectorScreen> createState() =>
      _MetadataInspectorScreenState();
}

class _MetadataInspectorScreenState
    extends ConsumerState<MetadataInspectorScreen> {
  final ImageMetadataEditorService _editorService =
      ImageMetadataEditorService();

  final List<InspectedImageMetadata> _items = [];
  int _selectedIndex = 0;
  _InspectorTab _activeTab = _InspectorTab.inspect;
  _EditMode _editMode = _EditMode.form;
  bool _syncStealth = false;
  bool _isBusy = false;
  bool _isDragging = false;
  bool _isVerifyingWatermark = false;
  String? _busyMessage;
  LfnWatermarkVerification? _watermarkVerification;
  String? _watermarkVerificationError;

  // 表单模式控制器
  final _promptController = TextEditingController();
  final _negativeController = TextEditingController();
  final _softwareController = TextEditingController();
  final _sourceController = TextEditingController();
  final _seedController = TextEditingController();
  final _stepsController = TextEditingController();
  final _scaleController = TextEditingController();
  final _samplerController = TextEditingController();

  // 原始 PNG 块编辑列表
  final List<_RawChunkRow> _rawRows = [];

  InspectedImageMetadata? get _current =>
      _items.isEmpty ? null : _items[_selectedIndex.clamp(0, _items.length - 1)];

  @override
  void dispose() {
    _promptController.dispose();
    _negativeController.dispose();
    _softwareController.dispose();
    _sourceController.dispose();
    _seedController.dispose();
    _stepsController.dispose();
    _scaleController.dispose();
    _samplerController.dispose();
    _disposeRawRows();
    super.dispose();
  }

  void _disposeRawRows() {
    for (final row in _rawRows) {
      row.dispose();
    }
    _rawRows.clear();
  }

  void _syncEditorsFromCurrent() {
    final item = _current;
    _disposeRawRows();
    _watermarkVerification = null;
    _watermarkVerificationError = null;
    if (item == null) {
      _promptController.clear();
      _negativeController.clear();
      _softwareController.clear();
      _sourceController.clear();
      _seedController.clear();
      _stepsController.clear();
      _scaleController.clear();
      _samplerController.clear();
      return;
    }

    final parsed = item.parsed;
    _promptController.text =
        parsed?.prompt ?? item.rawTextChunks['Description'] ?? '';
    _negativeController.text = parsed?.negativePrompt ?? '';
    _softwareController.text =
        item.rawTextChunks['Software'] ?? parsed?.software ?? '';
    _sourceController.text =
        item.rawTextChunks['Source'] ?? parsed?.source ?? '';
    _seedController.text = parsed?.seed?.toString() ?? '';
    _stepsController.text = parsed?.steps?.toString() ?? '';
    _scaleController.text = parsed?.scale?.toString() ?? '';
    _samplerController.text = parsed?.sampler ?? '';

    final entries = item.rawTextChunks.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    for (final entry in entries) {
      _rawRows.add(
        _RawChunkRow(
          keyController: TextEditingController(text: entry.key),
          valueController: TextEditingController(text: entry.value),
          originalKey: entry.key,
          isLocked:
              entry.key == ImageMetadataEditorService.protectedCarrierKeyword,
        ),
      );
    }
  }

  Future<void> _pickImages() async {
    try {
      final result = await pickImageFiles(allowMultiple: true, withData: true);
      if (result == null || result.files.isEmpty || !mounted) return;
      final loaded = <({Uint8List bytes, String fileName, String? filePath})>[];
      for (final file in result.files) {
        Uint8List? bytes = file.bytes;
        final path = file.path;
        if (bytes == null && path != null) {
          bytes = await File(path).readAsBytes();
        }
        if (bytes != null && bytes.isNotEmpty) {
          loaded.add((bytes: bytes, fileName: file.name, filePath: path));
        }
      }
      if (loaded.isNotEmpty) {
        await _ingestImages(loaded, replace: _items.isEmpty);
      }
    } catch (error, stackTrace) {
      AppLogger.e(
        'Failed to pick images in metadata inspector',
        error,
        stackTrace,
        'MetadataInspector',
      );
      if (mounted) {
        AppToast.error(context, context.l10n.metadataImport_readFailed);
      }
    }
  }

  Future<void> _pasteImage() async {
    try {
      final reader = ref.read(clipboardFileReaderProvider);
      final dropped = await reader(logTag: 'MetadataInspector');
      if (!mounted) return;
      if (dropped == null || dropped.bytes.isEmpty) {
        AppToast.warning(context, context.l10n.metadataImport_noDataFound);
        return;
      }
      await _ingestImages([
        (
          bytes: dropped.bytes,
          fileName: dropped.fileName,
          filePath: null,
        ),
      ], replace: _items.isEmpty);
    } catch (error, stackTrace) {
      AppLogger.e(
        'Failed to paste image in metadata inspector',
        error,
        stackTrace,
        'MetadataInspector',
      );
      if (mounted) {
        AppToast.error(context, context.l10n.metadataImport_readFailed);
      }
    }
  }

  Future<void> _handleDrop(PerformDropEvent event) async {
    final loaded = <({Uint8List bytes, String fileName, String? filePath})>[];
    for (final item in event.session.items) {
      final reader = item.dataReader;
      if (reader == null) continue;
      final file = await DroppedFileReader.read(
        reader,
        allowVibeFiles: false,
        allowRemoteImages: false,
        logTag: 'MetadataInspector',
      );
      if (file != null && file.bytes.isNotEmpty) {
        loaded.add((
          bytes: file.bytes,
          fileName: file.fileName,
          filePath: null,
        ));
      }
    }
    if (loaded.isNotEmpty && mounted) {
      await _ingestImages(loaded, replace: _items.isEmpty);
    }
  }

  Future<void> _ingestImages(
    List<({Uint8List bytes, String fileName, String? filePath})> files, {
    required bool replace,
  }) async {
    setState(() {
      _isBusy = true;
      _busyMessage = null;
    });
    try {
      final inspected = <InspectedImageMetadata>[];
      for (final file in files) {
        final item = await _editorService.inspectBytes(
          file.bytes,
          fileName: file.fileName,
          filePath: file.filePath,
        );
        inspected.add(item);
      }
      if (!mounted) return;
      setState(() {
        if (replace) {
          _items
            ..clear()
            ..addAll(inspected);
          _selectedIndex = 0;
        } else {
          final firstNew = _items.length;
          _items.addAll(inspected);
          _selectedIndex = firstNew;
        }
        _syncEditorsFromCurrent();
      });
    } catch (error, stackTrace) {
      AppLogger.e(
        'Failed to inspect image metadata',
        error,
        stackTrace,
        'MetadataInspector',
      );
      if (mounted) {
        AppToast.error(context, context.l10n.metadataImport_processFailed);
      }
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
          _busyMessage = null;
        });
      }
    }
  }

  Future<void> _importCurrentToGeneration() async {
    final item = _current;
    if (item == null) return;
    await ImageMetadataImportWorkflow.shared.run(
      context: context,
      read: ref.read,
      bytes: item.bytes,
      metadata: item.parsed,
      openGenerationPage: true,
    );
  }

  Future<void> _copySummary() async {
    final item = _current;
    if (item == null) return;
    final parsed = item.parsed;
    final lines = <String>[
      if ((parsed?.prompt ?? '').isNotEmpty) 'Prompt: ${parsed!.prompt}',
      if ((parsed?.negativePrompt ?? '').isNotEmpty)
        'Negative: ${parsed!.negativePrompt}',
      if (parsed?.effectiveModel != null) 'Model: ${parsed!.effectiveModel}',
      if (parsed?.seed != null) 'Seed: ${parsed!.seed}',
      if (parsed?.steps != null) 'Steps: ${parsed!.steps}',
      if (parsed?.scale != null) 'CFG Scale: ${parsed!.scale}',
      if (parsed?.sampler != null) 'Sampler: ${parsed!.sampler}',
      if (item.width != null && item.height != null)
        'Size: ${item.width}x${item.height}',
    ];
    final text = lines.isNotEmpty
        ? lines.join('\n')
        : item.rawTextChunks.entries
              .map((e) => '${e.key}: ${e.value}')
              .join('\n\n');
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      AppToast.success(context, context.l10n.common_copied);
    }
  }

  Future<Uint8List> _buildEditedBytes(InspectedImageMetadata item) {
    final effectiveSyncStealth = _syncStealth && !item.hasLfnAlphaWatermark;
    if (_editMode == _EditMode.form) {
      return _editorService.applyFormEdit(
        item,
        MetadataFormEdit(
          prompt: _promptController.text,
          negativePrompt: _negativeController.text,
          software: _softwareController.text,
          source: _sourceController.text,
          seed: _seedController.text,
          steps: _stepsController.text,
          scale: _scaleController.text,
          sampler: _samplerController.text,
        ),
        syncStealth: effectiveSyncStealth,
      );
    }

    final replacements = <String, String?>{};
    for (final row in _rawRows) {
      if (row.isLocked) continue;
      final newKey = row.keyController.text.trim();
      final oldKey = row.originalKey;
      if (row.markedDeleted) {
        if (oldKey != null && oldKey.isNotEmpty) {
          replacements[oldKey] = null;
        }
        continue;
      }
      if (oldKey != null && oldKey != newKey) {
        replacements[oldKey] = null;
      }
      if (newKey.isNotEmpty) {
        replacements[newKey] = row.valueController.text;
      }
    }
    return _editorService.applyRawChunkEdits(
      item.bytes,
      replacements,
      syncStealth: effectiveSyncStealth,
    );
  }

  Future<void> _verifyCurrentWatermark() async {
    final item = _current;
    if (item == null || _isVerifyingWatermark) return;
    setState(() {
      _isVerifyingWatermark = true;
      _watermarkVerification = null;
      _watermarkVerificationError = null;
    });
    final session = ref.read(authNotifierProvider).lfnSession;
    final guestClient = session == null
        ? LfnClient(LfnClient.defaultOrigin)
        : null;
    try {
      final result = await LfnArtifacts.inspectWatermark(
        session?.client ?? guestClient!,
        item.bytes,
      );
      if (!mounted || !identical(_current, item)) return;
      setState(() => _watermarkVerification = result);
    } catch (error) {
      if (!mounted || !identical(_current, item)) return;
      setState(() => _watermarkVerificationError = '$error');
    } finally {
      guestClient?.close();
      if (mounted) setState(() => _isVerifyingWatermark = false);
    }
  }

  Future<void> _saveEdited({required bool overwrite}) async {
    final item = _current;
    if (item == null || !item.canEditInPlace) return;
    if (overwrite && !(await _confirmOverwrite(item))) return;

    setState(() => _isBusy = true);
    try {
      var bytes = await _buildEditedBytes(item);
      final session = ref.read(authNotifierProvider).lfnSession;
      if (session != null &&
          (item.hasProtectedLfnCarrier || item.hasLfnAlphaWatermark)) {
        bytes = await LfnCleanCopy.signLossless(bytes, session: session);
      }
      await _persistBytes(
        item: item,
        bytes: bytes,
        defaultSuffix: '_edited',
        overwrite: overwrite,
      );
    } on LfnProtectedImageException {
      if (mounted) {
        AppToast.warning(context, context.l10n.metadataInspector_protectedError);
      }
    } catch (error, stackTrace) {
      AppLogger.e(
        'Failed to save edited metadata',
        error,
        stackTrace,
        'MetadataInspector',
      );
      if (mounted) {
        AppToast.error(context, '$error');
      }
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _stripCurrent({required bool overwrite}) async {
    final item = _current;
    if (item == null) return;
    if (overwrite && !(await _confirmOverwrite(item))) return;

    setState(() => _isBusy = true);
    try {
      final session = ref.read(authNotifierProvider).lfnSession;
      final sanitized = await _editorService.stripAllMetadata(
        item.bytes,
        fileName: item.fileName,
        stripImage: session == null
            ? null
            : (bytes) => LfnCleanCopy.create(bytes, session: session),
      );
      final outExt = p.extension(sanitized.fileName).toLowerCase();
      await _persistBytes(
        item: item,
        bytes: sanitized.bytes,
        defaultSuffix: '_cleaned',
        overwrite: overwrite,
        outputExtension: outExt.isEmpty ? '.png' : outExt,
        outputMimeType: sanitized.mimeType,
      );
    } on LfnProtectedImageException {
      if (mounted) {
        AppToast.warning(context, context.l10n.metadataInspector_protectedError);
      }
    } catch (error, stackTrace) {
      AppLogger.e(
        'Failed to strip image metadata',
        error,
        stackTrace,
        'MetadataInspector',
      );
      if (mounted) {
        AppToast.error(context, '$error');
      }
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _stripBatchToFolder() async {
    if (_items.isEmpty) return;
    final dirPath = await pickDirectoryPath(
      dialogTitle: context.l10n.metadataInspector_stripBatchAction,
    );
    if (dirPath == null || dirPath.isEmpty || !mounted) return;

    setState(() {
      _isBusy = true;
      _busyMessage = '0/${_items.length}';
    });
    var success = 0;
    try {
      for (var i = 0; i < _items.length; i++) {
        final item = _items[i];
        try {
          final session = ref.read(authNotifierProvider).lfnSession;
          final sanitized = await _editorService.stripAllMetadata(
            item.bytes,
            fileName: item.fileName,
            stripImage: session == null
                ? null
                : (bytes) => LfnCleanCopy.create(bytes, session: session),
          );
          final baseName = p.basenameWithoutExtension(item.fileName);
          final outExt = p.extension(sanitized.fileName).toLowerCase();
          final target = await FileExportService.resolveNonOverwritingPath(
            p.join(
              dirPath,
              '${baseName}_cleaned${outExt.isEmpty ? '.png' : outExt}',
            ),
          );
          await File(target).writeAsBytes(sanitized.bytes, flush: true);
          success++;
        } catch (error) {
          AppLogger.w(
            'Batch strip skipped ${item.fileName}: $error',
            'MetadataInspector',
          );
        }
        if (mounted) {
          setState(() => _busyMessage = '${i + 1}/${_items.length}');
        }
      }
      if (mounted) {
        AppToast.success(
          context,
          context.l10n.metadataInspector_stripBatchSuccess(
            success,
            _items.length,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
          _busyMessage = null;
        });
      }
    }
  }

  Future<bool> _confirmOverwrite(InspectedImageMetadata item) async {
    final path = item.filePath;
    if (path == null || path.isEmpty) return false;
    final confirmed = await ThemedConfirmDialog.show(
      context: context,
      title: context.l10n.metadataInspector_overwriteConfirmTitle,
      content:
          '${context.l10n.metadataInspector_overwriteConfirmBody}\n\n$path',
      type: ThemedConfirmDialogType.warning,
      icon: Icons.warning_amber_rounded,
    );
    return confirmed;
  }

  Future<void> _persistBytes({
    required InspectedImageMetadata item,
    required Uint8List bytes,
    required String defaultSuffix,
    required bool overwrite,
    String outputExtension = '.png',
    String outputMimeType = 'image/png',
  }) async {
    if (overwrite) {
      final path = item.filePath;
      if (path == null || path.isEmpty) return;
      final file = File(path);
      final tempFile = File('$path.tmp');
      await tempFile.writeAsBytes(bytes, flush: true);
      try {
        await tempFile.rename(path);
      } catch (_) {
        await file.writeAsBytes(bytes, flush: true);
        if (await tempFile.exists()) await tempFile.delete();
      }
      final refreshed = await _editorService.inspectBytes(
        bytes,
        fileName: item.fileName,
        filePath: path,
      );
      if (!mounted) return;
      setState(() {
        _items[_selectedIndex] = refreshed;
        _syncEditorsFromCurrent();
      });
      unawaited(
        ref.read(localGalleryNotifierProvider.notifier).refresh(scan: false),
      );
      AppToast.success(context, context.l10n.metadataInspector_overwriteSuccess);
      return;
    }

    final shareSettings = ref.read(shareImageSettingsProvider);
    final baseName = p.basenameWithoutExtension(item.fileName);
    final extWithoutDot = outputExtension.startsWith('.')
        ? outputExtension.substring(1)
        : outputExtension;
    final savedPath = await FileExportService.saveBytes(
      bytes: bytes,
      fileName: '$baseName$defaultSuffix.$extWithoutDot',
      dialogTitle: context.l10n.metadataInspector_saveAsNew,
      mimeType: outputMimeType,
      allowedExtensions: [extWithoutDot],
      preventOverwrite: shareSettings.effectivePreventOverwrite,
    );
    if (savedPath != null && mounted) {
      AppToast.success(
        context,
        context.l10n.metadataInspector_saveSuccess(savedPath),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = context.l10n;

    return DropRegion(
      formats: const [
        Formats.png,
        Formats.jpeg,
        Formats.webp,
        Formats.fileUri,
      ],
      onDropOver: (event) {
        if (!_isDragging) setState(() => _isDragging = true);
        return DropOperation.copy;
      },
      onDropLeave: (_) {
        if (_isDragging) setState(() => _isDragging = false);
      },
      onPerformDrop: (event) async {
        if (_isDragging) setState(() => _isDragging = false);
        await _handleDrop(event);
      },
      child: Scaffold(
        body: Column(
          children: [
            _buildHeader(context, theme, colorScheme),
            if (_isBusy)
              LinearProgressIndicator(
                minHeight: 2,
                color: colorScheme.primary,
              ),
            Expanded(
              child: Stack(
                children: [
                  _current == null
                      ? _buildEmptyDropZone(context, theme, colorScheme)
                      : LayoutBuilder(
                          builder: (context, constraints) {
                            final sizeClass = WindowSizeClass.fromWidth(
                              constraints.maxWidth,
                            );
                            if (sizeClass.isCompact) {
                              return _buildCompactBody(
                                context,
                                theme,
                                colorScheme,
                              );
                            }
                            return _buildWideBody(context, theme, colorScheme);
                          },
                        ),
                  if (_isDragging)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Container(
                          color: colorScheme.primary.withValues(alpha: 0.12),
                          alignment: Alignment.center,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 14,
                            ),
                            decoration: BoxDecoration(
                              color: overlaySurfaceColor(colorScheme),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: colorScheme.primary,
                                width: 1.5,
                              ),
                            ),
                            child: Text(
                              l10n.metadataInspector_dropHint,
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: colorScheme.primary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final l10n = context.l10n;
    return Container(
      constraints: const BoxConstraints(minHeight: 56),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      color: sectionSurfaceColor(colorScheme),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isNarrow = constraints.maxWidth < 560;
          final titleRow = Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.document_scanner_outlined,
                size: 22,
                color: colorScheme.primary,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  l10n.metadataInspector_title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          );
          final actions = Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonalIcon(
                onPressed: _isBusy ? null : _pickImages,
                icon: const Icon(Icons.add_photo_alternate_outlined, size: 18),
                label: Text(l10n.metadataInspector_pickImage),
              ),
              OutlinedButton.icon(
                onPressed: _isBusy ? null : _pasteImage,
                icon: const Icon(Icons.content_paste_rounded, size: 18),
                label: Text(l10n.metadataInspector_pasteImage),
              ),
              if (_items.isNotEmpty)
                TextButton.icon(
                  onPressed: _isBusy
                      ? null
                      : () {
                          setState(() {
                            _items.clear();
                            _selectedIndex = 0;
                            _syncEditorsFromCurrent();
                          });
                        },
                  icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                  label: Text(l10n.metadataInspector_clearList),
                ),
            ],
          );

          if (isNarrow) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                titleRow,
                const SizedBox(height: 8),
                actions,
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: titleRow),
              actions,
            ],
          );
        },
      ),
    );
  }

  Widget _buildEmptyDropZone(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final l10n = context.l10n;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: InkWell(
            onTap: _isBusy ? null : _pickImages,
            borderRadius: BorderRadius.circular(16),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 44),
              decoration: BoxDecoration(
                color: sectionSurfaceColor(colorScheme),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.document_scanner_outlined,
                    size: 52,
                    color: colorScheme.primary.withValues(alpha: 0.8),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    l10n.metadataInspector_title,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    l10n.metadataInspector_subtitle,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    l10n.metadataInspector_dropHint,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _isBusy ? null : _pickImages,
                        icon: const Icon(Icons.folder_open_outlined, size: 18),
                        label: Text(l10n.metadataInspector_pickImage),
                      ),
                      OutlinedButton.icon(
                        onPressed: _isBusy ? null : _pasteImage,
                        icon: const Icon(Icons.content_paste_rounded, size: 18),
                        label: Text(l10n.metadataInspector_pasteImage),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWideBody(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: 360,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: _buildPreviewColumn(context, theme, colorScheme),
          ),
        ),
        VerticalDivider(
          width: 1,
          color: colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: _buildWorkspaceColumn(context, theme, colorScheme),
          ),
        ),
      ],
    );
  }

  Widget _buildCompactBody(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildPreviewColumn(context, theme, colorScheme),
          const SizedBox(height: 16),
          _buildWorkspaceColumn(context, theme, colorScheme),
        ],
      ),
    );
  }

  Widget _buildPreviewColumn(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final item = _current!;
    final l10n = context.l10n;
    final sizeLabel = item.width != null && item.height != null
        ? '${item.width} × ${item.height}'
        : null;
    final kb = (item.bytes.length / 1024).toStringAsFixed(1);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: sectionSurfaceColor(colorScheme),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 340),
                  child: Image.memory(item.bytes, fit: BoxFit.contain),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                item.fileName,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                [
                  item.extension.toUpperCase().replaceFirst('.', ''),
                  ?sizeLabel,
                  '$kb KB',
                ].join(' · '),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 10),
              Text(
                l10n.metadataInspector_detectedSources,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (item.hasTextMetadata)
                    _CarrierChip(
                      label: l10n.metadataInspector_carrierText,
                      color: colorScheme.primary,
                    ),
                  if (item.hasStealthMetadata)
                    _CarrierChip(
                      label: l10n.metadataInspector_carrierStealth,
                      color: colorScheme.tertiary,
                    ),
                  if (item.hasExifMetadata)
                    _CarrierChip(
                      label: l10n.metadataInspector_carrierExif,
                      color: colorScheme.secondary,
                    ),
                  if (item.hasProtectedLfnCarrier)
                    _CarrierChip(
                      label: l10n.metadataInspector_carrierLfnProtected,
                      color: Colors.teal,
                    ),
                  if (item.hasLfnAlphaWatermark)
                    _CarrierChip(
                      label: item.lfnAlphaKind != null
                          ? 'LFN Alpha (${_provenanceLabel(LfnImageProvenance.tryParse(item.lfnAlphaKind)) ?? item.lfnAlphaKind})'
                          : 'LFN Alpha',
                      color: Colors.indigo,
                    ),
                  if (!item.hasAnyMetadata &&
                      !item.hasProtectedLfnCarrier &&
                      !item.hasLfnAlphaWatermark)
                    _CarrierChip(
                      label: l10n.metadataInspector_noMetadata,
                      color: colorScheme.outline,
                    ),
                ],
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _isBusy || _isVerifyingWatermark
                    ? null
                    : _verifyCurrentWatermark,
                icon: _isVerifyingWatermark
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.verified_user_outlined, size: 16),
                label: Text(
                  _isVerifyingWatermark ? '正在校验 LFN 水印…' : '校验 LFN 水印与溯源',
                ),
              ),
              if (_watermarkVerification != null ||
                  _watermarkVerificationError != null) ...[
                const SizedBox(height: 8),
                _buildWatermarkVerificationCard(theme, colorScheme),
              ],
            ],
          ),
        ),
        if (_items.length > 1) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: sectionSurfaceColor(colorScheme),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.metadataInspector_stripBatchCount(_items.length),
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 64,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: _items.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (context, index) {
                      final entry = _items[index];
                      final selected = index == _selectedIndex;
                      return GestureDetector(
                        onTap: () {
                          setState(() {
                            _selectedIndex = index;
                            _syncEditorsFromCurrent();
                          });
                        },
                        child: Container(
                          width: 64,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: selected
                                  ? colorScheme.primary
                                  : Colors.transparent,
                              width: 2,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: Image.memory(
                            entry.bytes,
                            fit: BoxFit.cover,
                            cacheWidth: 128,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildWorkspaceColumn(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final l10n = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<_InspectorTab>(
          segments: [
            ButtonSegment<_InspectorTab>(
              value: _InspectorTab.inspect,
              icon: const Icon(Icons.visibility_outlined, size: 18),
              label: Text(l10n.metadataInspector_tabInspect),
            ),
            ButtonSegment<_InspectorTab>(
              value: _InspectorTab.edit,
              icon: const Icon(Icons.edit_note_rounded, size: 18),
              label: Text(l10n.metadataInspector_tabEdit),
            ),
            ButtonSegment<_InspectorTab>(
              value: _InspectorTab.strip,
              icon: const Icon(Icons.cleaning_services_outlined, size: 18),
              label: Text(l10n.metadataInspector_tabStrip),
            ),
          ],
          selected: {_activeTab},
          showSelectedIcon: false,
          onSelectionChanged: (selection) {
            setState(() => _activeTab = selection.single);
          },
        ),
        const SizedBox(height: 16),
        switch (_activeTab) {
          _InspectorTab.inspect => _buildInspectTab(context, theme, colorScheme),
          _InspectorTab.edit => _buildEditTab(context, theme, colorScheme),
          _InspectorTab.strip => _buildStripTab(context, theme, colorScheme),
        },
      ],
    );
  }

  Widget _buildInspectTab(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final item = _current!;
    final parsed = item.parsed;
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (parsed?.hasData ?? false)
              FilledButton.icon(
                onPressed: _importCurrentToGeneration,
                icon: const Icon(Icons.file_download_outlined, size: 18),
                label: Text(l10n.metadataInspector_importToGeneration),
              ),
            if (item.hasAnyMetadata)
              OutlinedButton.icon(
                onPressed: _copySummary,
                icon: const Icon(Icons.copy_rounded, size: 18),
                label: Text(l10n.metadataInspector_copyAll),
              ),
          ],
        ),
        const SizedBox(height: 16),
        if (!item.hasAnyMetadata)
          _InfoPanel(
            colorScheme: colorScheme,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(
                child: Text(
                  l10n.metadataInspector_noMetadata,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          )
        else ...[
          if ((parsed?.prompt ?? '').isNotEmpty) ...[
            _MetadataBlockCard(
              title: l10n.metadataInspector_fieldPrompt,
              content: parsed!.prompt,
              colorScheme: colorScheme,
            ),
            const SizedBox(height: 12),
          ],
          if ((parsed?.negativePrompt ?? '').isNotEmpty) ...[
            _MetadataBlockCard(
              title: l10n.metadataInspector_fieldNegative,
              content: parsed!.negativePrompt,
              colorScheme: colorScheme,
            ),
            const SizedBox(height: 12),
          ],
          if (parsed != null)
            _InfoPanel(
              colorScheme: colorScheme,
              child: Wrap(
                spacing: 16,
                runSpacing: 10,
                children: [
                  if (parsed.effectiveModel != null)
                    _KeyValueItem(label: 'Model', value: parsed.effectiveModel!),
                  if (parsed.seed != null)
                    _KeyValueItem(label: 'Seed', value: '${parsed.seed}'),
                  if (parsed.steps != null)
                    _KeyValueItem(label: 'Steps', value: '${parsed.steps}'),
                  if (parsed.scale != null)
                    _KeyValueItem(label: 'CFG', value: '${parsed.scale}'),
                  if ((parsed.sampler ?? '').isNotEmpty)
                    _KeyValueItem(label: 'Sampler', value: parsed.sampler!),
                  if ((parsed.software ?? '').isNotEmpty)
                    _KeyValueItem(label: 'Software', value: parsed.software!),
                  if ((parsed.source ?? '').isNotEmpty)
                    _KeyValueItem(label: 'Source', value: parsed.source!),
                ],
              ),
            ),
          if (item.rawTextChunks.isNotEmpty) ...[
            const SizedBox(height: 12),
            _InfoPanel(
              colorScheme: colorScheme,
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(
                  '${l10n.metadataInspector_rawChunks} (${item.rawTextChunks.length})',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                children: [
                  for (final entry in item.rawTextChunks.entries)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            entry.key,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          SelectableText(
                            entry.value,
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildEditTab(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final item = _current!;
    final l10n = context.l10n;
    if (!item.canEditInPlace) {
      return _InfoPanel(
        colorScheme: colorScheme,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            l10n.metadataInspector_pngOnlyEditHint,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ChoiceChip(
              label: Text(l10n.metadataInspector_editModeForm),
              selected: _editMode == _EditMode.form,
              onSelected: (_) => setState(() => _editMode = _EditMode.form),
            ),
            ChoiceChip(
              label: Text(l10n.metadataInspector_editModeRaw),
              selected: _editMode == _EditMode.raw,
              onSelected: (_) => setState(() => _editMode = _EditMode.raw),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (_editMode == _EditMode.form)
          _InfoPanel(
            colorScheme: colorScheme,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _promptController,
                  minLines: 3,
                  maxLines: 6,
                  decoration: InputDecoration(
                    labelText: l10n.metadataInspector_fieldPrompt,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _negativeController,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: l10n.metadataInspector_fieldNegative,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    SizedBox(
                      width: 180,
                      child: TextField(
                        controller: _seedController,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: l10n.metadataInspector_fieldSeed,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 120,
                      child: TextField(
                        controller: _stepsController,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: l10n.metadataInspector_fieldSteps,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 120,
                      child: TextField(
                        controller: _scaleController,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: InputDecoration(
                          labelText: l10n.metadataInspector_fieldScale,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 220,
                      child: TextField(
                        controller: _samplerController,
                        decoration: InputDecoration(
                          labelText: l10n.metadataInspector_fieldSampler,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 220,
                      child: TextField(
                        controller: _softwareController,
                        decoration: InputDecoration(
                          labelText: l10n.metadataInspector_fieldSoftware,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 260,
                      child: TextField(
                        controller: _sourceController,
                        decoration: InputDecoration(
                          labelText: l10n.metadataInspector_fieldSource,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          )
        else
          _InfoPanel(
            colorScheme: colorScheme,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < _rawRows.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  _buildRawChunkRow(i, theme, colorScheme),
                ],
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () {
                      setState(() {
                        _rawRows.add(
                          _RawChunkRow(
                            keyController: TextEditingController(),
                            valueController: TextEditingController(),
                          ),
                        );
                      });
                    },
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(l10n.metadataInspector_addChunk),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 12),
        _InfoPanel(
          colorScheme: colorScheme,
          child: SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(l10n.metadataInspector_syncStealth),
            subtitle: Text(l10n.metadataInspector_syncStealthHint),
            value: _syncStealth,
            onChanged: (value) => setState(() => _syncStealth = value),
          ),
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              onPressed: _isBusy ? null : () => _saveEdited(overwrite: false),
              icon: const Icon(Icons.save_as_outlined, size: 18),
              label: Text(l10n.metadataInspector_saveAsNew),
            ),
            if (item.filePath != null && item.filePath!.isNotEmpty)
              OutlinedButton.icon(
                onPressed: _isBusy ? null : () => _saveEdited(overwrite: true),
                icon: const Icon(Icons.save_outlined, size: 18),
                label: Text(l10n.metadataInspector_overwriteOriginal),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildRawChunkRow(
    int index,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final row = _rawRows[index];
    final l10n = context.l10n;
    final disabled = row.isLocked || row.markedDeleted;
    return Opacity(
      opacity: row.markedDeleted ? 0.45 : 1.0,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 140,
            child: TextField(
              controller: row.keyController,
              enabled: !disabled,
              decoration: InputDecoration(
                labelText: l10n.metadataInspector_chunkKey,
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: row.valueController,
              enabled: !disabled,
              minLines: 1,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: l10n.metadataInspector_chunkValue,
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 4),
          if (row.isLocked)
            const Padding(
              padding: EdgeInsets.all(10),
              child: Icon(Icons.lock_outline, size: 18),
            )
          else
            IconButton(
              icon: Icon(
                row.markedDeleted
                    ? Icons.restore_outlined
                    : Icons.delete_outline,
                size: 20,
              ),
              onPressed: () {
                setState(() {
                  if (row.originalKey == null) {
                    _rawRows.removeAt(index).dispose();
                  } else {
                    row.markedDeleted = !row.markedDeleted;
                  }
                });
              },
            ),
        ],
      ),
    );
  }

  Widget _buildStripTab(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final item = _current!;
    final l10n = context.l10n;
    return _InfoPanel(
      colorScheme: colorScheme,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.cleaning_services_outlined, color: colorScheme.error),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.metadataInspector_tabStrip,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            l10n.metadataInspector_stripDescription,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          if (_busyMessage != null) ...[
            const SizedBox(height: 12),
            Text(
              _busyMessage!,
              style: theme.textTheme.labelMedium?.copyWith(
                color: colorScheme.primary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
          const SizedBox(height: 18),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              FilledButton.icon(
                onPressed: _isBusy
                    ? null
                    : () => _stripCurrent(overwrite: false),
                icon: const Icon(Icons.cleaning_services_outlined, size: 18),
                label: Text(l10n.metadataInspector_stripSingleAction),
              ),
              if (item.filePath != null && item.filePath!.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: _isBusy
                      ? null
                      : () => _stripCurrent(overwrite: true),
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: Text(l10n.metadataInspector_overwriteOriginal),
                ),
              if (_items.length > 1)
                FilledButton.tonalIcon(
                  onPressed: _isBusy ? null : _stripBatchToFolder,
                  icon: const Icon(Icons.drive_folder_upload_outlined, size: 18),
                  label: Text(
                    '${l10n.metadataInspector_stripBatchAction} (${_items.length})',
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  static String? _provenanceLabel(LfnImageProvenance? kind) => switch (kind) {
    LfnImageProvenance.generated => 'LFN 原始生成',
    LfnImageProvenance.processed => 'LFN 图片处理',
    LfnImageProvenance.gallery => 'LFN 画廊作品',
    LfnImageProvenance.shared => 'LFN 分享副本',
    LfnImageProvenance.imported => '外部导入作品',
    null => null,
  };

  Widget _buildWatermarkVerificationCard(
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    final error = _watermarkVerificationError;
    if (error != null) {
      return Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: colorScheme.errorContainer.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          error,
          style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.error),
        ),
      );
    }

    final result = _watermarkVerification!;
    final String title;
    final Color accent;
    final details = <String>[];

    if (result.isVerifiedOriginal) {
      title = 'LFN 水印完整有效';
      accent = Colors.teal;
      final kindLabel = _provenanceLabel(result.kind);
      if (kindLabel != null) details.add('来源：$kindLabel');
      if (result.encrypted) {
        details.add('载体：V2 加密签名');
      } else if (result.legacy) {
        details.add('载体：旧版签名');
      }
      if (result.alphaEmbedded) details.add('已嵌入 Alpha 隐写溯源与纠错');
      if (result.payload case final payload?) {
        if (payload.model != null) details.add('模型：${payload.model}');
        if (payload.timestamp != null) details.add('签发时间：${payload.timestamp}');
        if (payload.metadataStripped == true) details.add('已抹除生成参数');
        if (result.recordFound == true) details.add('命中服务端签发记录');
      }
    } else if (result.alpha case final alpha?) {
      final kindLabel = _provenanceLabel(alpha.kind);
      if (alpha.recoveredPixels != null && alpha.recoveredPixels! > 0) {
        title = '纠错后与 LFN 签发画面匹配（已修复 ${alpha.recoveredPixels} 像素）';
        accent = Colors.orange;
      } else if (alpha.pixelsMatch) {
        title = 'LFN 来源标记与画面匹配';
        accent = Colors.orange;
      } else {
        title = '仅检测到 LFN 来源标记（像素已变动）';
        accent = colorScheme.error;
      }
      if (kindLabel != null) details.add('来源：$kindLabel');
      details.add('原文件完整性校验未通过（不作为未改动原图证明）');
    } else {
      title = '未通过 LFN 水印校验';
      accent = colorScheme.error;
      if (result.error != null && result.error!.isNotEmpty) {
        details.add(result.error!);
      }
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: theme.textTheme.labelMedium?.copyWith(
              color: accent,
              fontWeight: FontWeight.w600,
            ),
          ),
          for (final line in details) ...[
            const SizedBox(height: 3),
            Text(
              line,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _InfoPanel extends StatelessWidget {
  const _InfoPanel({required this.colorScheme, required this.child});

  final ColorScheme colorScheme;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: sectionSurfaceColor(colorScheme),
        borderRadius: BorderRadius.circular(12),
      ),
      child: child,
    );
  }
}

class _CarrierChip extends StatelessWidget {
  const _CarrierChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _MetadataBlockCard extends StatelessWidget {
  const _MetadataBlockCard({
    required this.title,
    required this.content,
    required this.colorScheme,
  });

  final String title;
  final String content;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return _InfoPanel(
      colorScheme: colorScheme,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.copy_rounded, size: 16),
                tooltip: context.l10n.common_copy,
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: content));
                  if (context.mounted) {
                    AppToast.success(context, context.l10n.common_copied);
                  }
                },
              ),
            ],
          ),
          const SizedBox(height: 6),
          SelectableText(content, style: theme.textTheme.bodyMedium),
        ],
      ),
    );
  }
}

class _KeyValueItem extends StatelessWidget {
  const _KeyValueItem({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        SelectableText(
          value,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}
