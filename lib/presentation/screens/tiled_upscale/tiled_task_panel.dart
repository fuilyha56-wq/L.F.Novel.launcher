import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../../data/services/lfn/tiled/lfn_tiled_service.dart';
import '../../themes/design_tokens.dart';
import '../settings/widgets/settings_card.dart';

class TiledRecovery extends StatelessWidget {
  const TiledRecovery({
    super.key,
    required this.job,
    required this.onReconnect,
    required this.onResume,
    required this.onCancel,
    required this.onForget,
  });
  final TileJob job;
  final VoidCallback onReconnect, onResume, onCancel, onForget;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final plan = job.plan;
    final model = job.supportedModel;
    final modelLabel = model ?? '${t.generation_model} · ${t.common_disabled}';
    return SettingsCard(
      title: t.lfnTiledRecovery,
      icon: Icons.history,
      description: t.lfnTiledWindow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingXs,
        children: [
          Text('$modelLabel · ${plan.outputWidth} × ${plan.outputHeight}'),
          Text('${t.lfnTiledGrid} ${job.completed} / ${plan.total}'),
          if (job.failed > 0) Text('${t.lfnTiledFailedCount} ${job.failed}'),
          if (!job.terminal && job.retrying > 0)
            Text('${t.lfnTiledRetrying} ${job.retrying}'),
          if (job.savedPath != null) SelectableText(job.savedPath!),
          if (job.status == 'cancelled')
            Text(t.lfnTiledCancelled)
          else if (job.failedTerminal && model != null)
            Text(t.lfnTiledInterrupted),
          if (!job.terminal || job.status == 'done')
            FilledButton(
              onPressed: onReconnect,
              child: Text(
                job.status == 'done' ? t.lfnTiledRetrySave : t.lfnTiledReattach,
              ),
            ),
          if (job.resumable)
            FilledButton(onPressed: onResume, child: Text(t.lfnTiledResume)),
          if (!job.terminal)
            TextButton(onPressed: onCancel, child: Text(t.lfnTiledCancelJob)),
          TextButton(onPressed: onForget, child: Text(t.lfnTiledForget)),
        ],
      ),
    );
  }
}

class TiledProgressView extends StatelessWidget {
  const TiledProgressView({super.key, required this.progress, this.onCancel});
  final TileProgress? progress;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final value = progress;
    final t = context.l10n;
    final stage = switch (value?.stage) {
      TileStage.uploading => t.lfnTiledUpload,
      TileStage.submitting => t.lfnTiledSubmitting,
      TileStage.queued => t.lfnTiledQueued,
      TileStage.running => t.lfnTiledRunning,
      TileStage.cancelling => t.lfnTiledCancelling,
      TileStage.downloading => t.lfnTiledDownload,
      TileStage.saving => t.lfnTiledSaving,
      TileStage.acknowledging => t.lfnTiledAck,
      null => t.common_loading,
    };
    final cancellable = switch (value?.stage) {
      TileStage.uploading ||
      TileStage.submitting ||
      TileStage.queued ||
      TileStage.running => true,
      _ => false,
    };
    final count = value == null ? null : '${value.completed} / ${value.total}';
    final waiting = value != null && value.retryAfter > 0
        ? ' · ${value.retryAfter} s'
        : '';
    return Semantics(
      liveRegion: true,
      child: SettingsCard(
        title: stage,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: DesignTokens.spacingXs,
          children: [
            LinearProgressIndicator(
              semanticsLabel: stage,
              semanticsValue: count,
              value: value != null && value.stage == TileStage.running
                  ? value.completed / value.total
                  : null,
            ),
            if (count != null) Text(count),
            if (value != null && value.retrying > 0)
              Text('${t.lfnTiledRetrying} ${value.retrying}$waiting'),
            if (value != null && value.failed > 0)
              Text('${t.lfnTiledFailedCount} ${value.failed}'),
            if (cancellable)
              TextButton(onPressed: onCancel, child: Text(t.lfnTiledCancelJob)),
          ],
        ),
      ),
    );
  }
}

String tileFailure(BuildContext context, Object error, {TileJob? pending}) {
  final t = context.l10n;
  if (error is! LfnException) return t.lfnTiledError;
  if (error.status == 401) return t.lfnTiledSignIn;
  if (error.status == 404) return t.lfnTiledExpired;
  if (error.code.startsWith('artifact_')) return t.lfnTiledSaveError;
  return switch (error.code) {
    'tiled_source' || 'tiled_offset' => t.lfnTiledSourceError,
    'tiled_geometry' => t.lfnTiledGeometryError,
    'tiled_size' when pending?.status == 'done' => t.lfnTiledSizeError,
    'tiled_balance' => t.lfnTiledBalanceError,
    'tiled_capacity' => t.lfnTiledCapacityError,
    'ambiguous_billing' => t.lfnPayAmbiguous,
    'tiled_pricing' => t.lfnTiledPricingError,
    'tiled_price_changed' => t.lfnTiledPriceChanged,
    'tiled_model' => t.lfnTiledModelError,
    'tiled_ack' || 'tiled_original' => t.lfnTiledSaveError,
    'tiled_busy' || 'tiled_pending' => t.lfnTiledBusy,
    'tiled_failed' when pending != null && pending.supportedModel == null =>
      t.generation_generationFailed,
    'tiled_failed' => t.lfnTiledInterrupted,
    'tiled_expired' => t.lfnTiledExpired,
    'tiled_uncertain' => t.lfnTiledUncertain,
    'tiled_cancelled' || 'cancelled' => t.lfnTiledCancelled,
    _ => t.lfnTiledError,
  };
}
