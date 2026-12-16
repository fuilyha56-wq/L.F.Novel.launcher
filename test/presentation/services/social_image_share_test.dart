import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/utils/share_temp_directories.dart';
import 'package:lfn_launcher/data/services/metadata/unified_metadata_parser.dart';
import 'package:lfn_launcher/presentation/services/social_image_share.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../../lfn/artifacts/artifact_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.lfn.launcher/image_share');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late PathProviderPlatform original;

  setUp(() async {
    final base = await Directory('tool/.tmp').absolute.create(recursive: true);
    root = await base.createTemp('social-test-');
    original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempProvider(root.path);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    PathProviderPlatform.instance = original;
    await root.delete(recursive: true);
  });

  test(
    'Android shares one anonymous metadata-free copy per destination',
    () async {
      final bytes = UnifiedMetadataParser.embedTextChunkOnly(
        ordinaryPng(),
        'Comment',
        'private-prompt',
      );
      expect(latin1.decode(bytes), contains('private-prompt'));
      final image = await SocialImageShare.prepare(
        bytes,
        fileName: 'sensitive-name.png',
      );
      expect(image.fileName, 'shared.png');
      expect(latin1.decode(image.bytes), isNot(contains('private-prompt')));
      final folders = <String>{};
      final destinations = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'sendImage');
        final args = (call.arguments as Map).cast<String, String>();
        expect(args.keys, unorderedEquals(['target', 'folder']));
        destinations.add(args['target']!);
        final folder = args['folder']!;
        expect(folder, matches(RegExp(r'^share_[a-zA-Z0-9_-]+$')));
        folders.add(folder);
        final file = File(
          p.join(root.path, ShareTempDirectories.social, folder, 'shared.png'),
        );
        expect(await file.readAsBytes(), orderedEquals(image.bytes));
        return null;
      });
      await SocialImageShare.sendAndroid(SocialShareTarget.x, image);
      await SocialImageShare.sendAndroid(SocialShareTarget.discord, image);
      expect(destinations, ['x', 'discord']);
      expect(folders, hasLength(2));
      final removed = await ShareTempDirectories.sweepPreviousRuns(
        DateTime.now().add(const Duration(days: 1)),
        root: root,
      );
      expect(removed, 2);
    },
  );

  test('local sharing retains the original carrier rather than a preview', () async {
    final original = signedPng();
    final direct = await SocialImageShare.prepare(original, fileName: 'other.jpg');
    expect(LfnImageContainer.inspect(direct.bytes), LfnImageContainer.carrier);
    final source = await File(p.join(root.path, 'source.png')).writeAsBytes(original);
    final fromDisk = await SocialImageShare.prepare(
      ordinaryPng(),
      fileName: 'preview.png',
      sourceFilePath: source.path,
    );
    expect(fromDisk.bytes, orderedEquals(direct.bytes));
    final output = ordinaryPng();
    var strips = 0;
    final stripped = await SocialImageShare.prepare(
      ordinaryPng(),
      fileName: 'preview.png',
      sourceFilePath: source.path,
      stripImage: (bytes) async {
        strips++;
        expect(bytes, orderedEquals(original));
        return output;
      },
    );
    expect(strips, 1);
    expect(stripped.bytes, same(output));
  });

  test('sharing keeps the displayed carrier after replacement or deletion', () async {
    final displayed = signedPng('A');
    final source = await File(
      p.join(root.path, 'source.png'),
    ).writeAsBytes(displayed);
    final local = await SocialImageShare.prepare(displayed, fileName: 'a.png');
    final output = signedPng('response');
    final uploads = <Uint8List>[];
    await source.writeAsBytes(signedPng('B'));
    for (final deleted in [false, true]) {
      if (deleted) await source.delete();
      final prepared = await SocialImageShare.prepare(
        displayed,
        fileName: 'preview.jpg',
        sourceFilePath: source.path,
      );
      expect(prepared.bytes, orderedEquals(local.bytes));
      expect(uploads, isEmpty);
      final stripped = await SocialImageShare.prepare(
        displayed,
        fileName: 'preview.jpg',
        sourceFilePath: source.path,
        stripImage: (bytes) async {
          uploads.add(bytes);
          return output;
        },
      );
      expect(uploads.single, orderedEquals(displayed));
      expect(stripped.bytes, same(output));
      expect(stripped.fileName, 'shared.png');
      uploads.clear();
    }
  });

  test('an expired share cannot hand off files or launch a browser', () async {
    final image = await SocialImageShare.prepare(
      ordinaryPng(),
      fileName: 'image.png',
      stripImage: (bytes) async => bytes,
    );
    var current = true;
    final opened = await SocialImageShare.copyAndOpen(
      SocialShareTarget.x,
      image,
      copy: (_) async => current = false,
      open: (_) async => fail('stale action opened a browser'),
      isCurrent: () => current,
    );
    expect(opened, isFalse);
    await SocialImageShare.sendAndroid(
      SocialShareTarget.discord,
      image,
      isCurrent: () => current,
    );
    expect(await root.list().toList(), isEmpty);
  });

  test(
    'desktop opens a blank composer only after copying and handles browser failure',
    () async {
      final image = await SocialImageShare.prepare(
        ordinaryPng(),
        fileName: 'private-name.png',
      );
      Uint8List? copied;
      Uri? destination;
      final opened = await SocialImageShare.copyAndOpen(
        SocialShareTarget.x,
        image,
        copy: (bytes) async {
          copied = bytes;
        },
        open: (uri) async {
          expect(copied, orderedEquals(image.bytes));
          destination = uri;
          return true;
        },
      );
      expect(opened, isTrue);
      expect(destination.toString(), 'https://x.com/intent/post');
      expect(
        await SocialImageShare.copyAndOpen(
          SocialShareTarget.discord,
          image,
          copy: (_) async {},
          open: (uri) async {
            expect(uri.toString(), 'https://discord.com/channels/@me');
            throw PlatformException(code: 'browser_unavailable');
          },
        ),
        isFalse,
      );
      await expectLater(
        SocialImageShare.copyAndOpen(
          SocialShareTarget.x,
          image,
          copy: (_) async => throw StateError('clipboard unavailable'),
          open: (_) async => fail('should not open after copy failure'),
        ),
        throwsStateError,
      );
    },
  );
}

class _TempProvider extends PathProviderPlatform {
  _TempProvider(this.path);
  final String path;

  @override
  Future<String?> getTemporaryPath() async => path;
}
