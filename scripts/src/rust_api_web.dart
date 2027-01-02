/// The list that `lib/src/platform/rust_api_web.dart` needs from the bindings: the
/// functions that free an object of Rust's on the web, one for each type. That file
/// says what for.
///
/// `make codegen` writes it, after flutter_rust_bridge's generator, whose output it
/// is read from. It stands outside of `lib/src/rust/`, which `make release` holds to
/// the tag of the native crate, so that it never asks for a new crate by itself.
library;

import 'dart:math' show max;

/// The bindings it is read from: the web's half, and the one of every platform.
const webBindingsPath = 'lib/src/rust/frb_generated.web.dart';
const bindingsPath = 'lib/src/rust/frb_generated.dart';

/// The file it is written to.
const rustApiWebGeneratedPath = 'lib/src/platform/rust_api_web_generated.dart';

/// The text of [rustApiWebGeneratedPath], from that of [webBindingsPath] and that of
/// [bindingsPath].
///
/// Throws a [FormatException] when it does not find a function for every type: the
/// objects of one left out would still be freed by name, in the module of another page.
String rustApiWebGenerated({required String web, required String bindings}) {
  final functions = {
    for (final match in RegExp(
      r'void\s+(rust_arc_decrement_strong_count_\w+)\(\s*int ptr,?\s*\)\s*=>\s*'
      r'wasmModule\s*\.\s*\1\(\s*ptr,?\s*\);',
    ).allMatches(web))
      match[1]!,
  };
  // Each type has a class and what frees its objects. Two names, so that a new
  // flutter_rust_bridge that changes one of them is noticed by the other.
  final types = max(
    'extends RustOpaque'.allMatches(bindings).length,
    'RustArcStaticData('.allMatches(bindings).length,
  );
  if (functions.length != types) {
    throw FormatException(
      '$bindingsPath hands out objects of $types types, and in $webBindingsPath '
      'it finds the functions that free ${functions.length} of them',
    );
  }
  return '''
// Written by `make codegen`, from $webBindingsPath. Do not edit.
// ignore_for_file: non_constant_identifier_names
// dart format off

import '../rust/frb_generated.web.dart' show RustLibWire;

/// The functions of the bindings that free an object of Rust's, one for each type.
const freeingFunctions = <String>[
${functions.map((function) => "  '$function',\n").join()}];

/// The bindings, with [freeingFunctions] going through [free]: rust_api_web.dart says
/// why.
mixin FreeingFunctions on RustLibWire {
  /// Frees the object at [ptr] with [function], which is this page's own.
  void free(String function, int ptr);
${functions.map(_override).join()}}
''';
}

String _override(String function) =>
    '''

  @override
  void $function(int ptr) =>
      free('$function', ptr);
''';
