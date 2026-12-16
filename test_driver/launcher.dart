import 'package:flutter/foundation.dart';
import 'package:flutter_driver/driver_extension.dart';
import 'package:lfn_launcher/main.dart' as app;

/// Entry point for local MCP sessions only. Keep the production import graph
/// independent of Flutter Driver, even when a stray dart-define is present.
void main() {
  if (kDebugMode && const bool.fromEnvironment('ENABLE_FLUTTER_DRIVER')) {
    app.runLauncher(
      beforeBinding: () =>
          enableFlutterDriverExtension(enableTextEntryEmulation: false),
    );
    return;
  }
  app.main();
}
