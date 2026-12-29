// What a script in the page can reach of the WASM module. There is nothing of the kind
// natively, where a capability does not ask.
export 'web_module_web.dart' if (dart.library.io) 'web_module_io.dart';
