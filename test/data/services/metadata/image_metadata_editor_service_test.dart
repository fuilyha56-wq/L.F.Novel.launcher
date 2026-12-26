import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/data/services/metadata/image_metadata_container_codec.dart';
import 'package:lfn_launcher/data/services/metadata/image_metadata_editor_service.dart';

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
}
