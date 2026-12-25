import 'package:flutter/material.dart';

import '../../../core/utils/localization_extension.dart';
import 'menu_action_label.dart';

/// Bind to one immutable media revision. The coordinator revalidates ownership,
/// epoch and export policy at execution. No callback implies no menu entry.
@immutable
class ImageOutputActions {
  const ImageOutputActions({
    this.copy,
    this.saveClean,
    this.publishLfn,
    this.sendToAgent,
    this.shareToDiscord,
    this.shareToX,
  });

  final VoidCallback? copy;
  final VoidCallback? saveClean;
  final VoidCallback? publishLfn;
  final VoidCallback? sendToAgent;
  final VoidCallback? shareToDiscord;
  final VoidCallback? shareToX;

  bool get hasExtra =>
      saveClean != null ||
      publishLfn != null ||
      sendToAgent != null ||
      shareToDiscord != null ||
      shareToX != null;
  bool get isEmpty => !hasExtra && copy == null;

  /// PopupMenuItem dismisses the route before onTap. No second onSelected
  /// dispatch: these entries also fit the existing compact overflow enum.
  List<PopupMenuEntry<T>> entries<T>(BuildContext context) {
    final l10n = context.l10n;
    PopupMenuItem<T> item(
      String key,
      IconData icon,
      String label,
      VoidCallback f,
    ) => PopupMenuItem<T>(
      key: ValueKey(key),
      onTap: f,
      child: MenuActionLabel(leading: Icon(icon), label: label, iconSize: 24),
    );
    return [
      if (copy case final action?)
        item('image-copy', Icons.copy, l10n.shortcut_action_copy_image, action),
      if (saveClean case final action?)
        item(
          'image-save-clean',
          Icons.file_copy_outlined,
          l10n.detail_exportCleanCopy,
          action,
        ),
      if (publishLfn case final action?)
        item(
          'image-publish-lfn',
          Icons.cloud_upload_outlined,
          l10n.detail_publishLfn,
          action,
        ),
      if (sendToAgent case final action?)
        item(
          'image-send-to-agent',
          Icons.smart_toy_outlined,
          l10n.lfnSendToAgent,
          action,
        ),
      if (shareToDiscord case final action?)
        item(
          'image-share-discord',
          Icons.send_rounded,
          l10n.discordShare_action,
          action,
        ),
      if (shareToX case final action?)
        item(
          'image-share-x',
          Icons.ios_share_rounded,
          l10n.socialShare_x,
          action,
        ),
    ];
  }

  Widget button(BuildContext context, {Color? foreground}) => isEmpty
      ? const SizedBox.shrink()
      : PopupMenuButton<Object>(
          key: const ValueKey('image-output-menu'),
          tooltip: context.l10n.nav_more,
          icon: Icon(Icons.more_vert, color: foreground),
          itemBuilder: entries<Object>,
        );
}
