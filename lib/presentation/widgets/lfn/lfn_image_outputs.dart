import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/services/file_export_service.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/file_name_sanitizer.dart';
import '../../../core/utils/image_share_sanitizer.dart';
import '../../../core/utils/localization_extension.dart';
import '../../../data/services/auth_provider.dart';
import '../../../data/services/lfn/artifacts/lfn_clean_copy.dart';
import '../../../data/services/lfn/lfn_session.dart';
import '../../agent_chat/widgets/agent_image_attachment.dart';
import '../../providers/copy_drag_watermark_provider.dart';
import '../../providers/share_image_settings_provider.dart';
import '../../screens/creator_studio/lfn_publish_sheet.dart';
import '../../services/social_image_share.dart';
import '../../utils/clipboard_image.dart';
import '../common/app_toast.dart';
import '../common/image_card_action.dart';
import '../common/image_output_actions.dart';
import '../settings/lfn_account_entry.dart';

enum _Action { copy, clean, publish, shareDiscord, shareX }

/// One media revision shared by the top bar, context menu and native actions.
/// Loading a clean copy never changes the source used by Publish.
final class LfnImageOutputs {
  LfnImageOutputs({
    required this.context,
    required WidgetRef ref,
    required this.media,
    required this.loadBytes,
    required this.isCurrent,
    this.onCopy,
    this.writeClipboard = writeImageBytesToClipboardAsPng,
    this.fileName = 'image.png',
    this.allowPublish = true,
  }) : _container = ProviderScope.containerOf(ref.context, listen: false) {
    _session = _currentSession();
  }

  final BuildContext context;
  final Object media;
  final Future<Uint8List> Function() loadBytes;
  final bool Function() isCurrent;
  final Future<void> Function()? onCopy;
  final Future<void> Function(Uint8List bytes, {bool Function()? isCurrent})
  writeClipboard;
  final String fileName;
  final bool allowPublish;
  final ProviderContainer _container;
  late final LfnSession? _session;
  static final _busy = <Object>{};

  // Refresh callbacks on account switches but preserve a previously opened
  // menu's captured session for its entire lifetime.
  static void watchScope(WidgetRef ref) {
    if (ref.watch(lfnSessionProvider.exists) ||
        ref.watch(authNotifierProvider.exists)) {
      ref.watch(lfnSessionProvider);
    }
  }

  // Viewing offline media must not start auth restoration or trigger network IO.
  LfnSession? _currentSession() =>
      _container.read(lfnSessionProvider.exists) ||
          _container.read(authNotifierProvider.exists)
      ? _container.read(lfnSessionProvider)
      : null;

  bool _live() =>
      context.mounted &&
      isCurrent() &&
      (_session?.isCurrent ?? true) &&
      identical(_currentSession(), _session);

  static ImageOutputActions online({
    required BuildContext context,
    required WidgetRef ref,
    required Future<Uint8List> Function() loadBytes,
    required bool Function() isCurrent,
  }) {
    final outputs = LfnImageOutputs(
      context: context,
      ref: ref,
      media: context,
      loadBytes: loadBytes,
      isCurrent: isCurrent,
      allowPublish: false,
    );
    final agent = agentImageAttachmentAction(
      ref: ref,
      fileName: 'LFN',
      loadOriginal: loadBytes,
      isCurrent: outputs._live,
    );
    return outputs._menu(
      sendToAgent: () async {
        if (!outputs._live() || !_busy.add(outputs.media)) return;
        try {
          await agent.invoke();
        } finally {
          _busy.remove(outputs.media);
        }
      },
    );
  }

