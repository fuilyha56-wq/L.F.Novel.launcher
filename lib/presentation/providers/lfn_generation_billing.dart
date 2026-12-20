import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/request_builders/precise_reference_send_filter.dart';
import '../../core/services/anlas_calculator.dart';
import '../../core/services/character_conversion_service.dart';
import '../../core/utils/byte_content.dart';
import '../../data/datasources/remote/nai_generation_response_processor.dart';
import '../../data/models/image/image_params.dart';
import '../../data/services/lfn/generation/lfn_generation.dart';
import '../../data/services/lfn/generation/lfn_generation_input.dart';
import '../../data/services/lfn/lfn_billing.dart';
import '../../data/services/lfn/lfn_new_api_pricing.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../../data/services/lfn/models/lfn_models.dart';
import '../../data/services/lfn/tiled/lfn_tile_quote.dart';
import '../router/app_router_config.dart';
import '../utils/asset_protection_guard.dart';
import 'character_prompt_provider.dart';
import 'generation/generation_params_notifier.dart';
import 'generation/generation_request_resolution.dart';
import 'generation/generation_settings_notifiers.dart';
import 'generation/image_generation_coordinator.dart';
import 'generation/image_workflow_controller.dart';
import 'lfn_models.dart';
import 'share_image_settings_provider.dart';

/// A fresh login gets a fresh stream, even if it reuses the same account ID.
/// Riverpod can retain previous events on refresh, so keep those events and
/// cancellation scoped to the session instance, never the account name.
final lfnBillingProvider = StreamProvider.autoDispose
    .family<LfnBilling, LfnSession>(_watchBilling, retry: (_, _) => null);

Stream<LfnBilling> _watchBilling(Ref ref, LfnSession session) {
  if (!identical(session, ref.watch(lfnSessionProvider)) ||
      !session.isCurrent) {
    return const Stream.empty();
  }
  final token = CancelToken();
  void refresh() {
    if (ref.mounted) ref.invalidateSelf();
  }

  var expiry = Timer(const Duration(seconds: 30), refresh);
  ref.onDispose(() {
    expiry.cancel();
    token.cancel();
  });
  return LfnBilling.watchDisplay(session, cancelToken: token).where((snapshot) {
    if (!ref.mounted ||
        token.isCancelled ||
        !session.isCurrent ||
        !identical(session, ref.read(lfnSessionProvider))) {
      return false;
    }
    if (!snapshot.isPricingPending) {
      expiry.cancel();
      expiry = Timer(_refreshAfter(snapshot.pricing), refresh);
    }
    return true;
  });
}

// Follow the server clock, even on a client with a different date or timezone.
Duration _refreshAfter(LfnJson pricing) {
  final now = pricing['serverTime'];
  final change = pricing['nextChangeAt'];
  if (now is! int || now < 0) return const Duration(seconds: 30);
  const day = Duration.millisecondsPerDay;
  final midnight = day - (now + 8 * Duration.millisecondsPerHour) % day;
  final next = change is int && change > now && change - now < midnight
      ? change - now
      : midnight;
  return Duration(milliseconds: next.clamp(1000, 30000).toInt());
}

/// Riverpod retains previous data on refresh. Never surface that account's
/// balance or quote during a pending refresh, an error or a session transition.
final lfnDisplayBillingProvider = Provider.autoDispose<AsyncValue<LfnBilling?>>(
  (ref) {
    final session = ref.watch(lfnSessionProvider);
    if (session == null || !session.isCurrent) return const AsyncData(null);
    final state = ref.watch(lfnBillingProvider(session));
    if (state.isLoading) return const AsyncLoading();
    if (state.hasError) return AsyncError(state.error!, state.stackTrace!);
    return state;
  },
);

final _lfnDraftProvider = FutureProvider.autoDispose<ImageParams?>((ref) async {
  final params = ref.watch(
    generationParamsNotifierProvider.select(
      (p) => p.copyWith(prompt: '', nSamples: 1),
    ),
  );
  final samples = ref.watch(imagesPerRequestProvider);
  final config = ref.watch(characterPromptNotifierProvider);
  final workflow = ref.watch(
    imageWorkflowControllerProvider.select(
      (state) =>
          (upscale: state.isUpscale, focused: state.focusedInpaintEnabled),
    ),
  );
  if (workflow.upscale) return null;
  final geometry = workflow.focused && params.isInpainting
      ? await ref.watch(generationPageRequestGeometryProvider.future)
      : null;
  if (!ref.mounted) return null;

  final ready = Completer<void>();
  final timer = Timer(const Duration(milliseconds: 180), ready.complete);
  ref.onDispose(() {
    timer.cancel();
    if (!ready.isCompleted) ready.complete();
  });
  await ready.future;
  if (!ref.mounted) return null;
  final characters = CharacterConversionService().convert(
    config,
    resolveAliases: false,
  );
  return params.copyWith(
    width: geometry?.requestWidth ?? params.width,
    height: geometry?.requestHeight ?? params.height,
    nSamples: samples,
    characters: characters.characters,
    useCoords: characters.useCoords,
  );
}, retry: (_, _) => null);

