import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/data/services/lfn/generation/lfn_generation_response.dart';
import 'package:nai_launcher/data/services/lfn/lfn_client.dart';

import '../artifacts/artifact_fixtures.dart';

Future<List<Uint8List>> _decode(String text, [int samples = 2]) =>
    LfnGenerationResponse.decode(utf8.encode(text), samples);

String _event(String event, LfnJson payload) =>
    'event: $event\r\ndata: ${jsonEncode(payload)}\r\n\r\n';

void main() {
  final first = signedPng('a');
  final second = signedPng('b');
  final a = 'data:image/png;base64,${base64Encode(first)}';
  final b = 'data:image/png;base64,${base64Encode(second)}';
  final invalid = throwsA(
    isA<LfnException>().having(
      (e) => e.code,
      'code',
      'invalid_generation_result',
    ),
  );
  final unknown = throwsA(
    isA<LfnException>().having(
      (e) => e.code,
      'code',
      'generation_outcome_unknown',
    ),
  );

  test('JSON prefers images, with a single-image compatibility path', () async {
    final result = await _decode(
      jsonEncode({
        'images': [a, b],
        'image': b,
      }),
    );
    expect(result.first, orderedEquals(first));
    expect(result.last, orderedEquals(second));
    final fallback = await _decode(jsonEncode({'image': b}));
    expect(fallback.single, orderedEquals(second));
    final jpegBytes = jpeg();
    final webpBytes = webp();
    final other = await _decode(
      jsonEncode({
        'images': [
          'data:image/jpeg;base64,${base64Encode(jpegBytes)}',
          'data:image/webp;base64,${base64Encode(webpBytes)}',
        ],
      }),
    );
    expect(other.first, orderedEquals(jpegBytes));
    expect(other.last, orderedEquals(webpBytes));
  });

  test(
    'indexed SSE finals are deduplicated and returned in sample order',
    () async {
      final slot = _event('final', {'sampleIndex': 1, 'image': b});
      final result = await _decode(
        [
          ': keepalive\r\n\r\n',
          _event('meta', {'image': 'not an image'}),
          _event('preview', {'sampleIndex': 0, 'image': b}),
          slot,
          slot,
          _event('final', {'sampleIndex': 0, 'image': a}),
          _event('done', {'image': a}),
        ].join(),
      );
      expect(result, hasLength(2));
      expect(result.first, orderedEquals(first));
      expect(result.last, orderedEquals(second));
    },
  );

  test(
    'a done list supersedes the slot mirror; no unsent slot is added',
    () async {
      final result = await _decode(
        _event('final', {'sampleIndex': 0, 'image': a}) +
            _event('done', {
              'images': [b],
              'partial': true,
            }),
      );
      expect(result.single, orderedEquals(second));
    },
  );

  test('finals survive EOF or a server error, previews never do', () async {
    final preview = _event('preview', {'sampleIndex': 0, 'image': b});
    final finalSlot = _event('final', {'sampleIndex': 1, 'image': a});
    final error = _event('error', {'message': 'untrusted text'});
    for (final tail in ['', error]) {
      final result = await _decode(preview + finalSlot + tail);
      expect(result.single, orderedEquals(first));
      await expectLater(_decode(preview + tail), unknown);
    }
  });

  test(
    'ambiguous, over-count, noninline or malformed data is rejected',
    () async {
      for (final input in [
        '',
        'not a response',
        '{}',
        '{"images":',
        jsonEncode({
          'images': [a, a, a],
        }),
        jsonEncode({
          'images': [a, null],
        }),
        jsonEncode({'images': [], 'image': 1}),
        jsonEncode({'image': 'https://outside.invalid/file.png'}),
        jsonEncode({'image': '/api/images/result/1'}),
        jsonEncode({'image': 'data:image/png;base64,????'}),
        jsonEncode({'image': a.replaceFirst('image/png', 'image/jpeg')}),
        _event('final', {'sampleIndex': 2, 'image': a}),
        _event('final', {'sampleIndex': -1, 'image': a}),
        _event('final', {'sampleIndex': 0, 'image': a}) +
            _event('final', {'sampleIndex': 0, 'image': b}),
      ]) {
        await expectLater(_decode(input), invalid);
      }
    },
  );

  test('large SSE decode ignores preview content off the UI isolate', () async {
    final preview = _event('preview', {'image': 'p' * (256 * 1024)});
    final images = await _decode(preview + _event('done', {'image': a}));
    expect(images.single, orderedEquals(first));
  });
}
