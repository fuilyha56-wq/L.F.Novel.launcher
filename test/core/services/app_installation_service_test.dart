import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/core/services/app_installation_service.dart';

void main() {
  group('AppInstallationService', () {
    test('detects executable inside install directory', () {
      expect(
        AppInstallationService.isExecutableInsideInstallDir(
          executablePath:
              r'C:\Users\alice\AppData\Local\Programs\Love for NAI\lfn_launcher.exe',
          installLocation:
              r'C:\Users\alice\AppData\Local\Programs\Love for NAI',
        ),
        isTrue,
      );
    });

    test('does not match similar path prefixes', () {
      expect(
        AppInstallationService.isExecutableInsideInstallDir(
          executablePath:
              r'C:\Users\alice\AppData\Local\Programs\Love for NAI Portable\lfn_launcher.exe',
          installLocation:
              r'C:\Users\alice\AppData\Local\Programs\Love for NAI',
        ),
        isFalse,
      );
    });

    test('normalizes slash and trailing separator differences', () {
      expect(
        AppInstallationService.isExecutableInsideInstallDir(
          executablePath:
              'C:/Users/alice/AppData/Local/Programs/Love for NAI/lfn_launcher.exe',
          installLocation:
              r'C:\Users\alice\AppData\Local\Programs\Love for NAI\',
        ),
        isTrue,
      );
    });
  });
}
