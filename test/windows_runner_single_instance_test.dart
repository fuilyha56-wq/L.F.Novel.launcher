import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('runner waits for a starting first instance before exiting', () {
    final source = File('windows/runner/main.cpp').readAsStringSync();

    expect(source, contains('kExistingWindowWaitTimeoutMs'));
    expect(source, contains('WaitForExistingFlutterWindow'));
    expect(
      source,
      contains('WakeUpExistingWindow(kExistingWindowWaitTimeoutMs)'),
    );
    expect(source, contains('MessageBoxW'));
    expect(source, contains('already starting'));
  });

  test('Windows startup and the ready window use one wake-up title', () {
    final runner = File('windows/runner/main.cpp').readAsStringSync();
    final dart = File('lib/main.dart').readAsStringSync();
    const name = 'Love for NAI 启动器';
    expect(runner, contains('kLauncherWindowTitle[] = L"$name"'));
    expect(runner, contains('window.Create(kLauncherWindowTitle,'));
    expect(runner, contains('GetWindowTitle(hwnd) != kLauncherWindowTitle'));
    final title = RegExp(r"title:\s*Platform\.isWindows\s*\?\s*'([^']+)'");
    expect(title.firstMatch(dart)?.group(1), name);
  });
}
