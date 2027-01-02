// What flutter_rust_bridge makes its default API of, and does not export. pubspec.yaml
// pins it to one version. At an upgrade, read this file against
// `BaseEntrypoint.initImpl`, `PortManager` and `BaseLazyPortManager`.
// ignore_for_file: implementation_imports
//
// The analyzer resolves conditional imports for the VM, as in frb_generated.web.dart.
// ignore_for_file: argument_type_not_assignable, invalid_override
// ignore_for_file: return_of_invalid_type

import 'dart:js_interop_unsafe';
import 'dart:math';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_web.dart';
import 'package:flutter_rust_bridge/src/generalized_frb_rust_binding/_web.dart';
import 'package:flutter_rust_bridge/src/generalized_isolate/generalized_isolate.dart';
import 'package:flutter_rust_bridge/src/main_components/port_manager.dart';

import '../rust/frb_generated.dart';
import '../rust/frb_generated.web.dart' show RustLibWire;
import 'platform_web.dart' show WebModule;
import 'rust_api_web_generated.dart';

/// flutter_rust_bridge's API, but this page's objects are freed in its own module
/// alone, and the calls that Rust makes to Dart come to this page alone ([_Calls]).
///
/// The bindings look the module up on `window` at every call. When a page is reloaded,
/// or another one of the site follows it in the same tab, Chrome still runs the
/// finalizers of the page that is gone (measured in 97 to 159; the HTML standard
/// forbids it), and `window` is the new page's by then. So the old page's objects were
/// freed in the new page's module: a number at an address that means something else
/// there went down by one. That could be part of a value in use, or the count of an
/// object in use, which was then freed.
///
/// So the functions that free an object are taken off the module here, before it is
/// put on `window`, and only this page's bindings have them. What a page that is gone
/// finds in their place does nothing. That page can be one that was built before this
/// file existed.
///
/// A program can have one module only: the bindings keep the first of these functions
/// they were given, for each type. So this is null once `RustLib` is initialized, which
/// refuses another module: a call of `init` can come here after one whose
/// `#[frb(init)]` function failed. After `RustLib.dispose` it is not null, and nothing
/// may initialize the package again, as `cleanup` says. Two programs in one page, both
/// with this package in them, get in each other's way: the module of the second takes
/// the place of the first one's.
///
/// `RustLib.dispose` closes a [PortManager] that nothing uses, and the one made here
/// stays open until the page is gone.
RustLibApi? rustApi(ExternalLibrary library) {
  if (RustLib.instance.initialized) return null;
  library as WebModule;
  final functions = _takeFrom(library.module);
  library.putOnWindow();
  final handler = BaseHandler();
  final binding = GeneralizedFrbRustBinding(library);
  return RustLibApiImpl(
    handler: handler,
    wire: _Wire(library, functions),
    generalizedFrbRustBinding: binding,
    portManager: _Calls(binding, handler),
  );
}

/// Takes the functions that free an object off [module]. One that is not there is left
/// out: the module was built from other Rust, and `RustLib.init` is about to say so.
Map<String, JSFunction> _takeFrom(JSObject module) {
  final nothing = ((JSAny? _) {}).toJS;
  final functions = <String, JSFunction>{};
  for (final name in freeingFunctions) {
    final function = module[name];
    if (function == null) continue;
    functions[name] = function as JSFunction;
    module[name] = nothing;
  }
  return functions;
}

/// The bindings, with the functions that free an object taken from [_functions].
class _Wire extends RustLibWire with FreeingFunctions {
  _Wire(super.lib, this._functions) : super.fromExternalLibrary();

  final Map<String, JSFunction> _functions;

  @override
  void free(String function, int ptr) =>
      _functions[function]!.callAsFunction(null, ptr.toJS);
}

/// The way of the calls that Rust makes to this page's Dart.
///
/// It is a `BroadcastChannel`, and a message to one comes to every page of the site
/// that has opened one by the same name. flutter_rust_bridge counts the names from 0
/// in each page, so all tabs had the same one: a call that Rust made in one tab came to
/// the others too, which took the address in it for one in their own memory. After a hot
/// restart, the program from before it did the same. So here the name is random.
///
/// The channels of a `StreamSink` have the same fault, and nothing here helps them.
class _Calls extends DartHandlerPortManager implements PortManager {
  _Calls(super.binding, super.handler);

  late final ReceivePort _channel = broadcastPort(
    List.generate(4, (_) => Random.secure().nextInt(0x100000000)).join('-'),
  )..listen((message) => onData(message as List<dynamic>));

  @override
  NativePortType get port => _channel.sendPort.nativePort;

  @override
  NativePortType get dartHandlerPort => port;

  @override
  void dispose() => _channel.close();
}
