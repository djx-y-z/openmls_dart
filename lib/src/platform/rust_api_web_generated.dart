// Written by `make codegen`, from lib/src/rust/frb_generated.web.dart. Do not edit.
// ignore_for_file: non_constant_identifier_names
// dart format off

import '../rust/frb_generated.web.dart' show RustLibWire;

/// The functions of the bindings that free an object of Rust's, one for each type.
const freeingFunctions = <String>[
  'rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsCredential',
  'rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsEngine',
  'rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsSignatureKeyPair',
];

/// The bindings, with [freeingFunctions] going through [free]: rust_api_web.dart says
/// why.
mixin FreeingFunctions on RustLibWire {
  /// Frees the object at [ptr] with [function], which is this page's own.
  void free(String function, int ptr);

  @override
  void rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsCredential(int ptr) =>
      free('rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsCredential', ptr);

  @override
  void rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsEngine(int ptr) =>
      free('rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsEngine', ptr);

  @override
  void rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsSignatureKeyPair(int ptr) =>
      free('rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsSignatureKeyPair', ptr);
}