final _newApiPricing = FutureProvider.autoDispose
    .family<LfnJson?, (LfnSession, LfnBilling, String)>((ref, key) {
      final (session, _, wireId) = key;
      final token = CancelToken();
      ref.onDispose(() => token.cancel());
      return loadLfnNewApiPrice(session, wireId, cancelToken: token);
    }, retry: (_, _) => null);

final lfnAffEstimateProvider =
    Provider.autoDispose<AsyncValue<LfnAffEstimate?>>((ref) {
      final session = ref.watch(lfnSessionProvider);
      if (session == null || !session.isCurrent) return const AsyncData(null);
      final snapshot = ref.watch(lfnDisplayBillingProvider);
      final models = ref.watch(lfnModelsProvider);
      final draft = ref.watch(_lfnDraftProvider);
      for (final state in <AsyncValue<Object?>>[snapshot, models, draft]) {
        if (state.isLoading) return const AsyncLoading();
        if (state.hasError) return AsyncError(state.error!, state.stackTrace!);
      }
      final billing = snapshot.asData?.value;
      final params = draft.asData?.value;
      if (billing == null || params == null) return const AsyncData(null);
      if (billing.isPricingPending) return const AsyncLoading();
      try {
        final model = resolveLfnModel(params, models.requireValue);
        final estimate = billing.estimate(params, wireId: model);
        if (!estimate.usesNewApi) return AsyncData(estimate);
        final price = ref.watch(_newApiPricing((session, billing, model)));
        return price.whenData(
          (data) =>
              billing.estimate(params, wireId: model, newApiPricing: data),
        );
      } on LfnException catch (error, stack) {
        return AsyncError(error, stack);
      }
    });

String formatLfnAff(num value) =>
    '${value.toStringAsFixed(4).replaceFirst(RegExp(r'\.?0+$'), '')} AFF';

String formatLfnUsd(num value) =>
    '\$${value.toStringAsFixed(8).replaceFirst(RegExp(r'\.?0+$'), '')}';

String formatLfnQuote(LfnTileQuote quote) {
  if (quote.settlement == LfnSettlement.aff) {
    return formatLfnAff(quote.totalAff);
  }
  if (quote.settlement == LfnSettlement.automatic) return 'AFF / NewAPI';
  final price = quote.newApiUsd;
  return [
    if (quote.totalAff > 0) formatLfnAff(quote.totalAff),
    price == null ? 'NewAPI' : 'NewAPI ${formatLfnUsd(price)}',
  ].join(' + ');
}

final lfnHighAnlasWarningProvider = Provider<HighAnlasCostWarning>((ref) {
  return (estimate, threshold) async {
    final navigator = ref
        .read(appRouterProvider)
        .routerDelegate
        .navigatorKey
        .currentState;
    final context = navigator?.overlay?.context;
    if (context == null || !context.mounted) return false;
    return AssetProtectionGuard.showHighAnlasCostWarning(
      context,
      estimate,
      threshold,
    );
  };
});

