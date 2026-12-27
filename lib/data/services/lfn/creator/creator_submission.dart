import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:unorm_dart/unorm_dart.dart' as unorm;

import 'creator_media.dart';
import 'creator_models.dart';
import 'creator_prompt_subset.dart';

class CreatorPartialCharacter {
  const CreatorPartialCharacter({
    required this.sourceIndex,
    this.prompt = '',
    this.negativePrompt = '',
  });

  final int sourceIndex;
  final String prompt;
  final String negativePrompt;

  CreatorPartialCharacter copyWith({
    int? sourceIndex,
    String? prompt,
    String? negativePrompt,
  }) => CreatorPartialCharacter(
    sourceIndex: sourceIndex ?? this.sourceIndex,
    prompt: prompt ?? this.prompt,
    negativePrompt: negativePrompt ?? this.negativePrompt,
  );

  @override
  bool operator ==(Object other) =>
      other is CreatorPartialCharacter &&
      other.sourceIndex == sourceIndex &&
      other.prompt == prompt &&
      other.negativePrompt == negativePrompt;

  @override
  int get hashCode => Object.hash(sourceIndex, prompt, negativePrompt);
}

class CreatorDisclosure {
  const CreatorDisclosure({
    required this.mode,
    this.lock = false,
    this.upscaled = false,
    this.selected = const {},
    this.partialPrompt,
    this.partialNegativePrompt,
    this.partialCharacters,
  });

  final CreatorMode mode;
  final bool lock, upscaled;
  // Legacy whole-block selection: even indexes select positive, odd negative.
  final Set<int> selected;
  final String? partialPrompt;
  final String? partialNegativePrompt;
  final List<CreatorPartialCharacter>? partialCharacters;

  bool get hasCustomPartial =>
      partialPrompt != null ||
      partialNegativePrompt != null ||
      partialCharacters != null;

  static CreatorDisclosure partialFromPrompts(
    CreatorPrompts prompts, {
    bool lock = false,
    bool upscaled = false,
  }) => CreatorDisclosure(
    mode: CreatorMode.partial,
    lock: lock,
    upscaled: upscaled,
    partialPrompt: prompts.main.prompt,
    partialNegativePrompt: prompts.main.negative,
    partialCharacters: [
      for (final slot in prompts.characterSlots)
        CreatorPartialCharacter(
          sourceIndex: slot.sourceIndex,
          prompt: slot.prompt,
          negativePrompt: slot.negative,
        ),
    ],
  );

  CreatorJson fields({
    CreatorPrompts? prompts,
    bool allowManualPartial = false,
  }) {
    final data = <String, dynamic>{
      'promptMode': mode.name,
      'exposeParameters': mode.exposes,
      'requireLikeForParameters': mode.exposes && lock,
      'upscaled': upscaled,
    };
    if (mode != CreatorMode.partial) return data;
    if (hasCustomPartial) {
      return _customPartialFields(
        data,
        prompts: prompts,
        allowManualPartial: allowManualPartial,
      );
    }
    if (prompts == null ||
        prompts.characterSlots.length > 6 ||
        selected.isEmpty ||
        selected.any(
          (i) => i < 0 || i >= (prompts.characterSlots.length + 1) * 2,
        )) {
      throw CreatorIssue.disclosure;
    }
    String include(int index, String text) {
      if (!selected.contains(index)) return '';
      if (text.trim().isEmpty || text.length > 20000) {
        throw CreatorIssue.disclosure;
      }
      return text;
    }

    data['partialPrompt'] = include(0, prompts.main.prompt);
    data['partialNegativePrompt'] = include(1, prompts.main.negative);
    data['partialCharacters'] = [
      for (final (i, slot) in prompts.characterSlots.indexed)
        if (selected.contains(i * 2 + 2) || selected.contains(i * 2 + 3))
          {
            'sourceIndex': slot.sourceIndex,
            'prompt': include(i * 2 + 2, slot.prompt),
            'negativePrompt': include(i * 2 + 3, slot.negative),
          },
    ];
    return data;
  }

  CreatorJson _customPartialFields(
    CreatorJson data, {
    required CreatorPrompts? prompts,
    required bool allowManualPartial,
  }) {
    if (prompts == null && !allowManualPartial) {
      throw CreatorIssue.disclosure;
    }
    final prompt = partialPrompt ?? '';
    final negative = partialNegativePrompt ?? '';
    final characters = partialCharacters ?? const <CreatorPartialCharacter>[];
    if (prompt.length > 20000 ||
        negative.length > 20000 ||
        characters.length > 6) {
      throw CreatorIssue.disclosure;
    }
    if (prompts != null) {
      try {
        assertPromptSubset(prompts.main.prompt, prompt);
        assertPromptSubset(prompts.main.negative, negative);
      } on CreatorPromptSubsetException {
        throw CreatorIssue.disclosure;
      }
    }
    final seen = <int>{};
    final serializedCharacters = <Map<String, dynamic>>[];
    for (final character in characters) {
      if (character.sourceIndex < 0 ||
          character.sourceIndex >= 6 ||
          !seen.add(character.sourceIndex) ||
          character.prompt.length > 20000 ||
          character.negativePrompt.length > 20000) {
        throw CreatorIssue.disclosure;
      }
      if (character.prompt.trim().isEmpty &&
          character.negativePrompt.trim().isEmpty) {
        continue;
      }
      if (prompts != null) {
        final origin = prompts.slotAt(character.sourceIndex);
        if (origin == null) throw CreatorIssue.disclosure;
        try {
          assertPromptSubset(origin.prompt, character.prompt);
          assertPromptSubset(origin.negative, character.negativePrompt);
        } on CreatorPromptSubsetException {
          throw CreatorIssue.disclosure;
        }
      }
      serializedCharacters.add({
        'sourceIndex': character.sourceIndex,
        'prompt': character.prompt,
        'negativePrompt': character.negativePrompt,
      });
    }
    if (prompt.trim().isEmpty &&
        negative.trim().isEmpty &&
        serializedCharacters.isEmpty) {
      throw CreatorIssue.disclosure;
    }
    data['partialPrompt'] = prompt;
    data['partialNegativePrompt'] = negative;
    data['partialCharacters'] = serializedCharacters;
    return data;
  }
}

