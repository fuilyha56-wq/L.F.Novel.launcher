import 'dart:convert';

/// Thrown when a partially disclosed prompt is not a valid token subset of
/// the original generation prompt (mirrors LFN Web `gallery-publication.ts`).
class CreatorPromptSubsetException implements Exception {
  const CreatorPromptSubsetException(this.message);
  final String message;

  @override
  String toString() => message;
}

final _numericScopePattern = RegExp(r'^([+-]?(?:\d+(?:\.\d+)?|\.\d+))::');

/// Flatten tags with their exact emphasis ancestry; commas inside a weighted
/// group remain scoped, and parentheses stay literal tag text.
List<String> promptAtoms(String text) {
  final atoms = <String>[];
  var index = 0;

  void parse(List<String> scopes, [String closing = '']) {
    final leaf = StringBuffer();
    void flush() {
      final value = leaf.toString().trim();
      if (value.isNotEmpty) {
        atoms.add(jsonEncode([scopes, value]));
      }
      leaf.clear();
    }

    while (index < text.length) {
      if (closing.isNotEmpty && text.startsWith(closing, index)) {
        flush();
        index += closing.length;
        return;
      }
      final char = text[index];
      if (char == r'\') {
        if (index + 1 >= text.length) {
          throw const CreatorPromptSubsetException('Incomplete escape');
        }
        leaf.write(text.substring(index, index + 2));
        index += 2;
        continue;
      }
      if ((char == '"' || char == "'") && leaf.toString().trim().isEmpty) {
        final quote = char;
        leaf.write(char);
        index++;
        var ended = false;
        while (index < text.length) {
          final next = text[index++];
          leaf.write(next);
          if (next == r'\' && index < text.length) {
            leaf.write(text[index++]);
          } else if (next == quote) {
            ended = true;
            break;
          }
        }
        if (!ended) {
          throw const CreatorPromptSubsetException('Unclosed quote');
        }
        continue;
      }
      if (text.startsWith('/*', index)) {
        final end = text.indexOf('*/', index + 2);
        if (end < 0) {
          throw const CreatorPromptSubsetException('Unclosed comment');
        }
        leaf.write(text.substring(index, end + 2));
        index = end + 2;
        continue;
      }
      final numeric = leaf.toString().trim().isEmpty
          ? _numericScopePattern.firstMatch(text.substring(index))
          : null;
      if (numeric != null) {
        flush();
        index += numeric.group(0)!.length;
        parse([...scopes, '${numeric.group(1)}::'], '::');
        continue;
      }
      if (char == '{' || char == '[') {
        flush();
        index++;
        parse([...scopes, char], char == '{' ? '}' : ']');
        continue;
      }
      if (char == '(') {
        var depth = 0;
        do {
          final next = text[index++];
          leaf.write(next);
          if (next == r'\' && index < text.length) {
            leaf.write(text[index++]);
          } else if (next == '(') {
            depth++;
          } else if (next == ')') {
            depth--;
          }
        } while (index < text.length && depth > 0);
        if (depth != 0) {
          throw const CreatorPromptSubsetException('Unclosed parenthesis');
        }
        continue;
      }
      if (char == '}' || char == ']' || text.startsWith('::', index)) {
        throw const CreatorPromptSubsetException('Unbalanced weight scope');
      }
      if (char == ',' || char == '，' || char == '\n' || char == '\r') {
        flush();
        index++;
        continue;
      }
      leaf.write(char);
      index++;
    }
    if (closing.isNotEmpty) {
      throw const CreatorPromptSubsetException('Unclosed weight scope');
    }
    flush();
  }

  parse(const []);
  return atoms;
}

/// Validates that [disclosed] only removes atoms from [original] without
/// adding, rewriting, changing weights, or increasing duplicate counts.
void assertPromptSubset(String original, String disclosed) {
  if (disclosed.length > 20000) {
    throw const CreatorPromptSubsetException('Prompt exceeds 20000 characters');
  }
  final available = <String, int>{};
  for (final atom in promptAtoms(original)) {
    available[atom] = (available[atom] ?? 0) + 1;
  }
  for (final atom in promptAtoms(disclosed)) {
    final remaining = available[atom] ?? 0;
    if (remaining <= 0) {
      final decoded = jsonDecode(atom) as List<dynamic>;
      final content = decoded[1] as String;
      final preview =
          content.length > 120 ? content.substring(0, 120) : content;
      throw CreatorPromptSubsetException(preview);
    }
    available[atom] = remaining - 1;
  }
}

/// Returns the offending snippet or syntax reason if [disclosed] is not a
/// valid subset of [original], or `null` when valid.
String? validatePromptSubset(String original, String disclosed) {
  if (disclosed.trim().isEmpty) return null;
  try {
    assertPromptSubset(original, disclosed);
    return null;
  } on CreatorPromptSubsetException catch (error) {
    return error.message;
  }
}

/// Splits top-level prompt segments while keeping quotes, comments,
/// parentheses, `{...}`, `[...]`, and `num::...::` spans intact so users can
/// toggle whole tags or weighted groups cleanly via chips.
List<String> extractSelectablePromptSegments(String original) {
  final segments = <String>[];
  var start = 0;
  var index = 0;
  var braceDepth = 0;
  var bracketDepth = 0;
  var parenDepth = 0;
  var numericDepth = 0;

  void flush(int end) {
    final value = original.substring(start, end).trim();
    if (value.isNotEmpty) segments.add(value);
  }

  while (index < original.length) {
    final char = original[index];
    if (char == r'\' && index + 1 < original.length) {
      index += 2;
      continue;
    }
    if (original.startsWith('/*', index)) {
      final end = original.indexOf('*/', index + 2);
      if (end < 0) break;
      index = end + 2;
      continue;
    }
    if ((char == '"' || char == "'") &&
        original.substring(start, index).trim().isEmpty) {
      final quote = char;
      index++;
      while (index < original.length) {
        final next = original[index++];
        if (next == r'\' && index < original.length) {
          index++;
        } else if (next == quote) {
          break;
        }
      }
      continue;
    }
    final numeric = _numericScopePattern.firstMatch(original.substring(index));
    if (numeric != null && parenDepth == 0) {
      numericDepth++;
      index += numeric.group(0)!.length;
      continue;
    }
    if (original.startsWith('::', index) && numericDepth > 0 && parenDepth == 0) {
      numericDepth--;
      index += 2;
      continue;
    }
    if (char == '(') {
      parenDepth++;
      index++;
      continue;
    }
    if (char == ')' && parenDepth > 0) {
      parenDepth--;
      index++;
      continue;
    }
    if (parenDepth == 0) {
      if (char == '{') {
        braceDepth++;
        index++;
        continue;
      }
      if (char == '}' && braceDepth > 0) {
        braceDepth--;
        index++;
        continue;
      }
      if (char == '[') {
        bracketDepth++;
        index++;
        continue;
      }
      if (char == ']' && bracketDepth > 0) {
        bracketDepth--;
        index++;
        continue;
      }
      if (braceDepth == 0 &&
          bracketDepth == 0 &&
          numericDepth == 0 &&
          (char == ',' || char == '，' || char == '\n' || char == '\r')) {
        flush(index);
        index++;
        start = index;
        continue;
      }
    }
    index++;
  }
  flush(original.length);
  return segments;
}
