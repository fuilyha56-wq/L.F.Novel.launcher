import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/utils/localization_extension.dart';
import '../../adaptive/adaptive_presenter.dart';
import '../../widgets/common/app_toast.dart';
import '../derivatives/derivative_editor_launcher.dart';
import '../derivatives/derivative_editor_sample.dart';
import 'watermark_editor_screen.dart';

class WatermarkEditorLauncher {
  const WatermarkEditorLauncher._();

  static Future<String?> pickSourceAndOpen({required BuildContext context}) async {
    final selected = await _chooseSource();
    if (selected == null || !context.mounted) return null;
    return open(
      context: context,
      sourceBytes: selected.bytes,
      sourceFileName: selected.fileName,
      sourcePath: selected.path,
    );
  }

  static Future<String?> open({
    required BuildContext context,
    required Uint8List sourceBytes,
    required String sourceFileName,
    String? sourcePath,
  }) async {
    if (!context.mounted || sourceBytes.isEmpty) return null;
    if (LfnImageContainer.inspect(sourceBytes) == LfnImageContainer.suspect) {
      AppToast.warning(context, context.l10n.lfnArtifactsUnsupported);
      return null;
    }
    return _present(
      context,
      WatermarkEditorScreen(
        sourceBytes: sourceBytes,
        sourceFileName: sourceFileName,
        sourcePath: sourcePath,
        defaultsOnly: false,
        onChooseSource: _chooseSource,
      ),
    );
  }

  static Future<String?> openForLocalPath({
    required BuildContext context,
    required String path,
    Uint8List? fallbackBytes,
  }) async {
    final file = File(path);
    Uint8List? bytes;
    final exists = await file.exists();
    if (exists) {
      bytes = await file.readAsBytes();
    } else {
      bytes = fallbackBytes;
    }
    if (!context.mounted) return null;
    if (bytes == null || bytes.isEmpty) {
      AppToast.warning(context, context.l10n.watermark_sourceMissing);
      return null;
    }
    return open(
      context: context,
      sourceBytes: bytes,
      sourceFileName: p.basename(path),
      sourcePath: exists ? path : null,
    );
  }

  static Future<void> editDefaults({required BuildContext context}) async {
    final sample = await buildDerivativeSampleImage();
    if (!context.mounted) return;
    await _present(
      context,
      WatermarkEditorScreen(
        sourceBytes: sample,
        sourceFileName: 'watermark_preview.png',
        defaultsOnly: true,
      ),
    );
  }

  static Future<WatermarkEditorSource?> _chooseSource() async {
    final paths = await DerivativeEditorLauncher.pickPaths(
      allowMultiple: false,
    );
    if (paths.isEmpty) return null;
    final path = paths.single;
    final file = File(path);
    if (!await file.exists()) return null;
    return WatermarkEditorSource(
      bytes: await file.readAsBytes(),
      fileName: p.basename(path),
      path: path,
    );
  }

  static Future<String?> _present(
    BuildContext context,
    WatermarkEditorScreen screen,
  ) => AdaptivePresenter.showForm<String>(
    context: context,
    dialogWidth: 960,
    maxCenteredHeight: 920,
    barrierDismissible: false,
    showHeader: false,
    builder: (context, _) => screen,
  );
}
