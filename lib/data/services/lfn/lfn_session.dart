import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../auth_provider.dart';
import 'lfn_client.dart';

export 'lfn_client.dart';

/// Do not fall back to a NovelAI session during revalidation.
final lfnSessionProvider = Provider<LfnSession?>((ref) {
  return ref.watch(authNotifierProvider.select((s) => s.lfnSession));
});
