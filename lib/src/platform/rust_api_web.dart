// Two classes of flutter_rust_bridge that its default API is made of, and that it
// does not export. pubspec.yaml pins it to one version. At an upgrade, read this file
// against `BaseEntrypoint.initImpl`.
// ignore_for_file: implementation_imports
//
// The analyzer resolves conditional imports for the VM, as in frb_generated.web.dart.
// ignore_for_file: argument_type_not_assignable
//
// The names are the bindings'.
// ignore_for_file: non_constant_identifier_names

import 'dart:js_interop_unsafe';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_web.dart';
import 'package:flutter_rust_bridge/src/generalized_frb_rust_binding/_web.dart';
import 'package:flutter_rust_bridge/src/main_components/port_manager.dart';

import '../rust/frb_generated.dart';
import '../rust/frb_generated.web.dart' show RustLibWire;

/// flutter_rust_bridge's API, but with the objects of this page freed in the module
/// of this page, and in no other.
///
/// The bindings look the module up on `window` at every call. When a page is reloaded,
/// or another one of the site follows it in the same tab, Chrome still runs the
/// finalizers of the page that is gone (measured in 113 and 159; the HTML standard
/// forbids it), and `window` is the new page's by then. So the old page's objects were
/// freed in the new page's module: a number at an address that means something else
/// there went down by one. That could be part of a key or of a group's state, or the
/// count of an object in use, which was then freed.
///
/// So the functions that free an object are taken off the module here, and only this
/// page's bindings have them. What a page that is gone finds in their place does
/// nothing. That page can be one of an earlier release.
///
/// [library] has just been loaded, and no other call of `Openmls.init` has loaded one
/// since. Between the start of the module and this call there are only microtasks, and
/// finalizers do not run among those.
///
/// `RustLib.dispose` does not close the [PortManager] made here. No function of this
/// package uses it: one that takes a callback or another object of Dart's would.
RustLibApi? rustApi(ExternalLibrary library) {
  final handler = BaseHandler();
  final binding = GeneralizedFrbRustBinding(library);
  return RustLibApiImpl(
    handler: handler,
    wire: _Wire(library),
    generalizedFrbRustBinding: binding,
    portManager: PortManager(binding, handler),
  );
}

const _free = 'rust_arc_decrement_strong_count_';

/// Takes every function that frees an object off [module].
Map<String, JSFunction> _takeFrom(JSObject module) {
  final nothing = ((JSAny? _) {}).toJS;
  final names = (globalContext['Object']! as JSObject)
      .callMethod<JSArray<JSString>>('keys'.toJS, module)
      .toDart;
  final functions = <String, JSFunction>{};
  for (final name in names.map((name) => name.toDart)) {
    if (!name.startsWith(_free)) continue;
    functions[name] = module[name]! as JSFunction;
    module[name] = nothing;
  }
  return functions;
}

/// Every type that Rust hands out needs its function here:
/// `test/platform/rust_api_web_test.dart` compares them with the bindings.
class _Wire extends RustLibWire {
  _Wire(super.lib)
    : _functions = _takeFrom(globalContext[lib.wasmBindgenName]! as JSObject),
      super.fromExternalLibrary();

  final Map<String, JSFunction> _functions;

  void _call(String type, int ptr) =>
      _functions['${_free}RustOpaque_flutter_rust_bridgefor_generated'
              'RustAutoOpaqueInner$type']!
          .callAsFunction(null, ptr.toJS);

  @override
  void
  rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsCredential(
    int ptr,
  ) => _call('MlsCredential', ptr);

  @override
  void
  rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsEngine(
    int ptr,
  ) => _call('MlsEngine', ptr);

  @override
  void
  rust_arc_decrement_strong_count_RustOpaque_flutter_rust_bridgefor_generatedRustAutoOpaqueInnerMlsSignatureKeyPair(
    int ptr,
  ) => _call('MlsSignatureKeyPair', ptr);
}
