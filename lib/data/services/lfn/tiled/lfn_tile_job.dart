import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:nai_launcher/core/lfn/tile_layout_v2.dart';
import 'package:nai_launcher/core/storage/secure_storage_service.dart';
import 'package:uuid/uuid.dart';

import '../lfn_session.dart';
import 'lfn_tile_plan.dart';

const tileEndpoint = '/api/images/tiled-upscale/jobs';
const tileJobs = '/api/images/jobs';
const tileSource = '/api/images/tiled-upscale/source';
final _jobId = RegExp(r'^[a-f0-9]{64}$');
final _uuid = RegExp(
  r'^[\da-f]{8}-[\da-f]{4}-4[\da-f]{3}-[89ab][\da-f]{3}-[\da-f]{12}$',
);
final _artifact = RegExp(r'^[a-f0-9]{64}\.png$');

String hashString(String value) =>
    sha256.convert(utf8.encode(value)).toString();

enum TileStage {
  uploading,
  submitting,
  queued,
  running,
  cancelling,
  downloading,
  saving,
  acknowledging,
}

typedef TileProgress = ({
  TileStage stage,
  int completed,
  int total,
  int failed,
  int retrying,
  int retryAfter,
});

/// This local pointer contains a frozen request but never credentials or source
/// pixels. Keep it in device secure storage, not a synchronised preference.
final class TileJournal {
  TileJournal(this.scope, [SecureStorageService? storage])
    : _storage = storage ?? SecureStorageService();
  final String scope;
  final SecureStorageService _storage;
  String get _key => 'lfn_tiled_v2_$scope';

  Future<TileJob?> load() async {
    final value = await _storage.read(_key);
    if (value == null) return null;
    try {
      final data = jsonDecode(value) as Map<String, dynamic>;
      if (data['scope'] != scope) throw const FormatException();
      return TileJob.restore(data);
    } catch (_) {
      throw const LfnException('tiled_journal');
    }
  }

  Future<void> save(TileJob job) =>
      _storage.write(_key, jsonEncode({'scope': scope, ...job.toJson()}));
  Future<void> clear() => _storage.delete(_key);
}

final class TileJob {
  TileJob({
    required this.plan,
    required this.body,
    String? tab,
    String? observer,
    String? key,
    this.completed = 0,
  }) : tab = tab ?? const Uuid().v4(),
       observer = observer ?? const Uuid().v4(),
       key = key ?? const Uuid().v4();

  final LfnTilePlan plan;
  final Map<String, dynamic> body;
  final String tab, observer, key;
  String? id, archive, original, savedPath;
  // The server can reuse a previous continuation for the same parent, even
  // when its idempotency key differs from the approved local attempt.
  String? _serverKey;
  String expectedId(String owner) =>
      hashString('$owner:$tileEndpoint:${_serverKey ?? key}');
  String status = 'submitting';
  int cursor = 0, completed, failed = 0, retrying = 0, retryAfter = 0;
  bool acknowledged = false;
  // A private retry buffer may exist. This is never a delivery receipt.
  bool awaitingVerification = false;
  bool get failedTerminal =>
      const {'error', 'cancelled', 'interrupted'}.contains(status);
  bool get terminal => status == 'done' || failedTerminal;

  // A continuation buys a new job. Keep the frozen body for reconnect and
  // delivery, but never replace a retired or missing model with a default.
  String? get supportedModel {
    final model = parameters['model'];
    return model is String && LfnTileParameters.supported(model) ? model : null;
  }

  bool get resumable =>
      failedTerminal &&
      id != null &&
      archive != null &&
      !acknowledged &&
      supportedModel != null;
  int get remaining => plan.total - completed;
  Map<String, dynamic> get parameters =>
      body['parameters'] as Map<String, dynamic>;
  Map<String, String> get headers => {
    'x-lfn-tab-id': tab,
    'x-lfn-observer-id': observer,
  };

