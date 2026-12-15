/// Compatibility at LFN catalogue and saved-data boundaries only. Never
/// reinterpret a retired tier as a purchase of the regular model.
const _retiredTierKey = 'lfnLimitTier';

bool isRetiredLfnModel(String id) => id.toLowerCase().contains('limit');

bool hasUnavailableGenerationModel(Map<Object?, Object?> snapshot) {
  final model = snapshot['model'];
  return snapshot[_retiredTierKey] == true ||
      (model is String && (model.trim().isEmpty || isRetiredLfnModel(model)));
}

Map<String, dynamic> visibleGenerationSnapshot(Map<String, dynamic> snapshot) =>
    {
      for (final entry in snapshot.entries)
        if (entry.key != _retiredTierKey) entry.key: entry.value,
      if (hasUnavailableGenerationModel(snapshot)) 'model': '',
    };
