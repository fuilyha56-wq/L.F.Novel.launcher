import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/comfyui/comfyui_api_service.dart';
import 'package:lfn_launcher/core/comfyui/workflow_template.dart';
import 'package:lfn_launcher/core/comfyui/workflow_template_manager.dart';
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/data/services/lfn/generation/lfn_generation_input.dart';
import 'package:lfn_launcher/presentation/providers/generation/image_upscale_coordinator.dart';
import 'package:lfn_launcher/presentation/providers/generation/image_workflow_models.dart';

import '../artifacts/artifact_fixtures.dart';

const _template = WorkflowTemplate(
  id: 'test',
  name: 'Image and mask',
  description: '',
  workflowJson: {},
  slots: [
    WorkflowSlot(
      id: 'source',
      direction: SlotDirection.input,
      dataType: SlotDataType.image,
      nodeId: '1',
      label: 'source',
      required: true,
    ),
    WorkflowSlot(
      id: 'mask',
      direction: SlotDirection.input,
      dataType: SlotDataType.mask,
      nodeId: '2',
      label: 'mask',
    ),
  ],
);

class _Uploads extends Fake implements ComfyUIApiService {
  final sent = <Uint8List>[];
  void Function()? firstUpload;

  @override
  Future<String> uploadImage({
    required Uint8List imageBytes,
    required String filename,
    bool overwrite = true,
    String type = 'input',
    String? subfolder,
  }) async {
    sent.add(imageBytes);
    if (sent.length == 1) firstUpload?.call();
    return 'upload-${sent.length}';
  }
}

void main() {
  test('ambiguous suspect inputs fail before adoption on NovelAI and ComfyUI', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final coordinator = container.read(imageUpscaleCoordinatorProvider);
    for (final (source, settings) in [
      (
        jpeg(markers: 2),
        const UpscaleWorkflowSettings(backend: UpscaleBackend.novelai),
      ),
      for (final module in ComfyUpscaleModule.values)
        (
          jpeg(markers: 2),
          UpscaleWorkflowSettings(
            backend: UpscaleBackend.comfyui,
            comfyModule: module,
          ),
        ),
    ]) {
      final result = await coordinator.execute(
        ImageUpscaleRequest(source: source, settings: settings),
        adopt: (_) async => fail('unexpected adoption'),
      );
      expect(result, isA<ImageUpscaleRejected>());
      final rejection = result as ImageUpscaleRejected;
      expect(rejection.reason, ImageUpscaleFailure.requestFailed);
      expect(rejection.detail, LfnGenerationInput.protectedError);
    }
  });

  test('ComfyUI checks even a late optional mask before uploading', () async {
    final api = _Uploads();
    for (final data in [
      {'source': jpeg(markers: 2)},
      {'source': ordinaryPng(), 'mask': webp(markers: 2)},
    ]) {
      await expectLater(
        WorkflowTemplateManager().uploadInputImages(
          api: api,
          template: _template,
          imageData: data,
        ),
        throwsA(isA<LfnProtectedImageException>()),
      );
      expect(api.sent, isEmpty);
    }
  });

  test('selected source and mask retain their carrier bytes', () async {
    final api = _Uploads();
    final source = signedPng('source');
    final mask = signedPng('mask');
    await WorkflowTemplateManager().uploadInputImages(
      api: api,
      template: _template,
      imageData: {'source': source, 'mask': mask},
    );
    expect(api.sent, hasLength(2));
    expect(api.sent.first, orderedEquals(source));
    expect(api.sent.last, orderedEquals(mask));
    expect(() => api.sent.first[0] = 0, throwsUnsupportedError);
  });

  test('all selected slots are frozen before the first upload', () async {
    final mask = ordinaryPng();
    final data = {
      'source': jpeg(markers: 0),
      'mask': mask,
      'unused': signedPng(),
    };
    final api = _Uploads()
      ..firstUpload = () {
        mask.fillRange(0, mask.length, 0);
        data['mask'] = signedPng();
      };
    final uploads = await WorkflowTemplateManager().uploadInputImages(
      api: api,
      template: _template,
      imageData: data,
    );
    expect(uploads, {'source': 'upload-1', 'mask': 'upload-2'});
    expect(api.sent.first, orderedEquals(jpeg(markers: 0)));
    expect(api.sent.last, orderedEquals(ordinaryPng()));
    expect(() => api.sent.last[0] = 0, throwsUnsupportedError);
  });
}
