import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/api_constants.dart';
import '../../core/network/critical_network_activity.dart';
import '../../core/network/dio_client.dart';
import '../../core/network/nai_api_endpoint_service.dart';
import '../../core/services/anlas_calculator.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/decoded_image_size.dart';
import '../../core/utils/exif_orientation.dart';
import '../../core/utils/image_file_signature.dart';
import '../../core/utils/localization_extension.dart';
import '../../core/utils/zip_utils.dart';
import '../../data/datasources/remote/nai_image_enhancement_api_service.dart';
import '../../data/models/director/director_tool_output.dart';
import '../../data/models/image/image_params.dart';
import '../../data/services/lfn/artifacts/lfn_artifacts.dart';
import '../../data/services/lfn/generation/lfn_vibe_encoding.dart';
import '../../data/services/lfn/lfn_billing.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../../data/services/lfn/models/lfn_models.dart';
import '../../data/services/lfn/tiled/lfn_tile_quote.dart';
import '../router/app_router_config.dart';
import '../widgets/common/themed_confirm_dialog.dart';
import 'lfn_generation_billing.dart';

/// Saving library parameters can imply a separate purchase even though the
/// user did not choose Encode. Keep its review distinct from explicit encoding.
final lfnLibraryEncodingApprovalProvider = Provider<LfnPaymentApproval>((ref) {
  return (session, model, _, quote) async {
    final context = ref
        .read(appRouterProvider)
        .routerDelegate
        .navigatorKey
        .currentState
        ?.overlay
        ?.context;
    if (context == null || !context.mounted) return false;
    final l = context.l10n;
    return ThemedConfirmDialog.show(
      context: context,
      title: l.vibe_encodeDialogTitle,
      content: [
        session.displayName,
        '$model · ${l.vibe_encodeImageTitle}',
        if (quote.packageAff > 0 && quote.personalAff > 0) ...[
          '${l.lfnPayPackageDebit}: ${formatLfnAff(quote.packageAff)}',
          '${l.lfnPayPersonalDebit}: ${formatLfnAff(quote.personalAff)}',
        ],
        '${l.lfnPayEstimate}: ${formatLfnQuote(quote)}',
      ].join('\n'),
    );
  };
});

/// The original enhancement service is long-lived. Resolve the active
/// transport at invocation time, not when the editor was first opened.
class LfnVibeTransport extends NAIImageEnhancementApiService {
  LfnVibeTransport(Ref ref)
    : _container = ref.container,
      super(
        ref.watch(dioClientProvider),
        ref.watch(naiApiEndpointServiceProvider),
      );

  static const String _upscaleModel = ImageModels.animeDiffusionV5Curated;
  static const int _upscaleDeclaredBlurSigma = 0;
  static const String _reqTypeBgRemoval = 'bg-removal';
  static const String _reqTypeColorize = 'colorize';
  static const String _reqTypeEmotion = 'emotion';
  static const Map<String, List<DirectorResultVariant>>
  _resultVariantsByReqType = {
    _reqTypeBgRemoval: [
      DirectorResultVariant.masked,
      DirectorResultVariant.generated,
      DirectorResultVariant.blend,
    ],
  };

  final ProviderContainer _container;

  /// Non-null when an LFN session handles encoding instead of official NovelAI.
  String? get activeEncodingScope {
    final session = _container.read(lfnSessionProvider);
    return session == null ? null : '${identityHashCode(session)}';
  }

  @override
  Future<String> encodeVibe(
    Uint8List image, {
    required String model,
    double informationExtracted = 1,
    bool forLibrarySave = false,
  }) async {
    final session = _container.read(lfnSessionProvider);
    if (session == null) {
      return super.encodeVibe(
        image,
        model: model,
        informationExtracted: informationExtracted,
      );
    }
    void check() => _checkSession(session);

    check();
    final snapshot = Uint8List.fromList(image);
    final params = ImageParams(model: model);
    final wire = resolveLfnModel(params, await loadLfnModels(session));
    Future<LfnTileQuote> quote() async {
      check();
      final billing = await LfnBilling.load(session);
      check();
      return LfnTileQuote.estimateCharges(
        pricing: billing.pricing,
        wallet: billing.wallet,
        model: lfnBillingModel(model),
        charges: const [],
        vibeEncodings: 1,
      ).requireCoverage();
    }

    // Manual encoding already starts from the shared explicit encode action.
    // Keep both live quotes and identity checks, without a second dialog.
    final preview = await quote();
    check();
    if (forLibrarySave) {
      final approve = _container.read(lfnLibraryEncodingApprovalProvider);
      if (!await approve(session, wire, params, preview)) {
        throw const LfnException('cancelled');
      }
      check();
    }
    await session.client.identity();
    check();
    if (wire != resolveLfnModel(params, await loadLfnModels(session))) {
      throw const LfnException('model_unavailable');
    }
    if (!preview.sameCharge(await quote())) {
      throw const LfnException('quote_changed');
    }
    try {
      return await LfnVibeEncoding.encode(
        session: session,
        wireId: wire,
        image: snapshot,
        informationExtracted: informationExtracted,
        check: check,
      );
    } finally {
      if (session.isCurrent) _container.invalidate(lfnBillingProvider(session));
    }
  }

