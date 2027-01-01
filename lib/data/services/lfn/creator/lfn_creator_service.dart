import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../artifacts/lfn_artifacts.dart';
import '../lfn_session.dart';
import 'creator_media.dart';
import 'creator_models.dart';
import 'creator_submission.dart';

export 'creator_media.dart';
export 'creator_models.dart';
export 'creator_prompt_subset.dart';
export 'creator_submission.dart';

/// A single instance per signed-in session. Never retries a non-idempotent
/// operation, follows a remote image URL, or caches a private response on disk.
class LfnCreatorService {
  LfnCreatorService(this.session);
  final LfnSession session;
  final _writing = <String>{};
  final _uncertain = <String>{};
  DateTime? _retryAfter;

  void _owner(Object? id) {
    if (id == null || id.toString() != session.ownerId) {
      throw CreatorIssue.stale;
    }
  }

  Future<T> _call<T>(Future<T> Function() load) async {
    session.checkCurrent();
    final remaining = _retryAfter?.difference(DateTime.now());
    if (remaining != null && remaining > Duration.zero) {
      throw LfnException(
        'rate_limited',
        status: 429,
        retryAfter: remaining.inSeconds + 1,
      );
    }
    try {
      final data = await load();
      session.checkCurrent();
      return data;
    } on LfnException catch (error) {
      if (error.status == 429) {
        _retryAfter = DateTime.now().add(
          Duration(seconds: (error.retryAfter ?? 1).clamp(1, 86400).toInt()),
        );
      }
      rethrow;
    }
  }

  Future<CreatorJson> _get(String path, {int? page}) => _call(
    () => page == null
        ? session.client.get(path)
        : session.client.get(path, query: {'page': page}),
  );

  Future<CreatorPortfolio> mine() => _portfolio(recheck: true);

  Future<CreatorPortfolio> _portfolio({required bool recheck}) async {
    final outstanding = recheck ? _uncertain.toSet() : const <String>{};
    final data = await _get('/api/gallery/mine');
    final works = <CreatorWork>[];
    for (final row in creatorRows(data['items'])) {
      _owner(row['ownerId']);
      works.add(CreatorWork.fromJson(row));
    }
    _uncertain.removeAll(outstanding);
    return CreatorPortfolio(works);
  }

  Future<List<CreatorHistory>> history() async {
    final data = await _get('/api/history');
    _owner(data['userId']);
    return creatorRows(data['items'])
        .map(CreatorHistory.fromJson)
        .where((entry) => entry.thumbnail != null)
        .toList(growable: false);
  }

  Future<Uint8List> thumbnail(String path, CancelToken token) {
    if (!RegExp(
      r'^/api/(gallery|history)/[^/\\?#]+/image\?variant=thumbnail$',
    ).hasMatch(path)) {
      throw const FormatException();
    }
    return _call(() => session.client.bytes(path, cancelToken: token));
  }

  Future<CreatorOptions> options() async =>
      CreatorOptions.fromJson(await _get('/api/gallery/submission-options'));

  Future<void> refreshVisibility() async {
    // Refresh only. Never change the gallery's preferences to reveal a preview.
    await _get('/api/gallery/preference');
  }

  Future<CreatorPage<CreatorCampaign>> campaigns(int page) async {
    final data = await _get('/api/activities', page: page);
    return CreatorPage(
      creatorRows(data['items']).map(CreatorCampaign.fromJson).toList(),
      data['page'] as int,
      data['pageCount'] as int,
    );
  }

  Future<CreatorStandings> standings(
    String id,
    CreatorPortfolio portfolio,
    int page, {
    String? period,
  }) async {
    final path = '/api/activities/${Uri.encodeComponent(creatorId(id))}';
    final data = await _call(
      () => session.client.get(
        path,
        query: {'page': page, 'period': ?period},
      ),
    );
    if (period != null && creatorObject(data['week'])['endsAt'] != period) {
      throw CreatorIssue.stale;
    }
    if (creatorObject(data['campaign'])['id'] != id) {
      throw const FormatException();
    }
    return CreatorStandings.fromJson(data, portfolio, page);
  }

  Future<CreatorWallet> wallet() async =>
      CreatorWallet.fromJson(await _get('/api/wallet'));
  Future<CreatorLedger> ledger() async {
    final data = await _get('/api/aff/ledger');
    _owner(data['userId']);
    return CreatorLedger.fromJson(data);
  }

  Future<CreatorUsage> usage(int page) async =>
      CreatorUsage.fromJson(await _get('/api/usage', page: page));

  Future<void> _exclusive(String key, Future<void> Function() operation) async {
    session.checkCurrent();
    if (_uncertain.contains(key)) throw CreatorIssue.unknownResult;
    if (!_writing.add(key)) throw CreatorIssue.busy;
    try {
      await operation();
    } finally {
      _writing.remove(key);
    }
  }

