import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show ZipDecoder;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/agent/harness/env/dart_io_execution_env.dart';
import 'package:lfn_launcher/core/krita/krita_outbound_image.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/lfn/lfn_original_store.dart';
import 'package:lfn_launcher/core/save_naming/image_save_naming.dart';
import 'package:lfn_launcher/core/services/file_export_service.dart';
import 'package:lfn_launcher/core/services/image_save_as_service.dart';
import 'package:lfn_launcher/core/services/native_share_service.dart';
import 'package:lfn_launcher/core/utils/image_save_utils.dart';
import 'package:lfn_launcher/core/utils/image_share_sanitizer.dart';
import 'package:lfn_launcher/core/utils/zip_utils.dart';
import 'package:lfn_launcher/data/services/lfn/artifacts/lfn_artifacts.dart';
import 'package:lfn_launcher/data/services/lfn/artifacts/lfn_clean_copy.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_container_codec.dart';
import 'package:lfn_launcher/presentation/agent_chat/services/image_resource_action_service.dart';
import 'package:lfn_launcher/presentation/utils/card_image_drag_factory.dart';
import 'package:lfn_launcher/presentation/utils/clipboard_image.dart';
import 'package:lfn_launcher/presentation/widgets/lfn/lfn_image_outputs.dart';
import 'package:path/path.dart' as p;

import '../../helpers/exif_orientation_fixture.dart';
import '../../helpers/riff_webp_builder.dart';
import 'artifact_fixtures.dart';

Uint8List _markedWithComment() => ImageMetadataContainerCodec.embedTextChunkOnly(
  ImageMetadataContainerCodec.embedTextChunkOnly(
    ordinaryPng(),
    'Comment',
    'private-label',
  ),
  'LFN-Watermark',
  'original-proof',
);

void _expectCarrier(Uint8List bytes, String proof) {
  expect(LfnImageContainer.inspect(bytes), LfnImageContainer.carrier);
  final text = ImageMetadataContainerCodec.extractPngTextData(bytes);
  expect(text['LFN-Watermark'], proof);
  expect(text, isNot(contains('Comment')));
}