/// One binding per generation (or explicit retry), never per account. Parallel
/// requests share only the warning decision, not wallet snapshots or charges.
PaidImageRequest bindLfnGeneration(
  Ref ref,
  LfnSession session, {
  int batchCount = 1,
}) {
  Future<bool>? decision;
  int? estimatedAnlas;
  var reviewedAnlas = 0;
  var remaining = batchCount;
  Future<bool> reviewCost(
    LfnSession _,
    String _,
    ImageParams request,
    LfnTileQuote quote,
  ) {
    // The quote already includes all samples of one actual request. Separate
    // Vibe encodings are cached; inline encodings are paid on every request.
    final once = quote.encodeWithGeneration
        ? 0
        : AnlasCalculator.resolveVibeEncodingCost(request);
    final total = reviewedAnlas + (quote.anlas - once) * remaining + once;
    estimatedAnlas ??= total;
    if (remaining <= 0 || total > estimatedAnlas!) {
      throw const LfnException('quote_changed');
    }
    reviewedAnlas += quote.anlas;
    remaining--;
    return decision ??= AssetProtectionGuard.confirmEstimatedAnlasCost(
      estimate: (knownCost: total, confirmationCost: total),
      threshold: ref
          .read(shareImageSettingsProvider)
          .effectiveHighAnlasCostThreshold,
      warn: ref.read(lfnHighAnlasWarningProvider),
    );
  }

  bool current() =>
      ref.mounted &&
      identical(ref.read(lfnSessionProvider), session) &&
      session.isCurrent;
  return (
    params,
    cancel, {
    bool streamPreviewEnabled = true,
    bool focusedInpaintEnabled = false,
    double minimumContextMegaPixels = 88.0,
    Rect? focusedSelectionRect,
    Rect? focusedContextCrop,
    PaidImagePreviewCallback? onPreview,
    void Function(int sampleIndex)? onFinalizing,
  }) async {
    if (cancel.isCancelled) throw const LfnException('cancelled');
    if (!current()) throw const LfnException('session_changed');
    try {
      final needsEncoding =
          AnlasCalculator.resolveVibeEncodingCost(params) != 0;
      final notifier = needsEncoding
          ? ref.read(generationParamsNotifierProvider.notifier)
          : null;
      if (notifier != null) {
        final model = params.model;
        params = params.copyWith(
          vibeReferencesV4: params.vibeReferencesV4
              .map((vibe) {
                if (!vibe.enabled || !vibe.needsEncodingForModel(model)) {
                  return vibe;
                }
                final cached = notifier.getCachedVibeEncoding(
                  vibe.rawImageData!,
                  model: model,
                  informationExtracted: vibe.infoExtracted,
                );
                return cached == null
                    ? vibe
                    : vibe.withEncodedVibe(cached, model: model);
              })
              .toList(growable: false),
        );
      }
      Uint8List freeze(Uint8List value) =>
          Uint8List.fromList(value).asUnmodifiableView();
      final frozenParams = params.copyWith(
        sourceImage:
            params.sourceImage == null ? null : freeze(params.sourceImage!),
        maskImage: params.maskImage == null ? null : freeze(params.maskImage!),
        characters: List.unmodifiable(params.characters),
        preciseReferences: [
          for (final ref in resolveSendablePreciseReferences(params))
            ref.copyWith(image: LfnGenerationInput.freezeReference(ref.image)),
        ],
        vibeReferencesV4: [
          if (AnlasCalculator.usesVibeReferences(params))
            for (final ref in params.enabledVibeReferencesV4)
              ref.copyWith(
                thumbnail: null,
                rawImageData:
                    ref.rawImageData != null &&
                        (!params.capabilities.supportsEncodedVibeTransfer ||
                            ref.needsEncodingForModel(params.model))
                    ? freeze(ref.rawImageData!)
                    : null,
              ),
        ],
      );
      final responseProcessor = NaiGenerationResponseProcessor();
      final focusedRequest = await responseProcessor.prepareFocusedInpaint(
        frozenParams,
        enabled: focusedInpaintEnabled,
        minimumContextMegaPixels: minimumContextMegaPixels,
        focusedSelectionRect: focusedSelectionRect,
        focusedContextCrop: focusedContextCrop,
      );
      if (cancel.isCancelled) throw const LfnException('cancelled');
      if (!current()) throw const LfnException('session_changed');
      final quoteParams = responseProcessor.applyFocusedRequest(
        frozenParams,
        focusedRequest,
      );
      return await submitLfnGeneration(
        session: session,
        params: quoteParams,
        cancellation: cancel,
        approve: reviewCost,
        isCurrent: current,
        streamPreviewEnabled: streamPreviewEnabled,
        onPreview: onPreview,
        onFinalizing: onFinalizing,
        onVibeEncoded: (image, info, value) {
          if (notifier == null ||
              !current() ||
              !identical(
                ref.read(generationParamsNotifierProvider.notifier),
                notifier,
              )) {
            return;
          }
          notifier.storeVibeEncodingInCache(
            image,
            value,
            model: frozenParams.model,
            informationExtracted: info,
          );
          final live = ref.read(generationParamsNotifierProvider);
          if (live.model != frozenParams.model) return;
          for (final (index, vibe) in live.vibeReferencesV4.indexed) {
            if (vibe.enabled &&
                vibe.needsEncodingForModel(live.model) &&
                vibe.infoExtracted == info &&
                ByteContent.equals(vibe.rawImageData, image)) {
              notifier.updateVibeReference(index, vibeEncoding: value);
            }
          }
        },
        execute: ({
          required frozenParams,
          required expectedWireId,
          required encodeWithGeneration,
          required wallet,
          required encodeVibe,
        }) => LfnGeneration(session).generate(
          frozenParams,
          cancelToken: cancel,
          expectedWireId: expectedWireId,
          encodeWithGeneration: encodeWithGeneration,
          encodeVibe: encodeVibe,
          streamPreviewEnabled: streamPreviewEnabled,
          focusedInpaintEnabled: focusedRequest != null,
          minimumContextMegaPixels: minimumContextMegaPixels,
          focusedSelectionRect: focusedSelectionRect,
          focusedContextCrop: focusedContextCrop,
          preparedFocusedRequest: focusedRequest,
          wallet: wallet,
          onPreview: onPreview,
          onFinalizing: onFinalizing,
        ),
      );
    } on LfnException catch (error) {
      if (current() && error.code == 'model_unavailable') {
        ref.invalidate(lfnModelsProvider);
      }
      rethrow;
    } finally {
      if (current()) ref.invalidate(lfnBillingProvider);
    }
  };
}