class CreatorSubmission {
  CreatorSubmission({
    required this.image,
    required this.history,
    required String title,
    required String author,
    required this.source,
    required this.rating,
    required String tagText,
    required this.disclosure,
    this.proof,
  }) : title = title.trim(),
       author = author.trim(),
       tags = splitTags(tagText);

  final CreatorImage? image, proof;
  final CreatorHistory? history;
  final String title, author;
  final List<String> tags;
  final CreatorRating? rating;
  final CreatorSource source;
  final CreatorDisclosure disclosure;

  static List<String> splitTags(String raw) => raw
      .split(RegExp('[,，\r\n]'))
      .map((tag) => tag.trim())
      .where((tag) => tag.isNotEmpty)
      .toList(growable: false);
  static final _forbidden = RegExp(
    r'^(?:r[-_ ]?1(?:7|8(?:[-_ ]?g)?)|18\+|nsfw|porn(?:ography)?|hentai|色情|淫秽|成人色情)$',
    caseSensitive: false,
  );
  CreatorPrompts? get prompts =>
      proof?.prompts ?? image?.prompts ?? history?.prompts;
  bool get protected => image?.protected ?? history?.protected ?? true;

  void validate(Iterable<CreatorCampaign> activities) {
    if ((image == null) == (history == null) ||
        (source == CreatorSource.lfn) != (history != null)) {
      throw CreatorIssue.media;
    }
    if (title
            .replaceAll(RegExp(r'[\u200b-\u200d\u2060\ufeff]'), '')
            .trim()
            .isEmpty ||
        title.length > 500) {
      throw CreatorIssue.title;
    }
    if (author.isEmpty || author.length > 80) throw CreatorIssue.author;
    if (rating == null) throw CreatorIssue.rating;
    if (tags.length > 40 ||
        tags.any((tag) => _forbidden.hasMatch(unorm.nfkc(tag).trim()))) {
      throw CreatorIssue.tags;
    }
    if (proof != null &&
        (proof!.prompts == null ||
            !activities.any(
              (e) => e.proof && e.matches(source.name, rating!.name, tags),
            ))) {
      throw CreatorIssue.proof;
    }
    final reencode =
        disclosure.mode != CreatorMode.full ||
        disclosure.lock ||
        proof != null ||
        prompts == null;
    if (reencode && (image?.pixels ?? 0) > CreatorImage.maxCleanPixels) {
      throw CreatorIssue.reencode;
    }
    if (disclosure.mode.exposes && prompts == null) {
      throw CreatorIssue.disclosure;
    }
    if (history?.upscaled == true && !disclosure.upscaled) {
      throw CreatorIssue.disclosure;
    }
    disclosure.fields(prompts: prompts);
  }

  Object request(Iterable<CreatorCampaign> activities) {
    validate(activities);
    final data = <String, dynamic>{
      if (history != null) 'historyId': history!.id,
      'source': source.name,
      'title': title,
      'authorName': author,
      'rating': rating!.name,
      'tags': tags,
      ...disclosure.fields(prompts: prompts),
    };
    if (history != null && proof == null) {
      if (utf8.encode(jsonEncode(data)).length > 256 * 1024) {
        throw CreatorIssue.tooLarge;
      }
      return data;
    }
    final form = FormData();
    for (final field in data.entries) {
      final value = switch (field.key) {
        'tags' => tags.join(','),
        'partialCharacters' => jsonEncode(field.value),
        _ => field.value.toString(),
      };
      form.fields.add(MapEntry(field.key, value));
    }
    // A synthetic basename prevents disclosure of the user's local path.
    void attach(String key, CreatorImage media) {
      final file = MultipartFile.fromBytes(
        media.bytes,
        filename: media.png ? '$key.png' : '$key.jpg',
        contentType: DioMediaType.parse(media.png ? 'image/png' : 'image/jpeg'),
      );
      form.files.add(MapEntry(key, file));
    }

    if (image != null) attach('file', image!);
    if (proof != null) attach('originalFile', proof!);
    if (form.length > 42 * 1024 * 1024) throw CreatorIssue.tooLarge;
    return form;
  }
}
