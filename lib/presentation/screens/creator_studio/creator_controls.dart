import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/l10n/app_localizations.dart';

import '../../adaptive/content_sized_adaptive_form.dart';
import '../../widgets/common/horizontal_segmented_control.dart';
import '../../widgets/common/image_viewport_surface.dart';
import 'creator_state.dart';

String creatorDate(String raw) {
  final date = DateTime.tryParse(raw);
  return date == null
      ? '—'
      : DateFormat('yyyy-MM-dd HH:mm').format(date.toLocal());
}

String statusText(AppLocalizations l, CreatorStatus status) => switch (status) {
  CreatorStatus.pending => l.lfnCreatorPending,
  CreatorStatus.approved => l.lfnCreatorApproved,
  CreatorStatus.rejected => l.lfnCreatorRejected,
  CreatorStatus.withdrawn => l.lfnCreatorWithdrawn,
  CreatorStatus.unknown => l.lfnCreatorUnknown,
};
String metricText(AppLocalizations l, CreatorMetric metric) => switch (metric) {
  CreatorMetric.likes => l.lfnCreatorLikes,
  CreatorMetric.uses => l.lfnCreatorUses,
  CreatorMetric.downloads => l.lfnCreatorDownloads,
};
String modeText(AppLocalizations l, CreatorMode mode) => switch (mode) {
  CreatorMode.hidden => l.lfnCreatorHidden,
  CreatorMode.none => l.lfnCreatorNone,
  CreatorMode.partial => l.lfnCreatorPartial,
  CreatorMode.full => l.lfnCreatorFull,
};
String sourceText(AppLocalizations l, String source) => switch (source) {
  'local' => l.lfnCreatorLocal,
  'other' => l.lfnCreatorOther,
  'lfn' => l.lfnCreatorHistory,
  _ => l.lfnCreatorUnknown,
};
String ratingText(AppLocalizations l, String rating) =>
    rating == 'general' ? l.lfnCreatorGeneral : rating.toUpperCase();

String creatorError(AppLocalizations l, Object? error) => switch (error) {
  CreatorIssue.title => l.lfnCreatorInvalidTitle,
  CreatorIssue.author => l.lfnCreatorInvalidAuthor,
  CreatorIssue.note => l.lfnCreatorNote,
  CreatorIssue.rating => l.lfnCreatorInvalidRating,
  CreatorIssue.tags => l.lfnCreatorInvalidTags,
  CreatorIssue.proof => l.lfnCreatorInvalidProof,
  CreatorIssue.media => l.lfnCreatorInvalidMedia,
  CreatorIssue.disclosure => l.lfnCreatorInvalidDisclosure,
  CreatorIssue.reencode => l.lfnCreatorPixelLimit,
  CreatorIssue.signed => l.lfnCreatorSigned,
  CreatorIssue.busy => l.common_loading,
  CreatorIssue.unknownResult => l.lfnCreatorUnknownResult,
  CreatorIssue.verify => l.lfnCreatorVerifyFailed,
  CreatorIssue.stale => l.lfnCreatorStale,
  CreatorIssue.tooLarge => l.lfnCreatorTooLarge,
  LfnException(status: 401) => l.lfnCreatorLogin,
  LfnException(status: 403 || 404 || 409) => l.lfnCreatorStale,
  LfnException(status: 400) => l.lfnCreatorBadRequest,
  LfnException(status: 413) => l.lfnCreatorTooLarge,
  LfnException(status: 429) => l.lfnCreatorRate,
  LfnException(:final code) when code.startsWith('artifact_') =>
    l.lfnCreatorVerifyFailed,
  _ => l.lfnCreatorFailed,
};

class CreatorErrorView extends StatelessWidget {
  const CreatorErrorView(this.error, {super.key, this.retry});
  final Object? error;
  final VoidCallback? retry;
  @override
  Widget build(BuildContext context) => Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Semantics(
        liveRegion: true,
        child: Text(
          creatorError(context.l10n, error),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ),
      if (retry != null)
        TextButton(onPressed: retry, child: Text(context.l10n.common_retry)),
    ],
  );
}

class CreatorSpinner extends StatelessWidget {
  const CreatorSpinner({super.key});
  @override
  Widget build(BuildContext context) => Center(
    child: SizedBox.square(
      dimension: 16,
      child: CircularProgressIndicator(
        strokeWidth: 2,
        semanticsLabel: context.l10n.common_loading,
      ),
    ),
  );
}

