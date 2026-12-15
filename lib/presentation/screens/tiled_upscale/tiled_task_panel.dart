import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/tiled/local_tile_service.dart';
import '../../themes/design_tokens.dart';
import '../settings/widgets/settings_card.dart';

class TiledProgressView extends StatelessWidget {
  const TiledProgressView({
    super.key,
    required this.progress,
    required this.onCancel,
    this.redraw = false,
  });
  final bool redraw;
  final (int, int)? progress;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final value = progress;
    final title = switch (value) {
      null => t.common_loading,
      (final done, final total) when done < total =>
        redraw ? t.localTileRedrawing : t.lfnTiledRunning,
      _ => t.lfnTiledSaving,
    };
    final count = value == null ? null : '${value.$1} / ${value.$2}';
    return SettingsCard(
      title: title,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingXs,
        children: [
          LinearProgressIndicator(
            semanticsLabel: title,
            semanticsValue: count,
            value: value != null && value.$2 > 0 && value.$1 < value.$2
                ? (value.$1 / value.$2).clamp(0.0, 1.0)
                : null,
          ),
          if (count != null) Text(count),
          TextButton.icon(
            key: const Key('local-tile-cancel'),
            onPressed: onCancel,
            style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
            icon: onCancel == null
                ? SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      semanticsLabel: t.common_loading,
                    ),
                  )
                : const Icon(Icons.close_rounded),
            label: Text(t.lfnTiledCancelJob),
          ),
        ],
      ),
    );
  }
}

String tileFailure(BuildContext context, Object error) {
  final t = context.l10n;
  if (error is! LocalTileException) return t.lfnTiledError;
  return switch (error.code) {
    'tiled_source' => t.lfnTiledSourceError,
    'tiled_protected' => t.lfnArtifactsProtected,
    'tiled_size' => t.lfnTiledSizeError,
    'tiled_model' => t.lfnTiledModelError,
    'tiled_redraw' => t.localTileRedrawError,
    'tiled_save' => t.lfnTiledSaveError,
    'tiled_busy' => t.lfnTiledBusy,
    'tiled_cancelled' => t.lfnTiledCancelled,
    _ => t.lfnTiledError,
  };
}
