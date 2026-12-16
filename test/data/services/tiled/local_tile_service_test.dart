import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/data/services/tiled/local_png_writer.dart';
import 'package:lfn_launcher/data/services/tiled/local_tile_service.dart';

import '../../../lfn/artifacts/artifact_fixtures.dart' as fixtures;

void main() {
  test('tile preview accepts a carrier and freezes the approved bytes', () async {
    final original = fixtures.signedPng('tile-source');
    final source = await LocalTileSource.fromBytes(original);
    original.fillRange(0, original.length, 0);
    expect(source.size, (2, 1));
    expect(source.previewBytes, orderedEquals(fixtures.signedPng('tile-source')));
    expect(() => source.previewBytes[0] = 0, throwsUnsupportedError);
  });

  test('tile preview still rejects ambiguous or unreadable inputs', () async {
    for (final (input, code) in [
      (fixtures.jpeg(markers: 2), 'tiled_protected'),
      (Uint8List.fromList([1, 2, 3]), 'tiled_source'),
    ]) {
      await expectLater(
        LocalTileSource.fromBytes(input),
        throwsA(isA<LocalTileException>().having((e) => e.code, 'code', code)),
      );
    }
  });

  test('streamed PNG carries one exact tEXt payload and the new pixels', () {
    final root = Directory('tool/.tmp')..createSync(recursive: true);
    final folder = root.createTempSync('tile-writer-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final file = File('${folder.path}/out.png');
    final payload = latin1.encode('LFN-Watermark\x00tile-proof');
    final row = Uint8List.fromList([5, 8, 12, 250, 21, 32, 45, 255]);
    for (final marked in [true, false]) {
      final writer = LocalPngWriter(
        file,
        2,
        1,
        carrier: marked ? payload : null,
      );
      try {
        writer.writeRow(row);
        writer.finish();
      } finally {
        writer.abort();
      }
      final png = file.readAsBytesSync();
      final container = LfnImageContainer.inspect(
        png,
        onCarrier: (start, end) {
          expect(start, 8 + 12 + 13 + 8);
          expect(png.sublist(start, end), orderedEquals(payload));
          expect(
            ByteData.sublistView(png).getUint32(end),
            getCrc32(Uint8List.sublistView(png, start - 4, end)),
          );
        },
      );
      expect(
        container,
        marked ? LfnImageContainer.carrier : LfnImageContainer.ordinary,
      );
      final image = img.decodePng(png)!;
      expect(image.getBytes(order: img.ChannelOrder.rgba), orderedEquals(row));
    }
  });
}
