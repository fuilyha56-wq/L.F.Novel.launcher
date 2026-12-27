import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../../core/lfn/lfn_image_container.dart';
import '../../core/platform/platform_capabilities.dart';
import '../../core/services/native_share_service.dart';
import '../../core/utils/app_logger.dart';
import '../../core/utils/image_share_sanitizer.dart';
import '../../core/utils/localization_extension.dart';
import '../../core/utils/share_temp_directories.dart';
import '../../data/services/auth_provider.dart';
import '../../data/services/lfn/artifacts/lfn_clean_copy.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../utils/clipboard_image.dart';
import '../widgets/common/app_toast.dart';

/// A single explicit output action. Never attach this to a warm-up request:
/// only a live action may send the final image to the captured LFN session.
final class ImageShareOperation {
  ImageShareOperation.capture(this._ref, {bool Function()? isCurrent})
    : _ownerCurrent = isCurrent,
      _session = _readSession(_ref);

  final ProviderContainer _ref;
  final bool Function()? _ownerCurrent;
  final LfnSession? _session;

  // Offline image actions must not initialize login restoration.
  static LfnSession? _readSession(ProviderContainer ref) =>
      ref.read(lfnSessionProvider.exists) || ref.read(authNotifierProvider.exists)
      ? ref.read(lfnSessionProvider)
      : null;

  bool isCurrent() =>
      (_ownerCurrent?.call() ?? true) &&
      (_session?.isCurrent ?? true) &&
      identical(_readSession(_ref), _session);

  void checkCurrent() {
    if (!isCurrent()) throw const LfnException('session_changed');
  }

  Future<Uint8List> Function(Uint8List)? get stripImage =>
      _session == null ? null : _strip;

  Future<Uint8List> Function(Uint8List)? get signExport =>
      _session == null ? null : _signExport;

  Future<Uint8List> _strip(Uint8List bytes) async {
    checkCurrent();
    final result = await LfnCleanCopy.create(bytes, session: _session);
    checkCurrent();
    return result;
  }

  Future<Uint8List> _signExport(Uint8List bytes) async {
    checkCurrent();
    final result = await LfnCleanCopy.signLossless(bytes, session: _session!);
    checkCurrent();
    return result;
  }
}

enum SocialShareTarget {
  discord('https://discord.com/channels/@me'),
  x('https://x.com/intent/post');

  const SocialShareTarget(this.url);
  final String url;
}

/// These actions only hand off a sanitized copy. Publishing stays with the user.
abstract final class SocialImageShare {
  static const _channel = MethodChannel('com.lfn.launcher/image_share');

  static Future<void> share(
    BuildContext context, {
    required SocialShareTarget target,
    required Uint8List bytes,
    required String fileName,
    String? sourceFilePath,
    bool Function()? isCurrent,
  }) async {
    final l10n = context.l10n;
    final operation = ImageShareOperation.capture(
      ProviderScope.containerOf(context, listen: false),
      isCurrent: () => context.mounted && (isCurrent?.call() ?? true),
    );
    try {
      if (!operation.isCurrent()) return;
      final image = await prepare(
        bytes,
        fileName: fileName,
        sourceFilePath: sourceFilePath,
        stripImage: operation.stripImage,
      );
      if (!context.mounted || !operation.isCurrent()) return;
      final platform = PlatformCapabilities.current;
      if (platform.isAndroid) {
        await sendAndroid(target, image, isCurrent: operation.isCurrent);
      } else if (platform.isDesktop) {
        final opened = await copyAndOpen(
          target,
          image,
          isCurrent: operation.isCurrent,
        );
        if (!context.mounted || !operation.isCurrent()) return;
        AppToast.info(
          context,
          opened ? l10n.socialShare_copied : l10n.socialShare_openManually,
        );
      } else {
        final box = context.findRenderObject() as RenderBox?;
        await NativeShareService.shareImage(
          bytes: image.bytes,
          fileName: image.fileName,
          mimeType: image.mimeType,
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        );
      }
    } on LfnProtectedImageException {
      if (context.mounted && operation.isCurrent()) {
        AppToast.warning(context, l10n.lfnArtifactsProtected);
      }
    } on Object catch (error, stack) {
      if (!context.mounted || !operation.isCurrent()) return;
      AppLogger.e(
        'Unable to prepare or open image share',
        error,
        stack,
        'SocialImageShare',
      );
      if (context.mounted) AppToast.error(context, l10n.socialShare_failed);
    }
  }

  @visibleForTesting
  static Future<SanitizedShareImage> prepare(
    Uint8List bytes, {
    required String fileName,
    String? sourceFilePath,
    Future<Uint8List> Function(Uint8List)? stripImage,
  }) async {
    // A marked image is the displayed original; an unmarked preview may
    // be a thumbnail, so prefer its backing file when available.
    final source =
        sourceFilePath == null ||
            sourceFilePath.isEmpty ||
            LfnImageContainer.inspect(bytes).hasMarker
        ? null
        : File(sourceFilePath);
    final original = source != null && await source.exists()
        ? await source.readAsBytes()
        : bytes;
    return ImageShareSanitizer.prepareForCopyOrDragInBackground(
      original,
      fileName: 'shared${p.extension(fileName)}',
      stripMetadata: true,
      stripImage: stripImage,
    );
  }

  @visibleForTesting
  static Future<void> sendAndroid(
    SocialShareTarget target,
    SanitizedShareImage image, {
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false) return;
    // The Android channel only accepts shared.png, even if the server returned
    // another format. Convert the final output, not the unstripped input.
    final png = await imageBytesAsPng(image.bytes);
    final root = await ShareTempDirectories.resolve(
      ShareTempDirectories.social,
    );
    if (isCurrent?.call() == false) return;
    await root.create(recursive: true);
    final folder = await root.createTemp('share_');
    if (isCurrent?.call() != false) {
      await File(p.join(folder.path, 'shared.png')).writeAsBytes(png);
    }
    if (isCurrent?.call() == false) {
      await folder.delete(recursive: true);
      return;
    }
    await _channel.invokeMethod<void>('sendImage', {
      'target': target.name,
      'folder': p.basename(folder.path),
    });
  }

  @visibleForTesting
  static Future<bool> copyAndOpen(
    SocialShareTarget target,
    SanitizedShareImage image, {
    Future<void> Function(Uint8List)? copy,
    Future<bool> Function(Uri)? open,
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false) return false;
    if (copy == null) {
      await writeImageBytesToClipboardAsPng(image.bytes, isCurrent: isCurrent);
    } else {
      await copy(image.bytes);
    }
    if (isCurrent?.call() == false) return false;
    final uri = Uri.parse(target.url);
    try {
      return await (open?.call(uri) ??
          launchUrl(uri, mode: LaunchMode.externalApplication));
    } on Exception {
      // A browser failure does not undo the successful clipboard write.
      return false;
    }
  }
}
