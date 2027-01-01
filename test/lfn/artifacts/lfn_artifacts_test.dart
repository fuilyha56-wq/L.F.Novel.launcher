import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/lfn/lfn_original_store.dart';
import 'package:lfn_launcher/core/save_naming/image_save_naming.dart';
import 'package:lfn_launcher/core/save_naming/save_name_context.dart';
import 'package:lfn_launcher/core/services/image_save_as_service.dart';
import 'package:lfn_launcher/core/services/system_gallery_publisher.dart';
import 'package:lfn_launcher/core/utils/image_save_utils.dart';
import 'package:lfn_launcher/data/models/gallery/gallery_index_admission.dart';
import 'package:lfn_launcher/data/services/lfn/artifacts/lfn_artifacts.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_models.dart';
import 'package:lfn_launcher/presentation/screens/generation/services/generation_result_saver.dart';
import 'package:path/path.dart' as p;

import '../../helpers/fake_save_file_picker.dart';
import 'artifact_fixtures.dart';

class _Client extends Fake implements LfnClient {
  @override
  String origin = 'https://issuer.invalid';
  LfnJson verdict = {'valid': true, 'shaMatch': true};
  final sent = Completer<void>();
  Completer<void>? hold;
  Uint8List? body;
  String? mime;
  int posts = 0;

  @override
  Future<LfnJson> post(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    posts++;
    expect(path, '/api/images/verify-watermark');
    expect(query, isNull);
    body = data! as Uint8List;
    mime = headers!['content-type'];
    if (!sent.isCompleted) sent.complete();
    await hold?.future;
    return verdict;
  }
}

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  @override
  String accountId = 'local-account';
  @override
  String ownerId = 'private-identifier';
  @override
  String get origin => client.origin;
  @override
  int epoch = 9;
  @override
  bool isCurrent = true;
  @override
  void checkCurrent() {
    if (!isCurrent) throw const LfnException('session_changed');
  }
}

