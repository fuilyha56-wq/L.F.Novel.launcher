import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../core/lfn/lfn_image_container.dart';
import '../../../core/utils/decoded_image_size.dart';
import '../../../core/utils/exif_container.dart';
import '../../../core/utils/image_file_signature.dart';
import '../../../core/utils/image_share_sanitizer.dart';
import '../../../data/models/gallery/nai_image_metadata.dart';
import '../image_metadata_service.dart';
import 'image_metadata_container_codec.dart';

/// 图片元数据解析快照，包含解析后的结构化信息与底层容器载体状态。
class InspectedImageMetadata {
  const InspectedImageMetadata({
    required this.fileName,
    required this.bytes,
    required this.extension,
    required this.isPng,
    required this.rawTextChunks,
    required this.hasTextMetadata,
    required this.hasStealthMetadata,
    required this.hasExifMetadata,
    required this.hasProtectedLfnCarrier,
    this.hasLfnAlphaWatermark = false,
    this.lfnAlphaKind,
    this.filePath,
    this.width,
    this.height,
    this.parsed,
    this.stealthRawText,
  });

  final String fileName;
  final String? filePath;
  final Uint8List bytes;
  final String extension;
  final bool isPng;
  final int? width;
  final int? height;
  final NaiImageMetadata? parsed;
  final Map<String, String> rawTextChunks;
  final String? stealthRawText;
  final bool hasTextMetadata;
  final bool hasStealthMetadata;
  final bool hasExifMetadata;
  final bool hasProtectedLfnCarrier;
  final bool hasLfnAlphaWatermark;
  final String? lfnAlphaKind;

  bool get hasAnyMetadata =>
      hasTextMetadata ||
      hasStealthMetadata ||
      hasExifMetadata ||
      (parsed?.hasData ?? false);

  bool get canEditInPlace => isPng;
}

/// 表单模式下对原图常见生成参数的编辑补丁。
class MetadataFormEdit {
  const MetadataFormEdit({
    required this.prompt,
    required this.negativePrompt,
    required this.software,
    required this.source,
    required this.seed,
    required this.steps,
    required this.scale,
    required this.sampler,
  });

  final String prompt;
  final String negativePrompt;
  final String software;
  final String source;
  final String seed;
  final String steps;
  final String scale;
  final String sampler;
}

/// 图片解析、原图元数据修改与元数据抹除服务。
///
/// 复用现有 [ImageMetadataService]、[ImageMetadataContainerCodec] 与
/// [ImageShareSanitizer]，并自动遵循 [LfnImageContainer] 的溯源载体保护规则。
class ImageMetadataEditorService {
  ImageMetadataEditorService({ImageMetadataService? metadataService})
    : _metadataService = metadataService ?? ImageMetadataService();

  static const String protectedCarrierKeyword = 'LFN-Watermark';

  final ImageMetadataService _metadataService;