void main() {
  final protected = throwsA(isA<LfnProtectedImageException>());
  late Directory directory;
  setUp(() async {
    final root = await Directory('tool/.tmp').absolute.create(recursive: true);
    directory = await root.createTemp('lfn-guard-');
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test(
    'recognizes all three carriers by content independent of filename',
    () async {
      for (final bytes in [ordinaryPng(), jpeg(markers: 0), webp(markers: 0)]) {
        expect(LfnImageContainer.inspect(bytes), LfnImageContainer.ordinary);
        expect(await LfnArtifacts.isProtected(bytes), isFalse);
      }
      for (final bytes in [signedPng(), jpeg(), webp()]) {
        expect(LfnImageContainer.inspect(bytes), LfnImageContainer.carrier);
        expect(await LfnArtifacts.isProtected(bytes), isTrue);
        final file = await File(
          p.join(directory.path, 'photo.bin'),
        ).writeAsBytes(bytes);
        expect(await LfnImageContainer.fileHasMarker(file), isTrue);
      }
      expect(await LfnArtifacts.isProtected(Uint8List(0)), isTrue);
    },
  );

  test(
    'duplicate, empty, misplaced and truncated carriers are never ordinary',
    () async {
      final png = signedPng();
      final trailer = Uint8List.fromList([
        ...ordinaryPng(),
        ...ascii.encode('LFN-Watermark\x00proof'),
      ]);
      for (final bytes in [
        signedPng(''),
        png.sublist(0, png.length - 2),
        jpeg(markers: 2),
        webp(markers: 2),
        trailer,
      ]) {
        expect(LfnImageContainer.inspect(bytes), LfnImageContainer.suspect);
        await expectLater(LfnCleanCopy.create(bytes), protected);
      }
      final split = await File(p.join(directory.path, 'split.bin'))
          .writeAsBytes([
            ...Uint8List(65532),
            ...ascii.encode('LFN-Watermark\x00proof'),
          ]);
      await expectLater(LfnImageContainer.guardFile(split), protected);
    },
  );

  test('original PNG passes through local save, clipboard and share', () async {
    final bytes = _markedWithComment();
    final expected = Uint8List.fromList(bytes);
    final result = await ImageSaveUtils.prepareResultBytes(
      imageBytes: bytes,
      preserveOriginalBytes: false,
    );
    expect(result.bytes, same(bytes));
    final edited = ImageMetadataContainerCodec.embedTextChunkOnly(
      bytes,
      'Comment',
      'new',
    );
    final text = ImageMetadataContainerCodec.extractPngTextData(edited);
    expect(text['Comment'], 'new');
    expect(text['LFN-Watermark'], 'original-proof');
    expect(LfnImageContainer.inspect(edited), LfnImageContainer.carrier);
    await expectLater(LfnOriginalLease.require(edited), protected);
    final clipboard = <Uint8List>[];
    await writeImageBytesToClipboardAsPng(
      bytes,
      writePng: (png) async => clipboard.add(png),
    );
    expect(clipboard.single, orderedEquals(expected));
    final share = NativeShareService.imageFile(bytes: bytes, fileName: 'x.png');
    expect(share.mimeType, 'image/png');
    expect(await share.readAsBytes(), orderedEquals(expected));
    final copy = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
      bytes,
      fileName: 'x.png',
      stripMetadata: false,
    );
    expect(copy.bytes, orderedEquals(expected));
    final file = await FileExportService.writeBytesToDirectory(
      directory: directory.path,
      bytes: bytes,
      fileName: 'x.png',
      mimeType: 'image/png',
    );
    expect(await File(file).readAsBytes(), orderedEquals(expected));
    expect(await directory.list().toList(), hasLength(1));
  });

  test('stripping and PNG transforms preserve the original carrier', () async {
    final bytes = _markedWithComment();
    final expected = Uint8List.fromList(bytes);
    expect(latin1.decode(bytes), contains('private-label'));
    final clean = await LfnCleanCopy.create(bytes);
    _expectCarrier(clean, 'original-proof');
    expect(latin1.decode(clean), isNot(contains('private-label')));
    for (final strip in [false, true]) {
      final transformed = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
        bytes,
        fileName: 'x.png',
        stripMetadata: strip,
        transform: ShareImageTransform(
          cacheKey: 'user-watermark',
          apply: (image, {required stripMetadata}) async {
            expect(stripMetadata, strip);
            if (strip) {
              _expectCarrier(image.bytes, 'original-proof');
            } else {
              expect(image.bytes, orderedEquals(expected));
            }
            return SanitizedShareImage(
              bytes: ordinaryPng(),
              fileName: image.fileName,
              mimeType: 'image/png',
            );
          },
        ),
      );
      _expectCarrier(transformed.bytes, 'original-proof');
    }
    expect(bytes, orderedEquals(expected));
  });

  test(
    'non-stripped transforms delegate final signing to signExport without touching originals',
    () async {
      final bytes = _markedWithComment();
      var signCalls = 0;
      final signed = signedPng('editor-signed');
      final untouched = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
        bytes,
        fileName: 'x.png',
        stripMetadata: false,
        signExport: (_) async {
          signCalls++;
          return signed;
        },
      );
      expect(signCalls, 0);
      expect(untouched.bytes, orderedEquals(bytes));

      final transformed = await ImageShareSanitizer.prepareForCopyOrDragInBackground(
        bytes,
        fileName: 'x.png',
        stripMetadata: false,
        transform: ShareImageTransform(
          cacheKey: 'user-watermark',
          apply: (image, {required stripMetadata}) async => SanitizedShareImage(
            bytes: ordinaryPng(),
            fileName: image.fileName,
            mimeType: 'image/png',
          ),
        ),
        signExport: (input) async {
          signCalls++;
          expect(input, orderedEquals(ordinaryPng()));
          return signed;
        },
      );
      expect(signCalls, 1);
      expect(transformed.bytes, same(signed));
    },
  );

  test(
    'agent and MCP exports preserve originals and enforce file checks',
    () async {
      final original = _markedWithComment();
      final clipboard = <Uint8List>[];
      final layers = <Uint8List>[];
      final env = DartIoExecutionEnv(workingDirectory: directory.path);
      final service = ImageResourceActionService(
        env: env,
        resolve: (_) async => ResolvedImageResourceActionSource(
          label: 'layer.png',
          bytes: original,
        ),
        prepareExport: (source) async => source,
        clipboardWriter: (bytes) async => clipboard.add(bytes),
        supportsKritaBridge: () => true,
        readKritaBridgeState: () => const ImageResourceKritaBridgeState(
          configured: true,
          connected: true,
        ),
        sendToKrita: (bytes, {required name}) {
          layers.add(bytes);
          return true;
        },
      );
      const request = {
        'resource_ref': {
          'version': 1,
          'kind': 'generatedImage',
          'source': 'generation_history',
          'resourceId': 'image',
        },
      };
      final save = {...request, 'destination_path': 'copy.png'};
      for (final result in [
        await service.save(save),
        await service.copy(request),
        await service.sendKrita(request),
      ]) {
        expect(result.details['ok'], isTrue);
      }
      final file = File(p.join(directory.path, 'copy.png'));
      expect(await file.readAsBytes(), orderedEquals(original));
      expect(clipboard.single, orderedEquals(original));
      expect(layers.single, orderedEquals(original));
      final duplicate = await service.save(save);
      expect(duplicate.details['code'], 'destination_exists');
      final mismatch = await service.save({
        ...request,
        'destination_path': 'copy.jpg',
      });
      expect(mismatch.details['code'], 'invalid_destination_extension');

      final prepared = signedPng('prepared');
      final preparedExport = ImageResourceActionService(
        env: env,
        resolve: (_) async => ResolvedImageResourceActionSource(
          label: 'a.png',
          bytes: ordinaryPng(),
        ),
        prepareExport: (_) async => ResolvedImageResourceActionSource(
          label: 'b.png',
          bytes: prepared,
          metadataStripped: true,
        ),
        clipboardWriter: (bytes) async => clipboard.add(bytes),
      );
      for (final result in [
        await preparedExport.save({...request, 'destination_path': 'b.png'}),
        await preparedExport.copy(request),
      ]) {
        expect(result.details['ok'], isTrue);
        expect(result.details['metadata_stripped'], isTrue);
      }
      final output = File(p.join(directory.path, 'b.png'));
      expect(await output.readAsBytes(), orderedEquals(prepared));
      expect(clipboard.last, orderedEquals(prepared));
      expect(await file.readAsBytes(), orderedEquals(original));
      expect(await directory.list().toList(), hasLength(2));
    },
  );

  test(
    'Krita preserves carriers and orients ordinary JPEG and WebP layers',
    () async {
      final markedWebp = riffWebp([
        ...plainWebp.skip(12),
        ...riffChunk('LFNW', ascii.encode('LFN-Watermark\x00webp-proof')),
      ]);
      for (final (bytes, proof) in [
        (signedPng(), 'fake-proof'),
        (jpeg(), 'jpeg-proof'),
        (markedWebp, 'webp-proof'),
      ]) {
        final direct = KritaOutboundImage.prepare(bytes, name: 'layer.png');
        final background = await KritaOutboundImage.prepareInBackground(
          bytes,
          name: 'layer.png',
        );
        for (final layer in [direct, background]) {
          expect(img.decodePng(layer.bytes), isNotNull);
          _expectCarrier(layer.bytes, proof);
        }
      }
      expect(
        () => KritaOutboundImage.prepare(Uint8List(3), name: 'invalid.png'),
        throwsFormatException,
      );
      for (final (source, expectedSize) in [
        (orientedCameraJpeg(orientation: 6), (4, 6)),
        (orientedCameraWebp(orientation: 8), (14, 20)),
      ]) {
        final layer = await KritaOutboundImage.prepareInBackground(
          source,
          name: 'layer.jpg',
        );
        expect(layer.name, 'layer.png');
        final decoded = img.decodePng(layer.bytes)!;
        expect((decoded.width, decoded.height), expectedSize);
        final clean = await LfnCleanCopy.create(source);
        final upright = img.decodePng(clean)!;
        expect((upright.width, upright.height), expectedSize);
        expect(latin1.decode(clean), isNot(contains('LFN Camera')));
      }
    },
  );

  test(
    'unknown input is blocked before clearing metadata or rendering watermarks',
    () async {
      final input = Uint8List.fromList([1, 2, 3]);
      final transform = ShareImageTransform(
        cacheKey: 'mark',
        apply: (_, {required stripMetadata}) async => fail('unexpected render'),
      );
      final invalid = throwsA(isA<ImageSanitizeException>());
      for (final strip in [true, false]) {
        await expectLater(
          ImageShareSanitizer.prepareForCopyOrDragInBackground(
            input,
            fileName: 'unknown.png',
            stripMetadata: strip,
            transform: transform,
          ),
          invalid,
        );
      }
      await expectLater(
        ImageShareSanitizer.sanitizeForShare(input, fileName: 'unknown.png'),
        invalid,
      );
      final file = await File(
        p.join(directory.path, 'unknown.png'),
      ).writeAsBytes(input);
      final cache = ShareImageTransferCache(
        imageBytes: ordinaryPng(),
        fileName: 'unknown.png',
        sourceFilePath: file.path,
      );
      addTearDown(cache.dispose);
      await expectLater(
        cache.prepareImage(stripMetadata: true, transform: transform),
        invalid,
      );
      final service = ShareImagePreparationService();
      addTearDown(service.dispose);
      for (final (id, bytes, path) in [
        ('unknown', input, null),
        ('unknown-file', ordinaryPng(), file.path),
      ]) {
        service.enqueue(
          imageId: id,
          imageBytes: bytes,
          fileName: 'unknown.png',
          sourceFilePath: path,
          stripMetadata: true,
          transform: transform,
        );
        expect(
          await service.waitUntilReady(
            id,
            stripMetadata: true,
            transform: transform,
          ),
          isNull,
        );
        final snapshot = service.snapshotFor(
          id,
          stripMetadata: true,
          transform: transform,
        );
        expect(snapshot.status, ShareImagePreparationStatus.failed);
        expect(snapshot.error, isA<ImageSanitizeException>());
      }
      final ready = await File(
        p.join(directory.path, 'prepared.png'),
      ).writeAsBytes(ordinaryPng());
      final drag = imageCardDragResource(
        id: 'opaque',
        fileName: 'unknown.png',
        bytes: ordinaryPng(),
        filePath: file.path,
        preparedFile: ready,
        stripMetadata: true,
        transform: transform,
      );
      expect(await drag.readyFile!(), isNull);
      await expectLater(drag.prepare!(), invalid);
    },
  );

  test(
    'a local file wins over its preview without trusting a fake sidecar',
    () async {
      final original = _markedWithComment();
      final file = await File(
        p.join(directory.path, 'original.png'),
      ).writeAsBytes(original);
      await File(
        '${file.path}.lfn.json',
      ).writeAsString('{"valid":true,"shaMatch":true}');
      final preview = ordinaryPng();
      final transfer = ShareImageTransferCache(
        imageBytes: preview,
        fileName: 'x.png',
        sourceFilePath: file.path,
      );
      addTearDown(transfer.dispose);
      final clean = await transfer.prepareImage(stripMetadata: true);
      _expectCarrier(clean.bytes, 'original-proof');
      final raw = await transfer.prepareFile(stripMetadata: false);
      expect(raw.path, file.path);
      expect(await raw.readAsBytes(), orderedEquals(original));
      final drag = imageCardDragResource(
        id: 'tile',
        fileName: 'photo.png',
        stripMetadata: false,
        bytes: preview,
        filePath: file.path,
      );
      expect((await drag.readyFile!())?.path, file.path);
      expect(await drag.prepare!(), orderedEquals(original));
      final saved = await ImageSaveAsService.writeToDirectory(
        ImageSaveAsSource(bytes: preview, filePath: file.path),
        directory: directory.path,
        naming: ImageSaveNaming.standard,
      );
      expect(p.basename(saved), 'original (1).png');
      expect(await File(saved).readAsBytes(), orderedEquals(original));
      expect(await File('$saved.lfn.json').exists(), isFalse);
      await expectLater(LfnOriginalLease.require(original), protected);
    },
  );

  test('ZIP exports keep originals or strip only the parameters', () async {
    final original = _markedWithComment();
    final file = await File(
      p.join(directory.path, 'original.png'),
    ).writeAsBytes(original);
    Uint8List unpack(Uint8List archive) {
      final entry = ZipDecoder().decodeBytes(archive).files.single;
      expect(entry.name, 'original.png');
      return Uint8List.fromList(entry.content as List<int>);
    }

    final memory = await ZipUtils.createZipBytesFromImages([file.path]);
    expect(unpack(memory!), orderedEquals(original));
    for (final strip in [false, true]) {
      final target = p.join(directory.path, 'archive-$strip.zip');
      final result = await ZipUtils.createZipFromImagesDetailed(
        [file.path],
        target,
        stripMetadata: strip,
      );
      expect(result.exportedCount, 1);
      expect(result.failures, isEmpty);
      final copy = unpack(await File(target).readAsBytes());
      if (strip) {
        _expectCarrier(copy, 'original-proof');
        expect(latin1.decode(copy), isNot(contains('private-label')));
      } else {
        expect(copy, orderedEquals(original));
      }
    }
    expect(await file.readAsBytes(), orderedEquals(original));
  });

  test(
    'cached clipboard and drag data recheck replaced source and prepared files',
    () async {
      final preview = ordinaryPng();
      final original = await File(
        p.join(directory.path, 'image.png'),
      ).writeAsBytes(preview);
      final transfer = ShareImageTransferCache(
        imageBytes: preview,
        fileName: 'image.png',
        sourceFilePath: original.path,
        prepareImage:
            (bytes, {required fileName, required stripMetadata}) async =>
                SanitizedShareImage(
                  bytes: bytes,
                  fileName: fileName,
                  mimeType: 'image/png',
                ),
        writeTempFile: (image) => File(
          p.join(directory.path, 'prepared.png'),
        ).writeAsBytes(image.bytes),
      );
      addTearDown(transfer.dispose);
      final prepared = await transfer.prepareFile(stripMetadata: true);
      expect(await prepared.readAsBytes(), orderedEquals(preview));
      final replacement = signedPng('replaced');
      await original.writeAsBytes(replacement);
      final refreshed = await transfer.prepareImage(stripMetadata: true);
      expect(refreshed.bytes, orderedEquals(replacement));
      final latest = await transfer.prepareFile(stripMetadata: true);
      expect(await latest.readAsBytes(), orderedEquals(replacement));
      await latest.writeAsBytes(signedPng('modified-by-another-process'));
      final repaired = await transfer.prepareFile(stripMetadata: true);
      expect(await repaired.readAsBytes(), orderedEquals(replacement));
      expect(await original.readAsBytes(), orderedEquals(replacement));
    },
  );

  test(
    'a superseded pending copy cannot return its stale file or unblock a new variant',
    () async {
      final old = Completer<SanitizedShareImage>();
      final started = Completer<void>();
      final replacement = signedPng('next');
      final service = ShareImagePreparationService(
        prepareImage: (bytes, {required fileName, required stripMetadata}) async {
          if (!started.isCompleted) {
            started.complete();
            return old.future;
          }
          return SanitizedShareImage(
            bytes: bytes,
            fileName: 'next.png',
            mimeType: 'image/png',
          );
        },
        writePreparedFile: (key, image) => File(
          p.join(directory.path, image.fileName),
        ).writeAsBytes(image.bytes),
      );
      addTearDown(service.dispose);
      void enqueue(Uint8List bytes) => service.enqueue(
        imageId: 'same',
        imageBytes: bytes,
        fileName: 'old.png',
        stripMetadata: true,
      );
      enqueue(ordinaryPng());
      await started.future;
      final waiter = service.waitUntilReady('same', stripMetadata: true);
      enqueue(replacement);
      final latest = service.waitUntilReady('same', stripMetadata: true);
      old.complete(
        SanitizedShareImage(
          bytes: ordinaryPng(),
          fileName: 'old.png',
          mimeType: 'image/png',
        ),
      );
      expect(await waiter, isNull);
      final prepared = await latest;
      expect(prepared!.path, p.join(directory.path, 'next.png'));
      expect(await prepared.readAsBytes(), orderedEquals(replacement));
      final snapshot = service.snapshotFor('same', stripMetadata: true);
      expect(snapshot.status, ShareImagePreparationStatus.ready);
      expect(snapshot.file?.path, prepared.path);
      expect(snapshot.error, isNull);
      expect(await File(p.join(directory.path, 'old.png')).exists(), isFalse);
      await service.clearAll();
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test(
    'clean copies remove encoded metadata, trailing data and hidden carrier bits',
    () async {
      final input = Uint8List.fromList([
        ...ImageMetadataContainerCodec.embedTextChunkOnly(
          ordinaryPng(),
          'Comment',
          'private-label',
        ),
        ...ascii.encode('private-trailer'),
      ]);
      final before = Uint8List.fromList(input);
      final output = await LfnCleanCopy.create(input);
      expect(input, orderedEquals(before));
      expect(latin1.decode(output), isNot(contains('private-')));
      expect(ImageMetadataContainerCodec.extractPngTextData(output), isEmpty);
      final decoded = img.decodePng(output)!;
      expect((decoded.width, decoded.height), (2, 1));
      expect(decoded.getBytes(order: img.ChannelOrder.rgba), [
        12,
        18,
        30,
        255,
        10,
        10,
        12,
        255,
      ]);
    },
  );

  test(
    'invalid, high-depth, animated and oversized sources fail closed',
    () async {
      final deep = ordinaryPng()..[24] = 16;
      final large = ordinaryPng();
      ByteData.sublistView(large).setUint32(16, LfnCleanCopy.maxPixels + 1);
      for (final data in [
        deep,
        large,
        webp(markers: 0, animated: true),
        Uint8List(0),
      ]) {
        await expectLater(LfnCleanCopy.create(data), throwsFormatException);
      }
    },
  );

  test('disk loader enforces the gallery file revision', () async {
    final file = await File(
      p.join(directory.path, 'data'),
    ).writeAsBytes(ordinaryPng());
    final stat = await file.stat();
    expect(
      await LfnImageOutputs.readFile(
        file.path,
        size: stat.size,
        modified: stat.modified,
      ),
      orderedEquals(ordinaryPng()),
    );
    await file.writeAsBytes([0]);
    await expectLater(
      LfnImageOutputs.readFile(
        file.path,
        size: stat.size,
        modified: stat.modified,
      ),
      throwsA(isA<FileSystemException>()),
    );
  });
}
