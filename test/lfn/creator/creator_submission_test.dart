import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';

Uint8List _png() {
  final image = img.Image(width: 2, height: 2);
  image.textData = {
    'Software': 'NovelAI',
    'Comment': jsonEncode({
      'prompt': 'sky, rain',
      'uc': 'sun',
      'seed': 123,
      'characterPrompts': [
        {'prompt': 'coat', 'negative': 'hat'},
        {'prompt': 'scarf', 'negative': 'watch'},
      ],
    }),
  };
  return img.encodePng(image);
}

CreatorSubmission _draft({
  CreatorImage? image,
  CreatorHistory? history,
  CreatorImage? proof,
  CreatorMode mode = CreatorMode.hidden,
  String title = 'Test',
  String author = 'Artist',
  String tags = ' rain，street, ,',
  CreatorRating? rating = CreatorRating.general,
  Set<int> selected = const {},
  bool lock = false,
}) => CreatorSubmission(
  image: image,
  proof: proof,
  history: history,
  title: title,
  author: author,
  tagText: tags,
  source: history == null ? CreatorSource.local : CreatorSource.lfn,
  rating: rating,
  disclosure: CreatorDisclosure(mode: mode, selected: selected, lock: lock),
);

void main() {
  late CreatorImage image;
  setUp(() async {
    image = await CreatorImage.capture(_png(), (_) async => false);
  });

  test(
    'multipart is immutable and uses lowercase booleans and original bytes',
    () async {
      final input = _png();
      final snapshot = await CreatorImage.capture(input, (_) async => false);
      final expected = input.toList();
      input.fillRange(0, input.length, 0);
      final form = _draft(image: snapshot, lock: true).request([]) as FormData;
      final data = Map.fromEntries(form.fields);
      expect(data['source'], 'local');
      expect(data['tags'], 'rain,street');
      expect(data['promptMode'], 'hidden');
      expect(data['exposeParameters'], 'false');
      expect(data['requireLikeForParameters'], 'false');
      expect(data.containsKey('historyId'), isFalse);
      expect(form.files.single.key, 'file');
      expect(form.files.single.value.filename, 'file.png');
      final chunks = await form.files.single.value.finalize().toList();
      expect(chunks.expand((e) => e), orderedEquals(expected));
    },
  );

  test(
    'partial selection preserves role index and never includes seed or unselected text',
    () {
      final form =
          _draft(
                image: image,
                mode: CreatorMode.partial,
                selected: {0, 5},
                lock: true,
              ).request([])
              as FormData;
      final fields = Map.fromEntries(form.fields);
      expect(fields['partialPrompt'], 'sky, rain');
      expect(fields['partialNegativePrompt'], '');
      expect(fields['requireLikeForParameters'], 'true');
      expect(jsonDecode(fields['partialCharacters']!), [
        {'sourceIndex': 1, 'prompt': '', 'negativePrompt': 'watch'},
      ]);
      expect(fields.containsKey('parameters'), isFalse);
      expect(fields.containsKey('seed'), isFalse);
      expect(
        () => _draft(image: image, mode: CreatorMode.partial).request([]),
        throwsA(CreatorIssue.disclosure),
      );
      expect(
        () => _draft(
          image: image,
          mode: CreatorMode.partial,
          selected: {6},
        ).request([]),
        throwsA(CreatorIssue.disclosure),
      );
    },
  );

  test(
    'history carries only a server ID and typed JSON with explicit disclosure',
    () {
      final history = CreatorHistory.fromJson({
        'id': 'h',
        'watermarkStatus': 'skipped',
        'parameters': {'prompt': 'rain', 'seed': 42},
      });
      final data = _draft(history: history).request([]) as CreatorJson;
      expect(data, {
        'historyId': 'h',
        'source': 'lfn',
        'title': 'Test',
        'authorName': 'Artist',
        'tags': ['rain', 'street'],
        'rating': 'general',
        'promptMode': 'hidden',
        'exposeParameters': false,
        'requireLikeForParameters': false,
        'upscaled': false,
      });
      final unknown = CreatorHistory.fromJson({
        'id': 'k',
        'parameters': {'prompt': 'rain'},
      });
      expect(
        () => _draft(history: unknown).request([]),
        throwsA(CreatorIssue.signed),
      );
    },
  );

  test(
    'validates title, author, explicit rating, normalized prohibited tags and tag count',
    () {
      expect(
        () => _draft(image: image, title: ' \u200B\u200D ').request([]),
        throwsA(CreatorIssue.title),
      );
      expect(
        () => _draft(image: image, title: 'a' * 501).request([]),
        throwsA(CreatorIssue.title),
      );
      expect(
        () => _draft(image: image, author: 'a' * 81).request([]),
        throwsA(CreatorIssue.author),
      );
      expect(
        () => _draft(image: image, rating: null).request([]),
        throwsA(CreatorIssue.rating),
      );
      for (final tags in [
        'Ｒ－１８Ｇ',
        'NSFW',
        'rain,18+',
        List.filled(41, 'x').join(','),
      ]) {
        expect(
          () => _draft(image: image, tags: tags).request([]),
          throwsA(CreatorIssue.tags),
        );
      }
    },
  );

  test(
    'protection blocks every re-encode and refuses unknown or invalid formats',
    () async {
      final signed = await CreatorImage.capture(_png(), (_) async => true);
      expect(
        () => _draft(image: signed).request([]),
        throwsA(CreatorIssue.signed),
      );
      expect(
        () => _draft(
          image: signed,
          mode: CreatorMode.full,
          lock: true,
        ).request([]),
        throwsA(CreatorIssue.signed),
      );
      expect(
        _draft(image: signed, mode: CreatorMode.full).request([]),
        isA<FormData>(),
      );
      final unreadable = await CreatorImage.capture(
        img.encodePng(img.Image(width: 1, height: 1)),
        (_) async => true,
      );
      expect(
        () => _draft(image: unreadable, mode: CreatorMode.full).request([]),
        throwsA(CreatorIssue.signed),
      );
      await expectLater(
        CreatorImage.capture(Uint8List(16), (_) async => false),
        throwsA(CreatorIssue.media),
      );
      final large = _png();
      ByteData.sublistView(large)
        ..setUint32(16, 5000)
        ..setUint32(20, 5000);
      final pixels = await CreatorImage.capture(large, (_) async => false);
      expect(
        () => _draft(image: pixels).request([]),
        throwsA(CreatorIssue.reencode),
      );
      ByteData.sublistView(large).setUint32(20, 20000);
      await expectLater(
        CreatorImage.capture(large, (_) async => false),
        throwsA(CreatorIssue.media),
      );
    },
  );

  test(
    'proof requires exact current event rules; matching alone attaches nothing',
    () {
      final event = CreatorCampaign.fromJson({
        'id': 'a',
        'requiredTags': ['rain'],
        'requiredAnyTags': ['road', 'street'],
        'excludedTags': ['sun'],
        'allowedRatings': ['general'],
        'allowedSources': ['local'],
        'proofBoard': {'name': 'proof'},
      });
      expect(
        event.matches('local', 'general', ['Rain', 'street', 'sun']),
        isFalse,
      );
      expect(event.matches('lfn', 'general', ['rain', 'road']), isFalse);
      expect(event.matches('local', 'r13', ['rain', 'road']), isFalse);
      expect(event.matches('local', 'general', ['Rain', 'ROAD']), isTrue);
      expect(
        () => _draft(image: image, proof: image).request([]),
        throwsA(CreatorIssue.proof),
      );
      expect(
        (_draft(image: image).request([event]) as FormData).files,
        hasLength(1),
      );
      final form =
          _draft(image: image, proof: image).request([event]) as FormData;
      expect(form.files.map((entry) => entry.key), ['file', 'originalFile']);
    },
  );
}