  @override
  Future<Uint8List> upscaleImage(
    Uint8List image, {
    int scale = 2,
    void Function(int, int)? onProgress,
    void Function(int current, int total)? onPass,
    CancelToken? cancelToken,
  }) async {
    final session = _container.read(lfnSessionProvider);
    if (session == null) {
      return super.upscaleImage(
        image,
        scale: scale,
        onProgress: onProgress,
        onPass: onPass,
        cancelToken: cancelToken,
      );
    }
    if (scale != 2 && scale != 4) {
      throw ArgumentError.value(scale, 'scale', 'Expected 2 or 4');
    }

    void check() {
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      _checkSession(session);
    }

    check();
    final apiClient = session.apiClient;
    final apiKeyManager = session.apiKeyManager;
    if (apiClient == null ||
        apiKeyManager == null ||
        !await apiKeyManager.checkSupportsApiKeys(cancelToken: cancelToken)) {
      throw const LfnException('unsupported_operation');
    }
    check();

    // Allow LFN-signed inputs directly without running legacy snapshot guards.
    var upload = await ExifOrientation.bakeToPngAsync(
      Uint8List.fromList(image),
    );
    check();
    final (width, height) = await _readSize(upload);
    final limit = AnlasCalculator.novelAiUpscaleInputLimit(scale);
    if (width > limit ~/ height) {
      throw ArgumentError('Upscale input exceeds $limit pixels at $scale×');
    }
    check();

    final activity = CriticalNetworkActivityCoordinator.instance.acquire(
      CriticalNetworkActivityType.cloudUpscale,
    );
    try {
      final passes = scale == 4 ? 2 : 1;
      for (var pass = 1; pass <= passes; pass++) {
        check();
        onPass?.call(pass, passes);
        check();
        final response = await apiClient.postBytes(
          ApiConstants.upscaleEndpoint,
          data: <String, dynamic>{
            'image': base64Encode(upload),
            'model': _upscaleModel,
            'declared_blur_sigma': _upscaleDeclaredBlurSigma,
          },
          headers: const {'Accept': 'application/zip'},
          cancelToken: cancelToken,
        );
        check();
        final rawImages = await _extractImages(response.bytes);
        check();
        if (rawImages.isEmpty) {
          throw const LfnException('invalid_generation_result');
        }
        final verified = await LfnArtifacts.verifyOriginal(
          session,
          rawImages.first,
        );
        check();
        if (pass == passes) {
          await _readSize(verified);
          check();
          return verified;
        }
        final size = DecodedImageSize.readDeclaredSize(verified);
        if (size == null ||
            size.$1 <= width ||
            size.$2 <= height ||
            size.$1 > width * height * 4 ~/ size.$2 ||
            await DecodedImageSize.decode(verified) != size) {
          throw const FormatException('Invalid intermediate upscale image');
        }
        upload = verified;
      }
      throw StateError('Missing upscale result');
    } on LfnException catch (e) {
      throw _normalizeApiError(e, cancelToken);
    } finally {
      activity.release(mayHaveBilled: false);
      if (session.isCurrent) _container.invalidate(lfnBillingProvider(session));
    }
  }