  /// Read original disk bytes only. Check both the captured gallery revision
  /// and the file state after the read; never use a thumbnail as fallback.
  static Future<Uint8List> readFile(
    String path, {
    int? size,
    DateTime? modified,
  }) async {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        (size != null && size != stat.size) ||
        (modified != null &&
            modified.millisecondsSinceEpoch !=
                stat.modified.millisecondsSinceEpoch)) {
      throw const FileSystemException('Image revision changed');
    }
    if (stat.size > LfnCleanCopy.maxBytes) {
      throw const FormatException('Image too large');
    }
    final bytes = await file.readAsBytes();
    final after = await file.stat();
    if (stat.size != bytes.length ||
        after.size != stat.size ||
        after.modified != stat.modified ||
        after.changed != stat.changed) {
      throw const FileSystemException('Image changed while reading');
    }
    return bytes;
  }

  Future<void> copy() => _run(_Action.copy);

  Future<void> shareToDiscord() => _run(_Action.shareDiscord);

  Future<void> shareToX() => _run(_Action.shareX);

  ImageOutputActions get menu => _menu();

  ImageOutputActions _menu({VoidCallback? sendToAgent}) => ImageOutputActions(
    sendToAgent: sendToAgent,
    copy: () => unawaited(_run(_Action.copy)),
    saveClean: () => unawaited(_run(_Action.clean)),
    publishLfn: allowPublish ? () => unawaited(_run(_Action.publish)) : null,
    shareToDiscord: () => unawaited(_run(_Action.shareDiscord)),
    shareToX: () => unawaited(_run(_Action.shareX)),
  );

  List<ImageCardAction> get extraActions => [
    ImageCardAction(
      id: ImageCardActionId.saveClean,
      icon: Icons.file_copy_outlined,
      label: context.l10n.detail_exportCleanCopy,
      showOnHover: false,
      invoke: () => _run(_Action.clean),
    ),
    if (allowPublish)
      ImageCardAction(
        id: ImageCardActionId.publishLfn,
        icon: Icons.cloud_upload_outlined,
        label: context.l10n.detail_publishLfn,
        showOnHover: false,
        invoke: () => _run(_Action.publish),
      ),
  ];

  Future<Uint8List> _strip(Uint8List source) async {
    if (!_live()) throw const LfnException('session_changed');
    final clean = await LfnCleanCopy.create(source, session: _session);
    if (!_live()) throw const LfnException('session_changed');
    return clean;
  }

  Future<Uint8List> _signExport(Uint8List source) async {
    if (!_live()) throw const LfnException('session_changed');
    final signed = await LfnCleanCopy.signLossless(source, session: _session!);
    if (!_live()) throw const LfnException('session_changed');
    return signed;
  }

  Future<void> _saveClean(Uint8List source) async {
    final l10n = context.l10n;
    final clean = await _strip(source);
    if (!_live()) return;
    final format = LfnCleanCopy.formatOf(clean);
    final suffix = '.clean.${format.extension}';
    final location = await FileExportService.saveBytes(
      bytes: clean,
      fileName: FileNameSanitizer.segment(
        '${p.basenameWithoutExtension(fileName)}$suffix',
        fallback: 'image',
        protectedSuffix: suffix,
      ),
      dialogTitle: l10n.detail_exportCleanCopy,
      mimeType: format.mimeType,
      allowedExtensions: [format.extension],
      preventOverwrite: true,
      isCurrent: _live,
    );
    if (location != null && context.mounted && _live()) {
      AppToast.success(context, l10n.image_savedAsToChosenLocation);
    }
  }

  Future<void> _copy(Uint8List source) async {
    if (onCopy case final callback?) {
      await callback();
      return;
    }
    final strip = _container
        .read(shareImageSettingsProvider)
        .effectiveStripMetadataForCopyAndDrag;
    final transform = _container.read(copyDragWatermarkProvider);
    final prepared = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
      source,
      fileName: fileName,
      stripMetadata: strip,
      stripImage: strip ? _strip : null,
      signExport: !strip && transform != null && _session != null
          ? _signExport
          : null,
      transform: transform,
    );
    if (!_live()) return;
    await writeClipboard(prepared.bytes, isCurrent: _live);
    if (context.mounted && _live()) {
      AppToast.success(context, context.l10n.image_copiedToClipboard);
    }
  }

  Future<void> _run(_Action action) async {
    if (!_live()) return;
    final l10n = context.l10n;
    if (!_busy.add(media)) {
      AppToast.info(context, l10n.lfnArtifactsBusy);
      return;
    }
    try {
      if (action == _Action.publish && _session == null) {
        AppToast.info(context, l10n.lfnArtifactsRetryPublish);
        await showLfnAccountEntry(context);
        return; // Do not submit implicitly after a switch or sign-in.
      }
      final source = await loadBytes();
      if (!context.mounted || !_live()) return;
      switch (action) {
        case _Action.clean:
          await _saveClean(source);
        case _Action.publish:
          if (!allowPublish || _session == null) return;
          await showLfnPublishSheet(
            context,
            bytes: Uint8List.fromList(source).asUnmodifiableView(),
          );
        case _Action.copy:
          await _copy(source);
        case _Action.shareDiscord:
          await SocialImageShare.share(
            context,
            target: SocialShareTarget.discord,
            bytes: source,
            fileName: fileName,
            isCurrent: _live,
          );
        case _Action.shareX:
          await SocialImageShare.share(
            context,
            target: SocialShareTarget.x,
            bytes: source,
            fileName: fileName,
            isCurrent: _live,
          );
      }
    } on LfnProtectedImageException {
      if (context.mounted && _live()) {
        AppToast.warning(context, l10n.lfnArtifactsProtected);
      }
    } on FormatException {
      if (context.mounted && _live()) {
        AppToast.warning(context, l10n.lfnArtifactsUnsupported);
      }
    } on LfnException catch (error) {
      AppLogger.w(
        'Image ${action.name} failed (${error.runtimeType}: ${error.code})',
        'LfnImageOutputs',
      );
      if (context.mounted && _live()) {
        AppToast.error(context, l10n.lfnArtifactsFailed);
      }
    } on Object catch (error, stackTrace) {
      AppLogger.w(
        'Image ${action.name} failed (${error.runtimeType})',
        'LfnImageOutputs',
      );
      AppLogger.d(stackTrace.toString(), 'LfnImageOutputs');
      if (context.mounted && _live()) {
        AppToast.error(
          context,
          action == _Action.copy
              ? l10n.gallery_copyFailed(error.toString())
              : l10n.lfnArtifactsFailed,
        );
      }
    } finally {
      _busy.remove(media);
    }
  }
}
