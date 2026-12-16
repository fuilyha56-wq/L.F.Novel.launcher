import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_item.dart';
import 'package:lfn_launcher/data/models/online_gallery/gallery_source.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/data/services/online_gallery/lfn_gallery_access.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/gallery_media_actions.dart';
import 'package:lfn_launcher/presentation/screens/online_gallery/gallery_original_reader.dart';

import '../../../helpers/grayscale_png_fixture.dart';

const _first = GalleryMedia(
  id: 'first',
  previewUrl: 'https://images.example/preview.jpg',
  displayUrl: 'https://images.example/sample.jpg',
  downloadUrl: 'https://images.example/first.png',
);
const _second = GalleryMedia(
  id: 'second',
  downloadUrl: 'https://images.example/second.png',
);
const _ai = GalleryItem(id: 1, sourceId: GallerySourceId.aiTag, cover: _first);
const _summary = GalleryItem(
  id: 31,
  sourceId: GallerySourceId.lfn,
  rating: 'general',
  cover: GalleryMedia(id: '31', mediaType: 'image'),
  rawSourceMetadata: {
    'accessScope': 'A',
    'status': 'approved',
    'approvedDetail': false,
    'hasOriginal': false,
    'publicationVersion': '3',
  },
);
final _approved = _summary.copyWith(
  cover: const GalleryMedia(
    id: '31',
    mediaType: 'image',
    metadata: {'hasOriginal': true, 'publicationVersion': '3'},
  ),
  rawSourceMetadata: {
    ..._summary.rawSourceMetadata,
    'approvedDetail': true,
    'hasOriginal': true,
  },
);

void main() {
  final unavailable = throwsA(isA<GalleryOriginalUnavailable>());
  final bytes = grayscalePng(width: 2, height: 3);

  test('公共来源仅读取所选原图，不使用 preview 或 display', () async {
    final urls = <String>[];
    final reader = _reader(
      readPublic: (url) async {
        urls.add(url);
        return bytes;
      },
    );
    for (final source in [
      GallerySourceId.danbooru,
      GallerySourceId.safebooru,
      GallerySourceId.gelbooru,
      GallerySourceId.quickTagCloud,
      GallerySourceId.aiTag,
    ]) {
      final item = _ai.copyWith(sourceId: source);
      final original = await reader.read(item);
      expect(original.bytes, same(bytes));
      expect(urls.removeLast(), _first.downloadUrl);
    }
    await reader.read(_ai, media: _second);
    expect(urls, [_second.downloadUrl]);
  });

  test('缺原图、视频、动图和不可用占位不进入下载流程', () async {
    final reader = _reader();
    for (final item in [
      const GalleryItem(id: 9, previewFileUrl: 'https://example.com/p.jpg'),
      GalleryItem.fromDanbooruJson({
        'id': 1,
        'large_file_url': 'https://example.com/sample.jpg',
      }),
      _ai.copyWith(cover: GalleryMedia.noImage),
      _ai.copyWith(cover: _first.copyWith(mediaType: 'video')),
      _ai.copyWith(cover: _first.copyWith(extension: 'gif')),
      _ai.copyWith(cover: _first.copyWith(downloadUrl: '')),
      _ai.copyWith(cover: _first.copyWith(downloadUrl: 'file:///invalid.png')),
      _ai.copyWith(
        sourceId: GallerySourceId.quickTagCloud,
        cover: const GalleryMedia(
          id: 'sample',
          metadata: {'hasOriginal': false},
          downloadUrl: 'https://example.com/sample.webp',
        ),
      ),
      _summary.copyWith(rawSourceMetadata: {'unavailable': true}),
    ]) {
      expect(GalleryMediaActions.canUseOriginal(item), isFalse);
      await expectLater(reader.read(item), unavailable);
    }
  });

  test('AI TAG 占位经详情定位焦点，丢失或错作品时不误用首图', () async {
    final pending = _ai.copyWith(
      cover: GalleryMedia.pending(_ai.sourceWorkId),
      focusedMediaId: 'second',
    );
    var detail = const GalleryDetail(item: _ai, media: [_first, _second]);
    final urls = <String>[];
    final reader = _reader(
      loadDetail: (_) async => detail,
      readPublic: (url) async {
        urls.add(url);
        return bytes;
      },
    );
    expect(GalleryMediaActions.canUseOriginal(pending), isTrue);
    expect((await reader.read(pending)).media, same(_second));
    detail = const GalleryDetail(item: _ai, media: [_first]);
    await expectLater(reader.read(pending), unavailable);
    detail = GalleryDetail(item: _ai.copyWith(id: 2), media: const [_second]);
    await expectLater(reader.read(pending), unavailable);
    expect(urls, [_second.downloadUrl]);
  });

  test('坏响应和异步返回前失效的媒体均不可入库', () async {
    final reader = _reader(readPublic: (_) async => Uint8List(0));
    await expectLater(reader.read(_ai), unavailable);
    var active = true;
    final stale = _reader(
      isCurrent: () => active,
      readPublic: (_) async {
        active = false;
        return bytes;
      },
    );
    await expectLater(stale.read(_ai), unavailable);
  });

  test('角色素材只走已校验原图，回退失败时不尝试公共图片地址', () async {
    final item = _ai.copyWith(
      sourceId: GallerySourceId.characterAssets,
      title: '角色 / 夜:色',
      fileSize: bytes.length,
      cover: _first.copyWith(
        downloadUrl:
            'https://raw.githubusercontent.com/2786886095/'
            'novelai-reference-assets/main/assets/entry.png',
        width: 2,
        height: 3,
      ),
    );
    final reader = _reader(
      readCharacterAsset: (value) async {
        expect(value, same(item));
        return bytes;
      },
    );
    expect((await reader.read(item)).bytes, same(bytes));
    final fileName = GalleryMediaActions.characterAssetFileName(item);
    expect(fileName, endsWith('.png'));
    expect(fileName, isNot(contains('/')));
    expect(fileName, isNot(contains(':')));
    final failed = _reader(
      readCharacterAsset: (_) => throw const FormatException(),
    );
    await expectLater(failed.read(item), throwsFormatException);
    await expectLater(reader.read(item.copyWith(cover: _first)), unavailable);
  });

  group('LFN 持久化授权', () {
    test('摘要先取详情，原图从授权访问服务获取而非公共缓存', () async {
      final access = _Access(bytes);
      final reader = _reader(access: access, loadDetail: _lfnDetail);
      expect(GalleryMediaActions.canUseOriginal(_summary), isTrue);
      final image = await reader.read(_summary);
      expect(image.item, same(_approved));
      expect(image.bytes, same(bytes));
      expect(access.reads, 1);
      await image.checkBeforeSave();
      access.version = '4';
      await expectLater(image.checkBeforeSave(), unavailable);
    });

    test('访客、未经许可、已失效、错版或者错媒体均不取图', () async {
      final access = _Access(bytes)..session = null;
      final reader = _reader(access: access, loadDetail: _lfnDetail);
      await expectLater(reader.read(_summary), unavailable);
      access.session = _Session();
      access.permitted = false;
      await expectLater(reader.read(_summary), unavailable);
      access.permitted = true;
      await expectLater(reader.read(_approved, media: _second), unavailable);
      final old = _summary.copyWith(
        rawSourceMetadata: {
          ..._summary.rawSourceMetadata,
          'publicationVersion': '1',
        },
      );
      await expectLater(reader.read(old), unavailable);
      access.scope = 'B';
      await expectLater(reader.read(_summary), unavailable);
      expect(access.reads, 0);
    });

    test('原图传输中切号、确认窗口期间失效均阻断入库', () async {
      final access = _Access(bytes)..changeDuringRead = true;
      final reader = _reader(access: access);
      await expectLater(reader.read(_approved), unavailable);
      access.scope = 'A';
      access.changeDuringRead = false;
      final image = await reader.read(_approved, media: _approved.cover);
      access.permitted = false;
      expect(image.isCurrent, isFalse);
      await expectLater(image.checkBeforeSave(), unavailable);
    });
  });
}

