import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:nai_launcher/core/lfn/tile_layout_v2.dart';

import '../artifacts/lfn_artifacts.dart';
import '../lfn_billing.dart';
import '../lfn_session.dart';
import '../models/lfn_models.dart';
import 'lfn_pending_tile.dart';
import 'lfn_tile_job.dart';
import 'lfn_tile_plan.dart';
import 'lfn_tile_quote.dart';
import 'lfn_tile_transfer.dart';

export 'lfn_tile_job.dart' show TileJob, TileProgress, TileStage;
export 'lfn_tile_plan.dart';
export 'lfn_tile_quote.dart';
export 'lfn_tile_transfer.dart' show LfnTileSource;

/// The page and the Agent use the same per-account journal and in-flight guard.
/// A lost acceptance or a failed save must never become a second paid request.
class LfnTiledService {
  LfnTiledService(
    this.session, {
    TileJournal? journal,
    PendingTileOriginal? pendingOriginal,
    Future<String> Function(LfnSession, Uint8List)? saveOriginal,
    Future<void> Function(LfnSession, TileJob)? registerOriginal,
    Future<void> Function(LfnSession, TileJob, bool)? checkReceipt,
    Future<void> Function(Duration)? wait,
  }) : _journal =
           journal ??
           TileJournal(
             hashString(
               jsonEncode([session.origin, session.accountId, session.ownerId]),
             ),
           ),
       _pendingOriginal = pendingOriginal ?? const PendingTileOriginal(),
       _saveOriginal = saveOriginal ?? LfnArtifacts.saveOriginal,
       _registerOriginal = registerOriginal ?? registerTileOriginal,
       _checkReceipt = checkReceipt ?? checkTileReceipt,
       _wait = wait ?? Future<void>.delayed;

  final LfnSession session;

  /// Only the UI instance toggles this. Detaching never sends a DELETE.
  bool observing = true;
  final TileJournal _journal;
  final PendingTileOriginal _pendingOriginal;
  final Future<String> Function(LfnSession, Uint8List) _saveOriginal;
  final Future<void> Function(LfnSession, TileJob) _registerOriginal;
  final Future<void> Function(LfnSession, TileJob, bool) _checkReceipt;
  final Future<void> Function(Duration) _wait;
  static final _active = <String>{};
  LfnClient get _client => session.client;

  static Map<String, dynamic> normalizeParameters(
    Map<String, dynamic> parameters,
  ) => LfnTileParameters.normalize(parameters);

  Future<TileJob?> pending() async {
    session.checkCurrent();
    final saved = await _journal.load();
    session.checkCurrent();
    if (saved != null &&
        saved.id != null &&
        saved.id != saved.expectedId(session.ownerId)) {
      throw const LfnException('tiled_journal');
    }
    return saved;
  }

  /// Explicit dismissal also discards the local pending verification buffer.
  /// Never cancel a remote job, delete a verified original or issue an ACK here.
  Future<void> forget(String key) => _exclusive(() async {
    final job = await pending();
    if (job != null && job.key == key) await _clearDelivery(job);
  });

  Future<void> _clearDelivery(TileJob job) async {
    if (job.awaitingVerification) {
      await _pendingOriginal.clear(_journal.scope, job);
      session.checkCurrent();
    }
    await _journal.clear();
  }

  Future<T> _exclusive<T>(Future<T> Function() work) async {
    session.checkCurrent();
    if (!_active.add(_journal.scope)) throw const LfnException('tiled_busy');
    try {
      return await work();
    } finally {
      _active.remove(_journal.scope);
    }
  }

  void _check(CancelToken? token) {
    session.checkCurrent();
    if (token?.isCancelled == true) throw const LfnException('tiled_cancelled');
  }

  Future<LfnTileQuote> estimate({
    required LfnTilePlan plan,
    required Map<String, dynamic> parameters,
    CancelToken? cancelToken,
  }) => _quote(plan.total, normalizeParameters(parameters), cancelToken);

  Future<LfnTileQuote> estimateResume(TileJob job, {CancelToken? cancelToken}) {
    if (!job.resumable) throw const LfnException('tiled_expired');
    return _quote(job.remaining, job.parameters, cancelToken);
  }

