import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/krita/krita_outbound_image.dart';
import 'package:lfn_launcher/core/utils/isolate_pool.dart';

import '../../helpers/shared_compute_gate.dart';
import '../../lfn/artifacts/artifact_fixtures.dart' as fixtures;

void main() {
  group('KritaOutboundImage', () {
    test('keeps png bytes and normalizes extension', () {
      final png = _png();

      final prepared = KritaOutboundImage.prepare(
        png,
        name: 'sample.jpeg',
      );

      expect(prepared.bytes, png);
      expect(prepared.name, 'sample.png');
    });

    test('marked PNG keeps its exact bytes on both paths', () async {
      final png = fixtures.signedPng('original');
      final before = Uint8List.fromList(png);
      final direct = KritaOutboundImage.prepare(png, name: 'layer.jpg');
      final background = await KritaOutboundImage.prepareInBackground(
        png,
        name: 'layer.jpg',
      );
      for (final layer in [direct, background]) {
        expect(layer.name, 'layer.png');
        expect(layer.bytes, same(png));
        expect(layer.bytes, orderedEquals(before));
      }
    });

    test('converts decodable non-png images to png', () {
      final jpeg = Uint8List.fromList(img.encodeJpg(_image()));

      final prepared = KritaOutboundImage.prepare(
        jpeg,
        name: 'photo.jpg',
      );

      expect(prepared.name, 'photo.png');
      expect(_hasPngSignature(prepared.bytes), isTrue);
      expect(img.decodePng(prepared.bytes), isNotNull);
    });

    test('rejects undecodable bytes', () {
      expect(
        () => KritaOutboundImage.prepare(
          Uint8List.fromList([1, 2, 3]),
          name: 'broken.bin',
        ),
        throwsFormatException,
      );
    });
  });

  group('KritaOutboundImage.prepareInBackground', () {
    test('passes png through without waiting for the compute gate', () async {
      final gate = ComputeGate.forTesting(maxConcurrentTasks: 1);
      final png = _png();

      final prepared = await expectRunsWithoutComputeGate(
        gate,
        () => KritaOutboundImage.prepareInBackground(
          png,
          name: 'sample.jpeg',
          gate: gate,
        ),
      );

      expect(prepared.bytes, same(png));
      expect(prepared.name, 'sample.png');
    });

    test('converts non-png bytes exactly like prepare', () async {
      final jpeg = Uint8List.fromList(img.encodeJpg(_image()));
      final expected = KritaOutboundImage.prepare(jpeg, name: 'photo.jpg');

      final prepared = await KritaOutboundImage.prepareInBackground(
        jpeg,
        name: 'photo.jpg',
      );

      expect(prepared.bytes, orderedEquals(expected.bytes));
      expect(prepared.name, expected.name);
    });

    test('keeps the format error for undecodable bytes', () async {
      await expectLater(
        KritaOutboundImage.prepareInBackground(
          Uint8List.fromList([1, 2, 3]),
          name: 'broken.bin',
        ),
        throwsFormatException,
      );
    });
  });
}

img.Image _image() {
  final image = img.Image(width: 4, height: 4);
  img.fill(image, color: img.ColorRgb8(70, 45, 55));
  return image;
}

Uint8List _png() => Uint8List.fromList(img.encodePng(_image()));

bool _hasPngSignature(Uint8List bytes) {
  const signature = [137, 80, 78, 71, 13, 10, 26, 10];
  if (bytes.length < signature.length) {
    return false;
  }
  for (var i = 0; i < signature.length; i += 1) {
    if (bytes[i] != signature[i]) {
      return false;
    }
  }
  return true;
}
