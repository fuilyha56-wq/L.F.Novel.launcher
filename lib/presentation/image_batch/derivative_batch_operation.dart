import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/derivatives/derivative_copy_renderer.dart';
import '../../core/derivatives/derivative_render.dart';
import '../../core/utils/localization_extension.dart';
import '../../data/services/auth_provider.dart';
import '../../data/services/lfn/artifacts/lfn_clean_copy.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../screens/derivatives/derivative_copy_task.dart';
import 'image_batch_operation.dart';

/// 按编辑器里定好的每张处理，逐张渲染水印与打码副本。
class DerivativeBatchOperation extends ImageBatchOperation {
  DerivativeBatchOperation(
    this.tasks, {
    Ref? ref,
    DerivativeRenderOperation renderCopy = DerivativeCopyRenderer.render,
  }) : _ref = ref,
       _session = _readSession(ref),
       _renderCopy = renderCopy,
       super(sources: [for (final task in tasks) task.source]);

  final List<DerivativeCopyTask> tasks;
  final Ref? _ref;
  final LfnSession? _session;
  final DerivativeRenderOperation _renderCopy;

  static LfnSession? _readSession(Ref? ref) {
    if (ref == null) return null;
    if (!ref.read(lfnSessionProvider.exists) &&
        !ref.read(authNotifierProvider.exists)) {
      return null;
    }
    return ref.read(lfnSessionProvider);
  }

  void _checkSession() {
    final session = _session;
    if (session == null) return;
    if (!session.isCurrent || !identical(_readSession(_ref), session)) {
      throw const LfnException('session_changed');
    }
  }

  @override
  ImageBatchKind get kind => ImageBatchKind.watermarkMosaic;

  @override
  Future<DerivativeRenderedCopy> render(
    int index,
    Uint8List sourceBytes,
    CancelToken cancelToken,
  ) async {
    final cancellation = DerivativeRenderCancellationToken();
    unawaited(cancelToken.whenCancel.then((_) => cancellation.cancel()));
    final task = tasks[index];
    final session = _session;
    try {
      return await cancellation.race(
        _renderCopy(
          task.requestFor(
            sourceBytes,
            stripImage: !task.preservesMetadata && session != null
                ? (bytes) async {
                    _checkSession();
                    final result = await LfnCleanCopy.create(
                      bytes,
                      session: session,
                    );
                    _checkSession();
                    return result;
                  }
                : null,
            signExport: task.preservesMetadata && session != null
                ? (bytes) async {
                    _checkSession();
                    final result = await LfnCleanCopy.signLossless(
                      bytes,
                      session: session,
                    );
                    _checkSession();
                    return result;
                  }
                : null,
          ),
          cancellationToken: cancellation,
        ),
      );
    } on DerivativeRenderCancelledException {
      throw const ImageBatchInterruptedException();
    }
  }

  @override
  String describeError(BuildContext context, Object error) =>
      context.l10n.derivative_failed;
}
