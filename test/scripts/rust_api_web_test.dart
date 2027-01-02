import 'package:test/test.dart';

import '../../scripts/src/rust_api_web.dart';

const _free = 'rust_arc_decrement_strong_count_';
const _type =
    'RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerDoor';

/// Web bindings as flutter_rust_bridge writes them, with [functions] in the class
/// that the other half of the bindings calls.
String _web(String functions) =>
    '''
class RustLibWire implements BaseWire {
  RustLibWire.fromExternalLibrary(ExternalLibrary lib);
$functions}

@JS('demo_frb_wasm_bindgen')
external RustLibWasmModule get wasmModule;

@JS()
@anonymous
extension type RustLibWasmModule._(JSObject _) implements JSObject {
  external void $_free$_type(int ptr);
}
''';

/// The other half, which has this for each of [types] types.
String _bindings(int types) =>
    'class DoorImpl extends RustOpaque implements Door {\n'
        '  static final _kStaticData = RustArcStaticData(\n'
        '    rustArcDecrementStrongCount: …,\n'
        '  );\n'
        '}\n' *
    types;

/// A name too long for one line, so that `dart format` broke it into several.
const _long =
    '''

  void
  rust_arc_increment_strong_count_$_type(
    int ptr,
  ) => wasmModule
      .rust_arc_increment_strong_count_$_type(
        ptr,
      );

  void
  $_free$_type(
    int ptr,
  ) => wasmModule
      .$_free$_type(
        ptr,
      );
''';

/// A short one, on as few lines as fit.
const _short =
    '''

  void ${_free}RustOpaque_i_32(int ptr) =>
      wasmModule.${_free}RustOpaque_i_32(ptr);
''';

/// The functions that [source] overrides, each with the one it frees through.
Map<String, String> _overrides(String source) => {
  for (final match in RegExp(
    r"  @override\n  void (\w+)\(int ptr\) =>\n      free\('(\w+)', ptr\);\n",
  ).allMatches(source))
    match[1]!: match[2]!,
};

void main() {
  test('every function that frees an object is there once, under its name', () {
    final source = rustApiWebGenerated(
      web: _web('$_long$_short'),
      bindings: _bindings(2),
    );
    expect(
      source,
      contains(
        'const freeingFunctions = <String>[\n'
        "  '$_free$_type',\n"
        "  '${_free}RustOpaque_i_32',\n"
        '];\n',
      ),
    );
    expect(_overrides(source), {
      '$_free$_type': '$_free$_type',
      '${_free}RustOpaque_i_32': '${_free}RustOpaque_i_32',
    });
    expect('@override'.allMatches(source), hasLength(2));
  });

  test('a package that hands out no object gets an empty list', () {
    final source = rustApiWebGenerated(web: _web(''), bindings: _bindings(0));
    expect(source, contains('const freeingFunctions = <String>[\n];\n'));
    expect(source, contains('mixin FreeingFunctions on RustLibWire {'));
    expect(source, isNot(contains('@override')));
  });

  test('line endings of Windows change nothing', () {
    final web = _web('$_long$_short');
    expect(
      rustApiWebGenerated(
        web: web.replaceAll('\n', '\r\n'),
        bindings: _bindings(2).replaceAll('\n', '\r\n'),
      ),
      rustApiWebGenerated(web: web, bindings: _bindings(2)),
    );
  });

  // As a later flutter_rust_bridge may write them.
  for (final (what, function) in [
    ('has another name', _short.replaceAll(_free, 'rust_arc_free_')),
    ('calls another one', _short.replaceFirst('.$_free', '.free_')),
    ('does more', _short.replaceFirst('=>', '{').replaceFirst(';', '; }')),
  ]) {
    test('a type whose function $what is refused, not left out', () {
      expect(
        () => rustApiWebGenerated(
          web: _web('$_long$function'),
          bindings: _bindings(2),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains('objects of 2 types'), contains('free 1 of them')),
          ),
        ),
      );
    });
  }

  test('and so are all types, when neither name is what it was', () {
    for (final (name, later) in [
      ('RustArcStaticData', 'RustArcData'),
      ('extends RustOpaque', 'extends RustObject'),
    ]) {
      expect(
        () => rustApiWebGenerated(
          web: _web(_long.replaceAll(_free, 'rust_arc_free_')),
          bindings: _bindings(1).replaceAll(name, later),
        ),
        throwsFormatException,
        reason: '$name became $later',
      );
    }
  });
}