  TileProgress progress(TileStage stage) => (
    stage: stage,
    completed: completed,
    total: plan.total,
    failed: failed,
    retrying: retrying,
    retryAfter: retryAfter,
  );

  TileJob continuation(int concurrency) {
    if (!resumable) throw const LfnException('tiled_expired');
    return TileJob(
      plan: plan,
      tab: tab,
      observer: observer,
      completed: completed,
      body: {...body, 'concurrency': concurrency, 'resumeJobId': id},
    );
  }

  Map<String, dynamic> toJson() => {
    'width': plan.width,
    'height': plan.height,
    'body': body,
    'digest': hashString(jsonEncode(body)),
    'tab': tab,
    'observer': observer,
    'key': key,
    'id': id,
    if (_serverKey != null) 'serverKey': _serverKey,
    'status': status,
    'completed': completed,
    'cursor': cursor,
    'failed': failed,
    'retrying': retrying,
    'retryAfter': retryAfter,
    'archive': archive,
    'original': original,
    'savedPath': savedPath,
    if (awaitingVerification) 'awaitingVerification': true,
    'acknowledged': acknowledged,
  };

  factory TileJob.restore(Map<String, dynamic> data) {
    final body = data['body'] as Map<String, dynamic>;
    if (body['layoutVersion'] != TileLayoutV2.layoutVersion ||
        data['digest'] != hashString(jsonEncode(body)) ||
        data['tab'] is! String ||
        data['observer'] is! String ||
        data['key'] is! String ||
        body['parameters'] is! Map<String, dynamic> ||
        body['sourceId'] is! String ||
        body['concurrency'] is! int ||
        (body['concurrency'] as int) < 1 ||
        (body['concurrency'] as int) > 30 ||
        (body['resumeJobId'] != null &&
            !_jobId.hasMatch(body['resumeJobId'] as String))) {
      throw const LfnException('tiled_journal');
    }
    final job =
        TileJob(
            plan: LfnTilePlan(data['width'], data['height'], body['scale']),
            body: body,
            tab: data['tab'],
            observer: data['observer'],
            key: data['key'],
            completed: data['completed'],
          )
          ..id = data['id']
          ..status = data['status']
          ..cursor = data['cursor']
          ..archive = data['archive']
          ..original = data['original']
          .._serverKey = data['serverKey']
          ..failed = (data['failed'] ?? 0)
          ..retrying = (data['retrying'] ?? 0)
          ..retryAfter = (data['retryAfter'] ?? 0)
          ..acknowledged = data['acknowledged']
          ..awaitingVerification = data['awaitingVerification'] == true
          ..savedPath = data['savedPath'];
    // Older clients could persist a terminal status without the done event.
    // Re-read the durable events from zero, never submit a replacement job.
    if (job.status == 'done' && job.original == null && job.savedPath == null) {
      job.status = 'running';
      job.cursor = 0;
      job.completed = 0;
    }
    if (job.failedTerminal && job.original != null) job.status = 'done';
    if (![job.tab, job.observer, job.key].every(_uuid.hasMatch) ||
        !job.terminal &&
            !const {'submitting', 'queued', 'running'}.contains(job.status) ||
        job.id != null && !_jobId.hasMatch(job.id!) ||
        job._serverKey != null &&
            (body['resumeJobId'] == null || job.id == null) ||
        job.id == null && job.status != 'submitting' ||
        job.completed < 0 ||
        job.remaining < 0 ||
        job.cursor < 0 ||
        job.failed < 0 ||
        job.retrying < 0 ||
        job.retryAfter < 0 ||
        job.savedPath != null &&
            (job.savedPath!.trim().isEmpty || job.status != 'done') ||
        job.awaitingVerification && job.status != 'done' ||
        job.status == 'done' && job.original == null ||
        job.original != null &&
            (job.remaining != 0 || !job.validOriginal(job.original!))) {
      throw const LfnException('tiled_journal');
    }
    return job;
  }

