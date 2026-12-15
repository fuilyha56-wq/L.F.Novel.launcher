import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../themes/design_tokens.dart';
import '../../widgets/common/horizontal_segmented_control.dart';
import '../../widgets/common/image_detail/file_image_detail_data.dart';
import '../../widgets/common/image_detail/image_detail_viewer.dart';
import '../../widgets/common/image_picker_card/image_picker_card.dart';
import '../../widgets/common/image_viewport_surface.dart';
import '../generation/widgets/generation_param_sections.dart';
import '../generation/widgets/generation_segmented_toggle.dart';
import '../settings/widgets/settings_card.dart';
import 'tiled_editor.dart';

class TiledSourcePanel extends StatelessWidget {
  const TiledSourcePanel({
    super.key,
    required this.draft,
    required this.pick,
    required this.paste,
    required this.drop,
    required this.onError,
  });
  final TiledDraft draft;
  final VoidCallback pick, paste, onError;
  final ValueChanged<Uint8List> drop;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final source = draft.source;
    final plan = draft.plan;
    final theme = Theme.of(context);
    return SettingsCard(
      title: t.img2img_sourceImage,
      icon: Icons.image_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingSm,
        children: [
          if (source == null)
            ImagePickerCard(
              key: const Key('lfn-tile-source'),
              label: t.tagLibrary_selectImage,
              icon: Icons.add_photo_alternate_outlined,
              allowRemoteImages: false,
              centerHorizontalContent: true,
              height: 128,
              enableGlowEffect: false,
              onTap: pick,
              onImageSelected: (bytes, _, _) => drop(bytes),
              onError: (_) => onError(),
            )
          else
            _Preview(
              file: null,
              bytes: source.previewBytes,
              label: t.img2img_sourceImage,
            ),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: DesignTokens.spacingXs,
            children: [
              if (source != null)
                TextButton(onPressed: pick, child: Text(t.common_change)),
              TextButton.icon(
                onPressed: paste,
                icon: const Icon(Icons.content_paste),
                label: Text(t.common_paste),
              ),
              if (source != null)
                TextButton(
                  onPressed: () => draft.edit(() => draft.source = null),
                  child: Text(t.common_clear),
                ),
            ],
          ),
          ParamSectionTitle(t.lfnTiledScale),
          HorizontalSegmentedControl(
            child: Align(
              alignment: Alignment.centerLeft,
              child: GenerationSegmentedToggle<int>(
                semanticLabel: t.lfnTiledScale,
                segments: [
                  for (var i = 2; i <= 6; i++)
                    GenerationSegment(value: i, label: '$i×'),
                ],
                selected: draft.scale,
                onChanged: (n) => draft.edit(() => draft.scale = n),
              ),
            ),
          ),
          if (source != null && plan != null) ...[
            Text(
              '${source.size.$1} × ${source.size.$2}  →  ${plan.outputWidth} × ${plan.outputHeight}',
              style: theme.textTheme.titleMedium,
            ),
            Text(
              '${t.lfnTiledGrid}   ${plan.columns} × ${plan.rows} = ${plan.count}',
            ),
          ],
          Text(
            t.lfnTiledLayout,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class TiledResult extends StatelessWidget {
  const TiledResult({super.key, required this.path, this.seed});
  final String path;
  final int? seed;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    return SettingsCard(
      title: t.lfnTiledSaved,
      icon: Icons.photo_library_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingXs,
        children: [
          _Preview(file: File(path), label: t.lfnTiledSaved),
          if (seed != null) SelectableText('${t.generation_seed}: $seed'),
          SelectableText(path, style: Theme.of(context).textTheme.bodySmall),
          FilledButton.tonal(
            onPressed: () => ImageDetailViewer.show(
              context,
              images: [FileImageDetailData(filePath: path)],
              showThumbnails: false,
            ),
            child: Text(t.settings_saveNamingPreview),
          ),
        ],
      ),
    );
  }
}

class _Preview extends StatefulWidget {
  const _Preview({required this.file, required this.label, this.bytes});
  final File? file;
  final Uint8List? bytes;
  final String label;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  late Widget _preview;

  @override
  void initState() {
    super.initState();
    _preview = _buildPreview();
  }

  @override
  void didUpdateWidget(covariant _Preview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file?.path != widget.file?.path ||
        !identical(oldWidget.bytes, widget.bytes) ||
        oldWidget.label != widget.label) {
      _preview = _buildPreview();
    }
  }

  // Keep the bounded image subtree stable while controls and IME metrics change.
  Widget _buildPreview() {
    final ImageProvider provider = widget.file == null
        ? MemoryImage(widget.bytes!)
        : FileImage(widget.file!);
    return RepaintBoundary(
      child: SizedBox(
        height: 264,
        child: ImageViewportSurface(
          child: Image(
            image: ResizeImage(
              provider,
              width: 1024,
              height: 1024,
              policy: ResizeImagePolicy.fit,
            ),
            fit: BoxFit.contain,
            semanticLabel: widget.label,
            frameBuilder: (context, child, frame, synchronous) {
              if (synchronous || frame != null) return child;
              return Center(
                child: SizedBox.square(
                  dimension: 24,
                  child: CircularProgressIndicator(
                    color: ImageViewportSurface.foreground,
                    semanticsLabel: context.l10n.common_loading,
                  ),
                ),
              );
            },
            errorBuilder: (context, _, _) =>
                Center(child: Text(context.l10n.lfnTiledSourceError)),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _preview;
}
