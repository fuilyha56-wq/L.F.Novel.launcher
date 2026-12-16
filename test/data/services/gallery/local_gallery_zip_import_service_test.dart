import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/core/utils/zip_utils.dart';
import 'package:lfn_launcher/data/services/gallery/gallery_image_files.dart';
import 'package:lfn_launcher/data/services/gallery/local_gallery_zip_import_service.dart';
import 'package:lfn_launcher/data/services/image_zip_archive.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late Directory gallery;
  late File package;
  final image = img.Image(width: 4, height: 4);
  final png = img.encodePng(image);
  final jpg = img.encodeJpg(image);
  const service = LocalGalleryZipImportService();

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('gallery_import_test_');
    gallery = await Directory(p.join(temp.path, 'gallery')).create();
    package = File(p.join(temp.path, 'images.zip'));
  });

  tearDown(() => temp.delete(recursive: true));

  Future<int> load() =>
      service.importFromPath(package.path, rootPath: gallery.path);

  Future<void> reject(List<int> bytes) async {
    await package.writeAsBytes(bytes);
    await expectLater(load(), throwsFormatException);
    expect(await gallery.list().toList(), isEmpty);
  }

  for (final strip in [false, true]) {
    test('图库原生 ZIP 往返，可索引且同名不覆盖，去参=$strip', () async {
      final source = await File(p.join(temp.path, '参考.png')).writeAsBytes(png);
      final existing = await File(
        p.join(gallery.path, '参考.png'),
      ).writeAsBytes([1, 2, 3]);
      final result = await ZipUtils.createZipFromImagesDetailed(
        [source.path],
        package.path,
        stripMetadata: strip,
      );
      expect(result.succeeded, isTrue, reason: result.error);
      expect(await load(), 1);
      expect(await existing.readAsBytes(), [1, 2, 3]);
      final files = await const GalleryImageFiles().list(gallery);
      expect(files, hasLength(2));
      final copy = files.singleWhere((file) => file.path != existing.path);
      expect(p.basename(copy.path), '参考 (2).png');
      final bytes = await copy.readAsBytes();
      if (!strip) expect(bytes, orderedEquals(png));
      expect(img.decodePng(bytes)?.width, 4);
      expect(await gallery.list().toList(), hasLength(2));
    });
  }

  test('接受压缩图片及 .jpeg 别名', () async {
    await package.writeAsBytes(_zip({'a.png': png, 'b.JPEG': jpg}));
    expect(await load(), 2);
    expect(await File(p.join(gallery.path, 'b.JPEG')).readAsBytes(), jpg);
  });

  test('拒绝路径穿越、绝对路径、设备名、隐藏文件和非平铺包', () async {
    for (final name in [
      '../outside.png',
      r'..\outside.png',
      '/outside.png',
      'C:/outside.png',
      'folder/inner.png',
      'NUL.png',
      'copy:ads.png',
      '.hidden.png',
    ]) {
      await reject(_zip({name: png}));
    }
    expect(File(p.join(temp.path, 'outside.png')).existsSync(), isFalse);
  });

  test('拒绝错库、重复名、错误扩展名和损坏内容，已暂存的图片不提交', () async {
    await reject([1, 2, 3]);
    await reject(
      _zip({
        'manifest.json': [1],
        'images/a.png': png,
      }),
    );
    await reject(_zip({'a.png': png, 'A.PNG': png}));
    await reject(_zip({'a.png': png, 'b.jpg': png}));
    await reject(_zip({'a.png': png, 'b.png': png.sublist(0, 8)}));
    await reject(
      _zip({
        'a.png': png,
        'b.png': [1, 2, 3],
      }),
    );
  });

  test('拒绝超大声明、伪造实际解压长度、错误 CRC 与符号链接', () async {
    for (final length in [ImageZipArchive.maxImageBytes + 1, png.length - 1]) {
      final bytes = _zip({'a.png': png});
      final data = ByteData.sublistView(bytes);
      data.setUint32(22, length, Endian.little);
      data.setUint32(_central(data) + 24, length, Endian.little);
      await reject(bytes);
    }
    final corrupt = _zip({'a.png': png});
    final data = ByteData.sublistView(corrupt);
    data.setUint32(14, 0, Endian.little);
    data.setUint32(_central(data) + 16, 0, Endian.little);
    await reject(corrupt);
    final link = _zip({'a.png': png});
    final header = ByteData.sublistView(link);
    header.setUint32(_central(header) + 38, 0xa1ff0000, Endian.little);
    await reject(link);
  });
}

int _central(ByteData data) =>
    data.getUint32(data.lengthInBytes - 6, Endian.little);

Uint8List _zip(Map<String, List<int>> files) {
  final archive = Archive();
  for (final file in files.entries) {
    archive.addFile(ArchiveFile(file.key, file.value.length, file.value));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}
