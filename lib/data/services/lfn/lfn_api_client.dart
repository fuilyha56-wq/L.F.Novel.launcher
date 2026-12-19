import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/network/js_compatible_json.dart';
import 'auth/lfn_api_key_manager.dart';
import 'lfn_client.dart';

/// Streaming response returned by [LfnApiClient.postStream].
final class LfnApiStreamResponse {
  const LfnApiStreamResponse({
    required this.stream,
    required this.headers,
    required this.statusCode,
  });

  final Stream<Uint8List> stream;
  final Headers headers;
  final int statusCode;

  String get contentType =>
      (headers.value(Headers.contentTypeHeader) ?? '').toLowerCase();
}

/// Buffered binary response returned by [LfnApiClient.postBytes].
final class LfnApiBytesResponse {
  const LfnApiBytesResponse({
    required this.bytes,
    required this.headers,
    required this.statusCode,
  });

  final Uint8List bytes;
  final Headers headers;
  final int statusCode;

  String get contentType =>
      (headers.value(Headers.contentTypeHeader) ?? '').toLowerCase();
}

/// Isolated Bearer-authenticated HTTP client for LFN native API endpoints
/// (`/ai/generate-image-stream`, `/ai/generate-image`, `/ai/upscale`,
/// `/ai/augment-image`).
///
/// Pinned to the session's HTTPS origin with redirects disabled, no cookies,
/// and no browser header interceptor. Automatically inherits app proxy routing
/// via `SystemProxyHttpOverrides`.
class LfnApiClient {
  LfnApiClient({
    required String origin,
    required LfnApiKeyManager keyManager,
    required void Function() checkCurrent,
    HttpClientAdapter? adapter,
  }) : origin = LfnClient.normalizeOrigin(origin),
       _keyManager = keyManager,
       _checkCurrent = checkCurrent,
       _dio = Dio(
         BaseOptions(
           connectTimeout: const Duration(seconds: 15),
           sendTimeout: const Duration(seconds: 90),
           receiveTimeout: const Duration(seconds: 330),
           followRedirects: false,
           maxRedirects: 0,
           validateStatus: (_) => true,
           responseType: ResponseType.stream,
         ),
       )..transformer = JsCompatibleJsonTransformer() {
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }

  static const int defaultMaxBytes = 64 * 1024 * 1024;
  static const int _errorMaxBytes = 256 * 1024;
  static const Duration _streamTimeout = Duration(seconds: 330);
  static const Set<String> _reservedHeaders = {
    'authorization',
    'cookie',
    'origin',
    'host',
    'referer',
    'content-length',
    'transfer-encoding',
  };
  static final RegExp _safeCodePattern = RegExp(r'^[a-zA-Z0-9_-]{2,64}$');

  final String origin;
  final LfnApiKeyManager _keyManager;
  final void Function() _checkCurrent;
  final Dio _dio;
  bool _closed = false;

  bool get isClosed => _closed;

