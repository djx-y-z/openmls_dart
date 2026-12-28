/// IO-specific platform implementations for native platforms.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

/// Whether we're running on web.
const bool kIsWeb = false;

/// Whether this program was compiled to be shipped: by `dart build`, or as a
/// Flutter app in release mode.
const bool kIsShipped = bool.fromEnvironment('dart.vm.product');

/// Get a unique identifier for the current isolate.
int getIsolateId() => Isolate.current.hashCode;

/// Try to load library via native assets build hook.
///
/// Note: DynamicLibrary.open(assetId) with 'package:' URIs doesn't work
/// in Dart - it tries to open the URI as a literal file path. Only
/// `@Native(assetId:)` externals resolve through the asset mapping, and
/// flutter_rust_bridge needs an [ExternalLibrary] handle, so we resolve the
/// actual file path ourselves - see [nativeAssetSearchPaths].
// ignore: avoid_unused_constructor_parameters
ExternalLibrary? tryLoadNativeAsset(String assetId) {
  // The assetId parameter is kept for API compatibility but not used.
  // We know where the build hook puts the library.

  for (final path in nativeAssetSearchPaths(getLibraryName())) {
    final file = File(path);
    if (!file.existsSync()) continue;
    try {
      return ExternalLibrary.open(file.absolute.path);
    } catch (_) {
      // Keep probing: a candidate that cannot be opened at all - corrupt, or
      // built for another architecture - must not stop the search. This does
      // not cover a merely *stale* library: dlopen binds lazily, so an
      // out-of-date build opens fine and only fails later, on a missing
      // symbol.
    }
  }

  return null;
}

/// Where each toolchain installs the `CodeAsset` the build hook registered,
/// in probe order.
///
/// [libraryName] is the platform-specific file name from [getLibraryName].
///
/// The entries of a toolchain that runs a program out of its project are
/// relative to the current directory, the package root there. A [shipped]
/// program gets neither of them. It can be started from any directory, and one
/// that looked there would run whatever library somebody had left in it, ahead
/// of its own.
List<String> nativeAssetSearchPaths(
  String libraryName, {
  bool shipped = kIsShipped,
}) {
  final paths = <String>[
    // 1. `dart run` / `dart test` (JIT): the SDK copies bundled code assets
    //    here and maps them in .dart_tool/native_assets.yaml.
    if (!shipped) '.dart_tool/lib/$libraryName',
  ];

  // 2. The program's own bundle. `dart build cli` (AOT) puts the executable in
  //    bin/ and the library in lib/ next to it. A Flutter app keeps it beside
  //    the executable on Windows and in lib/ there on Linux; those go first,
  //    because `../lib/` is outside such an app's directory. On macOS it is a
  //    framework: see [shippedLibraryPath].
  try {
    final executableDir = File(Platform.resolvedExecutable).parent.path;
    if (shipped && Platform.isWindows) paths.add('$executableDir/$libraryName');
    if (shipped && Platform.isLinux) {
      paths.add('$executableDir/lib/$libraryName');
    }
    paths.add('$executableDir/../lib/$libraryName');
  } catch (_) {
    // An embedder without a resolvable executable path must not take the
    // other candidates down with it.
  }

  // 3. `flutter test`: flutter_tools installs the hooked library under
  //    build/native_assets/<os>/ and hands flutter_tester a
  //    build/unit_test_assets/NativeAssetsManifest.json pointing at it. It
  //    never creates .dart_tool/lib/, and on macOS and Linux nothing on
  //    flutter_tester's dlopen search path covers that directory - so without
  //    this entry a Flutter package's own unit tests cannot load the library
  //    the hook just provisioned for them. Windows already resolved it:
  //    flutter_tools prepends the same directory to the tester's PATH, which
  //    is where Windows looks for a DLL. `build` is flutter_tools'
  //    default build directory; a project that moved it with
  //    `flutter config --build-dir` falls through to the FRB loader.
  if (!shipped) {
    paths.add('build/native_assets/${Platform.operatingSystem}/$libraryName');
  }

  return paths;
}

/// What a [shipped] program opens once none of [nativeAssetSearchPaths] has
/// held the library, or null where flutter_rust_bridge's loader is to ask the
/// system for it by name.
///
/// macOS and Windows look for a bare name in the working directory as well:
/// macOS before the app's own bundle, unless the program has the hardened
/// runtime, and Windows after it. So there a shipped program names a place:
///
/// - macOS: the framework in the bundle of a Flutter app. By its path and not
///   by an `@rpath`, because the run paths of Flutter's engine name
///   `/usr/local/lib` before the bundle.
/// - Windows: the executable's directory. It has been searched by now, and the
///   error says where the library belongs.
///
/// Linux and Android do not look for a name in the working directory, and iOS
/// runs no code that the app was not signed with.
///
/// [stem] is the crate's name, without a platform's prefix or extension.
String? shippedLibraryPath(String stem, {bool shipped = kIsShipped}) {
  if (!shipped) return null;
  final executableDir = File(Platform.resolvedExecutable).parent;
  if (Platform.isMacOS) {
    return '${executableDir.parent.path}/Frameworks/$stem.framework/$stem';
  }
  // coverage:ignore-start
  if (Platform.isWindows) return '${executableDir.path}/$stem.dll';
  return null;
  // coverage:ignore-end
}

