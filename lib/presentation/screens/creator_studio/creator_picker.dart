import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';

import '../../adaptive/adaptive_presenter.dart';
import 'creator_controls.dart';
import 'creator_state.dart';

/// Read the picked file once into a bounded snapshot. The form never reopens
/// the path, so replacing the file cannot swap the confirmed upload bytes.
Future<CreatorImage?> pickCreatorImage(
  LfnCreatorService service, {
  bool deep = true,
}) async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['png', 'jpg', 'jpeg'],
    withReadStream: true,
  );
  if (result == null || result.files.isEmpty) return null;
  final file = result.files.single;
  if (file.size > CreatorImage.maxBytes) throw CreatorIssue.media;
  final stream =
      file.readStream ??
      (file.path == null ? null : File(file.path!).openRead());
  if (stream == null) {
    if (file.bytes == null) throw CreatorIssue.media;
    return service.capture(file.bytes!, deep: deep);
  }
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (builder.length + chunk.length > CreatorImage.maxBytes) {
      throw CreatorIssue.media;
    }
    builder.add(chunk);
  }
  return service.capture(builder.takeBytes(), deep: deep);
}

Future<CreatorHistory?> pickCreatorHistory(
  BuildContext context,
  LfnCreatorService service,
) => AdaptivePresenter.showForm<CreatorHistory>(
  context: context,
  title: context.l10n.lfnCreatorHistory,
  builder: (context, controller) => CreatorScopeGuard(
    service,
    controller,
    Consumer(
      builder: (context, ref, _) {
        final provider = creatorHistoryProvider(service);
        final history = ref.watch(provider);
        return history.when(
          loading: () => const CreatorSpinner(),
          error: (error, _) =>
              CreatorErrorView(error, retry: () => ref.invalidate(provider)),
          data: (records) => records.isEmpty
              ? Text(context.l10n.lfnCreatorEmpty)
              : ListView.builder(
                  controller: controller,
                  itemCount: records.length,
                  itemBuilder: (context, index) {
                    final record = records[index];
                    return TextButton(
                      onPressed: () => Navigator.pop(context, record),
                      child: Column(
                        children: [
                          CreatorPreview(service, path: record.thumbnail),
                          Text(creatorDate(record.created)),
                          Text(
                            record.id,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    );
                  },
                ),
        );
      },
    ),
  ),
);
