import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:html/parser.dart' as html;
import 'package:unorm_dart/unorm_dart.dart' as unorm;

/// SD1.5 CLIP byte-level BPE，仅读取本地 tokenizer 文件。
final class LocalClipTokenizer {
  LocalClipTokenizer._(this._vocab, this._ranks)
    : _bos = _vocab[_start]!,
      _eos = _vocab[_end]!;

  static const _start = '<|startoftext|>';
  static const _end = '<|endoftext|>';
  static final _bytes = _byteEncoder();
  static final _whitespace = RegExp(r'\s+', unicode: true);
  static final _pattern = RegExp(
    r"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d|\p{L}+|\p{N}|[^\s\p{L}\p{N}]+",
    caseSensitive: false,
    unicode: true,
  );

  final Map<String, int> _vocab;
  final Map<(String, String), int> _ranks;
  final int _bos;
  final int _eos;
  final _cache = <String, List<int>>{};

  factory LocalClipTokenizer.open(String directory) {
    if (directory.trim().isEmpty || directory.contains('\u0000')) {
      throw const FormatException('Invalid local tokenizer directory');
    }
    final root = Directory(directory).uri;
    final decoded = jsonDecode(
      File.fromUri(root.resolve('vocab.json')).readAsStringSync(encoding: utf8),
    );
    if (decoded is! Map<String, dynamic> || decoded.isEmpty) {
      throw const FormatException('CLIP vocabulary must be a nonempty object');
    }
    final vocab = <String, int>{};
    final ids = <int>{};
    for (final entry in decoded.entries) {
      final id = entry.value;
      if (entry.key.isEmpty ||
          id is! int ||
          id < 0 ||
          id >= decoded.length ||
          id > 0x7fffffff ||
          !ids.add(id)) {
        throw const FormatException('Invalid or duplicate CLIP vocabulary ID');
      }
      vocab[entry.key] = id;
    }
    final available = <String>{
      for (final byte in _bytes) ...[byte, '$byte</w>'],
    };
    if (!vocab.keys.toSet().containsAll({...available, _start, _end})) {
      throw const FormatException(
        'CLIP vocabulary lacks byte or special tokens',
      );
    }
    final ranks = <(String, String), int>{};
    final lines = const LineSplitter().convert(
      File.fromUri(root.resolve('merges.txt')).readAsStringSync(encoding: utf8),
    );
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (line.isEmpty || (index == 0 && line == '#version: 0.2')) continue;
      final pair = line.split(_whitespace);
      if (pair.length != 2 ||
          !available.contains(pair[0]) ||
          !available.contains(pair[1]) ||
          !vocab.containsKey('${pair[0]}${pair[1]}')) {
        throw FormatException('Invalid CLIP merge at line ${index + 1}');
      }
      final key = (pair[0], pair[1]);
      if (ranks.containsKey(key)) {
        throw FormatException('Duplicate CLIP merge at line ${index + 1}');
      }
      ranks[key] = ranks.length;
      available.add('${pair[0]}${pair[1]}');
    }
    if (vocab.length != available.length + 2) {
      throw const FormatException('CLIP vocabulary and merges do not agree');
    }
    return LocalClipTokenizer._(vocab, ranks);
  }

  /// 固定返回 77 个 ID：BOS、最多 75 个文本词元、EOS 和 EOS padding。
  Int32List encode(String text) {
    final result = Int32List(77)..fillRange(0, 77, _eos);
    result[0] = _bos;
    var offset = 1;
    final cleaned = _clean(
      text,
    ).replaceAll(_whitespace, ' ').trim().toLowerCase();
    for (final match in _pattern.allMatches(cleaned)) {
      for (final id in _tokenIds(match[0]!)) {
        if (offset == 76) return result;
        result[offset++] = id;
      }
    }
    return result;
  }

  List<int> _tokenIds(String token) {
    if (token == _start || token == _end) return [_vocab[token]!];
    final cached = _cache[token];
    if (cached != null) return cached;
    var pieces = [for (final byte in utf8.encode(token)) _bytes[byte]];
    pieces[pieces.length - 1] += '</w>';
    while (pieces.length > 1) {
      var bestIndex = -1;
      var bestRank = _ranks.length;
      for (var i = 0; i < pieces.length - 1; i++) {
        final rank = _ranks[(pieces[i], pieces[i + 1])];
        if (rank != null && rank < bestRank) {
          bestRank = rank;
          bestIndex = i;
        }
      }
      if (bestIndex < 0) break;
      final left = pieces[bestIndex];
      final right = pieces[bestIndex + 1];
      final merged = <String>[];
      for (var i = 0; i < pieces.length; i++) {
        if (i + 1 < pieces.length &&
            pieces[i] == left &&
            pieces[i + 1] == right) {
          merged.add('$left$right');
          i++;
        } else {
          merged.add(pieces[i]);
        }
      }
      pieces = merged;
    }
    final ids = [for (final piece in pieces) _vocab[piece]!];
    if (_cache.length < 4096) _cache[token] = ids;
    return ids;
  }

  static String _clean(String text) {
    text = unorm.nfc(text);
    // CLIP 连续两次解码 HTML 实体；保护尖括号，保留提示词中的字面标签。
    for (var i = 0; i < 2 && text.contains('&'); i++) {
      text =
          html
              .parseFragment(
                text.replaceAll('<', '&lt;').replaceAll('>', '&gt;'),
              )
              .text ??
          '';
    }
    return text;
  }

  static List<String> _byteEncoder() {
    final visible = <int>[
      for (var i = 33; i <= 126; i++) i,
      for (var i = 161; i <= 172; i++) i,
      for (var i = 174; i <= 255; i++) i,
    ].toSet();
    var extra = 256;
    return [
      for (var byte = 0; byte < 256; byte++)
        String.fromCharCode(visible.contains(byte) ? byte : extra++),
    ];
  }
}
