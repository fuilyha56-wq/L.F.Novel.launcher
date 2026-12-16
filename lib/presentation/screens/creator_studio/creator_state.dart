import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';

// Families include the captured service (and therefore session epoch). Riverpod
// must not deliver a previous account's AsyncData during dependency reloads.
final creatorServiceProvider = Provider<LfnCreatorService?>((ref) {
  final session = ref.watch(lfnSessionProvider);
  return session == null ? null : LfnCreatorService(session);
});
final creatorMineProvider = FutureProvider.autoDispose
    .family<CreatorPortfolio, LfnCreatorService>(
      (ref, service) => service.mine(),
    );
final creatorWalletProvider = FutureProvider.autoDispose
    .family<CreatorWallet, LfnCreatorService>(
      (ref, service) => service.wallet(),
    );
final creatorLedgerProvider = FutureProvider.autoDispose
    .family<CreatorLedger, LfnCreatorService>(
      (ref, service) => service.ledger(),
    );
final creatorUsageProvider = FutureProvider.autoDispose
    .family<CreatorUsage, (LfnCreatorService, int)>(
      (ref, arg) => arg.$1.usage(arg.$2),
    );
final creatorCampaignsProvider = FutureProvider.autoDispose
    .family<CreatorPage<CreatorCampaign>, (LfnCreatorService, int)>(
      (ref, arg) => arg.$1.campaigns(arg.$2),
    );
final creatorHistoryProvider = FutureProvider.autoDispose
    .family<List<CreatorHistory>, LfnCreatorService>(
      (ref, service) => service.history(),
    );
final creatorOptionsProvider = FutureProvider.autoDispose
    .family<CreatorOptions, LfnCreatorService>((ref, service) async {
      final options = await service.options();
      final delay = options.refreshAfter;
      if (ref.mounted && delay != null) {
        final timer = Timer(delay, () {
          if (ref.mounted) ref.invalidateSelf();
        });
        ref.onDispose(timer.cancel);
      }
      return options;
    });
final creatorThumbProvider = FutureProvider.autoDispose
    .family<Uint8List, (LfnCreatorService, String, Object)>((ref, arg) {
      final token = CancelToken();
      ref.onDispose(() => token.cancel());
      return arg.$1.thumbnail(arg.$2, token);
    });

void refreshStudio(WidgetRef ref, LfnCreatorService service) {
  ref.invalidate(creatorMineProvider(service));
  ref.invalidate(creatorWalletProvider(service));
  ref.invalidate(creatorLedgerProvider(service));
  ref.invalidate(creatorOptionsProvider(service));
  ref.invalidate(creatorCampaignsProvider);
  ref.invalidate(creatorUsageProvider);
}
