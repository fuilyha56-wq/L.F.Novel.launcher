import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

import '../../core/agent/resources/agent_chat_resource_reference.dart';
import '../../core/lfn/lfn_image_container.dart';
import '../../core/utils/image_file_signature.dart';
import '../../core/utils/image_share_sanitizer.dart';
import '../widgets/common/card_drag_resource.dart';
import 'clipboard_image.dart';

typedef ImageDragStrip = Future<Uint8List> Function(Uint8List);

/// The resource alone can only prepare a local variant. The native gesture
/// binds its session to the export batch, never to the card or hover cache.
final class ImageDragResource extends CardDragResource {
  ImageDragResource({
    required super.id,
    required super.fileName,
    required super.format,
    required super.reference,
    required super.localData,
    required super.readyFile,
    required this.stripMetadata,
    required Future<Uint8List> Function(ImageDragStrip?) prepareImage,
  }) : _prepareImage = prepareImage,
       super(prepare: () => prepareImage(null));

  final bool stripMetadata;
  final Future<Uint8List> Function(ImageDragStrip?) _prepareImage;

  CardDragResource forExport(ImageDragStrip? stripImage) {
    if (!stripMetadata || stripImage == null) return this;
    return CardDragResource(
      id: id,
      fileName: fileName,
      format: format,
      reference: reference,
      localData: localData,
      prepare: () => _prepareImage(stripImage),
    );
  }
}

ImageDragResource imageCardDragResource({
  required String id,
  required String fileName,
  required bool stripMetadata,
  ShareImageTransform? transform,
  Uint8List? bytes,
  Future<Uint8List> Function()? loadBytes,
  String? filePath,
  File? preparedFile,
  Object? localData,
  AgentChatResourceReference? reference,
}) {
  // Neither a gallery path nor a preheated file is tied to the displayed
  // original: either can have been replaced before the native drag starts.
  final displayedOriginal =
      bytes != null && LfnImageContainer.inspect(bytes).hasMarker ? bytes : null;
  final extension = p.extension(fileName).toLowerCase();
  final String outputName;
  if (stripMetadata || transform != null) {
    outputName = p.setExtension(fileName, '.png');
  } else {
    // History cards can suggest a PNG name even for a raw JPEG or WebP.
    final actual = displayedOriginal == null
        ? null
        : detectImageExtensionFromHeader(displayedOriginal);
    if (actual != null &&
        actual != extension &&
        !(actual == '.jpg' && extension == '.jpeg')) {
      outputName = p.setExtension(fileName, actual);
    } else {
      outputName = switch (extension) {
        '.png' || '.jpg' || '.jpeg' || '.webp' || '.gif' || '.bmp' || '.tiff' =>
          fileName,
        _ => p.setExtension(fileName, '.png'),
      };
    }
  }
  return ImageDragResource(
    id: id,
    fileName: outputName,
    reference: reference,
    localData: localData,
    format: imageDragFileFormat(outputName),
    stripMetadata: stripMetadata,
    readyFile: () async {
      // A preheated file is never a substitute for this gesture's clean copy.
      if (stripMetadata || displayedOriginal != null) return null;
      if (filePath != null &&
          filePath.isNotEmpty &&
          ImageShareSanitizer.preservesSourceBytes(
            fileName,
            stripMetadata: false,
            transform: transform,
          )) {
        final source = File(filePath);
        return await source.exists() ? source : null;
      }
      if (preparedFile != null && await preparedFile.exists()) {
        return preparedFile;
      }
      return null;
    },
    prepareImage: (stripImage) async {
      final original = displayedOriginal ??
          (filePath != null && filePath.isNotEmpty
              ? await File(filePath).readAsBytes()
              : loadBytes != null
              ? await loadBytes()
              : bytes);
      if (original == null || original.isEmpty) {
        throw StateError('Original image is unavailable: $id');
      }
      if (!stripMetadata && transform == null) return original;
      final image = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
        original,
        fileName: fileName,
        stripMetadata: stripMetadata,
        transform: transform,
        stripImage: stripImage,
      );
      // The native drag format is fixed before a server can return a JPEG/WebP.
      return imageBytesAsPng(image.bytes);
    },
  );
}

FileFormat imageDragFileFormat(String name) =>
    switch (p.extension(name).toLowerCase()) {
      '.jpg' || '.jpeg' => Formats.jpeg,
      '.webp' => Formats.webp,
      '.gif' => Formats.gif,
      '.bmp' => Formats.bmp,
      '.tiff' => Formats.tiff,
      _ => Formats.png,
    };
