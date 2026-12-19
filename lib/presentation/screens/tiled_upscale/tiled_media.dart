import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_plan.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_service.dart';
import '../../themes/design_tokens.dart';
import '../../widgets/common/image_detail/file_image_detail_data.dart';
import '../../widgets/common/image_detail/image_detail_viewer.dart';
import '../../widgets/common/image_picker_card/image_picker_card.dart';
import '../../widgets/common/image_viewport_surface.dart';
import '../settings/widgets/settings_card.dart';
import 'tiled_editor.dart';

class TiledSourcePanel extends StatelessWidget {
  const TiledSourcePanel({
    super.key,
    required this.draft,
    required this.pick,
    required this.paste,
    required this.drop,
    required this.onClear,
    required this.onError,
  });

  final TiledDraft draft;
  final VoidCallback pick;
  final VoidCallback paste;
  final ValueChanged<Uint8List> drop;
  final VoidCallback onClear;
  final VoidCallback onError;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final theme = Theme.of(context);
    final source = draft.source;
    final plan = draft.plan;
    final planError = draft.planError;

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
              height: 144,
              enableGlowEffect: false,
              onTap: pick,
              onImageSelected: (bytes, _, _) => drop(bytes),
              onError: (_) => onError(),
            )
          else
            _SourceGridPreview(
              bytes: source.bytes,
              sourceWidth: source.width,
              sourceHeight: source.height,
              plan: plan,
              label: t.img2img_sourceImage,
            ),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: DesignTokens.spacingXs,
            runSpacing: DesignTokens.spacingXxs,
            children: [
              if (source != null)
                TextButton(
                  onPressed: pick,
                  style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
                  child: Text(t.common_change),
                ),
              TextButton.icon(
                onPressed: paste,
                style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
                icon: const Icon(Icons.content_paste),
                label: Text(t.common_paste),
              ),
              if (source != null)
                TextButton(
                  onPressed: onClear,
                  style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
                  child: Text(t.common_clear),
                ),
            ],
          ),
          if (source != null && plan != null) ...[
            Text(
              '${source.width} × ${source.height} → '
              '${plan.outputWidth} × ${plan.outputHeight}',
              key: const Key('tiled-plan-dimensions'),
              style: theme.textTheme.titleMedium?.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            Text(
              t.lfnTiledOverlapSummary(
                plan.columns,
                plan.rows,
                plan.tileCount,
                plan.minOverlap,
              ),
              key: const Key('tiled-plan-grid'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ] else if (source != null && planError != null) ...[
            Text(
              t.lfnTiledSizeError,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class TiledResult extends StatelessWidget {
  const TiledResult({
    super.key,
    required this.result,
    required this.onOpenGallery,
    required this.onSaveAs,
    required this.onClear,
  });

  final TiledUpscaleRunResult result;
  final VoidCallback onOpenGallery;
  final VoidCallback onSaveAs;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return SettingsCard(
      title: t.lfnTiledSaved,
      icon: Icons.photo_library_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingSm,
        children: [
          _Preview(file: File(result.savedPath), label: t.lfnTiledSaved),
          Wrap(
            spacing: DesignTokens.spacingSm,
            runSpacing: DesignTokens.spacingXs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '${result.width} × ${result.height}',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              SelectableText(
                '${t.generation_seed}: ${result.seed}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (result.watermarkSigned)
                Container(
                  key: const Key('tiled-result-watermark-badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: DesignTokens.spacingXs,
                    vertical: DesignTokens.spacingXxs,
                  ),
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(DesignTokens.radiusSm),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: DesignTokens.spacingXxs,
                    children: [
                      Icon(
                        Icons.verified_outlined,
                        size: 14,
                        color: colors.onPrimaryContainer,
                      ),
                      Flexible(
                        child: Text(
                          t.lfnTiledWatermarkSigned,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: colors.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          SelectableText(
            result.savedPath,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          Wrap(
            spacing: DesignTokens.spacingXs,
            runSpacing: DesignTokens.spacingXs,
            children: [
              FilledButton.tonalIcon(
                onPressed: () => ImageDetailViewer.show(
                  context,
                  images: [FileImageDetailData(filePath: result.savedPath)],
                  showThumbnails: false,
                ),
                style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
                icon: const Icon(Icons.fullscreen_rounded),
                label: Text(t.settings_saveNamingPreview),
              ),
              FilledButton.tonalIcon(
                key: const Key('tiled-result-open-gallery'),
                onPressed: onOpenGallery,
                style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
                icon: const Icon(Icons.photo_library_outlined),
                label: Text(t.lfnTiledOpenGallery),
              ),
              FilledButton.tonalIcon(
                key: const Key('tiled-result-save-as'),
                onPressed: onSaveAs,
                style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
                icon: const Icon(Icons.save_alt_rounded),
                label: Text(t.lfnTiledSaveAs),
              ),
              TextButton(
                key: const Key('tiled-result-clear'),
                onPressed: onClear,
                style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
                child: Text(t.common_clear),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SourceGridPreview extends StatelessWidget {
  const _SourceGridPreview({
    required this.bytes,
    required this.sourceWidth,
    required this.sourceHeight,
    required this.plan,
    required this.label,
  });

  final Uint8List bytes;
  final int sourceWidth;
  final int sourceHeight;
  final TiledUpscalePlan? plan;
  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return RepaintBoundary(
      child: SizedBox(
        height: 280,
        child: ImageViewportSurface(
          child: Stack(
            fit: StackFit.expand,
            children: [
              _PreviewImage(file: null, bytes: bytes, label: label),
              if (plan case final activePlan?)
                IgnorePointer(
                  child: CustomPaint(
                    key: const Key('tiled-grid-overlay'),
                    painter: TileGridOverlayPainter(
                      sourceWidth: sourceWidth,
                      sourceHeight: sourceHeight,
                      plan: activePlan,
                      overlapColor: colors.primary.withValues(alpha: 0.22),
                      lineColor: Colors.white.withValues(alpha: 0.85),
                      shadowColor: Colors.black.withValues(alpha: 0.45),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Renders tile cell borders and overlap bands over the fitted source preview.
class TileGridOverlayPainter extends CustomPainter {
  const TileGridOverlayPainter({
    required this.sourceWidth,
    required this.sourceHeight,
    required this.plan,
    required this.overlapColor,
    required this.lineColor,
    required this.shadowColor,
  });

  final int sourceWidth;
  final int sourceHeight;
  final TiledUpscalePlan plan;
  final Color overlapColor;
  final Color lineColor;
  final Color shadowColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || sourceWidth <= 0 || sourceHeight <= 0) return;
    final fitted = applyBoxFit(
      BoxFit.contain,
      Size(sourceWidth.toDouble(), sourceHeight.toDouble()),
      size,
    );
    final dest = Alignment.center.inscribe(fitted.destination, Offset.zero & size);
    final sx = dest.width / plan.outputWidth;
    final sy = dest.height / plan.outputHeight;

    final overlapPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = overlapColor;

    // Draw vertical overlap bands between adjacent column tiles.
    for (final seg in plan.xSegments) {
      if (seg.overlapBefore <= 0) continue;
      final band = Rect.fromLTWH(
        dest.left + seg.start * sx,
        dest.top,
        seg.overlapBefore * sx,
        dest.height,
      );
      canvas.drawRect(band, overlapPaint);
    }

    // Draw horizontal overlap bands between adjacent row tiles.
    for (final seg in plan.ySegments) {
      if (seg.overlapBefore <= 0) continue;
      final band = Rect.fromLTWH(
        dest.left,
        dest.top + seg.start * sy,
        dest.width,
        seg.overlapBefore * sy,
      );
      canvas.drawRect(band, overlapPaint);
    }

    final shadowPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..color = shadowColor;
    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = lineColor;

    for (final tile in plan.tiles) {
      final rect = Rect.fromLTWH(
        dest.left + tile.outputX * sx,
        dest.top + tile.outputY * sy,
        tile.outputWidth * sx,
        tile.outputHeight * sy,
      );
      canvas.drawRect(rect, shadowPaint);
      canvas.drawRect(rect, linePaint);
    }
  }

  @override
  bool shouldRepaint(covariant TileGridOverlayPainter oldDelegate) =>
      oldDelegate.sourceWidth != sourceWidth ||
      oldDelegate.sourceHeight != sourceHeight ||
      oldDelegate.plan.outputWidth != plan.outputWidth ||
      oldDelegate.plan.outputHeight != plan.outputHeight ||
      oldDelegate.plan.columns != plan.columns ||
      oldDelegate.plan.rows != plan.rows ||
      oldDelegate.plan.minOverlap != plan.minOverlap ||
      oldDelegate.overlapColor != overlapColor ||
      oldDelegate.lineColor != lineColor ||
      oldDelegate.shadowColor != shadowColor;
}

class _Preview extends StatelessWidget {
  const _Preview({required this.file, required this.label});

  final File file;
  final String label;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox(
        height: 264,
        child: ImageViewportSurface(
          child: _PreviewImage(file: file, bytes: null, label: label),
        ),
      ),
    );
  }
}

class _PreviewImage extends StatefulWidget {
  const _PreviewImage({
    required this.file,
    required this.label,
    this.bytes,
  });

  final File? file;
  final Uint8List? bytes;
  final String label;

  @override
  State<_PreviewImage> createState() => _PreviewImageState();
}

class _PreviewImageState extends State<_PreviewImage> {
  late Widget _preview;

  @override
  void initState() {
    super.initState();
    _preview = _buildPreview();
  }

  @override
  void didUpdateWidget(covariant _PreviewImage oldWidget) {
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
    return Image(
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
      errorBuilder: (context, _, _) => Center(
        child: Text(
          context.l10n.lfnTiledSourceError,
          style: const TextStyle(color: ImageViewportSurface.foreground),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _preview;
}
