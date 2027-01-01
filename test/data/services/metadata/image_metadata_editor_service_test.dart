import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/data/services/metadata/image_metadata_container_codec.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_editor_service.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_parser_service.dart';

Uint8List _samplePngWithMetadata() {
  final canvas = img.Image(width: 64, height: 64, numChannels: 4);
  for (final pixel in canvas) {
    pixel
      ..r = 120
      ..g = 160
      ..b = 200
      ..a = 255;
  }
  final raw = Uint8List.fromList(img.encodePng(canvas));
  return ImageMetadataContainerCodec.embedTextChunks(raw, {
    'Software': 'NovelAI',
    'Source': 'NovelAI Diffusion V4.5 C02D4F98',
    'Description': '1girl, blue hair',
    'Comment': jsonEncode({
      'prompt': '1girl, blue hair',
      'uc': 'lowres',
      'seed': 123456,
      'steps': 28,
      'scale': 5.5,
      'sampler': 'k_euler_ancestral',
      'v4_prompt': {
        'caption': {'base_caption': '1girl, blue hair', 'char_captions': []},
      },
    }),
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('edits PNG metadata fields and strips all metadata cleanly', () async {
    final service = ImageMetadataEditorService();
    final original = _samplePngWithMetadata();

    final inspected = await service.inspectBytes(
      original,
      fileName: 'sample.png',
    );
    expect(inspected.isPng, isTrue);
    expect(inspected.hasTextMetadata, isTrue);
    expect(inspected.parsed?.prompt, '1girl, blue hair');

    final editedBytes = await service.applyFormEdit(
      inspected,
      const MetadataFormEdit(
        prompt: '1girl, silver hair, cathedral',
        negativePrompt: 'bad anatomy',
        software: 'LFN Studio',
        source: 'Custom Source',
        seed: '999888',
        steps: '32',
        scale: '6.0',
        sampler: 'k_dpmpp_2m',
      ),
      syncStealth: false,
    );

    final reInspected = await service.inspectBytes(
      editedBytes,
      fileName: 'edited.png',
    );
    expect(reInspected.rawTextChunks['Software'], 'LFN Studio');
    expect(reInspected.rawTextChunks['Source'], 'Custom Source');
    expect(reInspected.rawTextChunks['Description'], '1girl, silver hair, cathedral');
    final decodedComment =
        jsonDecode(reInspected.rawTextChunks['Comment']!)
            as Map<String, dynamic>;
    expect(decodedComment['prompt'], '1girl, silver hair, cathedral');
    expect(decodedComment['uc'], 'bad anatomy');
    expect(decodedComment['seed'], 999888);
    expect(decodedComment['steps'], 32);

    final stripped = await service.stripAllMetadata(
      editedBytes,
      fileName: 'edited.png',
    );
    final strippedInspected = await service.inspectBytes(
      stripped.bytes,
      fileName: stripped.fileName,
    );
    expect(strippedInspected.hasTextMetadata, isFalse);
    expect(strippedInspected.hasStealthMetadata, isFalse);
    expect(strippedInspected.hasExifMetadata, isFalse);
  });

  test(
    'parses LFN gallery JPEG COM, recipe flags, and separates LFN alpha watermark from stealth comments',
    () async {
      final jpegBytes = Uint8List.fromList(
        img.encodeJpg(img.Image(width: 8, height: 8)),
      );
      final recipeJson = jsonEncode({
        'Software': 'LFN Gallery (NovelAI compatible)',
        'prompt': '樱花, 1girl',
        'uc': 'blurry',
        'ucPreset': 2,
        'qualityToggle': false,
        'variety_boost': true,
      });
      final comBytes = utf8.encode(recipeJson);
      final jpegWithCom = Uint8List.fromList([
        ...jpegBytes.take(2),
        0xff,
        0xfe,
        (comBytes.length + 2) >> 8,
        (comBytes.length + 2) & 0xff,
        ...comBytes,
        ...jpegBytes.skip(2),
      ]);
      final parser = ImageMetadataParserService();
      final parsed = parser.parseFromJpeg(jpegWithCom);
      expect(parsed.success, isTrue);
      expect(parsed.metadata?.prompt, '樱花, 1girl');
      expect(parsed.metadata?.ucPreset, 2);
      expect(parsed.metadata?.qualityToggle, isFalse);
      expect(parsed.metadata?.varietyPlus, isTrue);

      // LFN alpha-only provenance packet (no Comment) must not be classified as generation stealth metadata.
      final blank = img.Image(width: 64, height: 64, numChannels: 4);
      for (final pixel in blank) {
        pixel
          ..r = 100
          ..g = 110
          ..b = 120
          ..a = 255;
      }
      final blankPng = Uint8List.fromList(img.encodePng(blank));
      final alphaOnly = await ImageMetadataContainerCodec.embedMetadata(
        blankPng,
        jsonEncode({
          'LFN': jsonEncode({
            'v': 1,
            'id': 'work-1',
            'kind': 'gallery',
            'pixels': 'abc',
          }),
          'LFNSignature': 'sig-token',
        }),
        useStealth: true,
      );
      // Strip the plain tEXt Comment written by embedMetadata so only alpha packet remains.
      final alphaOnlyNoText = ImageMetadataContainerCodec.embedTextChunks(
        alphaOnly,
        {'Comment': null},
      );
      final service = ImageMetadataEditorService();
      final alphaOnlyInspected = await service.inspectBytes(
        alphaOnlyNoText,
        fileName: 'alpha_only.png',
      );
      expect(alphaOnlyInspected.hasLfnAlphaWatermark, isTrue);
      expect(alphaOnlyInspected.lfnAlphaKind, 'gallery');
      expect(alphaOnlyInspected.hasStealthMetadata, isFalse);

      // LFN alpha packet WITH Comment unwraps cleanly on form edit without leaking LFN/LFNSignature keys.
      final alphaWithComment = await ImageMetadataContainerCodec.embedMetadata(
        blankPng,
        jsonEncode({
          'LFN': jsonEncode({
            'v': 1,
            'id': 'work-2',
            'kind': 'generated',
            'pixels': 'xyz',
          }),
          'LFNSignature': 'sig-token-2',
          'Software': 'LFN (NovelAI compatible)',
          'Comment': jsonEncode({'prompt': 'starry sky', 'uc': 'fog', 'seed': 7}),
        }),
        useStealth: true,
      );
      final alphaWithCommentOnly = ImageMetadataContainerCodec.embedTextChunks(
        alphaWithComment,
        {'Comment': null},
      );
      final inspectedEnvelope = await service.inspectBytes(
        alphaWithCommentOnly,
        fileName: 'alpha_envelope.png',
      );
      expect(inspectedEnvelope.hasLfnAlphaWatermark, isTrue);
      expect(inspectedEnvelope.hasStealthMetadata, isTrue);

      final edited = await service.applyFormEdit(
        inspectedEnvelope,
        const MetadataFormEdit(
          prompt: 'moonlight',
          negativePrompt: 'fog',
          software: 'LFN',
          source: '',
          seed: '7',
          steps: '',
          scale: '',
          sampler: '',
        ),
        syncStealth: false,
      );
      final editedChunks = ImageMetadataContainerCodec.extractPngTextData(edited);
      final editedComment =
          jsonDecode(editedChunks['Comment']!) as Map<String, dynamic>;
      expect(editedComment['prompt'], 'moonlight');
      expect(editedComment.containsKey('LFN'), isFalse);
      expect(editedComment.containsKey('LFNSignature'), isFalse);
    },
  );
}
