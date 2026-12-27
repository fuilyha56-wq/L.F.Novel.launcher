import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/autocomplete/prompt_phrase_translator.dart';
import '../../../core/autocomplete/tag_translation_lookup.dart';
import '../../../core/database/database_error_summary.dart';
import '../../../core/utils/app_logger.dart';

enum PromptTranslationStatus { pending, translated, missing, failed, skipped }

class PromptTranslation {
  const PromptTranslation(this.status, [this.text]);
  final PromptTranslationStatus status;
  final String? text;
}

typedef RemotePhraseTranslateFn =
    Future<Map<String, String>> Function(List<String> rawTexts);

/// Shared by the tag view, inline ruby captions, and text-selection caption.
/// Request generations are independent of widget identity, so an old response
/// cannot label new input.
class PromptTranslationController extends ChangeNotifier {
  PromptTranslationController(this.lookup, {this.remoteTranslate}) {
    lookup.addListener(_lookupUpdated);
  }

  final TagTranslationLookup lookup;
  final RemotePhraseTranslateFn? remoteTranslate;
  Map<String, PromptTranslation> values = {};
  Set<String> _texts = {};
  Timer? _timer;
  Timer? _remoteTimer;
  int _generation = 0;
  final Map<String, int> _inFlight = {};
  final Set<String> _remoteAttempted = {};
  bool _disposed = false;
  bool _composing = false;

  void _lookupUpdated() {
    final updated = <String, PromptTranslation>{};
    for (final text in _texts) {
      if (TagTranslationLookup.isArtistTag(text)) continue;
      final translation = lookup.cachedTranslation(text);
      if (translation == null || values[text]?.text == translation) continue;
      _inFlight.remove(text);
      updated[text] = PromptTranslation(
        PromptTranslationStatus.translated,
        translation,
      );
    }
    if (updated.isEmpty) return;
    values = {...values, ...updated};
    notifyListeners();
  }

  void update(
    Iterable<String> texts, {
    bool composing = false,
    bool immediate = false,
    bool force = false,
  }) {
    final next = texts.where((text) => text.trim().isNotEmpty).toSet();
    if (!force && setEquals(next, _texts) && composing == _composing) return;
    _composing = composing;
    _timer?.cancel();
    _remoteTimer?.cancel();
    _texts = next;
    if (force) {
      _remoteAttempted.clear();
    } else {
      final activeKeys = next.map(TagTranslationLookup.normalizeTag).toSet();
      _remoteAttempted.removeWhere((key) => !activeKeys.contains(key));
    }
    _inFlight.removeWhere((text, _) => force || !next.contains(text));
    values = {
      for (final text in next)
        text: TagTranslationLookup.isArtistTag(text)
            ? const PromptTranslation(PromptTranslationStatus.skipped)
            : !force && values.containsKey(text)
            ? values[text]!
            : const PromptTranslation(PromptTranslationStatus.pending),
    };
    notifyListeners();
    final pending = next
        .where(
          (text) =>
              values[text]!.status == PromptTranslationStatus.pending &&
              !_inFlight.containsKey(text),
        )
        .toSet();
    if (composing) return;
    if (pending.isEmpty) {
      if (remoteTranslate != null) {
        _scheduleRemoteFallback(immediate: immediate);
      }
      return;
    }
    if (immediate) {
      unawaited(_query(pending, immediateRemote: true));
    } else {
      _timer = Timer(
        const Duration(milliseconds: 150),
        () => _query(pending, immediateRemote: false),
      );
    }
  }

  Future<void> _query(
    Set<String> texts, {
    required bool immediateRemote,
  }) async {
    final generation = ++_generation;
    for (final text in texts) {
      _inFlight[text] = generation;
    }
    Map<String, PromptTranslation> resolved;
    try {
      final translations = await lookup.translateBatch(texts.toList());
      resolved = {
        for (final text in texts)
          text: TagTranslationLookup.isArtistTag(text)
              ? const PromptTranslation(PromptTranslationStatus.skipped)
              : _translation(
                  translations[TagTranslationLookup.normalizeTag(text)],
                ),
      };
    } catch (error, stack) {
      AppLogger.e(
        'Prompt tag translation failed',
        databaseErrorSummary(error),
        stack,
      );
      resolved = {
        for (final text in texts)
          text: const PromptTranslation(PromptTranslationStatus.failed),
      };
    }
    if (_disposed) return;
    final accepted = <String, PromptTranslation>{};
    for (final entry in resolved.entries) {
      if (_inFlight[entry.key] != generation) continue;
      _inFlight.remove(entry.key);
      accepted[entry.key] = entry.value;
    }
    if (accepted.isEmpty) return;
    values = {...values, ...accepted};
    notifyListeners();

    if (!_composing && remoteTranslate != null) {
      _scheduleRemoteFallback(immediate: immediateRemote);
    }
  }

  void _scheduleRemoteFallback({required bool immediate}) {
    final missing = _collectRemoteCandidates();
    if (missing.isEmpty) return;
    _remoteTimer?.cancel();
    if (immediate) {
      unawaited(_runRemoteFallback(missing));
    } else {
      _remoteTimer = Timer(
        const Duration(milliseconds: 350),
        () => unawaited(_runRemoteFallback(_collectRemoteCandidates())),
      );
    }
  }

  List<String> _collectRemoteCandidates() {
    final candidates = <String>[];
    final seenKeys = <String>{};
    for (final text in _texts) {
      final current = values[text];
      if (current == null || current.status != PromptTranslationStatus.missing) {
        continue;
      }
      if (!PromptPhraseTranslator.isTranslatableCandidate(text)) continue;
      final key = TagTranslationLookup.normalizeTag(text);
      if (key.isEmpty ||
          _remoteAttempted.contains(key) ||
          !seenKeys.add(key)) {
        continue;
      }
      candidates.add(text);
    }
    return candidates;
  }

  Future<void> _runRemoteFallback(List<String> rawTexts) async {
    final translator = remoteTranslate;
    if (_disposed || _composing || translator == null || rawTexts.isEmpty) {
      return;
    }
    final keys = rawTexts.map(TagTranslationLookup.normalizeTag).toSet();
    _remoteAttempted.addAll(keys);
    try {
      final resolved = await translator(rawTexts);
      if (_disposed || resolved.isEmpty) {
        return;
      }
      lookup.addTranslations(resolved);
    } catch (error) {
      AppLogger.d(
        'Remote phrase caption fallback skipped: ${error.runtimeType}',
        'PromptTranslate',
      );
    }
  }

  PromptTranslation _translation(String? text) => text == null
      ? const PromptTranslation(PromptTranslationStatus.missing)
      : PromptTranslation(PromptTranslationStatus.translated, text);

  void retry() => update(_texts, immediate: true, force: true);

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _timer?.cancel();
    _remoteTimer?.cancel();
    lookup.removeListener(_lookupUpdated);
    super.dispose();
  }
}
