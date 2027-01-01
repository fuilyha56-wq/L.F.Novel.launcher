import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lfn_launcher/core/utils/decoded_image_size.dart';

import '../../../models/gallery/nai_image_metadata.dart';
import '../../metadata/image_metadata_container_codec.dart';
import 'creator_models.dart';

enum CreatorIssue {
  title,
  author,
  rating,
  tags,
  media,
  reencode,
  signed,
  disclosure,
  proof,
  tooLarge,
  stale,
  busy,
  unknownResult,
  verify,
  note,
}

typedef CreatorPromptPair = ({String prompt, String negative});
typedef CreatorCharacterSlot = ({
  int sourceIndex,
  String prompt,
  String negative,
});

/// Extracted original generation prompts with true character source indexes.
/// No embedded model DTO is forwarded to /api/gallery.
class CreatorPrompts {
  CreatorPrompts(this.main, List<CreatorPromptPair> characters)
    : characterSlots = List.unmodifiable([
        for (final (i, role) in characters.indexed)
          (sourceIndex: i, prompt: role.prompt, negative: role.negative),
      ]);

  const CreatorPrompts.withSlots(this.main, this.characterSlots);

  final CreatorPromptPair main;
  final List<CreatorCharacterSlot> characterSlots;

  List<CreatorPromptPair> get characters => List.unmodifiable([
    for (final slot in characterSlots)
      (prompt: slot.prompt, negative: slot.negative),
  ]);

  CreatorCharacterSlot? slotAt(int sourceIndex) {
    for (final slot in characterSlots) {
      if (slot.sourceIndex == sourceIndex) return slot;
    }
    return null;
  }

  static CreatorPrompts? read(CreatorJson data) {
    String text(List<Object?> candidates, [int limit = 20000]) {
      final s = candidates.whereType<String>().firstOrNull ?? '';
      return s.length > limit ? s.substring(0, limit) : s;
    }

    CreatorJson caption(String key) =>
        creatorObject(creatorObject(data[key])['caption']);
    List<dynamic> items(Object? value) => value is List ? value : const [];
    final pos = caption('v4_prompt');
    final neg = caption('v4_negative_prompt');
    final p = items(pos['char_captions']);
    final n = items(neg['char_captions']);
    final direct = data['characterPrompts'] ?? data['characters'];
    final count = math.min(
      6,
      direct is List ? direct.length : math.max(p.length, n.length),
    );
    final roles = <CreatorCharacterSlot>[];
    for (var i = 0; i < count; i++) {
      final item = creatorObject(items(direct).elementAtOrNull(i));
      final prompt = text([
        item['prompt'],
        item['char_caption'],
        creatorObject(p.elementAtOrNull(i))['char_caption'],
      ], 4000);
      final negative = text([
        item['negativePrompt'],
        item['negative'],
        creatorObject(n.elementAtOrNull(i))['char_caption'],
      ], 4000);
      if (prompt.trim().isNotEmpty || negative.trim().isNotEmpty) {
        roles.add((sourceIndex: i, prompt: prompt, negative: negative));
      }
    }
    final main = (
      prompt: text([data['prompt'], data['input'], pos['base_caption']]),
      negative: text([
        data['negative_prompt'],
        data['uc'],
        data['negativePrompt'],
        neg['base_caption'],
      ]),
    );
    if (main.prompt.isEmpty && main.negative.isEmpty && roles.isEmpty) {
      return null;
    }
    return CreatorPrompts.withSlots(main, List.unmodifiable(roles));
  }

