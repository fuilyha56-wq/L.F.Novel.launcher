import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/localization_extension.dart';
import '../../../data/models/online_gallery/gallery_item.dart';
import '../../../data/services/online_gallery/lfn_gallery_access.dart';
import '../../providers/online_gallery_dependencies.dart';
import '../../providers/online_gallery_provider.dart';

/// Deliberately not an ImageProvider: private pixels never enter ImageCache.
class LfnGalleryImage extends ConsumerWidget {
  const LfnGalleryImage({
    super.key,
    required this.item,
    this.large = false,
    this.decodeWidth,
    this.onDecodedSize,
  });
  final GalleryItem item;
  final bool large;
  final int? decodeWidth;

  /// Intrinsic pixels, before the thumbnail decode budget is applied. Only a
  /// successfully decoded frame in the current access scope may report them.
  final ValueChanged<Size>? onDecodedSize;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final access = ref.watch(lfnGalleryAccessProvider);
    final scope = ref.watch(
      onlineGalleryNotifierProvider.select((state) => state.lfnScope),
    );
    if (scope != access.scope || !access.allows(item)) {
      return _Placeholder(
        Icons.visibility_off_outlined,
        context.l10n.lfnGalleryUnavailable,
      );
    }
    return _Frame(
      key: ValueKey((
        access,
        scope,
        item.detailStableKey,
        item.cover.id,
        large,
        decodeWidth,
      )),
      access: access,
      item: item,
      large: large,
      width: decodeWidth,
      onDecodedSize: onDecodedSize,
    );
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder(this.icon, this.label);
  final IconData icon;
  final String label;
  @override
  Widget build(BuildContext context) => Center(
    child: Tooltip(
      message: label,
      child: Icon(icon, semanticLabel: label),
    ),
  );
}

class _Frame extends StatefulWidget {
  const _Frame({
    super.key,
    required this.access,
    required this.item,
    required this.large,
    required this.width,
    required this.onDecodedSize,
  });
  final LfnGalleryAccess access;
  final GalleryItem item;
  final bool large;
  final int? width;
  final ValueChanged<Size>? onDecodedSize;
  @override
  State<_Frame> createState() => _FrameState();
}

class _FrameState extends State<_Frame> {
  LfnPreviewLease? _lease;
  ui.Image? _image;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  bool get _current => mounted && widget.access.allows(widget.item);

  Future<void> _read() async {
    ui.Codec? codec;
    Size? intrinsicSize;
    try {
      final lease = _lease = widget.access.acquire(
        widget.item,
        large: widget.large,
      );
      final bytes = await lease.bytes;
      if (!_current) return;
      final maxEdge = (widget.width ?? (widget.large ? 2048 : 512)).clamp(
        64,
        widget.large ? 4096 : 1024,
      );
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: (w, h) {
          intrinsicSize = Size(w.toDouble(), h.toDouble());
          final scale = math.min(1.0, maxEdge / math.max(w, h));
          return ui.TargetImageSize(
            width: math.max(1, (w * scale).round()),
            height: math.max(1, (h * scale).round()),
          );
        },
      );
      if (!_current) return;
      final frame = await codec.getNextFrame();
      if (!_current) {
        frame.image.dispose();
        return;
      }
      setState(() => _image = frame.image);
    } catch (_) {
      if (_current) setState(() => _failed = true);
      return;
    } finally {
      codec?.dispose();
      _lease?.release();
      _lease = null;
    }
    if (_current && !widget.item.cover.hasKnownDimensions) {
      final image = _image!;
      widget.onDecodedSize?.call(
        intrinsicSize ?? Size(image.width.toDouble(), image.height.toDouble()),
      );
    }
  }

  @override
  void dispose() {
    _lease?.release();
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return Center(
        child: IconButton(
          tooltip: context.l10n.common_retry,
          icon: const Icon(Icons.refresh),
          onPressed: () {
            setState(() => _failed = false);
            unawaited(_read());
          },
        ),
      );
    }
    if (_image == null) {
      return const Center(
        child: SizedBox.square(
          dimension: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return RawImage(
      image: _image,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
    );
  }
}