  Future<LfnTileQuote> _quote(
    int count,
    Map<String, dynamic> params,
    CancelToken? token,
  ) async {
    _check(token);
    // A retained archive may already contain every purchased tile (stitch
    // failed). Only an explicit continuation can reach this zero-work path.
    if (count == 0) {
      return const LfnTileQuote(
        requests: 0,
        packageAff: 0,
        personalAff: 0,
        anlas: 0,
      );
    }
    final billing = await LfnBilling.load(session, cancelToken: token);
    _check(token);
    return LfnTileQuote.calculate(
      pricing: billing.pricing,
      wallet: billing.wallet,
      parameters: params,
      requests: count,
    );
  }

  Future<int> _preflight(
    int count,
    Map<String, dynamic> params,
    int concurrency,
    LfnTileQuote? approved,
    CancelToken? token,
  ) async {
    _check(token);
    if (concurrency < 1 || concurrency > 30) {
      throw const LfnException('tiled_parameters');
    }
    final identity = await _client.identity();
    _check(token);
    if (identity.ownerId != session.ownerId) {
      throw const LfnException('session_changed');
    }
    final models = await loadLfnModels(session);
    if (!models.contains(params['model'])) {
      throw const LfnException('tiled_model');
    }
    _check(token);
    final response = await _client.get(
      '/api/image-capacity',
      cancelToken: token,
    );
    final cap = LfnTileParameters.capacity(response, params);
    final quote = await _quote(count, params, token);
    if (approved == null || !approved.sameCharge(quote)) {
      throw const LfnException('tiled_price_changed');
    }
    return math.min(cap, concurrency);
  }

  /// Agent entry. The caller owns explicit payment confirmation.
  Future<String> run({
    required Uint8List source,
    required int scale,
    required Map<String, dynamic> parameters,
    void Function(int done, int total)? onProgress,
    CancelToken? cancelToken,
    LfnTileQuote? approvedQuote,
  }) async {
    _check(cancelToken);
    return runSource(
      source: await LfnTileSource.fromBytes(source),
      scale: scale,
      parameters: parameters,
      cancelToken: cancelToken,
      approvedQuote: approvedQuote,
      onStatus: (p) => onProgress?.call(p.completed, p.total),
    );
  }

  Future<String> runSource({
    required LfnTileSource source,
    required int scale,
    required Map<String, dynamic> parameters,
    int concurrency = 2,
    LfnTileQuote? approvedQuote,
    CancelToken? cancelToken,
    void Function(TileProgress)? onStatus,
  }) => _exclusive(() async {
    final plan = source.plan(scale);
    final frozen = normalizeParameters(parameters);
    if (approvedQuote == null || approvedQuote.requests != plan.total) {
      throw const LfnException('tiled_price_changed');
    }
    if (await pending() != null) throw const LfnException('tiled_pending');
    _check(cancelToken);
    onStatus?.call((
      stage: TileStage.uploading,
      completed: 0,
      total: plan.total,
      failed: 0,
      retrying: 0,
      retryAfter: 0,
    ));
    try {
      final id = await source.upload(session, cancelToken);
      final workers = await _preflight(
        plan.total,
        frozen,
        concurrency,
        approvedQuote,
        cancelToken,
      );
      final job = TileJob(
        plan: plan,
        body: {
          'sourceId': id,
          'scale': scale,
          'layoutVersion': TileLayoutV2.layoutVersion,
          'concurrency': workers,
          'parameters': frozen,
        },
      );
      return await _drive(job, cancelToken, onStatus, submit: true);
    } on LfnException catch (e) {
      if (e.code == 'cancelled') throw const LfnException('tiled_cancelled');
      rethrow;
    }
  });

  /// Never creates a job. Re-attach to a running task, deliver a completed
  /// original, or retry only the ACK for a file which is already on disk.
  Future<String> reconnect({
    required String key,
    CancelToken? cancelToken,
    void Function(TileProgress)? onStatus,
  }) => _exclusive(() async {
    final job = await _require(key);
    _check(cancelToken);
    if (!job.terminal) {
      // Show the last durable progress (and cancel action) even if the first
      // snapshot is rate limited or the server is still discovering the job.
      final stage = job.id == null
          ? TileStage.submitting
          : job.status == 'queued'
          ? TileStage.queued
          : TileStage.running;
      onStatus?.call(job.progress(stage));
    }
    return _drive(job, cancelToken, onStatus);
  });