  Future<InspectedImageMetadata> inspectBytes(
    Uint8List bytes, {
    required String fileName,
    String? filePath,
  }) async {
    final ext = detectImageExtensionFromHeader(bytes) ?? '.png';
    final isPng = ImageMetadataContainerCodec.isPngHeader(bytes);
    final size = DecodedImageSize.readHeader(bytes);
    final parsed = await _metadataService.getMetadataFromBytes(bytes);

    final rawTextChunks = isPng
        ? ImageMetadataContainerCodec.extractPngTextData(bytes)
        : const <String, String>{};
    final visibleChunks = Map<String, String>.from(rawTextChunks);

    final hasExif = isPng
        ? ImageMetadataContainerCodec.scanPngExif(bytes).payloads.isNotEmpty
        : (ExifContainer.isJpeg(bytes)
              ? ExifContainer.jpegExifPayloads(bytes).isNotEmpty
              : (ExifContainer.isWebp(bytes)
                    ? ExifContainer.webpExifChunks(bytes).isNotEmpty
                    : false));

    final supportsAlphaStealth = isPng || ExifContainer.isWebp(bytes);
    final stealthText = supportsAlphaStealth
        ? await compute(
            ImageMetadataContainerCodec.extractStealthMetadataText,
            bytes,
          )
        : null;
    final stealthInfo = _classifyStealthPayload(stealthText);

    final container = LfnImageContainer.inspect(bytes);
    final hasProtectedCarrier =
        container == LfnImageContainer.carrier ||
        container == LfnImageContainer.suspect;

    final editableTextCount = visibleChunks.keys
        .where((key) => key != protectedCarrierKeyword)
        .length;

    return InspectedImageMetadata(
      fileName: fileName,
      filePath: filePath,
      bytes: bytes,
      extension: ext,
      isPng: isPng,
      width: size?.$1,
      height: size?.$2,
      parsed: parsed,
      rawTextChunks: Map.unmodifiable(visibleChunks),
      stealthRawText: stealthInfo.generationPayload,
      hasTextMetadata: editableTextCount > 0,
      hasStealthMetadata: stealthInfo.hasGenerationMetadata,
      hasExifMetadata: hasExif,
      hasProtectedLfnCarrier: hasProtectedCarrier,
      hasLfnAlphaWatermark: stealthInfo.hasLfnAlphaWatermark,
      lfnAlphaKind: stealthInfo.lfnAlphaKind,
    );
  }

  /// 通过表单字段修改 PNG 原图元数据，保留未触及的 Comment JSON 字段。
  Future<Uint8List> applyFormEdit(
    InspectedImageMetadata source,
    MetadataFormEdit edit, {
    bool syncStealth = false,
  }) async {
    if (!source.isPng) {
      throw const FormatException('Metadata editing only supports PNG files');
    }

    final rawComment = source.rawTextChunks['Comment'] ?? source.stealthRawText;
    final existingComment = rawComment == null
        ? null
        : NaiImageMetadata.unwrapEnvelopeComment(rawComment);
    final commentMap = _decodeJsonMap(existingComment);

    final prompt = edit.prompt.trim();
    final negative = edit.negativePrompt.trim();
    final software = edit.software.trim();
    final sourceField = edit.source.trim();
    final sampler = edit.sampler.trim();
    final seed = int.tryParse(edit.seed.trim());
    final steps = int.tryParse(edit.steps.trim());
    final scale = double.tryParse(edit.scale.trim());

    commentMap['prompt'] = prompt;
    commentMap['uc'] = negative;
    if (seed != null) {
      commentMap['seed'] = seed;
    } else if (edit.seed.trim().isEmpty) {
      commentMap.remove('seed');
    }
    if (steps != null) {
      commentMap['steps'] = steps;
    } else if (edit.steps.trim().isEmpty) {
      commentMap.remove('steps');
    }
    if (scale != null) {
      commentMap['scale'] = scale;
    } else if (edit.scale.trim().isEmpty) {
      commentMap.remove('scale');
    }
    if (sampler.isNotEmpty) {
      commentMap['sampler'] = sampler;
    } else {
      commentMap.remove('sampler');
    }

    // 若原图带有 V4/V5 结构化提示词字段，同步更新基础提示词以免读回旧内容。
    _syncV4Caption(commentMap, 'v4_prompt', prompt);
    _syncV4Caption(commentMap, 'v4_negative_prompt', negative);

    final encodedComment = jsonEncode(commentMap);
    final replacements = <String, String?>{
      'Comment': encodedComment,
      'Description': prompt.isEmpty ? null : prompt,
      'Software': software.isEmpty ? null : software,
      'Source': sourceField.isEmpty ? null : sourceField,
    };

    return applyRawChunkEdits(
      source.bytes,
      replacements,
      syncStealth: syncStealth,
      stealthPayload: encodedComment,
    );
  }