  /// Extracts generation prompts from embedded image carriers.
  ///
  /// When [deep] is false (used for `originalFile` activity proofs), matches
  /// the server's strict container-only `parseNaiImageMetadata` path (PNG tEXt
  /// or uncompressed iTXt, JPEG COM). When [deep] is true (used for main
  /// gallery uploads), also reads PNG zTXt, compressed iTXt, and PNG stealth
  /// LSB payloads (including LFN alpha stealth envelopes), matching the
  /// server's `submissionMetadata` path.
  static CreatorPrompts? embedded(
    Uint8List bytes,
    bool png, {
    bool deep = false,
  }) {
    final fields = png ? _pngFields(bytes, deep: deep) : _jpegFields(bytes);
    final extracted = _promptsFromFields(fields);
    if (extracted != null || !deep || !png) return extracted;
    final stealth = ImageMetadataContainerCodec.extractStealthMetadataText(
      bytes,
    );
    if (stealth == null || stealth.trim().isEmpty) return null;
    final unwrapped = NaiImageMetadata.unwrapEnvelopeComment(stealth);
    final envelopeFields = <String, String>{'Comment': unwrapped};
    try {
      final decoded = jsonDecode(stealth);
      if (decoded is Map) {
        if (decoded['Software'] is String) {
          envelopeFields['Software'] = decoded['Software'] as String;
        }
        if (decoded['Source'] is String) {
          envelopeFields['Source'] = decoded['Source'] as String;
        }
      }
    } on FormatException {
      // Unwrapped comment itself may still carry NAI fields.
    }
    return _promptsFromFields(envelopeFields);
  }

  static CreatorPrompts? _promptsFromFields(Map<String, String> fields) {
    final signature = RegExp(
      'novelai|stable diffusion|v4_prompt',
      caseSensitive: false,
    );
    for (final key in [
      'Comment',
      'comment',
      'Description',
      'description',
      'COM',
    ]) {
      final value = fields[key];
      if (value == null) continue;
      try {
        final obj = creatorObject(jsonDecode(value));
        if (obj['prompt'] is! String &&
            obj['input'] is! String &&
            obj['v4_prompt'] is! CreatorJson &&
            obj['parameters'] is! CreatorJson &&
            obj['width'] is! num &&
            obj['height'] is! num) {
          continue;
        }
        if (!signature.hasMatch(
          '${fields['Software']} ${fields['Source']} $value',
        )) {
          return null;
        }
        final nested = creatorObject(obj['parameters']);
        return read({
          ...obj,
          ...nested,
          'prompt':
              obj['prompt'] ??
              obj['input'] ??
              nested['prompt'] ??
              fields['Description'] ??
              fields['description'],
          'negative_prompt':
              obj['uc'] ??
              obj['negative_prompt'] ??
              obj['negativePrompt'] ??
              nested['uc'] ??
              nested['negative_prompt'],
        });
      } on FormatException {
        continue;
      }
    }
    return null;
  }

  static String _decodeUtf8OrLatin1(List<int> raw) {
    try {
      return utf8.decode(raw);
    } on FormatException {
      return latin1.decode(raw);
    }
  }

  static Map<String, String> _pngFields(Uint8List bytes, {bool deep = false}) {
    final view = ByteData.sublistView(bytes);
    final result = <String, String>{};
    var offset = 8;
    while (offset + 12 <= bytes.length) {
      final size = view.getUint32(offset);
      final type = view.getUint32(offset + 4);
      final start = offset + 8;
      final end = start + size;
      if (end + 4 > bytes.length || type == 0x49454e44) break;
      if (type == 0x6163544c) throw CreatorIssue.media; // APNG is not a still.
      offset = end + 4;
      if (type != 0x74455874 &&
          type != 0x69545874 &&
          (!deep || type != 0x7a545874)) {
        continue;
      }
      if (size > 1024 * 1024) return const {};
      final data = Uint8List.sublistView(bytes, start, end);
      final zero = data.indexOf(0);
      if (zero < 1 || zero > 79) continue;
      final key = latin1.decode(data.sublist(0, zero));
      if (!const {
        'Software',
        'Source',
        'Comment',
        'comment',
        'Description',
        'description',
      }.contains(key)) {
        continue;
      }
      if (type == 0x74455874) {
        result[key] = _decodeUtf8OrLatin1(data.sublist(zero + 1));
      } else if (type == 0x7a545874) {
        if (size <= zero + 2 || data[zero + 1] != 0) continue;
        try {
          final inflated = ZLibCodec().decode(data.sublist(zero + 2));
          if (inflated.length <= 4 * 1024 * 1024) {
            result[key] = _decodeUtf8OrLatin1(inflated);
          }
        } catch (_) {
          continue;
        }
      } else if (size > zero + 3) {
        final compressionFlag = data[zero + 1];
        final compressionMethod = data[zero + 2];
        if (compressionFlag != 0 && (!deep || compressionFlag != 1 || compressionMethod != 0)) {
          continue;
        }
        final language = data.indexOf(0, zero + 3);
        final translated = language == -1 ? -1 : data.indexOf(0, language + 1);
        if (translated >= 0) {
          final rawText = data.sublist(translated + 1);
          if (compressionFlag == 0) {
            result[key] = utf8.decode(rawText, allowMalformed: true);
          } else {
            try {
              final inflated = ZLibCodec().decode(rawText);
              if (inflated.length <= 4 * 1024 * 1024) {
                result[key] = utf8.decode(inflated, allowMalformed: true);
              }
            } catch (_) {
              continue;
            }
          }
        }
      }
    }
    return result;
  }

