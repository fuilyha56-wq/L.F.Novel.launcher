import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/utils/image_share_sanitizer.dart';
import '../../core/watermark/watermark_render_service.dart';
import '../../data/services/lfn/artifacts/lfn_artifacts.dart';
import 'share_image_settings_provider.dart';
import 'watermark_settings_provider.dart';

/// Source identity and actual strip/raw mode are part of the transfer cache's
/// outer key. This component identifies the saved non-LFN rendering snapshot.
final copyDragWatermarkProvider = Provider<ShareImageTransform?>((ref) {
  final enabled = ref.watch(
    shareImageSettingsProvider.select((s) => s.watermarkForCopyAndDrag),
  );
  if (!enabled) return null;
  final state = ref.watch(watermarkSettingsProvider);
  final library = state.library;
  final cacheKey = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'watermark:local-non-lfn:v2',
            library?.revision,
            library?.active.toJson() ?? state.configuration.toJson(),
            if (library == null) state.localLogoPath,
            state.loadIssue?.name,
          ]),
        ),
      )
      .toString();

  return ShareImageTransform(
    cacheKey: cacheKey,
    apply: (image, {required stripMetadata}) async {
      if (await LfnArtifacts.isProtected(image.bytes)) {
        throw const WatermarkRenderException('Protected or unknown source.');
      }
      final result = await state.renderCopy(
        image.bytes,
        fileName: image.fileName,
        // The editor's own preservation setting must not override sharing.
        preserveMetadata: !stripMetadata,
      );
      return SanitizedShareImage(
        bytes: result.bytes,
        fileName: result.fileName,
        mimeType: 'image/png',
      );
    },
  );
});