  /// The only path which can create a successor, after renewed user approval.
  Future<String> resume({
    required String key,
    required LfnTileQuote approvedQuote,
    CancelToken? cancelToken,
    void Function(TileProgress)? onStatus,
  }) => _exclusive(() async {
    final old = await _require(key);
    if (!old.resumable) throw const LfnException('tiled_expired');
    await _snapshot(old, cancelToken);
    if (old.status == 'done') return _deliver(old, onStatus);
    if (!old.resumable) throw const LfnException('tiled_expired');
    final concurrency = await _preflight(
      old.remaining,
      old.parameters,
      old.body['concurrency'] as int,
      approvedQuote,
      cancelToken,
    );
    return _drive(
      old.continuation(concurrency),
      cancelToken,
      onStatus,
      submit: true,
      previous: old,
    );
  });

  Future<TileJob> _require(String key) async {
    final job = await pending();
    if (job == null || key != job.key) {
      throw const LfnException('tiled_expired');
    }
    return job;
  }

  Future<String> _drive(
    TileJob job,
    CancelToken? token,
    void Function(TileProgress)? report, {
    bool submit = false,
    TileJob? previous,
  }) async {
    if (submit) {
      _check(token);
      if (!observing) throw const LfnException('tiled_detached');
      await _journal.save(job);
      // No POST has started yet. Restore the old pointer instead of looking
      // for a non-existent remote job if the observer left during the write.
      try {
        report?.call(job.progress(TileStage.submitting));
        _check(token);
        if (!observing) throw const LfnException('tiled_detached');
      } catch (_) {
        await _restore(previous);
        rethrow;
      }
    }
    try {
      if (submit) {
        await _submit(job, token, previous);
      } else if (job.id == null) {
        await _discover(job);
      }
      if (!job.terminal) await _poll(job, token, report);
      if (job.status == 'done') return await _deliver(job, report);
      throw LfnException(
        job.status == 'cancelled' ? 'tiled_cancelled' : 'tiled_failed',
      );
    } on LfnException {
      if (token?.isCancelled == true && !job.terminal && session.isCurrent) {
        report?.call(job.progress(TileStage.cancelling));
        // Ignore any partially parsed event or cursor that never made it to
        // the journal. A definitive rejection may have restored the parent.
        final checkpoint = await pending();
        if (checkpoint == null || checkpoint.key != job.key) rethrow;
        job = checkpoint;
        if (job.id == null) await _discover(job);
        if (!job.terminal) await _cancel(job);
        if (job.status == 'done') return _deliver(job, report);
        throw LfnException(
          job.status == 'cancelled' ? 'tiled_cancelled' : 'tiled_failed',
        );
      }
      rethrow;
    }
  }

  Future<void> _restore(TileJob? previous) =>
      previous == null ? _journal.clear() : _journal.save(previous);

  Future<void> _submit(
    TileJob job,
    CancelToken? token,
    TileJob? previous,
  ) async {
    final headers = {
      ...job.headers,
      'X-LFN-Background': '1',
      'Idempotency-Key': job.key,
    };
    // Never replay a paid POST after the server's 3-minute recovery window.
    // Leave margin for the full 45-second request and clock/network skew.
    final started = Stopwatch()..start();
    const retryWindow = Duration(minutes: 2);
    for (var attempt = 0; attempt < 3; attempt++) {
      _check(token);
      if (!observing) throw const LfnException('tiled_detached');
      if (started.elapsed >= retryWindow) break;
      final request = CancelToken();
      final timer = Timer(const Duration(seconds: 45), request.cancel);
      try {
        // Keep acceptance alive through a cancel click to obtain the server id.
        final result = await _client.post(
          tileEndpoint,
          data: job.body,
          headers: headers,
          cancelToken: request,
        );
        session.checkCurrent();
        job.accept(result, owner: session.ownerId);
        await _journal.save(job);
        return;
      } on LfnException catch (e) {
        // An explicit first-attempt admission rejection did not create a job.
        // In particular a 409 during archive settlement must preserve the
        // parent. A rejection *after* an ambiguous attempt proves nothing.
        if (attempt == 0 &&
            session.isCurrent &&
            e.status != null &&
            e.status! >= 400 &&
            e.status! < 500 &&
            e.status != 408 &&
            (e.status != 409 || previous != null)) {
          await _restore(previous);
          rethrow;
        }
        if (!_transient(e) && !(e.code == 'cancelled' && request.isCancelled)) {
          rethrow;
        }
        if (attempt < 2) {
          final wait = _backoff(e);
          if (started.elapsed + wait >= retryWindow) break;
          await _delay(wait, token);
        }
      } finally {
        timer.cancel();
      }
    }
    await _discover(job);
  }

