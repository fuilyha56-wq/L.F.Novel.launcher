import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/datasources/remote/nai_image_generation_api_service.dart';
import 'package:lfn_launcher/data/models/image/image_params.dart';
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
      paidRequest: (params, token) async {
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
        paidRequest: (params, token) async {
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
      paidRequest: (params, token) async {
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
        paidRequest: (params, token) async {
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
      paidRequest: (params, token) async {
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
        paidRequest: (params, token) async {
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
}
