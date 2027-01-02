// The bindings of the running page, which only a test asks for.
// ignore_for_file: implementation_imports, invalid_use_of_internal_member
// ignore_for_file: invalid_use_of_protected_member
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:openmls/src/platform/platform_web.dart';
import 'package:openmls/src/platform/rust_api_web.dart';
import 'package:openmls/src/platform/rust_api_web_generated.dart';
import 'package:openmls/src/rust/frb_generated.dart';

export 'package:openmls/src/platform/rust_api_web_generated.dart'
    show freeingFunctions;

/// The module, as the bindings find it at every call: `wasm_bindgen_name` in
/// flutter_rust_bridge.yaml.
const _name = 'openmls_frb_wasm_bindgen';
JSObject get moduleOnWindow => globalContext[_name]! as JSObject;

/// Calls [function] of the module as a page does that is gone.
void callByName(String function, int address) =>
    moduleOnWindow.callMethod<JSAny?>(function.toJS, address.toJS);

/// Calls [function] as the bindings of this page do to free the object at [address].
void free(String function, int address) {
  final bindings = (RustLib.instance.api as RustLibApiImpl).wire;
  (bindings as FreeingFunctions).free(function, address);
}

/// The name of the channel that brings this page the calls Rust makes to Dart.
String get channelOfCalls {
  // The analyzer takes the port for the VM's, which is no JS object.
  final Object port =
      (RustLib.instance.api as RustLibApiImpl).portManager.dartHandlerPort;
  return ((port as JSObject)['name']! as JSString).toDart;
}

/// Makes the next download hang whose address ends in [end], as on a network that has
/// gone quiet, and completes once it does.
Future<void> hangNextDownload(String end) {
  final fetch = globalContext['fetch']! as JSFunction;
  final hangs = Completer<void>();
  globalContext['fetch'] = ((JSAny? what, [JSAny? options]) {
    if (!'$what'.endsWith(end)) {
      return fetch.callAsFunction(null, what, options);
    }
    globalContext['fetch'] = fetch;
    hangs.complete();
    return Completer<JSAny?>().future.toJS;
  }).toJS;
  return hangs.future;
}

/// Loads the module once more and hands it to the bindings, which use another one.
Future<void> loadModuleAgain() async => rustApi(await loadWebModule(_name));

/// The memory of the module, as it is now: it moves when it grows. A project's own
/// test can see in it that an object is freed: its memory is used again.
Future<Uint8List> moduleMemory() async {
  // Once it has started, wasm-bindgen's init function answers with its exports.
  final start = moduleOnWindow as JSFunction;
  final exports = await (start.callAsFunction()! as JSPromise<JSObject>).toDart;
  final buffer = (exports['memory']! as JSObject)['buffer']! as JSArrayBuffer;
  return buffer.toDart.asUint8List();
}
