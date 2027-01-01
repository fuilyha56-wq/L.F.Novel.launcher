import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/storage/secure_storage_service.dart';
import 'auth/lfn_api_key_manager.dart';
import 'lfn_api_client.dart';

/// Never include request data or upstream text in a log or an exception string.
class LfnException implements Exception {
  const LfnException(
    this.code, {
    this.status,
    this.retryAfter,
    this.body = const {},
  });
  final String code;
  final int? status;
  final int? retryAfter;
  final Map<String, dynamic> body;

  @override
  String toString() => 'LFN: $code${status == null ? '' : ' ($status)'}';
}

typedef LfnJson = Map<String, dynamic>;

/// One isolated, non-redirecting HTTP client per sign-in attempt. No shared
/// interceptors, disk caches or bearer-token fallback from the NovelAI client.
class LfnClient {
  LfnClient(String origin, {HttpClientAdapter? adapter})
    : origin = normalizeOrigin(origin),
      _dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 15),
          sendTimeout: const Duration(seconds: 90),
          receiveTimeout: const Duration(seconds: 330),
          followRedirects: false,
          validateStatus: (_) => true,
          responseType: ResponseType.stream,
        ),
      ) {
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }

  static const defaultOrigin = String.fromEnvironment(
    'LFN_ORIGIN',
    defaultValue: 'https://nai.lycoris-radiata.fans',
  );
  static const _session = 'lfn_session';
  static const _challenge = 'lfn_2fa';
  static const _downloadLimit = 128 * 1024 * 1024;
  static const _timeout = Duration(seconds: 330);
  static const _reserved = {
    'authorization',
    'cookie',
    'origin',
    'host',
    'referer',
    'x-lfn-expected-owner',
    'content-length',
    'transfer-encoding',
  };

  final String origin;
  final Dio _dio;
  final _cookies = <String, ({String value, DateTime expires})>{};
  String? _owner;
  void Function()? _expire;
  bool _closed = false;

  static String normalizeOrigin(String value) {
    final u = Uri.tryParse(value.trim());
    if (u == null ||
        u.scheme != 'https' ||
        u.host.isEmpty ||
        u.userInfo.isNotEmpty ||
        u.hasFragment ||
        u.hasQuery ||
        (u.path.isNotEmpty && u.path != '/') ||
        u.port < 1 ||
        u.port > 65535 ||
        value.contains('\\')) {
      throw const LfnException('invalid_origin');
    }
    return u.origin;
  }

  Uri _resolve(String path) {
    final parsed = Uri.tryParse(path);
    if (parsed == null ||
        parsed.hasFragment ||
        parsed.userInfo.isNotEmpty ||
        path.contains('\\') ||
        path.startsWith('//') ||
        (!parsed.hasScheme && !path.startsWith('/'))) {
      throw const LfnException('invalid_path');
    }
    final uri = Uri.parse(origin).resolveUri(parsed);
    if (uri.scheme != 'https' || uri.host.isEmpty || uri.origin != origin) {
      throw const LfnException('cross_origin');
    }
    return uri;
  }

  void _check() {
    if (_closed) throw const LfnException('session_changed');
    final now = DateTime.now();
    _cookies.removeWhere((_, cookie) => !now.isBefore(cookie.expires));
    if (_owner != null && !_cookies.containsKey(_session)) {
      _expire?.call();
      throw const LfnException('expired', status: 401);
    }
  }

  bool get hasSession =>
      !_closed &&
      (_cookies[_session]?.expires.isAfter(DateTime.now()) ?? false);

  void _receiveCookies(Headers headers) {
    for (final line
        in headers[HttpHeaders.setCookieHeader] ?? const <String>[]) {
      Cookie cookie;
      try {
        cookie = Cookie.fromSetCookieValue(line);
      } on FormatException {
        continue;
      }
      if (cookie.name != _session && cookie.name != _challenge) continue;
      if (cookie.name == _challenge && _owner != null) continue;
      if (cookie.domain != null &&
          cookie.domain!.toLowerCase() != Uri.parse(origin).host) {
        continue;
      }
      if (cookie.path != null && cookie.path != '/') continue;
      final now = DateTime.now().toUtc();
      final maxAge = cookie.maxAge;
      final upperBound = cookie.name == _challenge ? 300 : 30 * 86400;
      final deadline = now.add(Duration(seconds: upperBound));
      final requested = maxAge == null
          ? cookie.expires ?? deadline
          : now.add(Duration(seconds: maxAge.clamp(0, upperBound).toInt()));
      final expires = requested.isBefore(deadline) ? requested : deadline;
      if (cookie.value.isEmpty || !expires.isAfter(now)) {
        _cookies.remove(cookie.name);
      } else {
        _cookies[cookie.name] = (value: cookie.value, expires: expires);
      }
    }
  }

  Future<LfnJson> get(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) => _json('GET', path, null, query, headers, cancelToken);
  Future<LfnJson> post(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) => _json('POST', path, data, query, headers, cancelToken);
  Future<LfnJson> put(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) => _json('PUT', path, data, query, headers, cancelToken);
  Future<LfnJson> patch(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) => _json('PATCH', path, data, query, headers, cancelToken);
  Future<LfnJson> delete(
    String path, {
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) => _json('DELETE', path, data, query, headers, cancelToken);
  Future<Uint8List> bytes(
    String path, {
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async => (await _request('GET', path, null, query, headers, cancelToken)).bytes;

  Future<Uint8List> postBytes(
    String path, {
    Object? data,
    CancelToken? cancelToken,
  }) async => (await _request('POST', path, data, null, null, cancelToken)).bytes;

  /// Raw image endpoints need both the response bytes and the declared type.
  /// Keep transport headers, authentication and redirects inside this client.
  Future<({Uint8List bytes, String mimeType})> postImage(
    String path, {
    required Uint8List data,
    required String mimeType,
    int maxBytes = _downloadLimit,
    CancelToken? cancelToken,
  }) => postImageWithHeaders(
    path,
    data: data,
    mimeType: mimeType,
    maxBytes: maxBytes,
    cancelToken: cancelToken,
  );

  /// Variant of [postImage] allowing extra non-reserved request headers
  /// (such as `X-LFN-Export-Source: editor` for `/api/images/editor-export`).
  Future<({Uint8List bytes, String mimeType})> postImageWithHeaders(
    String path, {
    required Uint8List data,
    required String mimeType,
    Map<String, String>? headers,
    int maxBytes = _downloadLimit,
    CancelToken? cancelToken,
  }) async {
    const types = {'image/png', 'image/jpeg', 'image/webp'};
    if (!types.contains(mimeType)) throw const LfnException('invalid_image_type');
    final mergedHeaders = <String, String>{
      if (headers != null)
        for (final entry in headers.entries)
          if (entry.key.trim().toLowerCase() != Headers.contentTypeHeader)
            entry.key: entry.value,
      Headers.contentTypeHeader: mimeType,
    };
    final response = await _request(
      'POST',
      path,
      data,
      null,
      mergedHeaders,
      cancelToken,
      maxBytes: maxBytes,
    );
    final values = response.headers[Headers.contentTypeHeader];
    if (values == null || values.length != 1) {
      throw const LfnException('invalid_response');
    }
    final type = values.single.split(';').first.trim().toLowerCase();
    if (!types.contains(type)) throw const LfnException('invalid_response');
    final watermarkHeader = response.headers
        .value('x-lfn-watermark')
        ?.trim()
        .toLowerCase();
    if (watermarkHeader == 'failed') {
      throw const LfnException('lfn_image_watermark_failed');
    }
    return (bytes: response.bytes, mimeType: type);
  }

  Future<LfnJson> _json(
    String method,
    String path,
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  ) async {
    final response = await _request(method, path, data, query, headers, cancelToken);
    final raw = response.bytes;
    if (raw.isEmpty) return {};
    final body = _decode(raw);
    if (body == null) throw const LfnException('invalid_response');
    return body;
  }

  static LfnJson? _decode(Uint8List bytes) {
    try {
      final parsed = jsonDecode(utf8.decode(bytes));
      return parsed is LfnJson ? parsed : null;
    } on FormatException {
      return null;
    }
  }

  Future<({Uint8List bytes, Headers headers})> _request(
    String method,
    String path,
    Object? data,
    LfnJson? query,
    Map<String, String>? headers,
    CancelToken? cancelToken, {
    int maxBytes = _downloadLimit,
  }) async {
    _check();
    final uri = _resolve(path);
    final owner = _owner;
    if (headers != null &&
        headers.keys.any((k) => _reserved.contains(k.trim().toLowerCase()))) {
      throw const LfnException('reserved_header');
    }
    final requestHeaders = <String, String>{
      if (data is Uint8List) 'content-type': 'application/octet-stream',
      ...?headers,
      'Origin': origin,
      'X-LFN-Expected-Owner': ?owner,
      if (_cookies.isNotEmpty)
        'Cookie': _cookies.entries
            .map((e) => '${e.key}=${e.value.value}')
            .join('; '),
    };
    try {
      final response = await _dio.request<ResponseBody>(
        uri.toString(),
        data: data,
        queryParameters: query,
        cancelToken: cancelToken,
        options: Options(method: method, headers: requestHeaders),
      );
      final code = response.statusCode ?? 0;
      final ok = code >= 200 && code < 300;
      final stream = response.data;
      if (stream == null) throw const LfnException('invalid_response');
      final out = BytesBuilder(copy: false);
      final limit = ok ? maxBytes.clamp(0, _downloadLimit) : 256 * 1024;
      await for (final chunk in stream.stream.timeout(_timeout)) {
        if (_closed) throw const LfnException('session_changed');
        if (chunk.length > limit - out.length) {
          throw const LfnException('response_too_large');
        }
        out.add(chunk);
      }
      if (_closed || _owner != owner) {
        throw const LfnException('session_changed');
      }
      if (owner == null &&
          ok &&
          method == 'POST' &&
          const {
            '/api/auth/login',
            '/api/auth/token',
            '/api/auth/2fa',
            '/api/auth/register',
          }.contains(uri.path)) {
        _receiveCookies(response.headers);
        if (hasSession) _cookies.remove(_challenge);
      }
      final payload = out.takeBytes();
      if (!ok) {
        final body = _decode(payload) ?? <String, dynamic>{};
        final retry = response.headers.value('retry-after');
        final error = LfnException(
          'http_error',
          status: code,
          body: body,
          retryAfter:
              int.tryParse(retry ?? '') ??
              int.tryParse('${body['retryAfter']}'),
        );
        if (owner != null && code == 401) _expire?.call();
        throw error;
      }
      if (owner != null && uri.path != '/api/auth/logout') _check();
      return (bytes: payload, headers: response.headers);
    } on DioException catch (e) {
      if (_closed) throw const LfnException('session_changed');
      if (e.type == DioExceptionType.cancel) {
        throw const LfnException('cancelled');
      }
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        throw const LfnException('timeout');
      }
      throw const LfnException('network');
    } on TimeoutException {
      throw const LfnException('timeout');
    } on IOException {
      throw const LfnException('network');
    }
  }

  Future<({String ownerId, String name})> identity() async {
    final body = await get('/api/me');
    if (body['upstreamUnavailable'] == true) {
      throw const LfnException('upstream_unavailable', status: 503);
    }
    final user = body['user'];
    if (!hasSession ||
        body['authenticated'] != true ||
        user is! Map ||
        !RegExp(r'^[1-9]\d{0,19}$').hasMatch('${user['id']}')) {
      if (_owner != null && body['authenticated'] == false) _expire?.call();
      throw const LfnException('unauthenticated', status: 401);
    }
    final id = user['id'].toString();
    if (_owner != null && id != _owner) {
      _expire?.call();
      throw const LfnException('owner_mismatch', status: 401);
    }
    final names = [
      user['displayName'],
      user['name'],
      user['username'],
    ].whereType<String>().where((s) => s.trim().isNotEmpty);
    return (ownerId: id, name: names.firstOrNull ?? 'LFN #$id');
  }

  /// Keep only the logout request alive while the main transport closes.
  Future<void> revoke() async {
    if (!hasSession) return;
    final logout = LfnClient(origin);
    logout._cookies[_session] = _cookies[_session]!;
    try {
      await logout
          .post('/api/auth/logout')
          .timeout(const Duration(seconds: 12));
    } catch (_) {
      // Local sign-out still wins when the server is offline.
    } finally {
      logout.close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _expire = null;
    _cookies.clear();
    _dio.close(force: true);
  }
}

/// Credentials are kept out of account metadata, cloud backup and global Bearer storage.
class LfnVault {
  const LfnVault(this.storage);
  final SecureStorageService storage;
  String _key(String id, String revision) => 'lfn.web.$id.$revision';
  String _apiKey(String id, String revision) => 'lfn.api.$id.$revision';

  Future<void> save(
    String id,
    String owner,
    String revision,
    LfnClient client,
  ) async {
    client._check();
    final session = client._cookies[LfnClient._session];
    if (session == null) throw const LfnException('expired', status: 401);
    await storage.write(
      _key(id, revision),
      jsonEncode({
        'origin': client.origin,
        'owner': owner,
        'id': id,
        'value': session.value,
        'expires': session.expires.millisecondsSinceEpoch,
      }),
    );
  }

  Future<LfnClient> restore(
    String id,
    String owner,
    String origin,
    String revision,
  ) async {
    final raw = await storage.read(_key(id, revision));
    if (raw == null) throw const LfnException('expired', status: 401);
    final data = jsonDecode(raw);
    if (data is! LfnJson ||
        data['id'] != id ||
        data['owner'] != owner ||
        data['origin'] != origin ||
        data['expires'] is! int ||
        data['value'] is! String) {
      throw const LfnException('credential_mismatch');
    }
    final expires = DateTime.fromMillisecondsSinceEpoch(data['expires'] as int);
    if (!expires.isAfter(DateTime.now())) {
      throw const LfnException('expired', status: 401);
    }
    final cookie = Cookie(LfnClient._session, data['value'] as String);
    final client = LfnClient(origin);
    client._cookies[LfnClient._session] = (
      value: cookie.value,
      expires: expires,
    );
    return client;
  }

  Future<String?> readApiKey(String id, String revision) async {
    final raw = await storage.read(_apiKey(id, revision));
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    return trimmed;
  }

  Future<void> writeApiKey(String id, String revision, String key) {
    final trimmed = key.trim();
    if (trimmed.isEmpty) {
      throw const LfnException('invalid_api_key');
    }
    return storage.write(_apiKey(id, revision), trimmed);
  }

  Future<void> removeApiKey(String id, String revision) =>
      storage.delete(_apiKey(id, revision));

  Future<void> remove(String id, String revision) async {
    Object? firstError;
    StackTrace? firstStack;
    try {
      await storage.delete(_key(id, revision));
    } catch (error, stack) {
      firstError = error;
      firstStack = stack;
    }
    try {
      await storage.delete(_apiKey(id, revision));
    } catch (error, stack) {
      firstError ??= error;
      firstStack ??= stack;
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStack!);
    }
  }
}

/// The object identity is part of the scope. Returning to the same account
/// later must not make a pending request from an earlier login current again.
class LfnSession {
  LfnSession({
    required this.accountId,
    required this.ownerId,
    required this.displayName,
    required this.epoch,
    required this.client,
    required void Function() onExpired,
    this.revision,
    LfnVault? vault,
    LfnApiKeyManager? apiKeyManager,
    LfnApiClient? apiClient,
    HttpClientAdapter? apiAdapter,
  }) {
    if (client._owner != null || !client.hasSession) {
      throw const LfnException('invalid_session');
    }
    client._owner = ownerId;
    client._expire = onExpired;
    client._cookies.remove(LfnClient._challenge);
    _apiKeyManager =
        apiKeyManager ??
        LfnApiKeyManager(
          client: client,
          accountId: accountId,
          revision: revision,
          vault: vault,
          checkCurrent: checkCurrent,
        );
    _apiClient =
        apiClient ??
        LfnApiClient(
          origin: client.origin,
          keyManager: _apiKeyManager,
          checkCurrent: checkCurrent,
          adapter: apiAdapter,
        );
  }
  final String accountId;
  final String ownerId;
  final String displayName;
  final int epoch;
  final LfnClient client;
  final String? revision;
  late final LfnApiKeyManager _apiKeyManager;
  late final LfnApiClient _apiClient;

  LfnApiKeyManager? get apiKeyManager => _apiKeyManager;
  LfnApiClient? get apiClient => _apiClient;

  String get origin => client.origin;
  bool get isCurrent => client.hasSession && client._owner == ownerId;
  void checkCurrent() => client._check();

  Future<bool> supportsApiKeys({
    LfnJson? wallet,
    CancelToken? cancelToken,
  }) async {
    checkCurrent();
    return _apiKeyManager.checkSupportsApiKeys(
      wallet: wallet,
      cancelToken: cancelToken,
    );
  }

  void close() {
    _apiKeyManager.clearMemory();
    _apiClient.close();
    client.close();
  }
}
