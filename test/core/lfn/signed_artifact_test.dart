import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/lfn/signed_artifact.dart';

void main() {
  const scope = (origin: 'https://example.invalid', owner: 'a', epoch: 7);
  const other = (origin: 'https://example.invalid', owner: 'a', epoch: 8);
  const original = ArtifactPurpose.original;
  const clean = ArtifactPurpose.metadataStripped;
  Stream<List<int>> staged() => Stream.fromIterable([[1], [2, 3]]);
  Future<SignedArtifact> admit({bool valid = true, bool match = true}) =>
      SignedArtifact.admit(
        scope: scope,
        purpose: original,
        current: () => scope,
        verify: () async => (
          scope: scope,
          purpose: original,
          length: 3,
          sha256Hex: sha256.convert([1, 2, 3]).toString(),
          valid: valid,
          shaMatch: match,
        ),
        readStaged: staged,
      );

  test('byte identity alone never admits a failed remote verdict', () async {
    await expectLater(admit(valid: false), throwsStateError);
    await expectLater(admit(match: false), throwsStateError);
  });

  test('re-chunking is fine; truncation and one-byte changes are not', () async {
    final file = await admit();
    Future<void> check(List<int> bytes) => file.checkCopy(
      current: () => scope,
      purpose: original,
      read: () => Stream.value(bytes),
    );
    await check([1, 2, 3]);
    await expectLater(check([1, 2]), throwsStateError);
    await expectLater(check([1, 2, 4]), throwsStateError);
    await expectLater(check([1, 2, 3, 4]), throwsStateError);
  });

  test('no original-as-clean fallback or account switch mid-copy', () async {
    final file = await admit();
    await expectLater(
      file.checkCopy(current: () => scope, purpose: clean, read: staged),
      throwsStateError,
    );
    var current = scope;
    Stream<List<int>> switched() async* {
      yield [1];
      current = other;
      yield [2, 3];
    }
    await expectLater(
      file.checkCopy(current: () => current, purpose: original, read: switched),
      throwsStateError,
    );
  });
}
