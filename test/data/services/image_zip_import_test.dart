import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/platform/platform_capabilities.dart';
import 'package:lfn_launcher/data/services/image_zip_archive.dart';
import 'package:lfn_launcher/data/services/image_zip_import.dart';
import 'package:lfn_launcher/data/services/precise_ref_library_archive_service.dart';

import '../../helpers/fake_save_file_picker.dart';

void main() {
  const gallery = ImageZipImport();
  const references = ImageZipImport(
    extensions: PreciseRefLibraryArchiveService.importExtensions,
  );

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    test('$platform 选择单个数据包，取消时无结果，不预读全包', () async {
      PlatformCapabilities.debugOverride = PlatformCapabilities.forPlatform(
        platform,
      );
      addTearDown(() => PlatformCapabilities.debugOverride = null);
      final mobile = platform == TargetPlatform.android;
      final picker = _Picker();
      useFakeFilePicker(picker);
      for (final importer in [gallery, references]) {
        expect(await importer.pick('导入数据包'), isNull);
        expect(picker.type, mobile ? FileType.any : FileType.custom);
        expect(picker.extensions, mobile ? null : importer.extensions);
      }
    });
  }

  test('按文档显示名分库，支持没有本地路径的文档流，并在回调后清理', () async {
    expect(gallery.accepts('a.naipreciseref'), isFalse);
    expect(gallery.accepts('a.ZIP'), isTrue);
    expect(references.accepts('a.NAIPRECISEREF'), isTrue);
    expect(references.accepts('a.zip'), isTrue);
    expect(references.accepts('a.zip.jpg'), isFalse);
    final selected = PlatformFile(
      name: 'refs.ZIP',
      size: 0,
      readStream: Stream<List<int>>.fromIterable([
        [1, 2],
        [3],
      ]),
    );
    final copy = await references.withFile(selected, (path) async {
      expect(await File(path).readAsBytes(), [1, 2, 3]);
      return File(path);
    });
    expect(await copy.parent.exists(), isFalse);
  });

  test('拒绝超限文档；预读字节回退在导入失败时也清理', () async {
    final tooLarge = PlatformFile(
      name: 'large.zip',
      size: ImageZipArchive.maxArchiveBytes + 1,
    );
    await expectLater(
      gallery.withFile(tooLarge, (path) async => fail('unexpected import')),
      throwsFormatException,
    );
    final document = PlatformFile(
      name: 'images.zip',
      size: 2,
      bytes: Uint8List.fromList([1, 2]),
    );
    late String temporary;
    await expectLater(
      gallery.withFile<void>(document, (path) async {
        temporary = path;
        throw const FormatException('invalid ZIP');
      }),
      throwsFormatException,
    );
    expect(await File(temporary).parent.exists(), isFalse);
  });
}

class _Picker extends FilePicker {
  FileType? type;
  List<String>? extensions;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    this.type = type;
    extensions = allowedExtensions;
    expect(allowMultiple, isFalse);
    expect(withData, isFalse);
    expect(withReadStream, isTrue);
    expect(allowCompression, isFalse);
    return null;
  }
}
