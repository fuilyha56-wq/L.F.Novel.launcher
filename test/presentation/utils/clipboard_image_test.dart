import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/presentation/utils/clipboard_image.dart';
import 'package:super_clipboard/super_clipboard.dart';

void main() {
  group('writeImageBytesToClipboardAsPng', () {
    const proof = 'synthetic-proof';
    final marked = img.Image(width: 3, height: 2)
      ..textData = {'LFN-Watermark': proof};
    final png = img.encodePng(marked);
    final jpeg = img.encodeJpg(img.Image(width: 3, height: 2));
    final payload = ascii.encode('LFN-Watermark\x00$proof');
    final signedJpeg = Uint8List.fromList([
      ...jpeg.take(2),
      0xff, 0xef, 0, payload.length + 2,
      ...payload,
      ...jpeg.skip(2),
    ]);

    test('passes an existing PNG carrier to the writer unchanged', () async {
      Uint8List? written;
      await writeImageBytesToClipboardAsPng(
        png,
        writePng: (value) async => written = value,
      );
      expect(LfnImageContainer.inspect(png), LfnImageContainer.carrier);
      expect(written, same(png));
    });

    test('retains the JPEG carrier when PNG is required', () async {
      Uint8List? written;
      await writeImageBytesToClipboardAsPng(
        signedJpeg,
        writePng: (value) async => written = value,
      );
      expect(LfnImageContainer.inspect(written!), LfnImageContainer.carrier);
      expect(img.decodePng(written!)!.textData?['LFN-Watermark'], proof);
    });

    test('a session change during conversion suppresses the write', () async {
      var current = true;
      var writes = 0;
      final pending = writeImageBytesToClipboardAsPng(
        signedJpeg,
        isCurrent: () => current,
        writePng: (_) async => writes++,
      );
      current = false;
      await pending;
      expect(writes, 0);
    });
  });

  group('clipboardDefersToText', () {
    test('text priority yields to text copied together with an image', () {
      final officeRange = _Reader([Formats.plainText, Formats.png]);

      expect(
        clipboardDefersToText(officeRange, ClipboardContentPriority.text),
        isTrue,
      );
      expect(
        clipboardDefersToText(officeRange, ClipboardContentPriority.image),
        isFalse,
      );
    });

    test('a copied file wins over the file name text beside it', () {
      final finderCopy = _Reader([Formats.plainText, Formats.fileUri]);

      expect(
        clipboardDefersToText(finderCopy, ClipboardContentPriority.text),
        isFalse,
      );
    });

    test('an image without text is never handed to text paste', () {
      final screenshot = _Reader([Formats.png]);

      expect(
        clipboardDefersToText(screenshot, ClipboardContentPriority.text),
        isFalse,
      );
    });
  });
}

class _Reader extends Fake implements DataReader {
  _Reader(this.formats);

  final List<DataFormat> formats;

  @override
  bool canProvide(DataFormat format) => formats.contains(format);
}
