import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// The host fixture and the Android build both link the same Rust crate.
DynamicLibrary openReaderLibrary() {
  if (Platform.isAndroid || Platform.operatingSystem == 'ohos') {
    return DynamicLibrary.open('librust.so');
  }
  if (kDebugMode && Platform.environment.containsKey('FLUTTER_TEST')) {
    final bridge = Platform.environment['JASMINE_TEST_BRIDGE_BINARY'];
    if (bridge != null && bridge.isNotEmpty) {
      final dir = File(bridge).absolute.parent.parent;
      final name =
          Platform.isWindows
              ? 'rust.dll'
              : Platform.isMacOS
              ? 'librust.dylib'
              : 'librust.so';
      return DynamicLibrary.open('${dir.path}/$name');
    }
  }
  return DynamicLibrary.process();
}
