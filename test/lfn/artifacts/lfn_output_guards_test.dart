import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nai_launcher/core/agent/harness/env/dart_io_execution_env.dart';
import 'package:nai_launcher/core/krita/krita_outbound_image.dart';
import 'package:nai_launcher/core/lfn/lfn_image_container.dart';
import 'package:nai_launcher/core/save_naming/image_save_naming.dart';
import 'package:nai_launcher/core/services/file_export_service.dart';
import 'package:nai_launcher/core/services/image_save_as_service.dart';
import 'package:nai_launcher/core/services/native_share_service.dart';
import 'package:nai_launcher/core/utils/image_save_utils.dart';
import 'package:nai_launcher/core/utils/image_share_sanitizer.dart';
import 'package:nai_launcher/core/utils/zip_utils.dart';
import 'package:nai_launcher/data/services/lfn/artifacts/lfn_artifacts.dart';
import 'package:nai_launcher/data/services/lfn/artifacts/lfn_clean_copy.dart';
import 'package:nai_launcher/data/services/metadata/image_metadata_container_codec.dart';
import 'package:nai_launcher/presentation/agent_chat/services/image_resource_action_service.dart';
import 'package:nai_launcher/presentation/utils/card_image_drag_factory.dart';
import 'package:nai_launcher/presentation/utils/clipboard_image.dart';
import 'package:nai_launcher/presentation/widgets/lfn/lfn_image_outputs.dart';
import 'package:path/path.dart' as p;