class CreatorTabs<T extends Object> extends StatelessWidget {
  const CreatorTabs({
    super.key,
    required this.labels,
    required this.value,
    required this.onChanged,
  });
  final Map<T, String> labels;
  final T? value;
  final ValueChanged<T> onChanged;
  @override
  Widget build(BuildContext context) => HorizontalSegmentedControl(
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final entry in labels.entries)
          Semantics(
            selected: entry.key == value,
            child: TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 48),
                backgroundColor: entry.key == value
                    ? Theme.of(context).colorScheme.primaryContainer
                    : null,
                foregroundColor: entry.key == value
                    ? Theme.of(context).colorScheme.onPrimaryContainer
                    : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              onPressed: () => onChanged(entry.key),
              child: Text(entry.value),
            ),
          ),
      ],
    ),
  );
}

class CreatorPager extends StatelessWidget {
  const CreatorPager(
    this.page,
    this.count,
    this.change, {
    super.key,
    this.hasMore = false,
  });
  final int page;
  final int? count;
  final bool hasMore;
  final ValueChanged<int> change;
  @override
  Widget build(BuildContext context) => Wrap(
    alignment: WrapAlignment.center,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      IconButton(
        tooltip: context.l10n.pagination_previousPage,
        onPressed: page <= 1 ? null : () => change(page - 1),
        icon: const Icon(Icons.chevron_left),
      ),
      Text(count == null ? '$page' : '$page / $count'),
      IconButton(
        tooltip: context.l10n.pagination_nextPage,
        onPressed: switch (count) {
          final pages? when page >= pages => null,
          null when !hasMore => null,
          _ => () => change(page + 1),
        },
        icon: const Icon(Icons.chevron_right),
      ),
    ],
  );
}

class CreatorPreview extends ConsumerWidget {
  const CreatorPreview(
    this.service, {
    super.key,
    this.path,
    this.bytes,
    this.height = 128,
    this.revision = '',
  });
  final LfnCreatorService service;
  final String? path;
  final Object revision;
  final Uint8List? bytes;
  final double height;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Widget image(Uint8List data) =>
        _PrivateImage(key: ObjectKey(data), bytes: data);
    final path = this.path;
    if (bytes == null && path == null) {
      return Text(context.l10n.lfnCreatorMasked);
    }
    final content = bytes != null
        ? image(bytes!)
        : ref
              .watch(creatorThumbProvider((service, path!, revision)))
              .when(
                data: image,
                loading: () => const CreatorSpinner(),
                error: (_, _) => const Icon(Icons.visibility_off_outlined),
              );
    return SizedBox(
      height: height,
      width: double.infinity,
      child: ImageViewportSurface(child: content),
    );
  }
}

/// Image.memory keeps compressed and decoded private media in the process-wide
/// cache. Decode a single bounded frame owned by this preview instead.
class _PrivateImage extends StatefulWidget {
  const _PrivateImage({super.key, required this.bytes});
  final Uint8List bytes;
  @override
  State<_PrivateImage> createState() => _PrivateImageState();
}

class _PrivateImageState extends State<_PrivateImage> {
  ui.Image? _image;
  bool _failed = false;
  @override
  void initState() {
    super.initState();
    _decode();
  }

  Future<void> _decode() async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(widget.bytes);
      if (!mounted) return;
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (!mounted) return;
      final width = descriptor.width;
      final height = descriptor.height;
      if (width <= 0 || height <= 0 || width > 80000000 ~/ height) {
        throw CreatorIssue.media;
      }
      final scale = math.min(1.0, 512 / math.max(width, height));
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (width * scale).round()),
        targetHeight: math.max(1, (height * scale).round()),
      );
      final frame = await codec.getNextFrame();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() => _image = frame.image);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return const Icon(Icons.broken_image_outlined);
    if (_image == null) return const CreatorSpinner();
    return RawImage(image: _image, fit: BoxFit.contain);
  }
}

class CreatorScopeGuard extends ConsumerWidget {
  const CreatorScopeGuard(
    this.service,
    this.controller,
    this.child, {
    super.key,
  });
  final LfnCreatorService service;
  final ScrollController controller;
  final Widget child;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (identical(ref.watch(creatorServiceProvider), service) &&
        service.session.isCurrent) {
      return child;
    }
    return ContentSizedAdaptiveForm(
      scrollController: controller,
      content: [
        Text(context.l10n.lfnCreatorStale),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.l10n.common_close),
        ),
      ],
    );
  }
}
