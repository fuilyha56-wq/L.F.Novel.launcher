import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/utils/image_share_sanitizer.dart';
import 'package:lfn_launcher/presentation/utils/card_image_drag_factory.dart';
import 'package:lfn_launcher/presentation/widgets/common/card_drag_resource.dart';
import 'package:path/path.dart' as p;

import '../../lfn/artifacts/artifact_fixtures.dart' show jpeg, ordinaryPng, signedPng;

void main() {
  late Directory root;
  late File source;
  late File prepared;
  final watermark = ShareImageTransform(
    cacheKey: 'mark',
    apply: (image, {required stripMetadata}) async => image,
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('card_image_drag_test_');
    source = await File(p.join(root.path, 'a.png')).writeAsBytes([1]);
    prepared = await File(p.join(root.path, 'b.png')).writeAsBytes([2]);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<File?> readyFile({
    String? filePath,
    File? preparedFile,
    String fileName = 'a.png',
    bool stripMetadata = false,
    ShareImageTransform? transform,
  }) => imageCardDragResource(
    id: 'a',
    fileName: fileName,
    filePath: filePath,
    preparedFile: preparedFile,
    bytes: Uint8List.fromList([1]),
    stripMetadata: stripMetadata,
    transform: transform,
  ).readyFile!();

  test('an untouched source file is handed out as is', () async {
    expect((await readyFile(filePath: source.path))?.path, source.path);
  });

  test('processing settings force a freshly exported file', () async {
    expect(await readyFile(filePath: source.path, stripMetadata: true), isNull);
    expect(
      await readyFile(filePath: source.path, transform: watermark),
      isNull,
    );
    expect(await readyFile(filePath: source.path, fileName: 'a.avif'), isNull);
  });

  test('a missing source falls back to exporting', () async {
    await source.delete();
    expect(await readyFile(filePath: source.path), isNull);
    expect(await readyFile(), isNull);
  });

  test('a preheated file cannot satisfy a strip request', () async {
    expect(
      await readyFile(
        filePath: source.path,
        preparedFile: prepared,
        stripMetadata: true,
      ),
      isNull,
    );
    await prepared.delete();
    expect(
      await readyFile(
        filePath: source.path,
        preparedFile: prepared,
        stripMetadata: true,
      ),
      isNull,
    );
  });

  test('raw carrier passes through without invoking the strip callback', () async {
    final png = img.encodePng(
      img.Image(width: 2, height: 2)..textData = {'LFN-Watermark': 'proof'},
    );
    expect(LfnImageContainer.inspect(png), LfnImageContainer.carrier);
    final resource = imageCardDragResource(
      id: 'raw',
      fileName: 'raw.png',
      stripMetadata: false,
      bytes: png,
    ).forExport((_) async => fail('unexpected strip request'));
    expect(await resource.prepare!(), same(png));
  });

  test('a marked drag ignores replaced, deleted and preheated files', () async {
    final displayed = signedPng('A');
    final replacement = signedPng('B');
    final output = signedPng('response');
    final uploads = <Uint8List>[];
    await source.writeAsBytes(displayed);
    await prepared.writeAsBytes(replacement);
    ImageDragResource drag({bool strip = false, bool withPath = true}) =>
        imageCardDragResource(
          id: 'displayed',
          fileName: 'a.png',
          stripMetadata: strip,
          bytes: displayed,
          filePath: withPath ? source.path : null,
          preparedFile: prepared,
          loadBytes: () async => fail('unexpected reload'),
        );

    final raw = drag();
    final warmed = drag(withPath: false);
    final clean = drag(strip: true);
    await source.writeAsBytes(replacement);
    for (final resource in [raw, warmed, clean]) {
      expect(await resource.readyFile!(), isNull);
    }
    expect(await raw.prepare!(), orderedEquals(displayed));
    expect(await warmed.prepare!(), orderedEquals(displayed));
    final export = clean.forExport((bytes) async {
      uploads.add(bytes);
      return output;
    });
    expect(uploads, isEmpty);
    final batch = CardDragPreparation([export]);
    final reads = await Future.wait([batch.bytesAt(0), batch.bytesAt(0)]);
    expect(uploads.single, orderedEquals(displayed));
    expect(reads, everyElement(orderedEquals(output)));

    await source.delete();
    expect(await raw.readyFile!(), isNull);
    expect(await raw.prepare!(), orderedEquals(displayed));
    expect(await CardDragPreparation([export]).bytesAt(0), orderedEquals(output));
    expect(uploads, hasLength(2));
    expect(uploads.last, orderedEquals(displayed));
  });

  test('raw marked JPEG uses its bytes, not the suggested PNG name', () async {
    final displayed = jpeg();
    await source.writeAsBytes(signedPng('B'));
    final drag = imageCardDragResource(
      id: 'jpeg',
      fileName: 'history.png',
      stripMetadata: false,
      bytes: displayed,
      filePath: source.path,
    ).forExport((_) async => fail('unexpected strip request'));
    expect(await drag.readyFile!(), isNull);
    expect(drag.fileName, 'history.jpg');
    expect(drag.format, imageDragFileFormat('history.jpg'));
    expect(await drag.prepare!(), same(displayed));
  });

  test('an ordinary preview drags the disk original, including for strip', () async {
    final original = signedPng('disk');
    await source.writeAsBytes(original);
    ImageDragResource drag(bool strip) => imageCardDragResource(
      id: 'preview',
      fileName: 'a.png',
      stripMetadata: strip,
      bytes: ordinaryPng(),
      filePath: source.path,
    );
    final raw = drag(false);
    expect((await raw.readyFile!())?.path, source.path);
    expect(await raw.prepare!(), orderedEquals(original));
    final uploads = <Uint8List>[];
    final clean = drag(true).forExport((bytes) async {
      uploads.add(bytes);
      return ordinaryPng();
    });
    expect(uploads, isEmpty);
    expect(await clean.prepare!(), orderedEquals(ordinaryPng()));
    expect(uploads.single, orderedEquals(original));
  });

  test('one gesture strips the transformed disk original exactly once', () async {
    final original = img.encodePng(img.Image(width: 3, height: 3));
    final transformed = img.encodePng(img.Image(width: 4, height: 4));
    final output = img.encodePng(img.Image(width: 5, height: 5));
    await source.writeAsBytes(original);
    final calls = <String>[];
    final resource = imageCardDragResource(
      id: 'image',
      fileName: 'image.png',
      bytes: Uint8List(1),
      filePath: source.path,
      preparedFile: prepared,
      stripMetadata: true,
      transform: ShareImageTransform(
        cacheKey: 'test',
        apply: (image, {required stripMetadata}) async {
          calls.add('transform');
          expect(image.bytes, orderedEquals(original));
          expect(stripMetadata, isTrue);
          return SanitizedShareImage(
            bytes: transformed,
            fileName: image.fileName,
            mimeType: image.mimeType,
          );
        },
      ),
    );
    expect(await resource.readyFile!(), isNull);
    final export = resource.forExport((bytes) async {
      calls.add('strip');
      expect(bytes, orderedEquals(transformed));
      return output;
    });
    expect(calls, isEmpty);
    final batch = CardDragPreparation([export]);
    final reads = await Future.wait([batch.bytesAt(0), batch.bytesAt(0)]);
    expect(calls, ['transform', 'strip']);
    expect(reads, everyElement(orderedEquals(output)));
  });

  test('a failed strip cannot fall back to a local or preheated file', () async {
    final resource = imageCardDragResource(
      id: 'image',
      fileName: 'image.png',
      stripMetadata: true,
      preparedFile: prepared,
      bytes: img.encodePng(img.Image(width: 2, height: 2)),
    ).forExport((_) async => throw StateError('stale'));
    expect(resource.readyFile, isNull);
    await expectLater(resource.prepare!(), throwsStateError);
  });

  test('card drag payloads are recognized by their marker only', () {
    final payload = imageCardDragResource(
      id: 'a',
      fileName: 'a.png',
      stripMetadata: false,
      localData: {'source': 'gallery_internal', 'path': source.path},
    ).payload;
    expect(CardDragResource.isPayload(payload), isTrue);
    expect(CardDragResource.isPayload({'source': 'gallery_internal'}), isFalse);
    expect(CardDragResource.isPayload(null), isFalse);
  });
}
