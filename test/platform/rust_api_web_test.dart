// On the web, an object of Rust's is freed in the module of the page it was made
// in: see lib/src/platform/rust_api_web.dart. What that does is checked in a browser,
// by `make test-example-web`. This checks that no type is left out.
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../scripts/src/rust_api_web.dart';

void main() {
  test('every type that Rust hands out is freed by its own page', () {
    // A checkout on Windows can have other line endings.
    String read(String path) =>
        File(path).readAsStringSync().replaceAll('\r\n', '\n');
    const written = rustApiWebGeneratedPath;
    expect(File(written).existsSync(), isTrue, reason: 'run `make codegen`');
    expect(
      read(written),
      rustApiWebGenerated(
        web: read(webBindingsPath),
        bindings: read(bindingsPath),
      ),
      reason: '$written is not what `make codegen` writes: run it',
    );
  });
}
