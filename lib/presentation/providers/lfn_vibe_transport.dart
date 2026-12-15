import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/dio_client.dart';
import '../../core/network/nai_api_endpoint_service.dart';
import '../../data/datasources/remote/nai_image_enhancement_api_service.dart';
import '../../data/models/image/image_params.dart';
import '../../data/services/lfn/generation/lfn_vibe_encoding.dart';
import '../../data/services/lfn/lfn_billing.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../../data/services/lfn/models/lfn_models.dart';
import '../../data/services/lfn/tiled/lfn_tile_quote.dart';
import 'lfn_generation_billing.dart';

/// The original Vibe service is long-lived. Resolve the active transport at
/// invocation time, not when the editor was first opened.
class LfnVibeTransport extends NAIImageEnhancementApiService {
  LfnVibeTransport(Ref ref)
    : _container = ref.container,
      super(
        ref.watch(dioClientProvider),
        ref.watch(naiApiEndpointServiceProvider),
      );

  final ProviderContainer _container;

  @override
  Future<String> encodeVibe(
    Uint8List image, {
    required String model,
    double informationExtracted = 1,
  }) async {
    final session = _container.read(lfnSessionProvider);
    if (session == null) {
      return super.encodeVibe(
        image,
        model: model,
        informationExtracted: informationExtracted,
      );
    }
    void check() {
      if (!identical(session, _container.read(lfnSessionProvider))) {
        throw const LfnException('session_changed');
      }
      session.checkCurrent();
    }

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
      ).requireAffCoverage();
    }

    final preview = await quote();
    final approve = _container.read(lfnPaymentApprovalProvider);
    if (!await approve(session, wire, params, preview)) {
      throw const LfnException('cancelled');
    }
    check();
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
}
