/// What the bindings call Rust through, where it is not flutter_rust_bridge's
/// default.
library;

export 'rust_api_io.dart' if (dart.library.js_interop) 'rust_api_web.dart';
