/// Web-specific platform implementations.
library;

import 'dart:async';
import 'dart:js_interop_unsafe';

// The web half of flutter_rust_bridge by name, not through the conditional
// export the generated code uses: the analyzer resolves that one for the VM,
// where `ExternalLibrary` has no constructor this file could call. This file
// is compiled for the web only (see platform.dart).
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_web.dart';

import 'web_asset_url.dart';

/// Whether we're running on web.
const bool kIsWeb = true;

/// Whether this app was compiled to be shipped. Nothing asks on the web: it
/// has no library to search for.
const bool kIsShipped = bool.fromEnvironment('dart.vm.product');

/// This package's name: Flutter serves a dependency's assets under it.
const _packageName = 'openmls';

/// The WASM module's directory as Flutter keys the assets of a dependency:
/// `packages/<package>/<directory in the package>`. The package declares it
/// under `flutter: assets:` in its pubspec.yaml, for the web only.
const _moduleAssetDir = 'packages/$_packageName/wasm';

/// The module's two files: wasm-bindgen's `no-modules` loader script, and the
/// module that script instantiates.
const _moduleScript = 'openmls_frb.js';
const _moduleWasm = 'openmls_frb_bg.wasm';

/// Web doesn't have isolates in the same way, use a constant.
int getIsolateId() => 0;

/// Native assets are not available on web.
ExternalLibrary? tryLoadNativeAsset(String assetId) => null;

/// No library to name on web.
String? shippedLibraryPath(String stem) => null;

/// Loading from path is not supported on web.
/// Throws [UnsupportedError].
ExternalLibrary openLibraryFromPath(String path) {
  throw UnsupportedError(
    'Custom library paths are not supported on web: the WASM module ships in '
    'the package, as a Flutter web asset.',
  );
}

/// Nothing to count on web: flutter_rust_bridge keeps neither a post function
/// nor an isolate count there, and its init steps for both are no-ops.
void countIsolateInLibrary(ExternalLibrary library) {}

/// A WASM module that [loadWebModule] has loaded, as `RustLib.init` takes it.
class WebModule extends ExternalLibrary {
  const WebModule(
    this.module, {
    required super.debugInfo,
    required super.wasmBindgenName,
  });

  /// What the module's script declares: wasm-bindgen's init function, which has
  /// the functions of the module as its properties.
  final JSFunction module;

  /// Puts it on `window`, where the bindings look the module up at every call.
  void putOnWindow() => globalContext[wasmBindgenName] =
      globalContext[_inUse(wasmBindgenName)] = module;
}

/// The property of `window` that keeps the module in use, for [_loadScript] to put
/// it back. A variable would not do: a script that a program had begun to load can
/// arrive after a hot restart, and that program's variables know no other module.
String _inUse(String wasmBindgenName) => '${wasmBindgenName}_in_use';

/// Loads this package's WASM module and returns what `RustLib.init` takes, a
/// [WebModule].
///
/// The module ships inside the package as a Flutter web asset, so Flutter
/// bundles it into every web app that depends on the package — directly,
/// through another package, or as a member of a pub workspace — and serves it
/// under `assets/`. No build hook is involved: a hook could not tell which
/// app of a workspace was being built, and Flutter's master no longer runs
/// hooks for a web build while data assets are off.
///
/// [wasmBindgenName] is the global the module's script declares, the name
/// the generated bindings read the module by (their `wasmBindgenName`, from
/// `wasm_bindgen_name` in flutter_rust_bridge.yaml), after which `make
/// build-web` names the script's global. wasm-bindgen's own name,
/// `wasm_bindgen`, is every package's, and two packages that kept it could not
/// load in one page.
///
/// Both URLs are asked of Flutter's asset manager ([webAssetUrl]) rather than
/// built from one prefix. Under `flutter build web --web-content-hash`
/// (Flutter 3.50 and later) each file is renamed by its own hash, which only
/// the asset manager knows, and the asset base an app sets applies to both.
/// Otherwise this does what `initializeWasmModule` of flutter_rust_bridge
/// 2.13.0 does, and has to be read against it again at every
/// flutter_rust_bridge upgrade. Five differences are deliberate:
///
/// - The module's URL is handed to wasm-bindgen's init function. That loader
///   calls the function through `Function.prototype.call`, which passes the
///   URL as `this` and no argument, so the function derives the URL from the
///   script's, which content hashing breaks.
/// - No `Function` constructor. That loader copies the script's `let` global
///   onto `window` through one, which a page's Content Security Policy allows
///   only with 'unsafe-eval'; `make build-web` declares it with `var`, already
///   a property of `window`.
/// - A file that does not load is an error, rather than a wait that never
///   ends.
/// - The module is not on `window` yet: [WebModule.putOnWindow] puts it there.
///   Each call of `init` loads a module of its own, and one that comes late,
///   after a download that had hung, say, must not take the place of the one in
///   use.
/// - No warning about cross-origin isolation, which flutter_rust_bridge only
///   logs.
Future<ExternalLibrary> loadWebModule(String wasmBindgenName) async {
  final scriptUrl = webAssetUrl('$_moduleAssetDir/$_moduleScript');
  final wasmUrl = webAssetUrl('$_moduleAssetDir/$_moduleWasm');
  await _ensureServed(scriptUrl);
  final module = await _loadScript(scriptUrl, wasmBindgenName);
  if (module == null || !module.isA<JSFunction>()) {
    throw StateError(
      '$scriptUrl loaded, but put no `$wasmBindgenName` on window: what is '
      "served there is not this package's module loader script, or one that "
      'declares another global. A module built before the bindings named this '
      'one needs a new crate release; bindings generated before the module '
      'need `make codegen`, then `make build-web`.',
    );
  }
  final init = module as JSFunction;
  // One object, as wasm-bindgen's init function takes it from 0.2.93 on
  // (rust/Cargo.toml asks for no older): positional arguments log a
  // deprecation warning there.
  final options = JSObject()..['module_or_path'] = wasmUrl.toJS;
  try {
    await (init.callAsFunction(null, options)! as JSPromise<JSAny?>).toDart;
  } catch (e) {
    await _ensureServed(wasmUrl);
    throw StateError('The WASM module $wasmUrl did not load: $e');
  }
  return WebModule(
    init,
    debugInfo: 'script=$scriptUrl wasm=$wasmUrl',
    wasmBindgenName: wasmBindgenName,
  );
}

