import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/constants/storage_keys.dart';
import 'package:lfn_launcher/core/storage/secure_storage_service.dart';
import 'package:lfn_launcher/core/storage/secure_storage_unavailable_exception.dart';
import 'package:mocktail/mocktail.dart';

class _MockFlutterSecureStorage extends Mock implements FlutterSecureStorage {}

const _unavailable = SecureStorageUnavailableException(
  SecureStorageStep.readFile,
  osErrorCode: 32,
);

void main() {
  test(
    'isTokenValid returns false when getAccessToken throws SecureStorageUnavailableException',
    () async {
      final backend = _MockFlutterSecureStorage();
      when(
        () => backend.read(key: StorageKeys.accessToken),
      ).thenThrow(_unavailable);
      final service = SecureStorageService(storage: backend);

      await expectLater(
        service.getAccessToken(),
        throwsA(isA<SecureStorageUnavailableException>()),
      );
      expect(await service.isTokenValid(), isFalse);
    },
  );

  test(
    'isTokenValid returns false when getTokenExpiry throws SecureStorageUnavailableException',
    () async {
      final backend = _MockFlutterSecureStorage();
      when(
        () => backend.write(
          key: StorageKeys.accessToken,
          value: any(named: 'value'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => backend.read(key: StorageKeys.tokenExpiry),
      ).thenThrow(_unavailable);
      final service = SecureStorageService(storage: backend);

      await service.saveAccessToken('pst-sample-token');

      expect(await service.getAccessToken(), 'pst-sample-token');
      expect(await service.isTokenValid(), isFalse);
    },
  );

  test('isTokenValid returns true for a non-expired token', () async {
    final backend = _MockFlutterSecureStorage();
    when(
      () => backend.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenAnswer((_) async {});
    final futureExpiry = DateTime.now().add(const Duration(hours: 1));
    when(
      () => backend.read(key: StorageKeys.tokenExpiry),
    ).thenAnswer((_) async => futureExpiry.toIso8601String());
    final service = SecureStorageService(storage: backend);

    await service.saveAccessToken('pst-valid-token');
    await service.saveTokenExpiry(futureExpiry);

    expect(await service.isTokenValid(), isTrue);
  });
}
