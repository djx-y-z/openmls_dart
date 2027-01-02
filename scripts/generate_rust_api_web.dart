#!/usr/bin/env dart

/// Writes lib/src/platform/rust_api_web_generated.dart from the bindings.
/// `make codegen` runs it after flutter_rust_bridge's generator. See
/// `scripts/src/rust_api_web.dart`.
library;

import 'dart:io';

import 'src/common.dart';
import 'src/rust_api_web.dart';

void main() {
  final root = getPackageDir().path;
  String read(String path) => File('$root/$path').readAsStringSync();
  try {
    final list = rustApiWebGenerated(
      web: read(webBindingsPath),
      bindings: read(bindingsPath),
    );
    File('$root/$rustApiWebGeneratedPath').writeAsStringSync(list);
  } on FileSystemException catch (e) {
    logError('${e.message}: ${e.path}');
    exit(1);
  } on FormatException catch (e) {
    logError(
      '$rustApiWebGeneratedPath was not written. scripts/src/rust_api_web.dart '
      'does not read these bindings right: ${e.message}.',
    );
    exit(1);
  }
  logSuccess('Wrote $rustApiWebGeneratedPath.');
}