  static Map<String, String> _jpegFields(Uint8List bytes) {
    final result = <String, String>{};
    final view = ByteData.sublistView(bytes);
    var offset = 2;
    while (offset + 4 <= bytes.length && bytes[offset] == 0xff) {
      final marker = bytes[offset + 1];
      if (marker == 0xda || marker == 0xd9) break;
      if (marker == 1 || (marker >= 0xd0 && marker <= 0xd8)) {
        offset += 2;
        continue;
      }
      final size = view.getUint16(offset + 2);
      if (size < 2 || offset + 2 + size > bytes.length) break;
      if (marker == 0xfe) {
        result['COM'] = _decodeUtf8OrLatin1(
          bytes.sublist(offset + 4, offset + 2 + size),
        );
      }
      offset += size + 2;
    }
    return result;
  }
}

class CreatorImage {
  CreatorImage._(
    this.bytes,
    this.png,
    this.pixels,
    this.prompts,
    this.protected,
  );
  static const maxBytes = 20 * 1024 * 1024;
  static const maxCleanPixels = 16777216;
  final Uint8List bytes;
  final bool png, protected;
  final int pixels;
  final CreatorPrompts? prompts;

  static Future<CreatorImage> capture(
    Uint8List input,
    Future<bool> Function(Uint8List) isProtected, {
    bool deep = true,
  }) async {
    if (input.length < 8 || input.length > maxBytes) throw CreatorIssue.media;
    final bytes = Uint8List.fromList(input).asUnmodifiableView();
    final png = bytes.first == 0x89;
    if (!png && !(bytes[0] == 0xff && bytes[1] == 0xd8)) {
      throw CreatorIssue.media;
    }
    final size = DecodedImageSize.readHeader(bytes);
    if (size == null ||
        size.$1 <= 0 ||
        size.$2 <= 0 ||
        size.$1 > 80000000 ~/ size.$2) {
      throw CreatorIssue.media;
    }
    final prompts = CreatorPrompts.embedded(bytes, png, deep: deep);
    return CreatorImage._(
      bytes,
      png,
      size.$1 * size.$2,
      prompts,
      await isProtected(bytes),
    );
  }
}

class CreatorHistory {
  CreatorHistory.fromJson(CreatorJson data)
    : id = creatorId(data['id']),
      created = creatorText(data['createdAt']),
      protected = data['watermarkStatus'] != 'skipped',
      thumbnail = creatorMedia(data, creatorId(data['id']), history: true),
      prompts = CreatorPrompts.read(creatorObject(data['parameters'])),
      upscaled = RegExp('upscale|superres', caseSensitive: false).hasMatch(
        ['action', 'operation', 'mode']
            .map((key) => creatorText(creatorObject(data['parameters'])[key]))
            .join(' '),
      );
  final String id, created;
  final String? thumbnail;
  final CreatorPrompts? prompts;
  final bool upscaled, protected;
}