  Future<LfnApiStreamResponse> postStream(
    String path, {
    required Map<String, dynamic> data,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    final response = await _sendWithSingleKeyRecovery(
      path: path,
      data: data,
      headers: headers,
      cancelToken: cancelToken,
    );
    final body = response.data!;
    return LfnApiStreamResponse(
      stream: _guardedStream(body.stream, cancelToken),
      headers: response.headers,
      statusCode: response.statusCode ?? 200,
    );
  }

  Future<LfnApiBytesResponse> postBytes(
    String path, {
    required Map<String, dynamic> data,
    Map<String, String>? headers,
    CancelToken? cancelToken,
    int maxBytes = defaultMaxBytes,
  }) async {
    final response = await _sendWithSingleKeyRecovery(
      path: path,
      data: data,
      headers: headers,
      cancelToken: cancelToken,
    );
    final body = response.data!;
    final limit = maxBytes.clamp(0, defaultMaxBytes);
    final payload = await _readBounded(
      body.stream,
      maxBytes: limit,
      cancelToken: cancelToken,
    );
    return LfnApiBytesResponse(
      bytes: payload,
      headers: response.headers,
      statusCode: response.statusCode ?? 200,
    );
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _dio.close(force: true);
  }

  /// Sends one POST request with at most ONE pre-charge retry when the server
  /// rejects the cached API key with `401 invalid_api_key`.
  ///
  /// Never retries on 5xx, timeout, cancel, network errors, or post-dispatch
  /// stream errors.
  Future<Response<ResponseBody>> _sendWithSingleKeyRecovery({
    required String path,
    required Map<String, dynamic> data,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    final uri = _resolve(path);
    _validateCallerHeaders(headers);

    for (var attempt = 0; attempt < 2; attempt++) {
      _check(cancelToken);
      final apiKey = await _keyManager.getApiKey(cancelToken: cancelToken);
      _check(cancelToken);

      final response = await _sendRaw(
        uri: uri,
        data: data,
        apiKey: apiKey,
        headers: headers,
        cancelToken: cancelToken,
      );
      final status = response.statusCode ?? 0;
      final body = response.data;
      if (body == null) {
        throw const LfnException('invalid_response');
      }
      if (status >= 200 && status < 300) {
        _check(cancelToken);
        return response;
      }

      final errorBytes = await _readBounded(
        body.stream,
        maxBytes: _errorMaxBytes,
        cancelToken: cancelToken,
        allowTruncation: true,
      );
      final error = parseApiError(
        status: status,
        bytes: errorBytes,
        headers: response.headers,
      );

      if (attempt == 0 && _isRecoverableInvalidApiKey(status, error, response.headers)) {
        await _keyManager.invalidate(apiKey);
        continue;
      }
      throw error;
    }

    throw const LfnException('invalid_api_key', status: 401);
  }

  Future<Response<ResponseBody>> _sendRaw({
    required Uri uri,
    required Map<String, dynamic> data,
    required String apiKey,
    Map<String, String>? headers,
    CancelToken? cancelToken,
  }) async {
    final requestHeaders = <String, String>{
      Headers.contentTypeHeader: Headers.jsonContentType,
      ...?headers,
      HttpHeaders.authorizationHeader: 'Bearer $apiKey',
    };
    try {
      return await _dio.request<ResponseBody>(
        uri.toString(),
        data: data,
        cancelToken: cancelToken,
        options: Options(
          method: 'POST',
          headers: requestHeaders,
          followRedirects: false,
          maxRedirects: 0,
          responseType: ResponseType.stream,
        ),
      );
    } on DioException catch (e) {
      throw _mapDioException(e, cancelToken);
    } on TimeoutException {
      throw const LfnException('timeout');
    } on IOException {
      if (_closed) throw const LfnException('session_changed');
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      throw const LfnException('network');
    }
  }

  Stream<Uint8List> _guardedStream(
    Stream<Uint8List> source,
    CancelToken? cancelToken,
  ) async* {
    try {
      await for (final chunk in source.timeout(_streamTimeout)) {
        if (_closed) throw const LfnException('session_changed');
        if (cancelToken?.isCancelled == true) {
          throw const LfnException('cancelled');
        }
        _checkCurrent();
        yield chunk;
      }
      if (_closed) throw const LfnException('session_changed');
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      _checkCurrent();
    } on LfnException {
      rethrow;
    } on DioException catch (e) {
      throw _mapDioException(e, cancelToken);
    } on TimeoutException {
      throw const LfnException('timeout');
    } on IOException {
      if (_closed) throw const LfnException('session_changed');
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      throw const LfnException('network');
    }
  }

  Future<Uint8List> _readBounded(
    Stream<Uint8List> source, {
    required int maxBytes,
    CancelToken? cancelToken,
    bool allowTruncation = false,
  }) async {
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in source.timeout(_streamTimeout)) {
        if (_closed) throw const LfnException('session_changed');
        if (cancelToken?.isCancelled == true) {
          throw const LfnException('cancelled');
        }
        final remaining = maxBytes - builder.length;
        if (chunk.length > remaining) {
          if (allowTruncation) {
            if (remaining > 0) {
              builder.add(Uint8List.sublistView(chunk, 0, remaining));
            }
            break;
          }
          throw const LfnException('response_too_large');
        }
        builder.add(chunk);
      }
    } on LfnException {
      rethrow;
    } on DioException catch (e) {
      throw _mapDioException(e, cancelToken);
    } on TimeoutException {
      throw const LfnException('timeout');
    } on IOException {
      if (_closed) throw const LfnException('session_changed');
      if (cancelToken?.isCancelled == true) {
        throw const LfnException('cancelled');
      }
      throw const LfnException('network');
    }
    _check(cancelToken);
    return builder.takeBytes();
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

  void _validateCallerHeaders(Map<String, String>? headers) {
    if (headers == null) return;
    for (final key in headers.keys) {
      if (_reservedHeaders.contains(key.trim().toLowerCase())) {
        throw const LfnException('reserved_header');
      }
    }
  }

  void _check(CancelToken? cancelToken) {
    if (_closed) throw const LfnException('session_changed');
    if (cancelToken?.isCancelled == true) {
      throw const LfnException('cancelled');
    }
    _checkCurrent();
  }

  LfnException _mapDioException(DioException e, CancelToken? cancelToken) {
    if (_closed) return const LfnException('session_changed');
    if (e.type == DioExceptionType.cancel || cancelToken?.isCancelled == true) {
      return const LfnException('cancelled');
    }
    if (e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.receiveTimeout) {
      return const LfnException('timeout');
    }
    return const LfnException('network');
  }

  static bool _isRecoverableInvalidApiKey(
    int status,
    LfnException error,
    Headers headers,
  ) {
    if (status != 401) return false;
    if (error.code == 'invalid_api_key') return true;
    final wwwAuth = headers.value(HttpHeaders.wwwAuthenticateHeader) ?? '';
    return error.code == 'unauthenticated' &&
        wwwAuth.toLowerCase().contains('bearer');
  }

  /// Parses OpenAI/LFN API JSON error envelopes (`{ error: { code, message, type } }`
  /// and `{ message, code }`) into a structured [LfnException] without leaking
  /// untrusted upstream text into the exception message.
  static LfnException parseApiError({
    required int status,
    required Uint8List bytes,
    Headers? headers,
  }) {
    final decoded = _decodeJson(bytes);
    final errorObj = decoded?['error'];

    String? rawCode;
    String? errorType;
    if (errorObj is Map) {
      final candidate = errorObj['code'];
      if (candidate is String && _safeCodePattern.hasMatch(candidate.trim())) {
        rawCode = candidate.trim().toLowerCase();
      }
      if (errorObj['type'] is String &&
          _safeCodePattern.hasMatch((errorObj['type'] as String).trim())) {
        errorType = (errorObj['type'] as String).trim().toLowerCase();
      }
    }
    if (rawCode == null && decoded != null) {
      final candidate = decoded['code'];
      if (candidate is String && _safeCodePattern.hasMatch(candidate.trim())) {
        rawCode = candidate.trim().toLowerCase();
      }
    }

    final retryHeader = headers?.value('retry-after');
    final retryAfter =
        int.tryParse(retryHeader ?? '') ??
        int.tryParse('${decoded?['retryAfter'] ?? ''}');

    final code = _normalizeCode(status, rawCode);
    final structuredBody = <String, dynamic>{
      if (rawCode != null) 'code': rawCode,
      if (errorType != null) 'type': errorType,
    };
    return LfnException(
      code,
      status: status,
      retryAfter: retryAfter,
      body: structuredBody,
    );
  }

  static String _normalizeCode(int status, String? rawCode) {
    if (status == 401) {
      if (rawCode == 'invalid_api_key') return 'invalid_api_key';
      return rawCode ?? 'unauthenticated';
    }
    if (status == 402 || rawCode == 'lfn_insufficient_credits') {
      return 'insufficient_balance';
    }
    if (status == 429 && rawCode == null) {
      return 'rate_limit_exceeded';
    }
    if (rawCode != null) return rawCode;
    return switch (status) {
      400 || 422 => 'unsupported_parameters',
      403 => 'forbidden',
      409 => 'unsupported_operation',
      413 => 'request_too_large',
      499 => 'request_cancelled',
      _ => 'http_error',
    };
  }

  static LfnJson? _decodeJson(Uint8List bytes) {
    if (bytes.isEmpty) return null;
    try {
      final parsed = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      return parsed is LfnJson ? parsed : null;
    } on FormatException {
      return null;
    }
  }
}