  Future<void> _discover(TileJob job) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      session.checkCurrent();
      final result = await _client.get(tileJobs, headers: job.headers);
      session.checkCurrent();
      if ('${result['ownerId']}' != session.ownerId ||
          result['jobs'] is! List) {
        throw const LfnException('tiled_protocol');
      }
      for (final item in (result['jobs'] as List).whereType<Map>()) {
        if (item['key'] == job.key ||
            (job.body['resumeJobId'] != null &&
                item['resumeOf'] == job.body['resumeJobId'])) {
          job.accept(item, owner: session.ownerId);
          await _journal.save(job);
          return;
        }
      }
      // The server excludes jobs older than the tab recovery window from the
      // list, but still permits the original observer to follow a live job.
      // The owner, endpoint and idempotency key determine its exact ID.
      if (attempt == 0 || attempt == 3) {
        try {
          await _snapshot(job, null);
          return;
        } on LfnException catch (e) {
          if (e.status != 404) rethrow;
        }
      }
      if (attempt < 3) await _wait(const Duration(milliseconds: 500));
    }
    throw const LfnException('tiled_uncertain');
  }

  static bool _transient(LfnException e) =>
      const {'network', 'timeout'}.contains(e.code) ||
      e.status == 408 ||
      e.status == 429 ||
      ((e.status ?? 0) >= 500 && e.status != 507);
  static Duration _backoff(LfnException e) => Duration(
    milliseconds: math.max(1500, (e.retryAfter ?? 0).clamp(0, 3600) * 1000),
  );

  Future<void> _delay(Duration time, CancelToken? token) async {
    var left = time;
    while (left > Duration.zero) {
      _check(token);
      if (!observing) throw const LfnException('tiled_detached');
      final step = left > const Duration(milliseconds: 400)
          ? const Duration(milliseconds: 400)
          : left;
      await _wait(step);
      left -= step;
    }
  }

  Future<void> _snapshot(TileJob job, CancelToken? token) async {
    _check(token);
    final data = await _client.get(
      tileJobs,
      headers: job.headers,
      query: {
        'job': job.id ?? job.expectedId(session.ownerId),
        'after': job.cursor,
      },
      cancelToken: token,
    );
    session.checkCurrent();
    final old = (job.id, job.cursor, job.status, job.acknowledged);
    job.consume(data, owner: session.ownerId);
    if (old != (job.id, job.cursor, job.status, job.acknowledged)) {
      await _journal.save(job);
    }
    session.checkCurrent();
  }

  Future<void> _poll(
    TileJob job,
    CancelToken? token,
    void Function(TileProgress)? report,
  ) async {
    var failures = 0;
    while (!job.terminal) {
      if (!observing) throw const LfnException('tiled_detached');
      try {
        await _snapshot(job, token);
        failures = 0;
      } on LfnException catch (e) {
        if (!_transient(e) || ++failures > 6) rethrow;
        await _delay(_backoff(e), token);
        continue;
      }
      report?.call(
        job.progress(
          job.status == 'queued' ? TileStage.queued : TileStage.running,
        ),
      );
      if (!job.terminal) await _delay(const Duration(milliseconds: 800), token);
    }
  }

  /// Returns the verified local result if the job finished ahead of DELETE.
  Future<String?> cancelPending(
    String key, {
    void Function(TileProgress)? onStatus,
  }) => _exclusive<String?>(() async {
    final job = await _require(key);
    onStatus?.call(job.progress(TileStage.cancelling));
    if (job.id == null) await _discover(job);
    if (!job.terminal) await _cancel(job);
    if (job.status == 'done') return _deliver(job, onStatus);
    if (job.status != 'cancelled') throw const LfnException('tiled_failed');
    return null;
  });

  Future<void> _cancel(TileJob job) async {
    session.checkCurrent();
    // A lost DELETE response is not proof of failure or cancellation. Read
    // the same job until its terminal state is confirmed; never re-submit.
    try {
      await _client.delete(
        tileJobs,
        headers: job.headers,
        query: {'job': job.id},
      );
    } on LfnException catch (e) {
      if (!_transient(e) || e.status == 429) rethrow;
    }
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        await _snapshot(job, null);
        if (job.terminal) return;
      } on LfnException catch (e) {
        if (!_transient(e)) rethrow;
        if (attempt < 4) await _delay(_backoff(e), null);
        continue;
      }
      if (attempt < 4) await _wait(const Duration(milliseconds: 500));
    }
    throw const LfnException('tiled_uncertain');
  }

  Future<String> _saveDownloaded(
    TileJob job,
    String url,
    void Function(TileProgress)? report,
  ) async {
    report?.call(job.progress(TileStage.downloading));
    session.checkCurrent();
    final cached = job.awaitingVerification
        ? await _pendingOriginal.read(_journal.scope, job)
        : null;
    session.checkCurrent();
    final bytes =
        cached ??
        (await _client.bytes(url, headers: job.headers)).asUnmodifiableView();
    session.checkCurrent();
    if (cached == null) await validateTileOriginal(job, bytes);
    session.checkCurrent();
    report?.call(job.progress(TileStage.saving));
    session.checkCurrent();
    try {
      // Apply the issuer's limit only to the actual encoded PNG. Neither the
      // download hash nor a previously staged file authorizes a gallery save.
      return await _saveOriginal(session, bytes);
    } on LfnException catch (error) {
      if (error.status != 413) rethrow;
      session.checkCurrent();
      if (cached == null) {
        try {
          await _pendingOriginal.retain(
            _journal.scope,
            job,
            bytes,
            checkpoint: () async {
              // Checkpoint before writing so a crash leaves the server retry
              // and the local cleanup path discoverable.
              session.checkCurrent();
              if (!job.awaitingVerification) {
                job.awaitingVerification = true;
                await _journal.save(job);
                session.checkCurrent();
              }
            },
          );
        } on LfnException {
          rethrow;
        } on Exception {
          throw const LfnException('artifact_save');
        }
      }
      session.checkCurrent();
      throw const LfnException('tiled_size', status: 413);
    }
  }

  Future<String> _deliver(
    TileJob job,
    void Function(TileProgress)? report,
  ) async {
    session.checkCurrent();
    final url = job.original;
    if (url == null || !job.validOriginal(url)) {
      throw const LfnException('tiled_original');
    }
    final restored = job.savedPath != null;
    if (!restored) {
      final path = await _saveDownloaded(job, url, report);
      if (path.trim().isEmpty) throw const LfnException('artifact_save');
      // The shared saver committed under the old session atomically. Preserve
      // that receipt in its own scope even if a switch just completed.
      job.savedPath = path;
      await _journal.save(job);
    }
    try {
      session.checkCurrent();
      if (restored) {
        report?.call(job.progress(TileStage.saving));
        try {
          await _checkReceipt(session, job, true);
        } on LfnException catch (error) {
          if (error.status != 413) rethrow;
          throw const LfnException('tiled_size', status: 413);
        }
        session.checkCurrent();
      }
      await _registerOriginal(session, job);
      session.checkCurrent();
      report?.call(job.progress(TileStage.acknowledging));
      await _acknowledge(job);
    } on LfnException catch (e) {
      if (e.code == 'artifact_delivery_changed' && session.isCurrent) {
        // Reconnect may download a fresh verified copy, never overwrite the
        // user's replacement or use its path as a delivery receipt.
        job.savedPath = null;
        await _journal.save(job);
      }
      rethrow;
    } catch (_) {
      throw const LfnException('artifact_index');
    }
    session.checkCurrent();
    await _clearDelivery(job);
    session.checkCurrent();
    return job.savedPath!;
  }

  Future<void> _acknowledge(TileJob job) async {
    for (var attempt = 0; ; attempt++) {
      session.checkCurrent();
      // Registration and the 409 settlement delay are asynchronous. Recheck
      // the on-disk bytes after both, immediately before each ACK attempt.
      await _checkReceipt(session, job, false);
      session.checkCurrent();
      if (job.acknowledged) return;
      try {
        final ack = await _client.post(
          tileJobs,
          query: {'job': job.id},
          headers: job.headers,
          data: {'ack': true},
        );
        session.checkCurrent();
        if (ack['acknowledged'] != true || ack['jobId'] != job.id) {
          throw const LfnException('tiled_ack');
        }
        job.accept(ack, owner: session.ownerId);
        job.acknowledged = true;
        return;
      } on LfnException catch (error) {
        // Server settlement can lag the done event by a few hundred ms.
        if (error.status != 409 || attempt >= 3) rethrow;
        await _wait(const Duration(milliseconds: 500));
      }
    }
  }
}
