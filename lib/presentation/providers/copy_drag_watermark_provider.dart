import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/utils/image_share_sanitizer.dart';
import 'share_image_settings_provider.dart';
import 'watermark_settings_provider.dart';

/// This transform also runs during preheating. Explicit sharing supplies any
/// session-bound cleanup separately, after the local watermark is rendered.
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
            'watermark:local:v3',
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
      final result = await state.renderCopy(
        image.bytes,
        fileName: image.fileName,
        // The editor's own preservation setting must not override sharing.
        preserveMetadata: !stripMetadata,
        stripHandledByShare: stripMetadata,
      );
      return SanitizedShareImage(
        bytes: result.bytes,
        fileName: result.fileName,
        mimeType: 'image/png',
      );
    },
  );
});
