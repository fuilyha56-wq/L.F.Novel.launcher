import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:mocktail/mocktail.dart' show Mock;
import 'package:lfn_launcher/core/lfn/lfn_image_container.dart';
import 'package:lfn_launcher/core/utils/image_share_sanitizer.dart';
import 'package:lfn_launcher/data/services/discord_share_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';
import 'package:lfn_launcher/presentation/providers/discord_share_task_provider.dart';

class _Client extends Fake implements LfnClient {
  @override
  String get origin => 'https://test.invalid';

  final requests = <Uint8List>[];
  final reply = Completer<Uint8List>();

  @override
  Future<({Uint8List bytes, String mimeType})> postImage(
    String path, {
    required Uint8List data,
    required String mimeType,
    int maxBytes = 0,
    CancelToken? cancelToken,
  }) async {
    expect(path, '/api/images/metadata-strip');
    requests.add(data);
    return (bytes: await reply.future, mimeType: 'image/png');
  }
}

class _Session extends Fake implements LfnSession {
  @override
  final _Client client = _Client();
  @override
  String get origin => client.origin;
  @override
  String get ownerId => 'owner';
  @override
  String get accountId => 'account';
  @override
  int get epoch => 1;
  @override
  bool get isCurrent => true;
  @override
  void checkCurrent() {}
}

class _Service extends Mock implements DiscordShareService {
  final images = <SanitizedShareImage>[];
  final calls = <Set<String>>[];
  final results = <Completer<DiscordShareResult>>[];
  @override
  Future<DiscordShareResult> share({
    required DiscordShareSession session,
    required SanitizedShareImage image,
    required Set<String> targetIds,
    required String prompt,
    required String caption,
    required int? width,
    required int? height,
    required bool longPromptAsFile,
  }) {
    images.add(image);
    calls.add(Set.of(targetIds));
    final result = Completer<DiscordShareResult>();
    results.add(result);
    return result.future;
  }
}

DiscordShareSubmission _submission(Uint8List bytes, Set<String> ids) =>
    DiscordShareSubmission(
      session: const DiscordShareSession(
        token: 'test',
        user: DiscordShareUser(id: '1', username: 'tester'),
      ),
      bytes: bytes,
      fileName: 'image.png',
      stripMetadata: true,
      targetIds: ids,
      prompt: 'original prompt',
      caption: '',
      width: 1,
      height: 1,
      longPromptAsFile: false,
    );

Future<void> _flush() => Future<void>.delayed(Duration.zero);

ProviderContainer _createContainer(
  DiscordShareService service, {
  required ShareImagePrepareFunction prepare,
}) {
  return ProviderContainer(
    overrides: [
      discordShareTaskProvider.overrideWith(
        () => DiscordShareTaskNotifier(service: service, prepare: prepare),
      ),
    ],
  );
}