  bool validOriginal(String url) {
    final prefix = '$tileJobs/$id/images/';
    return id != null &&
        url.startsWith(prefix) &&
        _artifact.hasMatch(url.substring(prefix.length));
  }

  void accept(Map data, {required String owner}) {
    final job = data['jobId'] ?? data['id'];
    final serverKey = data['key'];
    if (serverKey is! String ||
        job != hashString('$owner:$tileEndpoint:$serverKey') ||
        data['id'] != null && data['id'] != job ||
        data['kind'] != null && data['kind'] != 'tiled-upscale') {
      throw const LfnException('tiled_protocol');
    }
    if (job is! String ||
        !_jobId.hasMatch(job) ||
        (id != null && id != job) ||
        data['resumeOf'] != body['resumeJobId'] ||
        (serverKey != key && body['resumeJobId'] == null) ||
        data['endpoint'] != tileEndpoint) {
      throw const LfnException('tiled_protocol');
    }
    _serverKey = serverKey == key ? null : serverKey;
    id = job;
  }

  /// The server emits a header-only meta before the tiled meta. Preview is
  /// volatile; do not infer coordinates, or progress, from gaps in event ids.
  void consume(Map snapshot, {required String owner}) {
    accept(snapshot, owner: owner);
    final next = snapshot['status'];
    if (!const {
          'queued',
          'running',
          'done',
          'error',
          'cancelled',
          'interrupted',
        }.contains(next) ||
        snapshot['events'] is! List) {
      throw const LfnException('tiled_protocol');
    }
    for (final event in snapshot['events'] as List) {
      if (event is! Map || event['id'] is! int) {
        throw const LfnException('tiled_protocol');
      }
      final eventId = event['id'] as int;
      if (eventId <= cursor) continue;
      final payload = event['data'];
      if (payload is! Map) throw const LfnException('tiled_protocol');
      _event(event['event'], payload);
      cursor = eventId;
    }
    // A terminal summary can race the event read. Do not checkpoint 'done'
    // without its full-image URL: a reconnect must be able to fetch it again.
    if (next == 'done' && original == null) {
      throw const LfnException('tiled_original');
    }
    acknowledged = snapshot['acknowledged'] == true;
    status = next as String;
    if (terminal) {
      retrying = 0;
      retryAfter = 0;
      // A late DELETE may win the outer job status after the worker already
      // emitted a complete original. Verify and deliver it instead of resuming.
      if (original != null) status = 'done';
    }
  }

  void _event(Object? event, Map data) {
    if (data['total'] != null && data['total'] != plan.total ||
        data['width'] != null && data['width'] != plan.outputWidth ||
        data['height'] != null && data['height'] != plan.outputHeight) {
      throw const LfnException('tiled_geometry');
    }
    final archiveId = data['tiledResultId'];
    if (archiveId != null) {
      if (archiveId is! String ||
          archiveId.isEmpty ||
          archive != null && archive != archiveId) {
        throw const LfnException('tiled_protocol');
      }
      archive = archiveId;
    }
    final count = data['completed'];
    if (count != null) {
      final errors = data['failed'] ?? 0;
      final retries = data['retrying'] ?? 0;
      final seconds = data['retryAfterSeconds'] ?? 0;
      if (count is! int ||
          count < completed ||
          count > plan.total ||
          errors is! int ||
          errors < 0 ||
          errors > plan.total - count ||
          retries is! int ||
          retries < 0 ||
          retries > plan.total - count ||
          seconds is! int ||
          seconds < 0) {
        throw const LfnException('tiled_protocol');
      }
      completed = count;
      failed = errors;
      retrying = retries;
      retryAfter = seconds;
    }
    if (event == 'done') {
      final full = data['fullImage'];
      if (full is! String ||
          !validOriginal(full) ||
          remaining != 0 ||
          data['width'] != plan.outputWidth ||
          data['height'] != plan.outputHeight) {
        throw const LfnException('tiled_original');
      }
      original = full;
    }
  }
}
