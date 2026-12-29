// On the web, an object of Rust's is freed in the module of the page it was made
// in: see lib/src/platform/rust_api_web.dart. What that does is checked in a browser,
// by example/integration_test/capabilities/web_module.dart. This checks that no type
// is left out: the bindings name one function per type, and that file has to take
// every one of them over.
library;

import 'dart:io';

import 'package:test/test.dart';

const _overrides = 'lib/src/platform/rust_api_web.dart';

/// The functions that free an object which [path] declares: `void`, the name and the
/// parameter.
Set<String> _declaredIn(String path) => {
  for (final match in RegExp(
    r'void\s+(rust_arc_decrement_strong_count_\w+)\(\s*int ptr',
  ).allMatches(File(path).readAsStringSync()))
    match[1]!,
};

void main() {
  test('every type that Rust hands out is freed by its own page', () {
    final bindings = _declaredIn('lib/src/rust/frb_generated.web.dart');
    expect(bindings, isNotEmpty, reason: 'the bindings name them differently');
    expect(
      _declaredIn(_overrides),
      bindings,
      reason: 'add the missing ones to _Wire in rust_api_web.dart',
    );
  });

  test('and by the function of its own type', () {
    final calls = {
      for (final match in RegExp(
        r"RustAutoOpaqueInner(\w+)\(\s*int ptr,?\s*\) => _call\('(\w+)', ptr\);",
      ).allMatches(File(_overrides).readAsStringSync()))
        match[1]!: match[2]!,
    };
    expect(calls, hasLength(_declaredIn(_overrides).length));
    expect(calls, {for (final type in calls.keys) type: type});
  });
}
