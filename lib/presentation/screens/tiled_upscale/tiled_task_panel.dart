import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_exception.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_request.dart';
import '../../../data/services/tiled_upscale/tiled_upscale_service.dart';
import '../../providers/lfn_generation_billing.dart';
import '../../themes/design_tokens.dart';
import '../settings/widgets/settings_card.dart';

class TiledProgressView extends StatelessWidget {
  const TiledProgressView({
    super.key,
    required this.progress,
    required this.onCancel,
    this.retryCountdownSeconds,
  });

  final TiledUpscaleProgress? progress;
  final int? retryCountdownSeconds;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n;
    final theme = Theme.of(context);
    final value = progress;
    final title = switch (value?.stage) {
      null => t.common_loading,
      TiledUpscaleStage.preparing => t.lfnTiledPreparing,
      TiledUpscaleStage.rendering => t.lfnTiledRunning,
      TiledUpscaleStage.stitching => t.lfnTiledStitching,
      TiledUpscaleStage.watermarking => t.lfnTiledWatermarking,
      TiledUpscaleStage.saving => t.lfnTiledSaving,
      TiledUpscaleStage.completed => t.lfnTiledSaved,
    };
    final count = value != null && value.totalTiles > 0
        ? '${value.completedTiles} / ${value.totalTiles}'
        : null;
    final determinate =
        value != null &&
        value.stage == TiledUpscaleStage.rendering &&
        value.totalTiles > 0;
    final retrySeconds = retryCountdownSeconds ?? value?.retryingAfterSeconds;

    return SettingsCard(
      title: title,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: DesignTokens.spacingXs,
        children: [
          LinearProgressIndicator(
            semanticsLabel: title,
            value: determinate ? value.fraction : null,
          ),
          if (count != null)
            Text(
              count,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          if (retrySeconds != null && retrySeconds > 0)
            Text(
              t.lfnTiledRetryWait(retrySeconds),
              key: const Key('tiled-retry-countdown'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.tertiary,
              ),
            ),
          TextButton.icon(
            key: const Key('tiled-upscale-cancel'),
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

/// Formats a [TiledUpscaleQuote] into a concise localized cost label.
String formatTiledUpscaleCost(BuildContext context, TiledUpscaleQuote quote) {
  final t = context.l10n;
  if (quote.isFree) return t.lfnTiledQuoteFree;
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

/// Maps structured [TiledUpscaleException] codes to localized user messages.
String tileFailure(BuildContext context, Object error) {
  final t = context.l10n;
  if (error is! TiledUpscaleException) return t.lfnTiledError;
  return switch (error.code) {
    TiledUpscaleException.invalidSource => t.lfnTiledSourceError,
    TiledUpscaleException.invalidSize => t.lfnTiledSizeError,
    TiledUpscaleException.invalidParameters => t.lfnTiledParamError,
    TiledUpscaleException.authRequired => t.lfnTiledAuthError,
    TiledUpscaleException.modelUnavailable => t.lfnTiledModelError,
    TiledUpscaleException.protectedSource => t.lfnTiledProtectedError,
    TiledUpscaleException.cancelled => t.lfnTiledCancelled,
    TiledUpscaleException.saveFailed => t.lfnTiledSaveError,
    TiledUpscaleException.apiUnavailable => t.lfnTiledApiError,
    TiledUpscaleException.insufficientCredits => t.lfnTiledBalanceError,
    TiledUpscaleException.rateLimit => t.lfnTiledRateLimitError,
    TiledUpscaleException.partialFailure =>
      t.lfnTiledPartialError(error.failedTileIndices.length),
    TiledUpscaleException.pricingUnavailable => t.lfnTiledPricingError,
    TiledUpscaleException.sessionChanged => t.lfnTiledSessionError,
    TiledUpscaleException.busy => t.lfnTiledBusy,
    _ => t.lfnTiledError,
  };
}