import '../../helpers/exif_orientation_fixture.dart';
import 'artifact_fixtures.dart';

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

  test(
    'original-only policy blocks clipboard, sharing, rewrite and transformation',
    () async {
      final bytes = signedPng('private');
      final result = await ImageSaveUtils.prepareResultBytes(
        imageBytes: bytes,
        preserveOriginalBytes: false,
      );
      expect(result.bytes, same(bytes));
      expect(
        () => ImageMetadataContainerCodec.embedTextChunkOnly(
          bytes,
          'Comment',
          'new',
        ),
        protected,
      );
      await expectLater(LfnCleanCopy.create(bytes), protected);
      await expectLater(writeImageBytesToClipboardAsPng(bytes), protected);
      await expectLater(
        NativeShareService.shareImage(bytes: bytes, fileName: 'x.png'),
        protected,
      );
      for (final strip in [false, true]) {
        await expectLater(
          ImageShareSanitizer.prepareForCopyOrDragInBackground(
            bytes,
            fileName: 'x.png',
            stripMetadata: strip,
            transform: ShareImageTransform(
              cacheKey: 'user-watermark',
              apply: (_, {required stripMetadata}) async =>
                  fail('unexpected transform'),
            ),
          ),
          protected,
        );
      }
      await expectLater(
        FileExportService.writeBytesToDirectory(
          directory: directory.path,
          bytes: bytes,
          fileName: 'x.png',
          mimeType: 'image/png',
        ),
        protected,
      );
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test(
    'agent and MCP exports reject marked bytes before invoking external sinks',
    () async {
      final service = ImageResourceActionService(
        env: DartIoExecutionEnv(workingDirectory: directory.path),
        resolve: (_) async => ResolvedImageResourceActionSource(
          label: 'layer.png',
          bytes: signedPng(),
        ),
        prepareExport: (_) async => fail('unexpected sanitization'),
        clipboardWriter: (_) async => fail('unexpected clipboard write'),
        supportsKritaBridge: () => true,
        readKritaBridgeState: () => const ImageResourceKritaBridgeState(
          configured: true,
          connected: true,
        ),
        sendToKrita: (_, {required name}) => fail('unexpected layer'),
      );
      const request = {
        'resource_ref': {
          'version': 1,
          'kind': 'generatedImage',
          'source': 'generation_history',
          'resourceId': 'image',
        },
      };
      for (final result in [
        await service.save({...request, 'destination_path': 'copy.png'}),
        await service.copy(request),
        await service.sendKrita(request),
      ]) {
        expect(result.details['code'], 'lfn_protected_image');
      }
      final staleExport = ImageResourceActionService(
        env: DartIoExecutionEnv(workingDirectory: directory.path),
        resolve: (_) async => ResolvedImageResourceActionSource(
          label: 'a.png',
          bytes: ordinaryPng(),
        ),
        prepareExport: (_) async => ResolvedImageResourceActionSource(
          label: 'b.png',
          bytes: signedPng(),
        ),
        clipboardWriter: (_) async => fail('unexpected clipboard write'),
      );
      for (final result in [
        await staleExport.save({...request, 'destination_path': 'copy.png'}),
        await staleExport.copy(request),
      ]) {
        expect(result.details['code'], 'lfn_protected_image');
      }
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test(
    'Krita rejects marked originals, but ordinary JPEG and WebP are still upright PNGs',
    () async {
      for (final bytes in [signedPng(), jpeg(), webp()]) {
        expect(
          () => KritaOutboundImage.prepare(bytes, name: 'layer.png'),
          protected,
        );
        await expectLater(
          KritaOutboundImage.prepareInBackground(bytes, name: 'layer.png'),
          protected,
        );
      }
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
        expect(latin1.decode(clean), isNot(contains('Aaalice Camera')));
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
      for (final strip in [true, false]) {
        await expectLater(
          ImageShareSanitizer.prepareForCopyOrDragInBackground(
            input,
            fileName: 'unknown.png',
            stripMetadata: strip,
            transform: transform,
          ),
          protected,
        );
      }
      final file = await File(
        p.join(directory.path, 'unknown.png'),
      ).writeAsBytes(input);
      final cache = ShareImageTransferCache(
        imageBytes: ordinaryPng(),
        fileName: 'unknown.png',
        sourceFilePath: file.path,
      );
      await expectLater(
        cache.prepareImage(stripMetadata: true, transform: transform),
        protected,
      );
      await cache.dispose();
      final service = ShareImagePreparationService();
      service.enqueue(
        imageId: 'unknown',
        imageBytes: input,
        fileName: 'unknown.png',
        stripMetadata: true,
        transform: transform,
      );
      expect(
        service
            .snapshotFor('unknown', stripMetadata: true, transform: transform)
            .error,
        isA<LfnProtectedImageException>(),
      );
      service.enqueue(
        imageId: 'unknown-file',
        imageBytes: ordinaryPng(),
        fileName: 'unknown.png',
        sourceFilePath: file.path,
        stripMetadata: true,
        transform: transform,
      );
      expect(
        await service.waitUntilReady(
          'unknown-file',
          stripMetadata: true,
          transform: transform,
        ),
        isNull,
      );
      expect(
        service
            .snapshotFor(
              'unknown-file',
              stripMetadata: true,
              transform: transform,
            )
            .error,
        isA<LfnProtectedImageException>(),
      );
      service.dispose();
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
      await expectLater(drag.readyFile!(), protected);
      await expectLater(drag.prepare!(), protected);
    },
  );

  test(
    'unsigned thumbnail and fake sidecar grant no access to the original',
    () async {
      final file = await File(
        p.join(directory.path, 'original.png'),
      ).writeAsBytes(signedPng());
      await File(
        '${file.path}.lfn.json',
      ).writeAsString('{"valid":true,"shaMatch":true}');
      final preview = ordinaryPng();
      final transfer = ShareImageTransferCache(
        imageBytes: preview,
        fileName: 'x.png',
        sourceFilePath: file.path,
      );
      await expectLater(transfer.prepareImage(stripMetadata: true), protected);
      await expectLater(transfer.prepareFile(stripMetadata: false), protected);
      final drag = imageCardDragResource(
        id: 'tile',
        fileName: 'photo.png',
        stripMetadata: false,
        bytes: preview,
        filePath: file.path,
      );
      await expectLater(drag.readyFile!(), protected);
      await expectLater(drag.prepare!(), protected);
      await expectLater(
        ImageSaveAsService.writeToDirectory(
          ImageSaveAsSource(bytes: preview, filePath: file.path),
          directory: directory.path,
          naming: ImageSaveNaming.standard,
        ),
        protected,
      );
      expect(await ZipUtils.createZipBytesFromImages([file.path]), isNull);
      for (final strip in [false, true]) {
        final target = p.join(directory.path, 'archive.zip');
        final result = await ZipUtils.createZipFromImagesDetailed(
          [file.path],
          target,
          stripMetadata: strip,
        );
        expect(result.exportedCount, 0);
        expect(result.failures, hasLength(1));
        expect(await File(target).exists(), isFalse);
      }
      await transfer.dispose();
    },
  );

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
      await original.writeAsBytes(signedPng('replaced'));
      await expectLater(transfer.prepareImage(stripMetadata: true), protected);
      await expectLater(transfer.prepareFile(stripMetadata: true), protected);
      await original.writeAsBytes(preview);
      await prepared.writeAsBytes(signedPng('modified'));
      await expectLater(transfer.prepareFile(stripMetadata: true), protected);
    },
  );

  test(
    'a superseded pending copy cannot return its stale file or unblock a new variant',
    () async {
      final old = Completer<SanitizedShareImage>();
      final ready = Completer<void>();
      final service = ShareImagePreparationService(
        prepareImage: (bytes, {required fileName, required stripMetadata}) =>
            old.future,
        writePreparedFile: (key, image) async {
          final file = await File(
            p.join(directory.path, 'old.png'),
          ).writeAsBytes(image.bytes);
          ready.complete();
          return file;
        },
      );
      void enqueue(Uint8List bytes) => service.enqueue(
        imageId: 'same',
        imageBytes: bytes,
        fileName: 'old.png',
        stripMetadata: true,
      );
      enqueue(ordinaryPng());
      final waiter = service.waitUntilReady('same', stripMetadata: true);
      enqueue(signedPng());
      expect(await waiter, isNull);
      final finished = Completer<void>();
      service.addListener(() {
        if (ready.isCompleted && !finished.isCompleted) finished.complete();
      });
      old.complete(
        SanitizedShareImage(
          bytes: ordinaryPng(),
          fileName: 'old.png',
          mimeType: 'image/png',
        ),
      );
      await finished.future;
      expect(service.readyFileFor('same', stripMetadata: true), isNull);
      expect(
        service.snapshotFor('same', stripMetadata: true).error,
        isA<LfnProtectedImageException>(),
      );
      expect(await directory.list().toList(), isEmpty);
      service.dispose();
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