/// Throws a [StateError] when [url] is not served, with what to do about it.
///
/// A missing loader script would not always fail on its own: a server that
/// answers an unknown path with the app's HTML page and a 200 (Flutter 3.38's
/// `flutter run --release`, or a host that sends every path to index.html)
/// lets the `<script>` tag load that page and report success. So the script
/// is fetched first, and a response that is not a success, or one that is
/// HTML, is an error. When the request itself fails — an asset base on
/// another origin that sends no CORS headers, say — the script tag may still
/// load, so this stays out of the way.
Future<void> _ensureServed(String url) async {
  final _Response response;
  try {
    response = await _fetch(url.toJS).toDart;
  } catch (_) {
    return;
  }
  final contentType = response.headers.get('content-type'.toJS)?.toDart;
  if (response.ok && !(contentType ?? '').contains('text/html')) return;
  throw StateError(
    '$url is not served (HTTP ${response.status}, '
    '${contentType ?? 'no content type'}), so the WASM module cannot load. '
    '$_packageName ships it in the wasm/ directory of the package, as a '
    'Flutter web asset, which Flutter bundles into the web build of an app '
    'that depends on the package (not as a dev_dependency only). A checkout '
    "from before the package's first release holds none: `make build-web` "
    'builds one. A web app built without Flutter gets no Flutter assets: serve '
    "the package's wasm/ files at that URL. And a server that does not serve "
    'assets/ from the build output does not serve the module either.',
  );
}

/// Adds a `<script>` for [url] and completes once it has run, with what it has
/// declared as [name], or throws when it does not load.
///
/// `make build-web` declares that with `var` at the top level of a classic script,
/// which makes it a property of `window`. It is taken off again, and a module that
/// is in use put back: the browser fires the load event in the task that runs the
/// script, so nothing can come in between and find the wrong one.
Future<JSAny?> _loadScript(String url, String name) {
  final document = globalContext['document']! as JSObject;
  final script = document.callMethod<JSObject>(
    'createElement'.toJS,
    'script'.toJS,
  );
  final loaded = Completer<JSAny?>();
  script['onload'] = ((JSAny? _) {
    final declared = globalContext[name];
    final inUse = globalContext[_inUse(name)];
    // When the script declares nothing, what is there is the one in use, which can be
    // that of the program before a hot restart.
    loaded.complete(declared.strictEquals(inUse).toDart ? null : declared);
    globalContext[name] = inUse;
  }).toJS;
  script['onerror'] = ((JSAny? _) => loaded.completeError(
    StateError('The WASM module loader script $url did not load.'),
  )).toJS;
  script['src'] = url.toJS;
  (document['head']! as JSObject).callMethod<JSAny?>('append'.toJS, script);
  return loaded.future;
}

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external int get status;
  external _Headers get headers;
}

extension type _Headers._(JSObject _) implements JSObject {
  external JSString? get(JSString name);
}

/// Finding library paths is not applicable on web.
String? findLibraryPath(String libraryName, String? packageRoot) => null;

/// Finding package root is not applicable on web.
String? findPackageRoot() => null;

/// Library name is not applicable on web (uses WASM module).
String getLibraryName() => 'openmls_frb.wasm';
