import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:unorm_dart/unorm_dart.dart' as unorm;

import 'creator_media.dart';
import 'creator_models.dart';

class CreatorDisclosure {
  const CreatorDisclosure({
    required this.mode,
    this.lock = false,
    this.upscaled = false,
    this.selected = const {},
  });
  final CreatorMode mode;
  final bool lock, upscaled;
  // Even indexes select the positive text, odd indexes the negative text.
  // Pair 0 is the base prompt. Subsequent pairs are original role indexes.
  final Set<int> selected;

  CreatorJson fields({CreatorPrompts? prompts}) {
    final data = <String, dynamic>{
      'promptMode': mode.name,
      'exposeParameters': mode.exposes,
      'requireLikeForParameters': mode.exposes && lock,
      'upscaled': upscaled,
    };
    if (mode != CreatorMode.partial) return data;
    if (prompts == null ||
        prompts.characters.length > 6 ||
        selected.isEmpty ||
        selected.any(
          (i) => i < 0 || i >= (prompts.characters.length + 1) * 2,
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
      for (final (i, role) in prompts.characters.indexed)
        if (selected.contains(i * 2 + 2) || selected.contains(i * 2 + 3))
          {
            'sourceIndex': i,
            'prompt': include(i * 2 + 2, role.prompt),
            'negativePrompt': include(i * 2 + 3, role.negative),
          },
    ];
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
    if (reencode && protected) throw CreatorIssue.signed;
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