void main() {
  late Directory directory;
  late _Session session;
  final rejected = throwsA(isA<LfnProtectedImageException>());
  final invalid = throwsA(isA<LfnException>());

  setUp(() async {
    session = _Session();
    final root = await Directory('tool/.tmp').absolute.create(recursive: true);
    directory = await root.createTemp('lfn-original-');
  });
  tearDown(() async {
    session.isCurrent = false;
    await directory.delete(recursive: true);
  });

  test(
    'each MIME uses the very same immutable private verification body',
    () async {
      for (final (mime, original) in [
        ('image/png', signedPng('mime')),
        ('image/jpeg', jpeg()),
        ('image/webp', webp()),
      ]) {
        final expected = Uint8List.fromList(original);
        final pending = LfnArtifacts.verifyOriginal(session, original);
        original[0] = 0;
        final verified = await pending;
        expect(session.client.mime, mime);
        expect(verified, same(session.client.body));
        expect(verified, orderedEquals(expected));
        expect(() => verified[0] = 0, throwsUnsupportedError);
      }
    },
  );

  test(
    'a marker alone, valid alone and truthy non-booleans grant nothing',
    () async {
      for (final verdict in <LfnJson>[
        {},
        {'valid': true},
        {'valid': true, 'shaMatch': false},
        {'valid': false, 'shaMatch': true},
        {'valid': 'true', 'shaMatch': 1},
      ]) {
        session.client.verdict = verdict;
        final input = signedPng('bad-verdict');
        await expectLater(LfnArtifacts.verifyOriginal(session, input), invalid);
        await expectLater(LfnOriginalLease.require(input), rejected);
      }
    },
  );

  test(
    'ordinary, truncated, duplicate and over-limit originals never post',
    () async {
      for (final input in [
        ordinaryPng(),
        signedPng().sublist(0, signedPng().length - 1),
        jpeg(markers: 2),
        webp(markers: 2),
        Uint8List(LfnArtifacts.maxOriginalBytes + 1),
      ]) {
        await expectLater(LfnArtifacts.verifyOriginal(session, input), invalid);
      }
      expect(session.client.sent.isCompleted, isFalse);
    },
  );

  test(
    'account, origin, owner, epoch and logout invalidate an in-flight post',
    () async {
      for (final change in <void Function(_Session)>[
        (s) => s.accountId = 'other',
        (s) => s.client.origin = 'https://other.invalid',
        (s) => s.ownerId = 'other',
        (s) => s.epoch++,
        (s) => s.isCurrent = false,
      ]) {
        final initial = _Session();
        final reply = initial.client.hold = Completer<void>();
        final result = LfnArtifacts.verifyOriginal(initial, signedPng('race'));
        await initial.client.sent.future;
        change(initial);
        reply.complete();
        await expectLater(result, invalid);
      }
    },
  );

  test('verified gallery downloads retain a private scoped sidecar', () async {
    final bytes = await LfnArtifacts.verifyOriginal(session, signedPng('proof'));
    final lease = await LfnOriginalLease.require(bytes);
    final path = await lease.saveInGallery(bytes, directory.path);
    final raw = await File('$path.lfn.json').readAsString();
    expect(raw, isNot(contains(session.ownerId)));
    expect(raw, isNot(contains(session.accountId)));
    expect(raw, isNot(contains(session.origin)));
    final sidecar = jsonDecode(raw) as Map<String, dynamic>;
    expect(sidecar['sha256'], sha256.convert(bytes).toString());
    expect(sidecar['length'], bytes.length);
    expect(await File(path).readAsBytes(), orderedEquals(bytes));
    session.isCurrent = false;
    await expectLater(LfnOriginalLease.require(bytes), invalid);
    await expectLater(LfnOriginalLease.require(Uint8List.fromList(bytes)), rejected);
  });

  test(
    'local saves preserve original bytes and digest without a lease or upload',
    () async {
      final original = signedPng('generation');
      final bytes = Uint8List.fromList(original);
      session.isCurrent = false;
      await expectLater(LfnOriginalLease.require(bytes), rejected);
      final generated = GeneratedImage.create(
        bytes,
        width: 2,
        height: 1,
        preserveOriginalBytesOnSave: true,
      );
      final saved = await ImageSaveUtils.saveResultImage(
        rootPath: directory.path,
        imageBytes: generated.bytes,
        preserveOriginalBytes: generated.preserveOriginalBytesOnSave,
        naming: ImageSaveNaming.standard,
        context: SaveNameContext(createdAt: DateTime(2026)),
      );
      expect(saved.bytes, same(bytes));
      expect(saved.contentHash, sha256.convert(original).toString());
      expect(p.extension(saved.path), '.png');
      expect(await File(saved.path).readAsBytes(), orderedEquals(original));
      expect(await File('${saved.path}.lfn.json').exists(), isFalse);
      final chosen = p.join(directory.path, 'picked.png');
      final picker = FakeSaveFilePicker(savePath: chosen);
      useFakeFilePicker(picker);
      final single = await ImageSaveAsService.saveOne(
        ImageSaveAsSource(bytes: generated.bytes),
        dialogTitle: 'Save as',
        naming: ImageSaveNaming.standard,
      );
      expect(single, chosen);
      expect(picker.saveRequests, hasLength(1));
      expect(await File(chosen).readAsBytes(), orderedEquals(original));
      final stale = await File(
        p.join(directory.path, 'other.png'),
      ).writeAsBytes(ordinaryPng());
      final fromMemory = await ImageSaveAsService.writeToDirectory(
        ImageSaveAsSource(bytes: generated.bytes, filePath: stale.path),
        directory: directory.path,
        naming: ImageSaveNaming.standard,
      );
      expect(await File(fromMemory).readAsBytes(), orderedEquals(original));
      expect(await stale.readAsBytes(), orderedEquals(ordinaryPng()));
      final exported = await ImageSaveAsService.writeToDirectory(
        ImageSaveAsSource.deferred(
          filePath: saved.path,
          loadBytes: () async => throw StateError('must read the saved file'),
        ),
        directory: directory.path,
        naming: ImageSaveNaming.standard,
      );
      expect(await File(exported).readAsBytes(), orderedEquals(original));
      expect(await File('$exported.lfn.json').exists(), isFalse);
      expect(session.client.posts, 0);
      await expectLater(LfnOriginalLease.require(bytes), rejected);
      await expectLater(LfnOriginalLease.require(original), rejected);
    },
  );

  test(
    'saved generation paths are reused only for the verified bytes',
    () async {
      final bytes = await LfnArtifacts.verifyOriginal(
        session,
        signedPng('history'),
      );
      final original = await File(
        p.join(directory.path, 'old.png'),
      ).writeAsBytes(bytes);
      final paths = <String>[];
      final indexed = <String>[];
      final saver = GenerationResultSaver(
        resolveGalleryRootPath: () async => directory.path,
        naming: ImageSaveNaming.standard,
        systemGallery: SystemGalleryPublisher(syncEnabled: false),
        recordSavedPath: (_, path) => paths.add(path),
        addGalleryImages: (images) async {
          indexed.addAll(images);
          return GalleryIndexAdmission.added;
        },
      );
      final request = GenerationResultSaveRequest(
        imageId: 'history',
        bytes: bytes,
        preserveOriginalBytes: true,
        createdAt: DateTime(2026),
        savedPath: original.path,
      );
      expect(await saver.save(request), isA<GenerationResultAlreadySaved>());
      expect(paths, isEmpty);
      expect(indexed, isEmpty);
      final replacement = signedPng('changed');
      expect(replacement.length, bytes.length);
      await original.writeAsBytes(replacement);
      final restored = await saver.save(request);
      expect(restored, isA<GenerationResultNewlySaved>());
      final location = restored!.path;
      expect(location, isNot(original.path));
      expect(await original.readAsBytes(), orderedEquals(replacement));
      expect(await File(location).readAsBytes(), orderedEquals(bytes));
      expect(paths, [location]);
      expect(indexed, [location]);
      session.isCurrent = false;
      await expectLater(LfnOriginalLease.require(bytes), invalid);
      final offline = await saver.save(request);
      expect(offline, isA<GenerationResultNewlySaved>());
      expect(offline!.path, isNot(location));
      expect(await File(offline.path).readAsBytes(), orderedEquals(bytes));
      expect(paths, [location, offline.path]);
      expect(indexed, paths);
      expect(session.client.posts, 1);
      expect(await original.readAsBytes(), orderedEquals(replacement));
    },
  );

  test(
    'a changed buffer, incorrect extension and occupied destination do not commit',
    () async {
      final bytes = await LfnArtifacts.verifyOriginal(
        session,
        signedPng('integrity'),
      );
      final lease = await LfnOriginalLease.require(bytes);
      final damaged = Uint8List.fromList(bytes);
      damaged[damaged.length - 1] ^= 1;
      final path = p.join(directory.path, 'saved.png');
      await expectLater(
        lease.commit(damaged, path, gallery: true),
        throwsStateError,
      );
      await expectLater(lease.commit(bytes, '$path.jpg'), rejected);
      expect(await directory.list().toList(), isEmpty);
      await File(path).writeAsBytes([1, 2, 3]);
      await expectLater(
        lease.commit(bytes, path, gallery: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File(path).readAsBytes(), [1, 2, 3]);
      expect(await directory.list().toList(), hasLength(1));
    },
  );

  test(
    'guest preview is not an export, explicit download is identity-bound and single-use',
    () async {
      final data = signedPng('guest');
      final preview = await LfnArtifacts.verifyPublicOriginal(
        session.client,
        data,
      );
      await expectLater(LfnOriginalLease.require(preview), rejected);
      final download = await LfnArtifacts.verifyPublicOriginal(
        session.client,
        data,
        isCurrent: () => true,
      );
      await expectLater(
        LfnOriginalLease.require(Uint8List.fromList(download)),
        rejected,
      );
      final lease = await LfnOriginalLease.require(download);
      await expectLater(LfnOriginalLease.require(download), rejected);
      await expectLater(
        lease.saveInGallery(download, directory.path),
        rejected,
      );
      final path = p.join(directory.path, 'guest.png');
      await lease.commit(download, path);
      expect(await File(path).readAsBytes(), orderedEquals(data));
      await expectLater(lease.commit(download, '$path.png'), rejected);
    },
  );

  test('expired guest access stops the download before the picker', () async {
    var active = true;
    final bytes = await LfnArtifacts.verifyPublicOriginal(
      session.client,
      signedPng('expired'),
      isCurrent: () => active,
    );
    final picker = FakeSaveFilePicker(
      savePath: p.join(directory.path, 'expired.png'),
    );
    useFakeFilePicker(picker);
    active = false;
    await expectLater(
      ImageSaveAsService.saveGuestDownload(bytes, dialogTitle: 'Download'),
      invalid,
    );
    expect(picker.saveRequests, isEmpty);
    expect(await directory.list().toList(), isEmpty);
    expect(session.client.posts, 1);
  });

  test('a closed guest dialog cancels commit before any write', () async {
    var open = true;
    final data = await LfnArtifacts.verifyPublicOriginal(
      session.client,
      signedPng('closed'),
      isCurrent: () => open,
    );
    final lease = await LfnOriginalLease.require(data);
    open = false;
    await expectLater(
      lease.commit(data, p.join(directory.path, 'a.png')),
      invalid,
    );
    expect(await directory.list().toList(), isEmpty);
  });

  test(
    'inspectWatermark parses V2 provenance and alpha FEC fallback without granting an original lease',
    () async {
      session.client.verdict = {
        'valid': true,
        'shaMatch': true,
        'encrypted': true,
        'kind': 'gallery',
        'alphaEmbedded': true,
        'recordFound': true,
        'payload': {
          'schema': '2',
          'model': 'nai-diffusion-4-5-full',
          'metadataStripped': false,
        },
      };
      final validVerdict = await LfnArtifacts.inspectWatermark(
        session.client,
        signedPng('v2-gallery'),
      );
      expect(validVerdict.isVerifiedOriginal, isTrue);
      expect(validVerdict.encrypted, isTrue);
      expect(validVerdict.kind, LfnImageProvenance.gallery);
      expect(validVerdict.alphaEmbedded, isTrue);
      expect(validVerdict.recordFound, isTrue);
      expect(validVerdict.payload?.model, 'nai-diffusion-4-5-full');

      // Plain image without container chunk still posts to inspect alpha FEC.
      session.client.verdict = {
        'valid': false,
        'shaMatch': false,
        'error': 'missing watermark',
        'alpha': {
          'kind': 'generated',
          'pixelsMatch': true,
          'recoveredPixels': 3,
        },
      };
      final plain = ordinaryPng();
      final alphaVerdict = await LfnArtifacts.inspectWatermark(
        session.client,
        plain,
      );
      expect(alphaVerdict.isVerifiedOriginal, isFalse);
      expect(alphaVerdict.alpha?.kind, LfnImageProvenance.generated);
      expect(alphaVerdict.alpha?.pixelsMatch, isTrue);
      expect(alphaVerdict.alpha?.recoveredPixels, 3);
      await expectLater(LfnOriginalLease.require(plain), rejected);
    },
  );
}
