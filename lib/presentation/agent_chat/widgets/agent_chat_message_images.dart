import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../core/agent/agent_types.dart';
import '../../widgets/common/decoded_memory_image.dart';
import '../../widgets/common/draggable_memory_image.dart';
import '../../widgets/common/image_viewport_surface.dart';
import 'agent_chat_panel_controller.dart';
import 'agent_chat_visible_image.dart';

/// Inline attachments in a user message, including off-screen placeholders.
class AgentChatMessageImages extends StatelessWidget {
  const AgentChatMessageImages({
    super.key,
    required this.images,
    required this.controller,
    required this.maxWidth,
  });

  final List<ImageContent> images;
  final AgentChatPanelController controller;
  final double maxWidth;

  static const _gap = 6.0;
  static const _fallback = Size(160, 120);
  static const _network = Size(180, 140);

  Size _fit(Size size) =>
      size.width > maxWidth ? size * (maxWidth / size.width) : size;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    var width = 0.0;
    for (final image in images) {
      final source = image.source;
      final inline = source.base64Data != null;
      final size = _fit(
        inline
            ? controller.estimateMessageImageSize(source)
            : source.url != null
            ? _network
            : _fallback,
      );
      if (children.isNotEmpty) width += _gap;
      width += size.width;
      children.add(
        inline ? _inline(source, size) : _render(source, null, size),
      );
    }
    // Wrap's maximum intrinsic width omits spacing. Supply the natural row
    // width up front so a short caption doesn't force the last image to wrap.
    // The bubble still constrains the row and wider text may stretch it.
    return SizedBox(
      width: width.clamp(0.0, maxWidth),
      child: Wrap(
        spacing: _gap,
        runSpacing: _gap,
        alignment: WrapAlignment.end,
        children: children,
      ),
    );
  }

  Widget _inline(ImageSource source, Size size) {
    final placeholder = SizedBox.fromSize(
      size: size,
      child: const ColoredBox(color: ImageViewportSurface.background),
    );
    Widget render(Uint8List? bytes) => _render(
      source,
      bytes,
      bytes == null
          ? size
          : _fit(controller.displaySizeForMessageImage(source, bytes)),
    );
    return AgentChatVisibleImage(
      placeholder: placeholder,
      builder: (context) {
        final cached = controller.messageImages.lookup(source);
        return cached != null
            ? render(cached)
            : _RestoredMessageImage(
                key: ObjectKey(source),
                load: () => controller.messageImages.resolve(source),
                placeholder: placeholder,
                render: render,
              );
      },
    );
  }

  Widget _render(ImageSource source, Uint8List? bytes, Size size) {
    final Widget imageWidget;
    if (bytes != null) {
      imageWidget = DecodedMemoryImage(
        key: ObjectKey(bytes),
        bytes: bytes,
        maxLogicalWidth: size.width,
        maxLogicalHeight: size.height,
        evictOnDispose: true,
        fit: BoxFit.contain,
        gaplessPlayback: false,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, __, ___) => _brokenImage,
      );
    } else if (source.url case final url?) {
      imageWidget = Image.network(
        url,
        width: size.width,
        height: size.height,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, __, ___) => _brokenImage,
      );
    } else {
      imageWidget = _brokenImage;
    }
    final content = SizedBox.fromSize(
      size: size,
      child: ImageViewportSurface(child: imageWidget),
    );
    if (bytes == null) return content;
    final extension = switch (source.mimeType) {
      'image/jpeg' => 'jpg',
      'image/webp' => 'webp',
      'image/gif' => 'gif',
      'image/bmp' => 'bmp',
      _ => 'png',
    };
    return DraggableMemoryImage(
      imageBytes: bytes,
      fileName: 'attachment.$extension',
      localData: const {'source': 'agent_chat_internal'},
      feedbackWidth: 200,
      child: content,
    );
  }

  static const _brokenImage = ColoredBox(
    color: ImageViewportSurface.background,
    child: Center(
      child: Icon(
        Icons.broken_image_outlined,
        size: 20,
        color: ImageViewportSurface.mutedForeground,
      ),
    ),
  );
}

class _RestoredMessageImage extends StatefulWidget {
  const _RestoredMessageImage({
    super.key,
    required this.load,
    required this.placeholder,
    required this.render,
  });

  final Future<Uint8List?> Function() load;
  final Widget placeholder;
  final Widget Function(Uint8List?) render;

  @override
  State<_RestoredMessageImage> createState() => _RestoredMessageImageState();
}

class _RestoredMessageImageState extends State<_RestoredMessageImage> {
  late final _bytes = widget.load();

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _bytes,
    builder: (context, snapshot) =>
        snapshot.connectionState == ConnectionState.done
        ? widget.render(snapshot.data)
        : widget.placeholder,
  );
}
