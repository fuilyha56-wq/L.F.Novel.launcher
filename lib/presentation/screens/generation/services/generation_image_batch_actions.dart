import 'dart:io';

import 'package:flutter/material.dart';

import '../../../../core/utils/image_file_signature.dart';
import '../../../../core/utils/localization_extension.dart';
import '../../../providers/generation/image_card_selection_provider.dart';
import '../../../providers/image_generation_provider.dart';
import '../../../utils/zip_export_progress.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/image_card_action.dart';
import 'generation_image_deletion.dart';

class GenerationImageBatchActions {
  GenerationImageBatchActions({
    required this.context,
    required this.images,
    required this.selection,
    required this.deletion,
    required this.saveImages,
    required this.saveImagesToFolder,
  });
  final BuildContext context;
  final List<GeneratedImage> images;
  final GenerationImageCardSelection selection;
  final GenerationImageDeletion deletion;

  /// 全部成功才返回 true。
  final Future<bool> Function(List<GeneratedImage> images) saveImages;

  /// 另存为到用户选择的文件夹，全部成功才返回 true。
  final Future<bool> Function(List<GeneratedImage> images) saveImagesToFolder;

  List<ImageCardAction> build() => [
    ImageCardAction(
      id: ImageCardActionId.export,
      icon: Icons.archive_outlined,
      label: context.l10n.common_pack,
      supportsBatch: true,
      invoke: _packSelectedImages,
    ),
    ImageCardAction(
      id: ImageCardActionId.save,
      icon: Icons.save_alt,
      label: context.l10n.image_save,
      supportsBatch: true,
      isPrimary: true,
      invoke: _saveSelectedImages,
    ),
    ImageCardAction(
      id: ImageCardActionId.saveAs,
      icon: Icons.save_as_outlined,
      label: context.l10n.image_saveAsToFolder,
      supportsBatch: true,
      invoke: _saveSelectedImagesToFolder,
    ),
    ImageCardAction(
      id: ImageCardActionId.delete,
      icon: Icons.delete_outline,
      label: context.l10n.common_delete,
      supportsBatch: true,
      isDanger: true,
      invoke: () => deletion.confirmAndDelete(images),
    ),
  ];
  Future<void> _saveSelectedImages() async {
    if (images.isEmpty) return;
    // 部分失败时保留选择，重试会复用已保存的文件，不会重复落盘。
    if (await saveImages(images) && context.mounted) {
      selection.deselectAll(images.map((image) => image.id));
    }
  }

  Future<void> _saveSelectedImagesToFolder() async {
    if (images.isEmpty) return;
    // 部分失败或取消时保留选择，方便重试。
    if (await saveImagesToFolder(images) && context.mounted) {
      selection.deselectAll(images.map((image) => image.id));
    }
  }

  /// 打包选中的图片成压缩包
  Future<void> _packSelectedImages() async {
    if (images.isEmpty || images.any((image) => !image.canBulkSelect)) return;

    Directory? tempDir;
    try {
      final result = await exportImagesAsZip(
        context: context,
        ref: deletion.ref,
        count: images.length,
        preparePaths: () async {
          final paths = <String>[];
          final timestamp = DateTime.now().millisecondsSinceEpoch;
          for (final image in images) {
            final saved = image.filePath;
            if (saved != null && saved.isNotEmpty && !saved.contains('://')) {
              paths.add(saved);
              continue;
            }
            final directory = tempDir ??= await Directory.systemTemp.createTemp(
              'LFN-launcher_pack_',
            );
            final ext = detectImageExtensionFromHeader(image.bytes) ?? '.png';
            final name = 'LFN-launcher_${timestamp}_${paths.length + 1}$ext';
            final file = File('${directory.path}/$name');
            await file.writeAsBytes(image.bytes);
            paths.add(file.path);
          }
          return paths;
        },
      );
      if (result == null || !context.mounted) return;
      if (result.isPartial) {
        AppToast.warning(
          context,
          context.l10n.localGallery_packedImagesWithFailures(
            result.exportedCount,
            result.failures.length,
          ),
        );
      } else if (result.succeeded) {
        selection.deselectAll(images.map((image) => image.id));
      }
    } catch (e) {
      if (context.mounted) {
        AppToast.error(
          context,
          context.l10n.toast_packFailedWithError(e.toString()),
        );
      }
    } finally {
      final directory = tempDir;
      if (directory != null && await directory.exists()) {
        await directory.delete(recursive: true);
      }
    }
  }
}
