import 'dart:convert';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:nai_launcher/data/services/metadata/image_metadata_container_codec.dart';

Uint8List ordinaryPng() {
  final image = img.Image(width: 2, height: 1, numChannels: 4)
    ..setPixelRgba(0, 0, 13, 18, 31, 254)
    ..setPixelRgba(1, 0, 10, 11, 12, 255);
  return img.encodePng(image);
}

Uint8List signedPng([String data = 'fake-proof']) =>
    ImageMetadataContainerCodec.embedTextChunkOnly(
      ordinaryPng(),
      'LFN-Watermark',
      data,
    );

Uint8List jpeg({int markers = 1}) {
  final raw = img.encodeJpg(img.Image(width: 2, height: 1));
  final payload = ascii.encode('LFN-Watermark\x00jpeg-proof');
  return Uint8List.fromList([
    ...raw.take(2),
    for (var i = 0; i < markers; i++) ...[
      0xff,
      0xef,
      0,
      payload.length + 2,
      ...payload,
    ],
    ...raw.skip(2),
  ]);
}

// Structural RIFF fixture only; the verifier never decodes the pixel stream.
Uint8List webp({int markers = 1, bool animated = false}) {
  List<int> chunk(String type, List<int> body) => [
    ...ascii.encode(type),
    body.length,
    0,
    0,
    0,
    ...body,
    if (body.length.isOdd) 0,
  ];
  final payload = ascii.encode('LFN-Watermark\x00webp-proof');
  final riff = [
    ...ascii.encode('WEBP'),
    if (animated) ...chunk('ANIM', [0, 0, 0, 0, 0, 0]),
    ...chunk('VP8L', [47, 0, 0, 0, 0]),
    for (var i = 0; i < markers; i++) ...chunk('LFNW', payload),
  ];
  return Uint8List.fromList([
    ...ascii.encode('RIFF'),
    riff.length,
    0,
    0,
    0,
    ...riff,
  ]);
}