void main() {
  group('LFN share operation', () {
    late _Service service;
    late _Session session;
    late ProviderContainer container;
    late DiscordShareTaskNotifier notifier;
    final source = img.encodePng(img.Image(width: 2, height: 2));
    final output = img.encodePng(
      img.Image(width: 2, height: 2)
        ..textData = {'LFN-Watermark': 'synthetic-proof'},
    );

    setUp(() {
      expect(LfnImageContainer.hasStripResponseCarrier(output), isTrue);
      service = _Service();
      session = _Session();
      container = ProviderContainer(
        overrides: [
          lfnSessionProvider.overrideWith((ref) => session),
          discordShareTaskProvider.overrideWith(
            () => DiscordShareTaskNotifier(service: service),
          ),
        ],
      );
      container.read(lfnSessionProvider);
      notifier = container.read(discordShareTaskProvider.notifier);
    });
    tearDown(() => container.dispose());

    test('manual retries reuse only the final stripped image', () async {
      session.client.reply.complete(output);
      notifier.submit(_submission(source, {'one', 'two'}));
      await _flush();
      expect(session.client.requests.single, orderedEquals(source));
      expect(service.images.single.bytes, orderedEquals(output));
      service.results.single.complete(
        const DiscordShareResult(
          deliveredTargets: ['One'],
          failedTargets: ['Two'],
          failedTargetIds: ['two'],
        ),
      );
      await _flush();
      notifier.retry();
      await _flush();
      expect(service.calls.last, {'two'});
      expect(service.images.last, same(service.images.first));
      expect(session.client.requests, hasLength(1));
      service.results.last.complete(
        const DiscordShareResult(deliveredTargets: ['Two'], failedTargets: []),
      );
      await _flush();
      expect(notifier.state?.canRetry, isFalse);
    });

    test('session replacement during stripping discards the reply', () async {
      final previous = session;
      notifier.submit(_submission(source, {'one'}));
      await _flush();
      expect(previous.client.requests, hasLength(1));
      session = _Session();
      container.invalidate(lfnSessionProvider);
      expect(container.read(lfnSessionProvider), same(session));
      previous.client.reply.complete(output);
      await _flush();
      notifier.retry();
      await _flush();
      expect(previous.client.requests.single, orderedEquals(source));
      expect(service.calls, isEmpty);
      expect(session.client.requests, isEmpty);
      expect(notifier.state, isNull);
    });
  });

  test(
    'snapshot survives caller changes and partial retry sends only failed IDs',
    () async {
      final service = _Service();
      Uint8List? prepared;
      final container = _createContainer(
        service,
        prepare: (bytes, {required fileName, required stripMetadata}) async {
          prepared = bytes;
          return SanitizedShareImage(
            bytes: bytes,
            fileName: fileName,
            mimeType: 'image/png',
          );
        },
      );
      addTearDown(container.dispose);
      final notifier = container.read(discordShareTaskProvider.notifier);
      final bytes = Uint8List.fromList([1, 2, 3]);
      final ids = {'first', 'second'};
      final snapshot = _submission(bytes, ids);
      bytes[0] = 9;
      ids.clear();
      notifier.submit(snapshot);
      await _flush();
      expect(prepared, orderedEquals([1, 2, 3]));
      expect(service.calls.single, {'first', 'second'});
      expect(notifier.state!.running, isTrue);
      expect(
        () => notifier.submit(snapshot),
        throwsA(isA<DiscordShareException>()),
      );
      service.results.first.complete(
        const DiscordShareResult(
          deliveredTargets: ['First'],
          failedTargets: ['Second'],
          failedTargetIds: ['second'],
        ),
      );
      await _flush();
      expect(notifier.state!.canRetry, isTrue);
      notifier.retry();
      await _flush();
      expect(service.calls.last, {'second'});
      service.results.last.complete(
        const DiscordShareResult(
          deliveredTargets: ['Second'],
          failedTargets: [],
        ),
      );
      await _flush();
      expect(notifier.state!.canRetry, isFalse);
      notifier.retry();
      expect(service.calls, hasLength(2));
    },
  );

  test(
    'rate limit retains manual retry and never automatically resends',
    () async {
      final service = _Service();
      final container = _createContainer(
        service,
        prepare: (bytes, {required fileName, required stripMetadata}) async =>
            SanitizedShareImage(
              bytes: bytes,
              fileName: fileName,
              mimeType: 'image/png',
            ),
      );
      addTearDown(container.dispose);
      final notifier = container.read(discordShareTaskProvider.notifier);
      notifier.submit(_submission(Uint8List(1), {'first'}));
      await _flush();
      service.results.single.completeError(
        const DiscordShareException(
          code: 'rate_limited',
          message: 'limited',
          retryAfter: Duration(seconds: 5),
        ),
      );
      await _flush();
      expect(notifier.state!.retrySeconds, 5);
      notifier.retry();
      await _flush();
      expect(service.calls, hasLength(1));
      expect(notifier.state!.error, isA<DiscordShareException>());
    },
  );

  test(
    'disposing owner during image preparation does not begin a send',
    () async {
      final service = _Service();
      final prepared = Completer<SanitizedShareImage>();
      final container = _createContainer(
        service,
        prepare: (bytes, {required fileName, required stripMetadata}) =>
            prepared.future,
      );
      final notifier = container.read(discordShareTaskProvider.notifier);
      notifier.submit(_submission(Uint8List(1), {'first'}));
      container.dispose();
      prepared.complete(
        SanitizedShareImage(
          bytes: Uint8List(1),
          fileName: 'image.png',
          mimeType: 'image/png',
        ),
      );
      await _flush();
      expect(service.calls, isEmpty);
    },
  );

  test('a share in flight survives a rebuilt share service', () async {
    final services = <_Service>[];
    final container = ProviderContainer(
      overrides: [
        discordShareServiceProvider.overrideWith((ref) {
          final service = _Service();
          services.add(service);
          return service;
        }),
        discordShareTaskProvider.overrideWith(
          () => DiscordShareTaskNotifier(
            prepare:
                (bytes, {required fileName, required stripMetadata}) async =>
                    SanitizedShareImage(
                      bytes: bytes,
                      fileName: fileName,
                      mimeType: 'image/png',
                    ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(discordShareTaskProvider, (_, _) {});
    final notifier = container.read(discordShareTaskProvider.notifier);
    notifier.submit(_submission(Uint8List.fromList([1]), {'first'}));
    await _flush();

    container.invalidate(discordShareServiceProvider);
    container.read(discordShareServiceProvider);
    await _flush();
    expect(container.read(discordShareTaskProvider)?.running, isTrue);

    services.first.results.single.complete(
      const DiscordShareResult(
        deliveredTargets: [],
        failedTargets: ['First'],
        failedTargetIds: ['first'],
      ),
    );
    await _flush();
    notifier.retry();
    await _flush();
    expect(services.expand((service) => service.calls), [
      {'first'},
      {'first'},
    ]);
  });
}
