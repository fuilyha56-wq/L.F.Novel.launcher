import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/services/app_installation_service.dart';
import 'package:nai_launcher/core/services/update_check_service.dart';
import 'package:nai_launcher/data/datasources/remote/github_api_service.dart';
import 'package:package_info_plus/package_info_plus.dart';

const _repo = 'fuilyha56-wq/L.F.Novel.launcher';
const _base = 'https://github.com/$_repo/releases';
const _version = '4.4.2+49';
const _tag = 'v4.4.2';
const _files = [
  'LFN_Android_${_version}_arm64-v8a.apk',
  'LFN_Android_${_version}_armeabi-v7a.apk',
  'LFN_Android_${_version}_x86_64.apk',
  'LFN_macOS_${_version}_Portable.zip',
  'LFN_Windows_x64_${_version}_Portable.zip',
  'LFN_Windows_x64_${_version}_Setup.exe',
];

Map<String, dynamic> _asset(String name) => {
  'fileName': name,
  'downloadUrl': '$_base/download/$_tag/${Uri.encodeComponent(name)}',
  'sha256': 'a' * 64,
  'size': 123,
};

class _Installation extends AppInstallationService {
  _Installation(this.type);
  final AppInstallationType type;

  @override
  AppInstallationType getInstallationType() => type;
}

class _ReleaseAdapter implements HttpClientAdapter {
  _ReleaseAdapter(this.assets);
  final List<Map<String, dynamic>> assets;
  final requests = <Uri>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final uri = options.uri;
    requests.add(uri);
    if (uri.host == 'api.github.com' && uri.path == '/repos/$_repo/releases') {
      expect(options.headers['User-Agent'], 'Love-for-NAI');
      return ResponseBody.fromString(
        jsonEncode([
          {'tag_name': 'autocomplete-data-tag-catalog-test'},
          {'tag_name': 'v9.0.0', 'draft': true},
          {'tag_name': _tag},
        ]),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    if (uri.toString() == '$_base/latest/download/release_manifest.json' ||
        uri.toString() == '$_base/download/$_tag/release_manifest.json') {
      return ResponseBody.fromString(
        jsonEncode({
          'version': _version,
          'tag': _tag,
          'assets': assets,
          'releaseNotes': 'LFN release notes',
        }),
        200,
      );
    }
    throw StateError('Unexpected request: $uri');
  }

  @override
  void close({bool force = false}) {}
}

UpdateCheckService _service(
  _ReleaseAdapter adapter,
  AppInstallationType type, {
  List<String> abis = const [],
}) {
  final dio = Dio()..httpClientAdapter = adapter;
  addTearDown(() => dio.close(force: true));
  return UpdateCheckService(
    gitHubApiService: GitHubApiService(
      dio: dio,
      supportedAbisLoader: () async => abis,
    ),
    packageInfo: PackageInfo(
      appName: 'Love for NAI',
      packageName: 'nai_launcher',
      version: '4.4.1',
      buildNumber: '48',
    ),
    installationService: _Installation(type),
  );
}

void main() {
  test('stable update channel resolves all six LFN artifacts', () async {
    expect(UpdateCheckService.repository, _repo);
    const targets = [
      (AppInstallationType.androidApk, ['arm64-v8a', 'armeabi-v7a']),
      (AppInstallationType.androidApk, ['armeabi-v7a']),
      (AppInstallationType.androidApk, ['x86_64', 'arm64-v8a']),
      (AppInstallationType.macosPortable, <String>[]),
      (AppInstallationType.windowsPortable, <String>[]),
      (AppInstallationType.windowsInstaller, <String>[]),
    ];
    for (final (index, target) in targets.indexed) {
      final adapter = _ReleaseAdapter(_files.map(_asset).toList());
      final service = _service(adapter, target.$1, abis: target.$2);
      final info = await service.checkForUpdates();
      expect(info?.name, 'Love for NAI $_tag');
      expect(info?.htmlUrl, '$_base/tag/$_tag');
      expect(info?.currentVersion, '4.4.1+48');
      expect(info?.primaryAsset?.fileName, _files[index]);
      expect(info?.downloadUrl, contains('%2B49'));
      expect(info?.supportsInAppInstall, index != 3);
      expect(info?.releaseNotes, 'LFN release notes');
      expect(adapter.requests.map((uri) => uri.toString()), [
        '$_base/latest/download/release_manifest.json',
      ]);
    }
  });

  test('opt-in uses LFN release list and skips data tags and drafts', () async {
    final adapter = _ReleaseAdapter(_files.map(_asset).toList());
    final service = _service(adapter, AppInstallationType.androidApk);
    await service.setIncludePrerelease(true);
    final info = await service.checkForUpdates();
    expect(info?.primaryAsset?.abi, 'arm64-v8a');
    expect(adapter.requests.first.host, 'api.github.com');
    expect(adapter.requests.first.path, '/repos/$_repo/releases');
    expect(
      adapter.requests[1].toString(),
      '$_base/download/$_tag/release_manifest.json',
    );
  });

  test(
    'legacy package names and universal APK still work on this repo',
    () async {
      const oldNames = {
        AppInstallationType.androidApk: 'NAI_Launcher_Android_$_version.apk',
        AppInstallationType.macosPortable:
            'NAI_Launcher_macOS_${_version}_Portable.zip',
        AppInstallationType.windowsPortable:
            'NAI_Launcher_Windows_${_version}_Portable.zip',
        AppInstallationType.windowsInstaller:
            'NAI_Launcher_Windows_${_version}_Setup.exe',
      };
      for (final entry in oldNames.entries) {
        final adapter = _ReleaseAdapter(oldNames.values.map(_asset).toList());
        final info = await _service(adapter, entry.key).checkForUpdates();
        expect(info?.primaryAsset?.fileName, entry.value);
        expect(info?.primaryAsset?.abi, isNull);
      }
    },
  );

  test(
    'rejects wrong channel, extra path, type, ABI or installation mode',
    () async {
      final apk = _asset(_files.first);
      final url = apk['downloadUrl'] as String;
      final invalid = [
        {...apk, 'downloadUrl': url.replaceFirst(_repo, 'another/repo')},
        {...apk, 'downloadUrl': url.replaceFirst('/$_tag/', '/$_tag/other/')},
        {...apk, 'type': 'windows-installer'},
        {...apk, 'abi': 'x86_64'},
        {...apk, 'platform': 'windows'},
        {...apk, 'sha256': 'bad'},
      ];
      final error = throwsA(
        isA<UpdateCheckException>().having(
          (e) => e.type,
          'type',
          UpdateCheckFailureType.invalidResponse,
        ),
      );
      for (final item in invalid) {
        final service = _service(
          _ReleaseAdapter([item]),
          AppInstallationType.androidApk,
        );
        await expectLater(service.checkForUpdates(), error);
      }
      for (final type in [
        AppInstallationType.windowsPortable,
        AppInstallationType.unsupported,
      ]) {
        final service = _service(_ReleaseAdapter([_asset(_files.last)]), type);
        await expectLater(service.checkForUpdates(), error);
      }
    },
  );
}
