import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_generation_api_service.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
import 'package:lfn_launcher/data/models/image/image_stream_chunk.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_client.dart';
import 'package:lfn_launcher/presentation/providers/generation/generation_command.dart';
import 'package:lfn_launcher/presentation/providers/generation/image_generation_coordinator.dart';

// Any call, including retry/lease cleanup on a different transport, fails.
class _Unused extends Fake implements NAIImageGenerationApiService {}

GenerationCommand _command({int batches = 3, int size = 2}) =>
    GenerationCommand(
      runId: 1,
      params: const ImageParams(prompt: 'flower', seed: 8),
      batchCount: batches,
      batchSize: size,
      requestEachImage: true,
      prepareBatch: (index, params) async => params,
    );

void main() {
  test('a paid batch is never split or retried after a partial run', () async {
    final calls = <int>[];
    final first = Uint8List.fromList([1, 2]);
    final second = Uint8List.fromList([3, 4]);
    final coordinator = ImageGenerationCoordinator(
      apiService: _Unused(),
      paidRequest:
          (
            params,
            token, {
            streamPreviewEnabled = true,
            focusedInpaintEnabled = false,
            minimumContextMegaPixels = 88.0,
            focusedSelectionRect,
            focusedContextCrop,
            onPreview,
            onFinalizing,
          }) async {
            calls.add(params.nSamples);
            if (calls.length == 1) return [first, second];
            throw const LfnException('generation_outcome_unknown', status: 504);
          },
      delay: (_) => fail('paid request was retried'),
    );
    final command = _command();
    final events = await coordinator
        .execute(command, coordinator.start(command))
        .toList();
    expect(calls, [2, 2]);
    final saved = events.whereType<GenerationRequestCompleted>().single;
    expect(saved.images.first, same(first));
    expect(saved.images.last, same(second));
    expect(
      events.whereType<GenerationRequestFailed>().single.isTerminal,
      isTrue,
    );
    expect(events.whereType<GenerationCompleted>(), isEmpty);
    expect(events.last, isA<GenerationFailed>());
  });

  test(
    'partial batch keeps verified originals and stops later charges',
    () async {
      var charges = 0;
      final coordinator = ImageGenerationCoordinator(
        apiService: _Unused(),
        paidRequest:
            (
              params,
              token, {
              streamPreviewEnabled = true,
              focusedInpaintEnabled = false,
              minimumContextMegaPixels = 88.0,
              focusedSelectionRect,
              focusedContextCrop,
              onPreview,
              onFinalizing,
            }) async {
              charges++;
              return [Uint8List(1)];
            },
      );
      final command = _command();
      final events = await coordinator
          .execute(command, coordinator.start(command))
          .toList();
      expect(
        events.whereType<GenerationRequestCompleted>().single.images,
        hasLength(1),
      );
      expect(
        (events.last as GenerationFailed).error,
        'LFN: partial_generation',
      );
      expect(charges, 1);
    },
  );

  test('cancelling after a paid batch does not publish a completion', () async {
    var calls = 0;
    final coordinator = ImageGenerationCoordinator(
      apiService: _Unused(),
      paidRequest:
          (
            params,
            token, {
            streamPreviewEnabled = true,
            focusedInpaintEnabled = false,
            minimumContextMegaPixels = 88.0,
            focusedSelectionRect,
            focusedContextCrop,
            onPreview,
            onFinalizing,
          }) async {
            if (++calls == 1) return [Uint8List(2), Uint8List(3)];
            token.cancel();
            throw const LfnException('cancelled');
          },
    );
    final command = _command();
    final events = await coordinator
        .execute(command, coordinator.start(command))
        .toList();
    expect(calls, 2);
    expect(
      events.whereType<GenerationRequestCompleted>().single.images,
      hasLength(2),
    );
    expect(events.whereType<GenerationCompleted>(), isEmpty);
    expect(events.last, isA<GenerationCancelled>());
  });

  for (final count in [0, 3]) {
    test('invalid output count $count stops before any later batch', () async {
      var calls = 0;
      final coordinator = ImageGenerationCoordinator(
        apiService: _Unused(),
        paidRequest:
            (
              params,
              token, {
              streamPreviewEnabled = true,
              focusedInpaintEnabled = false,
              minimumContextMegaPixels = 88.0,
              focusedSelectionRect,
              focusedContextCrop,
              onPreview,
              onFinalizing,
            }) async {
              calls++;
              return List.generate(count, (_) => Uint8List(1));
            },
      );
      final command = _command();
      final events = await coordinator
          .execute(command, coordinator.start(command))
          .toList();
      expect(calls, 1);
      expect(events.whereType<GenerationRequestCompleted>(), isEmpty);
      expect(events.last, isA<GenerationFailed>());
    });
  }

  test('stop cancels only the pending paid call and leaves no retry', () async {
    final started = Completer<void>();
    var charges = 0;
    final coordinator = ImageGenerationCoordinator(
      apiService: _Unused(),
      paidRequest:
          (
            params,
            token, {
            streamPreviewEnabled = true,
            focusedInpaintEnabled = false,
            minimumContextMegaPixels = 88.0,
            focusedSelectionRect,
            focusedContextCrop,
            onPreview,
            onFinalizing,
          }) async {
            charges++;
            started.complete();
            await token.whenCancel;
            throw const LfnException('cancelled');
          },
    );
    final command = _command();
    final handle = coordinator.start(command);
    final result = coordinator.execute(command, handle).toList();
    await started.future;
    expect(coordinator.skipCurrentRequest(handle), isFalse);
    expect((await result).last, isA<GenerationCancelled>());
    expect(charges, 1);
  });

  test(
    'declining confirmation terminates the run without an error event',
    () async {
      var approvals = 0;
      final coordinator = ImageGenerationCoordinator(
        apiService: _Unused(),
        paidRequest:
            (
              params,
              token, {
              streamPreviewEnabled = true,
              focusedInpaintEnabled = false,
              minimumContextMegaPixels = 88.0,
              focusedSelectionRect,
              focusedContextCrop,
              onPreview,
              onFinalizing,
            }) async {
              approvals++;
              token.cancel();
              throw const LfnException('cancelled');
            },
      );
      final command = _command();
      final events = await coordinator
          .execute(command, coordinator.start(command))
          .toList();
      expect(events.whereType<GenerationRequestFailed>(), isEmpty);
      expect(events.last, isA<GenerationCancelled>());
      expect(approvals, 1);
    },
  );

  test(
    'paid streaming emits live previews and finalizing without retries or fallback',
    () async {
      final preview = Uint8List.fromList([10, 20, 30]);
      final finalImage = Uint8List.fromList([40, 50, 60]);
      var calls = 0;
      bool? receivedStreamFlag;
      final coordinator = ImageGenerationCoordinator(
        apiService: _Unused(),
        paidRequest:
            (
              params,
              token, {
              streamPreviewEnabled = false,
              focusedInpaintEnabled = false,
              minimumContextMegaPixels = 88.0,
              focusedSelectionRect,
              focusedContextCrop,
              onPreview,
              onFinalizing,
            }) async {
              calls++;
              receivedStreamFlag = streamPreviewEnabled;
              onPreview?.call(
                preview,
                0.5,
                sampleIndex: 0,
                currentStep: 14,
                totalSteps: 28,
              );
              onFinalizing?.call(0);
              return [finalImage];
            },
        delay: (_) => fail('paid request must never retry'),
      );
      final command = _command(batches: 1, size: 1);
      final events = await coordinator
          .execute(command, coordinator.start(command))
          .toList();
      expect(calls, 1);
      expect(receivedStreamFlag, isTrue);
      final previews = events.whereType<GenerationPreviewReceived>().toList();
      expect(previews, hasLength(1));
      expect(previews.single.bytes, orderedEquals(preview));
      expect(previews.single.progress, 0.5);
      expect(previews.single.currentStep, 14);
      expect(previews.single.totalSteps, 28);
      expect(events.whereType<GenerationImageFinalizing>(), hasLength(1));
      expect(
        events.whereType<GenerationRequestCompleted>().single.images.single,
        same(finalImage),
      );
      expect(events.last, isA<GenerationCompleted>());
    },
  );

  test(
    'paid streaming forwards focused inpaint parameters and focusedPreviewPlacement',
    () async {
      final preview = Uint8List.fromList([11, 22, 33]);
      final finalImage = Uint8List.fromList([44, 55, 66]);
      final placement = FocusedStreamPreviewPlacement(
        sourceImage: Uint8List.fromList([1, 2, 3]),
        maskImage: Uint8List.fromList([4, 5, 6]),
        xPercent: 0.25,
        yPercent: 0.125,
        widthPercent: 0.5,
        heightPercent: 0.75,
      );
      bool? receivedFocused;
      double? receivedMinContext;
      Rect? receivedSelection;
      Rect? receivedCrop;

      final coordinator = ImageGenerationCoordinator(
        apiService: _Unused(),
        paidRequest:
            (
              params,
              token, {
              streamPreviewEnabled = false,
              focusedInpaintEnabled = false,
              minimumContextMegaPixels = 88.0,
              focusedSelectionRect,
              focusedContextCrop,
              onPreview,
              onFinalizing,
            }) async {
              receivedFocused = focusedInpaintEnabled;
              receivedMinContext = minimumContextMegaPixels;
              receivedSelection = focusedSelectionRect;
              receivedCrop = focusedContextCrop;
              onPreview?.call(
                preview,
                0.4,
                sampleIndex: 0,
                currentStep: 8,
                totalSteps: 20,
                focusedPreviewPlacement: placement,
              );
              onFinalizing?.call(0);
              return [finalImage];
            },
      );
      const selection = Rect.fromLTWH(16, 32, 128, 128);
      const crop = Rect.fromLTWH(0, 0, 512, 512);
      final command = GenerationCommand(
        runId: 2,
        params: const ImageParams(prompt: 'flower', seed: 8),
        batchCount: 1,
        batchSize: 1,
        requestEachImage: true,
        prepareBatch: (_, params) async => params,
        focusedInpaintEnabled: true,
        minimumContextMegaPixels: 112.0,
        focusedSelectionRect: selection,
        focusedContextCrop: crop,
      );
      final events = await coordinator
          .execute(command, coordinator.start(command))
          .toList();
      expect(receivedFocused, isTrue);
      expect(receivedMinContext, 112.0);
      expect(receivedSelection, selection);
      expect(receivedCrop, crop);
      final previewEvent = events.whereType<GenerationPreviewReceived>().single;
      expect(previewEvent.focusedPreviewPlacement, same(placement));
      expect(events.last, isA<GenerationCompleted>());
    },
  );
}