  Future<void> _send(
    String key,
    Future<CreatorJson> Function() request,
    CreatorStatus expected, {
    String? id,
  }) async {
    try {
      final response = await _call(request);
      final item = creatorObject(response['item']);
      final returnedId = creatorId(item['id']);
      if (item['ownerId']?.toString() == session.ownerId &&
          (id == null || returnedId == id) &&
          item['status'] == expected.name) {
        return;
      }
    } on LfnException catch (error) {
      if (error.status != null && error.status != 408 && error.status! < 500) {
        rethrow;
      }
    } on CreatorIssue {
      rethrow;
    } on Exception {
      // A timeout or malformed success body is not proof that no write occurred.
    }
    _uncertain.add(key);
    throw CreatorIssue.unknownResult;
  }

  Future<void> changeStatus(
    CreatorWork work,
    CreatorAction action, {
    String note = '',
  }) {
    _owner(work.owner);
    if (work.action != action) throw CreatorIssue.stale;
    if (note.trim().length > 500) throw CreatorIssue.note;
    final data = {
      'id': work.id,
      'action': action.name,
      if (action == CreatorAction.resubmit && note.trim().isNotEmpty)
        'note': note.trim(),
    };
    return _exclusive(work.id, () async {
      final latest = (await _portfolio(recheck: false)).byId[work.id];
      if (latest == null ||
          latest.status != work.status ||
          latest.version != work.version ||
          latest.submittedAt != work.submittedAt) {
        throw CreatorIssue.stale;
      }
      await _send(
        work.id,
        () => session.client.post('/api/gallery/mine', data: data),
        action == CreatorAction.withdraw
            ? CreatorStatus.withdrawn
            : CreatorStatus.pending,
        id: work.id,
      );
    });
  }

  Future<CreatorPrompts?> publication(CreatorWork work) async {
    _owner(work.owner);
    if (!work.canEdit) throw CreatorIssue.stale;
    final data = await _get('/api/gallery/${Uri.encodeComponent(work.id)}');
    final item = creatorObject(data['item']);
    _owner(item['ownerId']);
    final latest = CreatorWork.fromJson(item);
    if (latest.id != work.id ||
        latest.version != work.version ||
        latest.submittedAt != work.submittedAt ||
        latest.status != work.status) {
      throw CreatorIssue.stale;
    }
    // After a partial publication, returned roles no longer have their original
    // indexes. Never guess those indexes when offering another partial edit.
    if (latest.mode != CreatorMode.full) return null;
    return CreatorPrompts.read(creatorObject(item['parameters']));
  }

  Future<void> edit(CreatorWork work, CreatorDisclosure disclosure) =>
      _exclusive(work.id, () async {
        final prompts = await publication(work);
        if (work.upscaled && !disclosure.upscaled) {
          throw CreatorIssue.disclosure;
        }
        final fields = disclosure.fields(
          prompts: prompts,
          allowManualPartial: work.readable || work.mode.exposes,
        );
        await _send(
          work.id,
          () => session.client.patch(
            '/api/gallery/${Uri.encodeComponent(work.id)}',
            data: fields,
          ),
          CreatorStatus.pending,
          id: work.id,
        );
      });

  Future<CreatorImage> capture(Uint8List bytes, {bool deep = true}) =>
      _call(() => CreatorImage.capture(bytes, LfnArtifacts.isProtected, deep: deep));

  /// Called only after the user confirms the preview, target account, any
  /// verification upload, original proof and public disclosure together.
  Future<void> publish(CreatorSubmission submission) =>
      _exclusive('', () async {
        final activities = submission.proof == null
            ? const <CreatorCampaign>[]
            : (await options()).activities;
        final request = submission.request(activities);
        final chosen = submission.history;
        if (chosen != null) {
          final latest = (await history())
              .where((item) => item.id == chosen.id)
              .firstOrNull;
          if (latest == null ||
              latest.created != chosen.created ||
              latest.protected != chosen.protected ||
              latest.upscaled != chosen.upscaled ||
              latest.prompts?.main != chosen.prompts?.main ||
              !listEquals(
                latest.prompts?.characters,
                chosen.prompts?.characters,
              )) {
            throw CreatorIssue.stale;
          }
        }
        // Server moderated gallery uploads (`stripGalleryMetadata` with
        // `discardInvalidWatermark: true`) intentionally accept edited or
        // watermark-modified main artworks (especially for proof boards). Only
        // enforce strict original verification on the unmodified activity proof.
        final proof = submission.proof;
        if (proof != null && proof.protected) {
          try {
            final checked = await _call(
              () => LfnArtifacts.verifyOriginal(session, proof.bytes),
            );
            if (!listEquals(checked, proof.bytes)) throw CreatorIssue.verify;
          } on LfnException {
            rethrow;
          } catch (_) {
            throw CreatorIssue.verify;
          }
        }
        await _send(
          '',
          () => session.client.post('/api/gallery', data: request),
          CreatorStatus.pending,
        );
      });
}
