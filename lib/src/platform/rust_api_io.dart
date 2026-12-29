import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import '../rust/frb_generated.dart';

/// The default one: natively a finalizer holds the address of the function that
/// frees its object, so it cannot reach another library.
RustLibApi? rustApi(ExternalLibrary library) => null;