  /// 直接按 PNG 文本块键值增删改元数据；值为 `null` 时移除该块。
  Future<Uint8List> applyRawChunkEdits(
    Uint8List originalPng,
    Map<String, String?> replacements, {
    bool syncStealth = false,
    String? stealthPayload,
  }) async {
    if (!ImageMetadataContainerCodec.isPngHeader(originalPng)) {
      throw const FormatException('Metadata editing only supports PNG files');
    }

    // 禁止改写受保护的 LFN 溯源载体键。
    final sanitized = Map<String, String?>.from(replacements)
      ..remove(protectedCarrierKeyword);

    if (!syncStealth) {
      return ImageMetadataContainerCodec.embedTextChunks(
        originalPng,
        sanitized,
      );
    }

    final payload = stealthPayload ?? sanitized['Comment'];
    if (payload == null || payload.isEmpty) {
      return ImageMetadataContainerCodec.embedTextChunks(
        originalPng,
        sanitized,
      );
    }

    final withStealth = await ImageMetadataContainerCodec.embedMetadata(
      originalPng,
      payload,
      useStealth: true,
    );
    final extra = Map<String, String?>.from(sanitized)..remove('Comment');
    if (extra.isEmpty) return withStealth;
    return ImageMetadataContainerCodec.embedTextChunks(withStealth, extra);
  }

  /// 彻底抹除图片全部明文元数据、EXIF 与 Alpha Stealth 隐写，
  /// 在登录 LFN 会话并传入 [stripImage] 时通过服务端去参重签，否则保留受保护的 LFN 溯源载体。
  Future<SanitizedShareImage> stripAllMetadata(
    Uint8List bytes, {
    required String fileName,
    Future<Uint8List> Function(Uint8List)? stripImage,
  }) {
    return ImageShareSanitizer.sanitizeForShare(
      bytes,
      fileName: fileName,
      stripImage: stripImage,
    );
  }

  ({
    bool hasLfnAlphaWatermark,
    String? lfnAlphaKind,
    bool hasGenerationMetadata,
    String? generationPayload,
  })
  _classifyStealthPayload(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return (
        hasLfnAlphaWatermark: false,
        lfnAlphaKind: null,
        hasGenerationMetadata: false,
        generationPayload: null,
      );
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final lfnRaw = decoded['LFN'];
        final signature = decoded['LFNSignature'];
        if (lfnRaw is String && signature is String && signature.isNotEmpty) {
          String? kind;
          var validHeader = false;
          try {
            final header = jsonDecode(lfnRaw);
            if (header is Map && header['v'] == 1) {
              validHeader = true;
              if (header['kind'] is String &&
                  (header['kind'] as String).isNotEmpty) {
                kind = header['kind'] as String;
              }
            }
          } catch (_) {
            // Malformed LFN alpha header is ignored as a provenance claim.
          }
          if (validHeader) {
            final comment = decoded['Comment'];
            final hasComment = comment is String && comment.trim().isNotEmpty;
            return (
              hasLfnAlphaWatermark: true,
              lfnAlphaKind: kind,
              hasGenerationMetadata: hasComment,
              generationPayload: hasComment ? comment : null,
            );
          }
        }
      }
    } catch (_) {
      // Non-JSON or direct stealth text still counts as stealth metadata.
    }
    return (
      hasLfnAlphaWatermark: false,
      lfnAlphaKind: null,
      hasGenerationMetadata: true,
      generationPayload: raw,
    );
  }

  Map<String, dynamic> _decodeJsonMap(String? raw) {
    if (raw == null || raw.trim().isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return Map<String, dynamic>.from(decoded);
      }
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
    } catch (_) {
      // 非 JSON Comment（例如旧版纯文本）时构建新的结构化映射。
    }
    return <String, dynamic>{};
  }

  void _syncV4Caption(
    Map<String, dynamic> commentMap,
    String sectionKey,
    String value,
  ) {
    final section = commentMap[sectionKey];
    if (section is! Map) return;
    final caption = section['caption'];
    if (caption is! Map) return;
    final updatedCaption = Map<String, dynamic>.from(caption)
      ..['base_caption'] = value;
    commentMap[sectionKey] = Map<String, dynamic>.from(section)
      ..['caption'] = updatedCaption;
  }
}