/// Load library from a file path.
// coverage:ignore-start
ExternalLibrary openLibraryFromPath(String path) {
  return ExternalLibrary.open(path);
}
// coverage:ignore-end

/// Counts this isolate in [library]'s own count of live isolates. Call it
/// before `RustLib.init`.
///
/// Every Rust-to-Dart message - the result of an async call, the invocation of
/// a store callback - goes through one process-wide function pointer per
/// native library, and flutter_rust_bridge replaces it with a no-op once that
/// library's count of live isolates drops to zero (its guard against posting
/// after `Dart_Cleanup`). An isolate left out of the count is therefore left
/// with the no-op as soon as the last counted isolate shuts down: every async
/// call from then on waits forever for an answer that was dropped, while sync
/// calls, which post nothing, keep working. flutter_rust_bridge 2.13.0 leaves
/// an isolate out in two ways, and counting it here first closes both:
///
/// - **Another FRB library was initialized first in this isolate.** The
///   watcher that counts an isolate is one per isolate in flutter_rust_bridge's
///   Dart code, shared by every FRB library, while each native library keeps a
///   count of its own. `RustLib.init` therefore counts the isolate only in
///   whichever library initialized first, and a worker isolate that uses only
///   this one and exits takes its count to zero while this isolate still uses
///   it. Deterministic, no timing involved.
/// - **An isolate shut down during `RustLib.init`.** It installs the real
///   function before it counts the isolate, so the last other counted isolate
///   can install the no-op in between. Counted first, this isolate keeps the
///   count above zero for as long as it lives. What stays open is a finalizer
///   that has already taken the count to zero and not yet written the no-op -
///   a few instructions on another thread, which only a lock inside
///   flutter_rust_bridge can close.
///
/// Where this library is the first, `RustLib.init` counts the isolate a second
/// time. That is harmless: each count is undone by its own finalizer when the
/// isolate shuts down.
///
/// The isolate is counted once in each native library it is given, not once
/// altogether. An `init` that failed after this call and is tried again with
/// another library path loads another native image, which keeps a count of
/// its own; remembering only that the isolate had been counted somewhere left
/// it out of the library the second attempt went on to use. The address of the
/// library's counting function tells the images apart: it is the function that
/// owns the count, so the same library opened twice is still counted once.
///
/// `frb_create_shutdown_callback` is flutter_rust_bridge's internal symbol, not
/// its API. A release that renames it makes the lookup, and so `init`, fail
/// loudly rather than hang; this goes once flutter_rust_bridge counts an
/// isolate in every library it initializes.
void countIsolateInLibrary(ExternalLibrary library) {
  final create = library.ffiDynamicLibrary
      .lookup<NativeFunction<Pointer<NativeFinalizerFunction> Function()>>(
        'frb_create_shutdown_callback',
      );
  _isolateCounts[create.address] ??= _IsolateCount(
    create.asFunction<Pointer<NativeFinalizerFunction> Function()>()(),
  );
}

/// Native platforms load no WASM module: the web's loader, never called here.
// coverage:ignore-start
Future<ExternalLibrary> loadWebModule(String wasmBindgenName) =>
    throw UnsupportedError('The WASM module is loaded on the web only.');
// coverage:ignore-end

/// This isolate's entry in the count of each native library it was counted in,
/// by the address of that library's counting function; see
/// [countIsolateInLibrary].
final _isolateCounts = <int, _IsolateCount>{};

/// Keeps the isolate counted for as long as it lives: the native finalizer
/// undoes the count when the isolate shuts down, as flutter_rust_bridge's own
/// watcher does.
final class _IsolateCount implements Finalizable {
  _IsolateCount(Pointer<NativeFinalizerFunction> callback)
    : _finalizer = NativeFinalizer(callback) {
    _finalizer.attach(this, Pointer.fromAddress(0));
  }

  final NativeFinalizer _finalizer;
}

/// Get the platform-specific library name.
String getLibraryName() {
  if (Platform.isMacOS) {
    return 'libopenmls_frb.dylib';
  }
  // coverage:ignore-start
  if (Platform.isLinux) {
    return 'libopenmls_frb.so';
  }
  if (Platform.isWindows) {
    return 'openmls_frb.dll';
  }
  if (Platform.isAndroid) {
    return 'libopenmls_frb.so';
  }
  if (Platform.isIOS) {
    return 'libopenmls_frb.dylib';
  }
  throw UnsupportedError('Unsupported platform: ${Platform.operatingSystem}');
  // coverage:ignore-end
}