  @override
  Future<DirectorToolOutput> augmentImage(
    Uint8List image, {
    required String reqType,
    String? prompt,
    int defry = 0,
  }) async {
    final session = _container.read(lfnSessionProvider);
    if (session == null) {
      return super.augmentImage(
        image,
        reqType: reqType,
        prompt: prompt,
        defry: defry,
      );
    }

    void check() => _checkSession(session);

    check();
    final apiClient = session.apiClient;
    final apiKeyManager = session.apiKeyManager;
    if (apiClient == null ||
        apiKeyManager == null ||
        !await apiKeyManager.checkSupportsApiKeys()) {
      throw const LfnException('unsupported_operation');
    }
    check();

    // Allow LFN-signed inputs directly without running legacy snapshot guards.
    final upload = await ExifOrientation.bakeToPngAsync(
      Uint8List.fromList(image),
    );
    check();
    final (width, height) = await _readSize(upload);
    check();

    final activity = CriticalNetworkActivityCoordinator.instance.acquire(
      CriticalNetworkActivityType.directorTool,
    );
    try {
      final hasPromptControls =
          reqType == _reqTypeColorize || reqType == _reqTypeEmotion;
      final response = await apiClient.postBytes(
        ApiConstants.augmentImageEndpoint,
        data: <String, dynamic>{
          'req_type': reqType,
          'use_new_shared_trial': true,
          if (hasPromptControls) 'prompt': prompt ?? '',
          if (hasPromptControls) 'defry': defry.clamp(0, 5),
          'width': width,
          'height': height,
          'image': base64Encode(upload),
        },
        headers: const {'Accept': 'application/zip'},
      );
      check();
      final rawImages = await _extractImages(response.bytes);
      check();
      if (rawImages.isEmpty) {
        throw const LfnException('invalid_generation_result');
      }

      final verified = <Uint8List>[];
      LfnException? rejected;
      for (final raw in rawImages) {
        try {
          verified.add(await LfnArtifacts.verifyOriginal(session, raw));
        } on LfnException catch (error) {
          check();
          if (error.status == 401 ||
              error.code == 'artifact_scope_changed' ||
              error.code == 'session_changed' ||
              error.code == 'cancelled') {
            rethrow;
          }
          rejected ??= error;
          if (!error.code.startsWith('artifact_')) break;
        }
        check();
      }
      if (verified.isEmpty && rejected != null) throw rejected;
      if (verified.isEmpty) {
        throw const LfnException('invalid_generation_result');
      }

      final variants = _resultVariantsByReqType[reqType];
      final expectedCount = variants?.length ?? 1;
      if (verified.length != expectedCount) {
        AppLogger.w(
          'LFN augment $reqType returned ${verified.length} images, '
              'expected $expectedCount',
          'NAIEnhancement',
        );
      }
      if (variants == null) return DirectorToolOutput.single(verified.first);
      return DirectorToolOutput.labelled(verified, variants: variants);
    } on LfnException catch (e) {
      throw _normalizeApiError(e, null);
    } finally {
      activity.release(mayHaveBilled: false);
      if (session.isCurrent) _container.invalidate(lfnBillingProvider(session));
    }
  }

  void _checkSession(LfnSession session) {
    if (!identical(session, _container.read(lfnSessionProvider))) {
      throw const LfnException('session_changed');
    }
    session.checkCurrent();
  }

  static Future<(int, int)> _readSize(Uint8List image) async {
    final size = await DecodedImageSize.read(image);
    if (size == null) {
      throw Exception('无法解析图像尺寸');
    }
    return size;
  }

  static Future<List<Uint8List>> _extractImages(Uint8List raw) async {
    if (raw.length > 4 && raw[0] == 0x50 && raw[1] == 0x4b) {
      return ZipUtils.extractAllImagesAsync(raw);
    }
    if (detectImageExtensionFromHeader(raw) != null) {
      return [raw];
    }
    return const [];
  }

  static LfnException _normalizeApiError(
    LfnException e,
    CancelToken? cancelToken,
  ) {
    if (cancelToken?.isCancelled == true || e.code == 'cancelled') {
      return const LfnException('cancelled');
    }
    if (e.code == 'session_changed' ||
        e.code == 'artifact_scope_changed' ||
        e.code.startsWith('artifact_')) {
      return e;
    }
    if (e.status == 402 ||
        e.code == 'insufficient_balance' ||
        e.code == 'lfn_insufficient_credits') {
      return const LfnException('insufficient_balance', status: 402);
    }
    if (e.code == 'network' ||
        e.code == 'timeout' ||
        e.code == 'invalid_response' ||
        e.code == 'response_too_large' ||
        e.status == 408 ||
        (e.status ?? 0) >= 500) {
      return LfnException('generation_outcome_unknown', status: e.status);
    }
    return LfnException(e.code, status: e.status, retryAfter: e.retryAfter);
  }
}
