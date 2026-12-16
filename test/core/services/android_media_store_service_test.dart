import 'dart:io';

import 'package:lfn_launcher/core/platform/platform_capabilities.dart';
import 'package:lfn_launcher/core/services/android_media_store_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../../lfn/artifacts/artifact_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.lfn.launcher/media_store');
  late Directory tempDir;

  setUp(() async {
    PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
      TargetPlatform.android,
    );
    tempDir = await Directory.systemTemp.createTemp('media_store_test_');
  });

  tearDown(() async {
    PlatformCapabilities.debugOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await tempDir.delete(recursive: true);
  });

  test('保存现有图片时传递真实路径、文件名和 MIME 到 Android MediaStore', () async {
    final source = File('${tempDir.path}/source.webp');
    await source.writeAsBytes(const [1, 2, 3, 4]);
    MethodCall? receivedCall;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          receivedCall = call;
          return 'content://media/external/images/media/42';
        });

    final uri = await AndroidMediaStoreService.saveImageFromPath(
      sourcePath: source.path,
      fileName: 'gallery image.webp',
    );

    expect(uri, 'content://media/external/images/media/42');
    expect(receivedCall?.method, 'saveImageFromPath');
    expect(receivedCall?.arguments, {
      'sourcePath': source.path,
      'fileName': 'gallery image.webp',
      'mimeType': 'image/webp',
    });
  });

  test('本地带标记的原件原字节交给相册并清理中转文件', () async {
    final originalProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
    addTearDown(() => PathProviderPlatform.instance = originalProvider);
    final bytes = webp();
    late String temporaryPath;
    late Uint8List transferred;
    late Map<Object?, Object?> arguments;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          arguments = call.arguments as Map<Object?, Object?>;
          temporaryPath = arguments['sourcePath']! as String;
          transferred = await File(temporaryPath).readAsBytes();
          return 'content://media/external/images/media/77';
        });

    final uri = await AndroidMediaStoreService.saveImage(
      bytes: bytes,
      fileName: 'original.webp',
    );

    expect(uri, 'content://media/external/images/media/77');
    expect(arguments['fileName'], 'original.webp');
    expect(arguments['mimeType'], 'image/webp');
    expect(transferred, orderedEquals(bytes));
    expect(await File(temporaryPath).exists(), isFalse);
  });

  test('不存在的源文件不会调用 Android MediaStore', () async {
    var called = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          called = true;
          return null;
        });

    await expectLater(
      AndroidMediaStoreService.saveImageFromPath(
        sourcePath: '${tempDir.path}/missing.png',
        fileName: 'missing.png',
      ),
      throwsArgumentError,
    );
    expect(called, isFalse);
  });
}

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.path);

  final String path;

  @override
  Future<String?> getTemporaryPath() async => path;
}
