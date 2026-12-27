import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';

class _Client extends Mock implements LfnClient {}

class _Session extends Mock implements LfnSession {}

CreatorJson _item(
  String id, {
  String status = 'approved',
  int owner = 8,
  bool masked = false,
}) => {
  'id': id,
  'ownerId': owner,
  'title': id,
  'status': status,
  'publicationVersion': 'v2',
  'likes': 7,
  'uses': 4,
  'imageUrl': masked ? '' : '/api/gallery/$id/image',
  'thumbnailUrl': masked ? '' : '/api/gallery/$id/image?variant=thumbnail',
};

void main() {
  late LfnCreatorService service;
  late _Session session;
  late _Client client;
  setUp(() {
    client = _Client();
    session = _Session();
    when(() => session.client).thenReturn(client);
    when(() => session.ownerId).thenReturn('8');
    service = LfnCreatorService(session);
  });

  test(
    'scopes owner, honors the server mask, never treats missing metrics as zero',
    () async {
      when(() => client.get('/api/gallery/mine')).thenAnswer(
        (_) async => {
          'items': [
            _item('published'),
            _item('masked', masked: true, status: 'pending'),
          ],
        },
      );
      final data = await service.mine();
      expect(data.byId['masked']!.thumbnail, isNull);
      expect(data.byId['masked']!.canEdit, isFalse);
      expect(data.byId['published']!.canEdit, isTrue);
      expect(data.total(CreatorMetric.likes), 14);
      expect(data.total(CreatorMetric.uses, approvedOnly: true), 4);
      expect(data.total(CreatorMetric.downloads), isNull);
      expect(data.top(CreatorMetric.downloads), isEmpty);
      when(() => client.get('/api/gallery/mine')).thenAnswer(
        (_) async => {
          'items': [_item('x', owner: 9)],
        },
      );
      await expectLater(service.mine(), throwsA(CreatorIssue.stale));
    },
  );

  test(
    'drops stale response and rejects history owned by another user',
    () async {
      final future = Completer<CreatorJson>();
      when(() => client.get('/api/history')).thenAnswer((_) => future.future);
      final pending = service.history();
      when(
        () => session.checkCurrent(),
      ).thenThrow(const LfnException('session_changed'));
      future.complete({'userId': 8, 'items': []});
      await expectLater(pending, throwsA(isA<LfnException>()));
      when(() => session.checkCurrent()).thenAnswer((_) {});
      when(
        () => client.get('/api/history'),
      ).thenAnswer((_) async => {'userId': 99, 'items': []});
      await expectLater(service.history(), throwsA(CreatorIssue.stale));
    },
  );

  test(
    'strict actions and results, per-ID write lock, no duplicate after ambiguous write',
    () async {
      final item = _item('work');
      final work = CreatorWork.fromJson(item);
      expect(work.action, CreatorAction.withdraw);
      expect(
        CreatorWork.fromJson(_item('a', status: 'withdrawn')).action,
        CreatorAction.resubmit,
      );
      expect(
        CreatorWork.fromJson(_item('a', status: 'rejected')).action,
        CreatorAction.resubmit,
      );
      expect(CreatorWork.fromJson(_item('a', status: 'other')).action, isNull);
      expect(
        () => service.changeStatus(work, CreatorAction.resubmit),
        throwsA(CreatorIssue.stale),
      );
      when(() => client.get('/api/gallery/mine')).thenAnswer(
        (_) async => {
          'items': [item],
        },
      );
      final first = Completer<CreatorJson>();
      when(
        () => client.post('/api/gallery/mine', data: any(named: 'data')),
      ).thenAnswer((_) => first.future);
      final write = service.changeStatus(work, CreatorAction.withdraw);
      await expectLater(
        service.changeStatus(work, CreatorAction.withdraw),
        throwsA(CreatorIssue.busy),
      );
      first.completeError(const LfnException('timeout'));
      await expectLater(write, throwsA(CreatorIssue.unknownResult));
      await expectLater(
        service.changeStatus(work, CreatorAction.withdraw),
        throwsA(CreatorIssue.unknownResult),
      );
      final captured = verify(
        () => client.post('/api/gallery/mine', data: captureAny(named: 'data')),
      ).captured;
      expect(captured, [
        {'action': 'withdraw', 'id': 'work'},
      ]);
      await service.mine();
      when(
        () => client.post('/api/gallery/mine', data: any(named: 'data')),
      ).thenAnswer((_) async => {'item': _item('work', status: 'withdrawn')});
      await service.changeStatus(work, CreatorAction.withdraw);
    },
  );

  test(
    'history is revalidated under the current owner before POST and sends only the selected ID',
    () async {
      final entry = <String, dynamic>{
        'id': 'h',
        'createdAt': '2025-01-01',
        'watermarkStatus': 'embedded',
        'imageUrl': '/api/history/h/image',
        'thumbnailUrl': '/api/history/h/image?variant=thumbnail',
        'parameters': {'prompt': 'rain', 'seed': 4},
      };
      when(() => client.get('/api/history')).thenAnswer(
        (_) async => {
          'userId': 8,
          'items': [entry],
        },
      );
      when(
        () => client.post('/api/gallery', data: any(named: 'data')),
      ).thenAnswer((_) async => {'item': _item('a', status: 'pending')});
      final draft = CreatorSubmission(
        image: null,
        history: (await service.history()).single,
        title: 'work',
        author: 'author',
        source: CreatorSource.lfn,
        rating: CreatorRating.general,
        tagText: '',
        disclosure: const CreatorDisclosure(mode: CreatorMode.full),
      );
      await service.publish(draft);
      final sent =
          verify(
                () => client.post(
                  '/api/gallery',
                  data: captureAny(named: 'data'),
                ),
              ).captured.single
              as CreatorJson;
      expect(sent['historyId'], 'h');
      expect(sent['exposeParameters'], isTrue);
      expect(sent.containsKey('parameters'), isFalse);
      entry['parameters'] = {'prompt': 'different'};
      await expectLater(service.publish(draft), throwsA(CreatorIssue.stale));
      verifyNever(() => client.post('/api/gallery', data: any(named: 'data')));
    },
  );

  test('no retry on rate limits and PATCH supports unstripped full works', () async {
    when(
      () => client.get('/api/gallery/mine'),
    ).thenThrow(const LfnException('rate', status: 429, retryAfter: 20));
    await expectLater(service.mine(), throwsA(isA<LfnException>()));
    await expectLater(service.mine(), throwsA(isA<LfnException>()));
    verify(() => client.get('/api/gallery/mine')).called(1);

    final unstripped = CreatorWork.fromJson({
      ..._item('x'),
      'promptMode': 'full',
      'metadataState': 'readable',
    });
    expect(unstripped.canEdit, isTrue);

    final freshService = LfnCreatorService(session);
    when(() => client.get('/api/gallery/x')).thenAnswer(
      (_) async => {
        'item': {
          ..._item('x'),
          'promptMode': 'full',
          'metadataState': 'readable',
          'parameters': {'prompt': 'sky, rain', 'uc': 'fog'},
        },
      },
    );
    when(
      () => client.patch('/api/gallery/x', data: any(named: 'data')),
    ).thenAnswer((_) async => {'item': _item('x', status: 'pending')});

    await freshService.edit(
      unstripped,
      const CreatorDisclosure(
        mode: CreatorMode.partial,
        lock: true,
        partialPrompt: 'sky',
        partialNegativePrompt: '',
      ),
    );
    final sent =
        verify(
              () => client.patch(
                '/api/gallery/x',
                data: captureAny(named: 'data'),
              ),
            ).captured.single
            as CreatorJson;
    expect(sent['promptMode'], 'partial');
    expect(sent['partialPrompt'], 'sky');
    expect(sent['requireLikeForParameters'], isTrue);
  });

  test('rewards use sourceTotals and origin, not type or recent net sum', () {
    final ledger = CreatorLedger.fromJson({
      'sourceTotals': {'creator-reward': 98.1},
      'transactions': [
        {'type': 'creator-reward', 'origin': 'purchase', 'amount': 8},
        {'type': 'credit', 'origin': 'creator-reward', 'amount': 2},
      ],
    });
    expect(ledger.total, 98.1);
    expect(ledger.rewards.single.amount, 2);
    expect(
      CreatorWallet.fromJson({
        'aff': {'balance': 0},
      }).balance,
      0,
    );
    expect(
      CreatorWallet.fromJson({
        'aff': {'balance': 0},
      }).package,
      isNull,
    );
  });

  test(
    'rank uses exact IDs and known versions; no award inferred from a missing page',
    () {
      final portfolio = CreatorPortfolio([
        CreatorWork.fromJson(_item('work')),
        CreatorWork.fromJson(_item('p', status: 'pending')),
      ]);
      final standings = CreatorStandings.fromJson(
        {
          'boards': [
            {
              'name': 'weekly',
              'pageCount': 4,
              'rows': [
                {'id': 'work', 'ownerId': 9, 'rank': 1},
                {'id': 'work', 'publicationVersion': 'v1', 'rank': 2},
                {'id': 'work', 'unavailable': true, 'rank': 3},
                {'id': 'p', 'rank': 4},
                {'id': 'work', 'rank': 5, 'score': 18, 'reward': 0},
                {'id': 'other', 'title': 'work', 'rank': 6},
              ],
            },
          ],
        },
        portfolio,
        1,
      );
      expect(standings.results.items.single.rank, 5);
      expect(standings.results.items.single.versionConfirmed, isFalse);
      expect(standings.results.pageCount, 4);
    },
  );
}