GalleryOriginalReader _reader({
  LfnGalleryAccess? access,
  Future<GalleryDetail> Function(GalleryItem)? loadDetail,
  Future<Uint8List> Function(String)? readPublic,
  Future<Uint8List> Function(GalleryItem)? readCharacterAsset,
  bool Function()? isCurrent,
}) => GalleryOriginalReader(
  access: access,
  loadDetail: loadDetail ?? (_) => fail('Unexpected detail lookup'),
  readCharacterAsset: readCharacterAsset ?? (_) => fail('Unexpected asset'),
  readPublic: readPublic ?? (_) => fail('Unexpected public cache access'),
  isCurrent: isCurrent ?? () => true,
);

Future<GalleryDetail> _lfnDetail(GalleryItem item) async {
  expect(item.stableKey, _summary.stableKey);
  return GalleryDetail(item: _approved, media: [_approved.cover]);
}

class _Session extends Fake implements LfnSession {}

class _Access extends Fake implements LfnGalleryAccess {
  _Access(this.bytes);
  final Uint8List bytes;
  bool permitted = true;
  bool changeDuringRead = false;
  String version = '3';
  int reads = 0;

  @override
  String scope = 'A';

  @override
  LfnSession? session = _Session();

  @override
  bool allows(GalleryItem item) =>
      item.rawSourceMetadata['accessScope'] == scope;

  @override
  bool canExport(GalleryItem item) =>
      permitted &&
      allows(item) &&
      item.rawSourceMetadata['hasOriginal'] == true;

  @override
  Future<LfnJson> readPublished(GalleryItem item, CancelToken token) async => {
    'rating': item.rating,
    'publicationVersion': version,
    'hasOriginal': true,
  };

  @override
  Future<Uint8List> readImage(
    GalleryItem item,
    CancelToken token, {
    required bool large,
    bool Function()? outputCurrent,
    bool guestExport = false,
  }) async {
    reads++;
    expect(large, isTrue);
    expect(guestExport, isFalse);
    expect(outputCurrent!(), isTrue);
    if (changeDuringRead) {
      scope = 'B';
      expect(outputCurrent(), isFalse);
    }
    return bytes;
  }
}
