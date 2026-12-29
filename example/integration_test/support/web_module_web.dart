import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

/// The module, as the bindings find it at every call: `wasm_bindgen_name` in
/// flutter_rust_bridge.yaml.
JSObject get _module => globalContext['openmls_frb_wasm_bindgen']! as JSObject;

/// The names of the module's functions that free an object of Rust's.
List<String> freeingFunctions() => (globalContext['Object']! as JSObject)
    .callMethod<JSArray<JSString>>('keys'.toJS, _module)
    .toDart
    .map((name) => name.toDart)
    .where((name) => name.startsWith('rust_arc_decrement_strong_count_'))
    .toList();

/// Calls [function] of the module as a page does that is gone.
void callByName(String function, int address) =>
    _module.callMethod<JSAny?>(function.toJS, address.toJS);

/// The memory of the module, as it is now: it moves when it grows.
Future<Uint8List> moduleMemory() async {
  // Once it has started, wasm-bindgen's init function answers with its exports.
  final start = _module as JSFunction;
  final exports = await (start.callAsFunction()! as JSPromise<JSObject>).toDart;
  final buffer = (exports['memory']! as JSObject)['buffer']! as JSArrayBuffer;
  return buffer.toDart.asUint8List();
}
