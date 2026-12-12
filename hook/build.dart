/// Build hook for downloading and bundling openmls native libraries.
///
/// This hook is automatically invoked by the Dart/Flutter build system
/// when building applications that depend on the openmls package.
///
/// The hook downloads pre-built native libraries from GitHub Releases
/// based on the target platform and architecture.
///
/// Every download is checked against the SHA256 the release publishes, and
/// there is no way to skip the check. Nothing could reach the hook to switch it
/// off in any case: Dart's and Flutter's hook runners give a hook only a fixed
/// list of environment variables (`HOME`, `PATH`, `TMPDIR` and a few more).
///
/// ## How it works
///
/// ### Native platforms (iOS, Android, macOS, Linux, Windows)
/// 1. Hook downloads the appropriate `openmls_frb` binary for the target
/// 2. Registers it as a CodeAsset with asset ID `package:openmls/openmls`
/// 3. Dart runtime bundles and loads the asset automatically
///
/// ### Web platform
/// 1. Hook detects web build (no code_assets config)
/// 2. Downloads WASM files to `<app_root>/web/pkg/`
/// 3. FRB loads WASM at runtime from that location
///
/// ## For development
///
/// A locally built library is picked up automatically — no marker needed. The
/// hook prefers a `rust/target/` build over downloading, as long as the build
/// is stamped with the current crate version and lock file:
/// ```bash
/// # This machine → rust/target/release/lib<crate>.<ext>
/// make build
///
/// # A device, a simulator or an emulator → rust/target/<triple>/release/
/// make build-android ARGS="--target arm64-v8a"
/// make build-ios ARGS="--target aarch64-apple-ios-sim"
///
/// # Web/WASM → rust/target/wasm32/
/// make build-web
/// ```
///
/// `.skip_openmls_hook` is an INTERNAL escape used by the Makefile while it
/// wraps pub-get/codegen/doc: when present the hook returns immediately and
/// registers NO native asset. It is not the way to select a local build.
library;

import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';

/// Package name for asset registration.
const _packageName = 'openmls';

/// Asset ID used for looking up the library at runtime.
/// Note: This is just the name part; CodeAsset combines it with package
/// to form the full ID: package:openmls/openmls
const _assetId = 'openmls';

/// GitHub repository for downloading releases.
const _githubRepo = 'djx-y-z/openmls_dart';

/// Rust crate name (used for library filenames and release tags).
const _crateName = 'openmls_frb';

/// WASM files for web platform.
const _wasmFiles = ['openmls_frb.js', 'openmls_frb_bg.wasm'];

/// Marker file recording which package version provisioned `web/pkg/`.
/// Lets the web build hook detect a version upgrade and refresh the WASM
/// instead of serving a stale copy left behind by a previous version.
const _wasmVersionMarkerName = '.wasm-version';

/// Sentinel written to the marker when `web/pkg/` came from a local dev build,
/// so a later switch back to released binaries always forces a refresh.
const _localWasmMarker = 'local-dev';

/// Name of the stamp `make build` writes beside the host library in
/// `rust/target/release/`, `make build-web` beside the module in
/// `rust/target/wasm32/`, and `make build-android`, `make build-ios` and
/// `make build ARGS="--target <triple>"` beside a cross build in
/// `rust/target/<triple>/release/`, recording the crate version each was built
/// from.
///
/// It exists because nothing else can answer the question. A local build
/// directory is a build artefact: its files change whenever
/// anyone rebuilds, and their timestamps move on a checkout, a stash or a
/// no-op rebuild, in both directions — so neither content nor mtime says which
/// crate version they came from.
const localBuildStampName = '.crate-version';

/// Whether a local build may be used for [version], in place of the released
/// one.
///
/// [stamped] is the trimmed contents of [localBuildStampName], or null when
/// the file is absent — which is the case for every directory built before
/// its stamp existed, and is deliberately treated as a mismatch.
///
/// ⚠ `rustContentHash` does NOT cover this. That check hashes only the
/// *names* of the bridged functions, and those can stay the same across a
/// release that moves the vendored native code underneath them, which is
/// exactly what a patch release looks like. So the one value that already
/// crosses the Dart-to-binary boundary is blind to a stale local build by
/// construction, and a version stamp is the check that is not.
///
/// Pure so it is testable without a build tree.
bool localBuildMatchesCrate({
  required String? stamped,
  required String version,
}) => stamped != null && stamped.trim() == version;

/// Reads [localBuildStampName] from a local build directory, or null.
String? readLocalBuildStamp(Directory buildDir) {
  final file = File('${buildDir.path}/$localBuildStampName');
  if (!file.existsSync()) return null;
  return file.readAsStringSync().trim();
}

/// Name of the copy of `rust/Cargo.lock` that the make targets above leave
/// beside their stamps: the dependency graph the build was made from.
///
/// The version stamp cannot tell two builds of one crate version apart, and an
/// upstream update moves the dependencies without moving the crate version,
/// which moves at release time. A local build from before such an update passes
/// the version check and runs the previous upstream code. Comparing the lock
/// file the build was made from with the one in the tree catches that. It is a
/// copy rather than a hash so that the Makefile needs no hashing tool — they
/// differ from one platform to the next — and the comparison stays exact.
const localBuildLockName = '.cargo-lock';

/// Whether a local build was made from the lock file the tree has now.
///
/// [built] is the copy in [localBuildLockName] and [current] is
/// `rust/Cargo.lock`, each null when absent. A build without the copy predates
/// it and is treated as a mismatch, exactly as a missing version stamp is.
///
/// Pure so it is testable without a build tree.
bool localBuildMatchesLock({
  required String? built,
  required String? current,
}) => built != null && current != null && built == current;

/// Reads [file] as text, or null when it is absent.
String? readIfPresent(File file) =>
    file.existsSync() ? file.readAsStringSync() : null;

/// Marker written into a version-keyed download cache directory as the LAST
/// step of a successful download+verify+extract. Its absence means the cache
/// entry is incomplete (e.g. an interrupted extraction left a truncated file),
/// so the entry must be re-provisioned rather than reused unverified.
const _cacheCompleteMarker = '.download-complete';

/// Entry point for the build hook.
void main(List<String> args) async {
  await build(args, (input, output) async {
    final packageRoot = input.packageRoot;

    // Check for skip marker file (used during library building via `make build`)
    // This avoids chicken-and-egg problem when building native libraries
    final skipMarkerUri = packageRoot.resolve('.skip_openmls_hook');
    final skipFile = File.fromUri(skipMarkerUri);

    if (skipFile.existsSync()) {
      // Declare the marker only while it exists. Declaring a missing file makes
      // hooks_runner treat it as "modified during build" on every invocation,
      // forcing a redundant hook pass on every build for every consumer. Once
      // the Makefile removes an existing marker, this dependency becomes
      // missing and invalidates the skipped result as intended.
      output.dependencies.add(skipMarkerUri);
      return;
    }

    // Handle web builds (buildCodeAssets is false for web platform)
    if (!input.config.buildCodeAssets) {
      // Web builds don't produce CodeAssets - they copy WASM files to web/pkg/.

      // Declare rust/Cargo.toml as a dependency so a crate-version bump forces
      // the hook to re-run (the version-marker check inside then refreshes
      // web/pkg/). Without this the build system can reuse a cached hook result
      // and keep serving the previous version's WASM after an upgrade.
      output.dependencies.add(packageRoot.resolve('rust/Cargo.toml'));
      await _handleWebBuild(input, output, packageRoot);
      return;
    }

    final codeConfig = input.config.code;
    final targetOS = codeConfig.targetOS;
    final targetArch = codeConfig.targetArchitecture;
    final iosSdk = targetOS == OS.iOS ? codeConfig.iOS.targetSdk : null;

    // Read version from rust/Cargo.toml
    final version = await _readVersion(packageRoot);

    // Check for local build first (development mode)
    // This allows developers to use locally built libraries without downloading
    final localDir = localBuildDirectory(
      targetOS: targetOS,
      targetArchitecture: targetArch,
      iosSdk: iosSdk,
      hostOS: OS.current,
      hostArchitecture: Architecture.current,
    );
    final localFile = localDir == null
        ? null
        : packageRoot.resolve('$localDir${_getLibraryFileName(targetOS)}');
    final localLib = localFile != null && File.fromUri(localFile).existsSync()
        ? localFile
        : null;
    if (localLib != null) {
      // A local build wins over the released one, so it must be shown to
      // belong to THIS crate version, exactly as the local WASM build must.
      // Nothing else would notice: a library left over from an earlier crate
      // loads, and when the way values cross the bridge has moved since, the
      // calls fail in ways no check names — every error a `TypeError`, say.
      final buildDir = Directory.fromUri(localLib.resolve('.'));
      final stamped = readLocalBuildStamp(buildDir);
      if (!localBuildMatchesCrate(stamped: stamped, version: version)) {
        throw HookException(
          'The local build ${localLib.toFilePath()} was produced by '
          '${stamped == null ? 'an unknown crate version' : 'crate $stamped'}, '
          'but rust/Cargo.toml is at $version. It takes priority over the '
          'released library, so loading it would run the wrong code. '
          'Run ${_rebuildCommand(localDir!, targetOS)} to rebuild it, or '
          'delete ${buildDir.path} to use the released library instead.',
        );
      }
      // The crate version does not move with the dependencies, so the same
      // version stamp is no proof of the same code: compare the lock file too.
      final lockUri = packageRoot.resolve('rust/Cargo.lock');
      final builtLock = readIfPresent(
        File('${buildDir.path}/$localBuildLockName'),
      );
      if (!localBuildMatchesLock(
        built: builtLock,
        current: readIfPresent(File.fromUri(lockUri)),
      )) {
        throw HookException(
          'The local build ${localLib.toFilePath()} was made from '
          '${builtLock == null ? 'an unrecorded rust/Cargo.lock' : 'another rust/Cargo.lock than the tree has now'}: '
          'its dependencies may have moved while the crate version stayed at '
          '$version. It takes priority over the released library, so loading '
          'it could run the wrong code. Run '
          '${_rebuildCommand(localDir!, targetOS)} to rebuild it, or delete '
          '${buildDir.path} to use the released library instead.',
        );
      }
      // ignore: avoid_print
      print(
        'Using local $targetOS-$targetArch build: ${localLib.toFilePath()}',
      );
      output.assets.code.add(
        CodeAsset(
          package: _packageName,
          name: _assetId,
          linkMode: DynamicLoadingBundled(),
          file: localLib,
        ),
      );
      // Declare the library itself, not only the manifest. It was taken
      // above because it exists right now, so this follows the same
      // declare-only-while-it-exists rule as the skip marker above. Without it
      // the build system keeps a cached result pointing at this path:
      // rebuilding the crate without touching Cargo.toml keeps serving the
      // previous binary, and removing the build (`make clean`) makes the next
      // `dart test` / `dart run` fail outright — hooks_runner reuses the cached
      // asset and the SDK aborts copying a file that is no longer there.
      output.dependencies
        ..add(packageRoot.resolve('rust/Cargo.toml'))
        ..add(lockUri)
        ..add(localLib)
        ..add(buildDir.uri.resolve(localBuildStampName))
        ..add(buildDir.uri.resolve(localBuildLockName));
      return;
    }

    // For native platforms, download from GitHub Releases and bundle with the app
    final assetInfo = _resolveAssetInfo(
      targetOS: targetOS,
      targetArch: targetArch,
      iosSdk: iosSdk,
      version: version,
    );

    // Output directory for cached downloads
    final archSubdir = downloadCacheSubdir(
      version: version,
      targetOS: targetOS,
      targetArchitecture: targetArch,
      iosSdk: iosSdk,
    );
    final cacheDir = input.outputDirectoryShared.resolve('$archSubdir/');
    final libFile = File.fromUri(cacheDir.resolve(assetInfo.fileName));

    // Download unless the cache entry is COMPLETE. Existence alone is not
    // enough: an interrupted extraction can leave a truncated library that
    // would then be reused (and registered) forever. The completeness marker is
    // written only after a fully verified extraction, so a missing marker
    // re-provisions and heals the entry.
    if (!_isCacheComplete(cacheDir) || !libFile.existsSync()) {
      final baseUrl =
          'https://github.com/$_githubRepo/releases/download/$_crateName-$version';

      // SECURITY: resolve the expected SHA256 before fetching the binary.
      // Fail-closed — if a trusted checksum cannot be obtained the build
      // aborts, so a failed or interfered checksum fetch cannot downgrade to
      // running an unverified native library.
      final expectedChecksum = await resolveExpectedChecksum(
        baseUrl,
        version,
        assetInfo.archiveFileName,
      );

      await _downloadAndExtract(
        assetInfo.downloadUrl,
        cacheDir,
        assetInfo.archiveFileName,
        assetInfo.fileName,
        expectedChecksum: expectedChecksum,
      );
    }

    // Verify file exists after download
    if (!libFile.existsSync()) {
      throw HookException(
        'Failed to download openmls library for $targetOS-$targetArch. '
        'File not found: ${libFile.path}',
      );
    }

    // Register native asset (Flutter converts .dylib to Framework for iOS)
    output.assets.code.add(
      CodeAsset(
        package: _packageName,
        name: _assetId,
        linkMode: DynamicLoadingBundled(),
        file: libFile.uri,
      ),
    );

    // Add dependency on Cargo.toml for cache invalidation
    output.dependencies.add(packageRoot.resolve('rust/Cargo.toml'));
  });
}

/// Reads the crate version from rust/Cargo.toml.
Future<String> _readVersion(Uri packageRoot) async {
  final cargoFile = File.fromUri(packageRoot.resolve('rust/Cargo.toml'));
  if (!cargoFile.existsSync()) {
    throw HookException('rust/Cargo.toml not found at ${cargoFile.path}');
  }

  final content = await cargoFile.readAsString();

  // Extract version from [package] section
  final versionMatch = RegExp(
    r'^version\s*=\s*"([^"]+)"',
    multiLine: true,
  ).firstMatch(content);

  if (versionMatch == null) {
    throw HookException('version not found in rust/Cargo.toml');
  }

  return versionMatch.group(1)!.trim();
}

// =============================================================================
// Web Build Support
// =============================================================================

/// Checks if all required WASM files exist in a directory.
bool _wasmFilesExist(Directory dir) {
  if (!dir.existsSync()) return false;

  for (final fileName in _wasmFiles) {
    final file = File('${dir.path}/$fileName');
    if (!file.existsSync()) return false;
  }
  return true;
}

/// Reads the version marker from a provisioned `web/pkg/` directory.
///
/// Returns the recorded version string, or null if the marker is absent or
/// unreadable (treated as "unknown", forcing a refresh).
String? _readWasmVersionMarker(Directory webPkgDir) {
  final file = File('${webPkgDir.path}/$_wasmVersionMarkerName');
  if (!file.existsSync()) return null;
  try {
    return file.readAsStringSync().trim();
  } catch (_) {
    return null;
  }
}

/// Records which version provisioned `web/pkg/` so a later build can detect an
/// upgrade and refresh. Best-effort: a write failure must not fail the build —
/// without the marker the next build simply re-provisions.
///
/// The marker is given the modification time of [derivedFrom], the file its
/// content was read from, when there is one; see [refreshWebPkg] for why.
void _writeWasmVersionMarker(
  Directory webPkgDir,
  String version, {
  File? derivedFrom,
}) {
  try {
    if (!webPkgDir.existsSync()) {
      webPkgDir.createSync(recursive: true);
    }
    final marker = File('${webPkgDir.path}/$_wasmVersionMarkerName')
      ..writeAsStringSync('$version\n');
    if (derivedFrom != null) {
      marker.setLastModifiedSync(derivedFrom.lastModifiedSync());
    }
  } catch (_) {
    // Non-fatal.
  }
}

/// Finds local WASM build in the package's rust/target/wasm32 directory.
///
/// This enables development mode where developers can use locally built
/// WASM files instead of downloading from GitHub Releases.
Directory? _findLocalWasmBuild(Uri packageRoot) {
  final localDir = Directory.fromUri(
    packageRoot.resolve('rust/target/wasm32/'),
  );
  if (_wasmFilesExist(localDir)) {
    return localDir;
  }
  return null;
}

/// Handles web builds by downloading WASM files and copying them to the app's web/pkg/ directory.
///
/// Flutter web apps need WASM files in the web/pkg/ directory to be accessible at runtime.
/// This function:
/// 1. First checks for local WASM build (development mode)
/// 2. Otherwise downloads WASM files from GitHub Releases to a shared cache
/// 3. Finds the Flutter app root (the consuming application)
/// 4. Copies WASM files to `{app_root}/web/pkg/` where Flutter web expects them
Future<void> _handleWebBuild(
  BuildInput input,
  BuildOutputBuilder output,
  Uri packageRoot,
) async {
  // Declare the local WASM build outputs and the web/pkg version marker as
  // dependencies so a rebuild or a deletion of the local build, or a manual
  // web/pkg/ wipe (which removes the marker), invalidates a cached hook result
  // instead of keeping web/pkg/ stale. The local build's files only while they
  // exist: see existingLocalWasmBuildFiles.
  output.dependencies.addAll(existingLocalWasmBuildFiles(packageRoot));

  // The app the project names comes first; only without one is it searched
  // for. A named directory that is not a Flutter web app stops the build
  // rather than receive a web/pkg/ of its own.
  final appRoot = chooseWebAppRoot(
    defined: webAppRootFromDefine(
      raw: input.userDefines[webAppRootKey],
      resolve: () => input.userDefines.path(webAppRootKey),
      windows: Platform.isWindows,
    ),
    search: () => findAppRoot(input.outputDirectoryShared),
  );
  if (appRoot == null) {
    final projectRoot = findProjectRoot(input.outputDirectoryShared);
    output.dependencies.addAll(appRootNotFoundDependencies(projectRoot));
    // stderr, not stdout: Flutter shows a hook's stdout only under --verbose,
    // and this build goes on to produce an app that cannot load the module.
    // It shows only in a build that runs the hook: one served from the hook
    // runner's cache is silent, which is why init()'s error says it too.
    stderr.writeln(appRootNotFoundMessage(projectRoot));
    return;
  }

  final webPkgDir = Directory.fromUri(appRoot.resolve('web/pkg/'));
  output.dependencies.add(webPkgDir.uri.resolve(_wasmVersionMarkerName));

  // Read version from rust/Cargo.toml up front — it keys both the download
  // cache and the freshness check below.
  final version = await _readVersion(packageRoot);

  // Check for local WASM build first (development mode) — takes priority
  // over cached/downloaded files to avoid stale content hash mismatches.
  final localWasmDir = _findLocalWasmBuild(packageRoot);
  if (localWasmDir != null) {
    // A local build wins over the released one, so it must be shown to belong
    // to THIS crate version. Nothing downstream would notice if it did not:
    // the marker written below is a sentinel rather than a version, so the
    // freshness check further down is unreachable on this path, and
    // `rustContentHash` hashes only the bridged functions' names, which a
    // release may leave unchanged while replacing the native code behind
    // them. A stale module would then be served silently, and on the web that
    // means running an upstream version the rest of the package has already
    // moved past.
    final stamped = readLocalBuildStamp(localWasmDir);
    if (!localBuildMatchesCrate(stamped: stamped, version: version)) {
      throw HookException(
        'The local WASM build in ${localWasmDir.path} was produced by '
        '${stamped == null ? 'an unknown crate version' : 'crate $stamped'}, '
        'but rust/Cargo.toml is at $version. It takes priority over the '
        'released module, so serving it would run the wrong code. '
        'Run `make build-web` to rebuild it, or delete '
        '${localWasmDir.path} to use the released WASM instead.',
      );
    }
    // Same version, same code only if the dependencies did not move either.
    final lockUri = packageRoot.resolve('rust/Cargo.lock');
    final builtLock = readIfPresent(
      File('${localWasmDir.path}/$localBuildLockName'),
    );
    if (!localBuildMatchesLock(
      built: builtLock,
      current: readIfPresent(File.fromUri(lockUri)),
    )) {
      throw HookException(
        'The local WASM build in ${localWasmDir.path} was made from '
        '${builtLock == null ? 'an unrecorded rust/Cargo.lock' : 'another rust/Cargo.lock than the tree has now'}: '
        'its dependencies may have moved while the crate version stayed at '
        '$version. It takes priority over the released module, so serving it '
        'could run the wrong code. Run `make build-web` to rebuild it, or '
        'delete ${localWasmDir.path} to use the released WASM instead.',
      );
    }
    output.dependencies.add(lockUri);
    // ignore: avoid_print
    print('Using local WASM build from ${localWasmDir.path}');
    await refreshWebPkg(
      localWasmDir.uri,
      webPkgDir,
      _localWasmMarker,
      derivedFrom: File('${localWasmDir.path}/$localBuildStampName'),
    );
    return;
  }

  // Skip only when web/pkg/ already holds THIS version's WASM. Existence alone
  // is NOT sufficient: a stale web/pkg/ left over from an older package version
  // carries an outdated FRB wire signature, so `*_with_callbacks` calls would
  // panic with an argument-count mismatch. The marker forces a refresh on
  // upgrade (native platforms get this for free via a version-keyed cache).
  if (_wasmFilesExist(webPkgDir) &&
      _readWasmVersionMarker(webPkgDir) == version) {
    // ignore: avoid_print
    print('WASM files for $version already present in ${webPkgDir.path}');
    return;
  }

  final baseUrl =
      'https://github.com/$_githubRepo/releases/download/$_crateName-$version';
  // Version-key the download cache (mirrors the native path) so bumping the
  // package version resolves to a fresh directory and re-downloads instead of
  // reusing a previous version's archive.
  final cacheDir = input.outputDirectoryShared.resolve('web/$version/');

  // Download WASM files to cache
  final archiveFileName = '$_crateName-$version-wasm32.tar.gz';
  await provisionWasmCache(
    cacheDir: cacheDir,
    url: '$baseUrl/$archiveFileName',
    archiveFileName: archiveFileName,
    // SECURITY: resolved before the download (fail-closed, see the native path
    // above). The WASM assets are shipped in a single archive, so one checksum
    // covers every file extracted from it.
    expectedChecksum: () =>
        resolveExpectedChecksum(baseUrl, version, archiveFileName),
  );

  // Copy WASM files to web/pkg/ and record the version so the next build can
  // detect an upgrade and refresh instead of serving stale binaries.
  await refreshWebPkg(
    cacheDir,
    webPkgDir,
    version,
    derivedFrom: File.fromUri(packageRoot.resolve('rust/Cargo.toml')),
  );
}

/// Fills [webPkgDir] with [files] from [sourceDir], then records [marker]
/// there: the version they came from, or the local build's sentinel.
///
/// The marker is a dependency the hook declares, so that a wiped web/pkg/ runs
/// it again, and it is also a file the hook writes. hooks_runner takes a
/// dependency modified after it started the hook for one that changed under
/// it: it prints "File modified during build. Build must be rerun.", in red in
/// the output of a build that succeeds, and holds the hook's result for stale.
/// Dart 3.10 reads a modification time to the second, so there that was every
/// run of the hook that outlasted the second it started in: a download always,
/// the copy of a local build now and then. Dart 3.14 reads it to the
/// millisecond, and there it was every run that wrote the marker. Two things
/// here keep the hook's own writing from reading as that:
///
/// - Nothing is written when [webPkgDir] holds exactly this already (see
///   [webPkgHolds]). A local build was laid out again on every run of the
///   hook, its marker being a sentinel that names no version. Where
///   hooks_runner is asked on every launch, as under `flutter run` from
///   Flutter 3.44, a run reported that way was therefore followed by another
///   on the next launch, and that one could be reported in its turn.
/// - The marker takes the modification time of [derivedFrom], the file its
///   content was read from: the crate manifest for a version, the local
///   build's stamp for the sentinel. Both are dependencies in their own right,
///   so a marker as old as its source is reported exactly when the source is.
///   Without it the build that lays web/pkg/ out printed that line, once for
///   every install and every upgrade.
///
/// The old marker goes first. A marker naming this version is what lets the
/// next build skip all of this, and one left in place while the files are
/// replaced would vouch for a copy an interruption cut short. Public for its
/// tests.
Future<void> refreshWebPkg(
  Uri sourceDir,
  Directory webPkgDir,
  String marker, {
  List<String> files = _wasmFiles,
  File? derivedFrom,
}) async {
  if (webPkgHolds(sourceDir, webPkgDir, marker, files: files)) return;
  final old = File('${webPkgDir.path}/$_wasmVersionMarkerName');
  if (old.existsSync()) old.deleteSync();
  await _copyWasmFilesToAppRoot(sourceDir, webPkgDir, files);
  _writeWasmVersionMarker(webPkgDir, marker, derivedFrom: derivedFrom);
}

/// Whether [webPkgDir] holds every one of [files] byte for byte as [sourceDir]
/// has it, under [marker].
///
/// Bytes, not names or times: the local build's marker is the same sentinel
/// after every rebuild, so only the files themselves say whether the copy is
/// the build that is there now. A file that cannot be read counts as a
/// difference, which costs one more copy. Public for its tests.
bool webPkgHolds(
  Uri sourceDir,
  Directory webPkgDir,
  String marker, {
  List<String> files = _wasmFiles,
}) {
  if (_readWasmVersionMarker(webPkgDir) != marker) return false;
  try {
    for (final name in files) {
      final source = File.fromUri(sourceDir.resolve(name));
      final copy = File('${webPkgDir.path}/$name');
      if (!source.existsSync() || !copy.existsSync()) return false;
      if (source.lengthSync() != copy.lengthSync()) return false;
      final sourceBytes = source.readAsBytesSync();
      final copyBytes = copy.readAsBytesSync();
      if (sourceBytes.length != copyBytes.length) return false;
      for (var i = 0; i < sourceBytes.length; i++) {
        if (sourceBytes[i] != copyBytes[i]) return false;
      }
    }
  } on FileSystemException {
    return false;
  }
  return true;
}

/// The files of a local WASM build that exist now, for the hook to declare as
/// its dependencies.
///
/// Only those that exist: a hook runner counts a declared file that is missing
/// as changed. Declaring them all made every web build of a consumer run the
/// hook again, since the package it gets from pub.dev has no rust/target/.
/// A local build made after the hook last ran is still seen, because
/// `make build-web` drops the hook's cached result, as `make build` does.
List<Uri> existingLocalWasmBuildFiles(Uri packageRoot) => [
  for (final name in [..._wasmFiles, localBuildStampName, localBuildLockName])
    packageRoot.resolve('rust/target/wasm32/$name'),
].where((file) => File.fromUri(file).existsSync()).toList();

/// Makes [cacheDir] hold every one of [files] from the archive at [url],
/// unless it already holds them all, complete.
///
/// Complete means the completeness marker is there: it is written only after a
/// verified extraction. Nothing in an entry without it is reused, a file that
/// exists included, since an interrupted extraction can leave a truncated one.
/// Downloading only the files that were missing kept such a file: it went to
/// web/pkg/ under this version's marker and was never replaced. The native
/// path re-provisions an incomplete entry the same way.
///
/// [expectedChecksum] is asked only when there is something to download, so a
/// complete cache re-provisions web/pkg/ offline, after a manual wipe of it.
Future<void> provisionWasmCache({
  required Uri cacheDir,
  required String url,
  required String archiveFileName,
  required Future<String> Function() expectedChecksum,
  List<String> files = _wasmFiles,
  List<Duration> delays = downloadRetryDelays,
}) async {
  bool present(String file) =>
      File.fromUri(cacheDir.resolve(file)).existsSync();
  if (_isCacheComplete(cacheDir) && files.every(present)) return;

  await _downloadAndExtract(
    url,
    cacheDir,
    archiveFileName,
    files.first,
    expectedChecksum: await expectedChecksum(),
    delays: delays,
  );
  for (final file in files) {
    if (!present(file)) {
      throw HookException('Failed to download WASM file: $file');
    }
  }
}

/// The user-define that names the app whose web/pkg/ gets the module, under
/// `hooks: user_defines: <this package>:` in a pubspec.yaml.
///
/// Flutter reads user-defines from one pubspec.yaml only: the one at the root
/// of the project being built, which in a pub workspace is the workspace's.
/// Measured on Flutter 3.38.4 and 3.50.1, a define in a workspace member's or
/// a dependency's pubspec.yaml reaches no hook. In a workspace the hook runs
/// once for all the apps in it, so one define can name one app.
const webAppRootKey = 'web_app_root';

/// The directory [webAppRootKey] names, as a URI ending in a slash, or null
/// when the project sets no such define.
///
/// [raw] is the define as written and [resolve] the hooks package's reading of
/// it, relative to the pubspec.yaml it came from. That reading parses the value
/// as a URI reference, so it is refused rather than repaired where the two
/// part ways: a `#` or a `?` would end the path there and name another
/// directory than the one meant, a `%` would be decoded, and before hooks
/// 2.2.0 a Windows drive letter was taken for a URI scheme. On Windows a path
/// with a drive letter is therefore read here, by [Uri.file]. A `\` in a
/// relative path is read as a `/`, as a separator on Windows; elsewhere a
/// directory with one in its name cannot be named relatively. The slash
/// matters as much: without it `web/pkg/` resolves beside the directory, not
/// inside it.
///
/// Pure, [windows] included, so the whole table runs on any host.
Uri? webAppRootFromDefine({
  required Object? raw,
  required Uri? Function() resolve,
  required bool windows,
}) {
  if (raw == null) return null;
  if (raw is! String || raw.trim().isEmpty) {
    throw HookException(
      _badWebAppRoot(raw, 'it must be the path of a directory'),
    );
  }
  if (raw.contains(RegExp('[#?%]'))) {
    throw HookException(
      _badWebAppRoot(
        raw,
        'a #, a ? or a % in it would be read as part of a URI and change the '
        'path, so they are not accepted there',
      ),
    );
  }
  Uri? uri;
  if (windows && RegExp(r'^[A-Za-z]:[\\/]').hasMatch(raw)) {
    uri = Uri.file(raw, windows: true);
  } else {
    try {
      uri = resolve();
    } on FormatException {
      uri = null;
    }
  }
  // A host is a network share: a UNC path on Windows, and nothing a path on
  // any other system can name.
  if (uri == null ||
      uri.scheme != 'file' ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.host.isNotEmpty && !windows)) {
    throw HookException(
      _badWebAppRoot(raw, 'it does not read as a path on this machine'),
    );
  }
  return uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');
}

String _badWebAppRoot(Object raw, String why) =>
    '$_packageName: hooks.user_defines.$_packageName.$webAppRootKey is '
    '"$raw": $why. Nothing was written.';

/// The app whose web/pkg/ gets the module: [defined], once [checkWebAppRoot]
/// has accepted it, and only without one what [search] finds.
///
/// A define is an answer, not a hint: a search that would find another app is
/// not asked. Public for its tests.
Uri? chooseWebAppRoot({
  required Uri? defined,
  required Uri? Function() search,
}) {
  if (defined == null) return search();
  checkWebAppRoot(defined);
  return defined;
}

/// Refuses a [webAppRootKey] that names something other than a Flutter app
/// with web support: no pubspec.yaml, or no web/ directory.
///
/// A mistyped path would otherwise get a web/pkg/ of its own, and the app
/// meant would get nothing. Public for its tests.
void checkWebAppRoot(Uri root) {
  final missing = [
    if (!File.fromUri(root.resolve('pubspec.yaml')).existsSync())
      'pubspec.yaml',
    if (!Directory.fromUri(root.resolve('web/')).existsSync()) 'web/',
  ];
  if (missing.isEmpty) return;
  throw HookException(
    '$_packageName: hooks.user_defines.$_packageName.$webAppRootKey names '
    '${Directory.fromUri(root).path}, which has no ${missing.join(' and no ')}: '
    'it must be a Flutter app with web support. Nothing was written.',
  );
}

/// The root of the project being built: the nearest directory above
/// [sharedOutputDir] that holds `.dart_tool/package_config.json`, or null.
///
/// The hook runner keeps its output under that `.dart_tool/`, and the
/// pubspec.yaml beside it is the one Flutter reads user-defines from.
Uri? findProjectRoot(Uri sharedOutputDir) {
  var dir = Directory.fromUri(sharedOutputDir);
  while (true) {
    final parent = dir.parent;
    if (parent.path == dir.path) return null;
    dir = parent;
    if (File('${dir.path}/.dart_tool/package_config.json').existsSync()) {
      return dir.uri;
    }
  }
}

/// What a web build that found no app depends on: the pubspec.yaml at
/// [projectRoot], while it exists (only then, as for
/// [existingLocalWasmBuildFiles]).
///
/// The search looks there for an app that names this package. Undeclared, a
/// fix there went unseen: making the app name the package leaves
/// package_config.json as it was when the package was already in the graph,
/// and the hook runner served the empty result again. Measured on Flutter
/// 3.38.4: web/pkg/ stayed empty and nothing was printed. A define needs no
/// such help, being part of the hook's input. Public for its tests.
List<Uri> appRootNotFoundDependencies(Uri? projectRoot) => [
  if (projectRoot != null) projectRoot.resolve('pubspec.yaml'),
].where((file) => File.fromUri(file).existsSync()).toList();

/// What the hook says when it has nowhere to put the module.
///
/// The hook runs only for an app that depends on this package, directly or
/// through another one: measured on Flutter 3.38.4 and 3.50.1, building a
/// workspace member that does not left this package's hook unrun. So the
/// message may take the dependency for granted. [projectRoot] is where the
/// define goes; null when the layout is not one the hook recognises.
String appRootNotFoundMessage(Uri? projectRoot) {
  final pubspec = projectRoot == null
      ? 'the pubspec.yaml at the root of the project or workspace'
      : File.fromUri(projectRoot.resolve('pubspec.yaml')).path;
  const what =
      '$_packageName: this web build found no Flutter app to copy the WASM '
      'module into (web/pkg/): a web app built this way fails at init() in '
      'the browser.';
  final where =
      'In a pub workspace, or with $_packageName only through another '
      'package, name the app in $pubspec:';
  return [
    what,
    where,
    '  hooks:',
    '    user_defines:',
    '      $_packageName:',
    '        $webAppRootKey: path/to/the/app/',
    'One app per workspace: the hook runs once for all of its apps.',
  ].join('\n');
}

/// Finds the Flutter app whose web/pkg/ gets the module, with no define to
/// name it: the nearest directory above [sharedOutputDir] with a pubspec.yaml
/// and a web/ directory, whose pubspec.yaml names this package.
///
/// The search stops at the root of the project being built (see
/// [findProjectRoot]) and never looks above it. It used to go ten directories
/// up from the hook runner's output, past that root: measured on Flutter
/// 3.38.4 and 3.50.1, building an app that has this package only through
/// another one laid web/pkg/ out in an unrelated app above it that names the
/// package, and left its own empty. A layout with no recognisable root finds
/// nothing, so the hook writes nowhere and says so. Public for its tests.
Uri? findAppRoot(Uri sharedOutputDir) {
  // No recognisable root: write nowhere rather than walk without a bound.
  if (findProjectRoot(sharedOutputDir) == null) return null;
  var dir = Directory.fromUri(sharedOutputDir);
  while (true) {
    final parent = dir.parent;
    if (parent.path == dir.path) return null;
    dir = parent;
    final pubspec = File('${dir.path}/pubspec.yaml');
    if (pubspec.existsSync() &&
        Directory('${dir.path}/web').existsSync() &&
        _pubspecDependsOnPackage(pubspec)) {
      return dir.uri;
    }
    // The root of the project being built, tested here rather than compared
    // with a path found by another walk: two spellings of one directory
    // would let a comparison miss it and the search run on to the top.
    if (File('${dir.path}/.dart_tool/package_config.json').existsSync()) {
      return null;
    }
  }
}

/// Checks if a pubspec.yaml file depends on this package.
///
/// Returns true if the pubspec has this package as a dependency (regular, dev, or path).
bool _pubspecDependsOnPackage(File pubspec) {
  try {
    final content = pubspec.readAsStringSync();

    // Look for package name in dependencies section
    // Handles: package_name:, "package_name":, 'package_name':
    final packagePattern = RegExp(
      '^\\s*["\']?$_packageName["\']?\\s*:',
      multiLine: true,
    );

    return packagePattern.hasMatch(content);
  } catch (e) {
    // If we can't read the file, assume it doesn't depend on us
    return false;
  }
}

/// Copies WASM files from cache to the app's web/pkg/ directory.
Future<void> _copyWasmFilesToAppRoot(
  Uri cacheDir,
  Directory webPkgDir,
  List<String> files,
) async {
  // Create web/pkg/ directory if it doesn't exist
  if (!webPkgDir.existsSync()) {
    await webPkgDir.create(recursive: true);
  }

  // Copy each WASM file, always overwriting. The caller only reaches this
  // point after deciding web/pkg/ needs (re)provisioning, so an mtime-based
  // skip here would wrongly keep a stale copy — e.g. on a version downgrade
  // where the fresh source is older than the leftover destination.
  for (final fileName in files) {
    final sourceFile = File.fromUri(cacheDir.resolve(fileName));
    final destFile = File('${webPkgDir.path}/$fileName');

    if (sourceFile.existsSync()) {
      await sourceFile.copy(destFile.path);
    }
  }
}

// =============================================================================
// Native Build Support
// =============================================================================

/// The directory under the package root that holds a local build for this
/// target, or null when this target can have none.
///
/// `make build` puts the host's library in `rust/target/release/`, and only a
/// target that matches the host OS AND architecture may use it — anything else
/// would bundle e.g. a macOS dylib into an iOS app, which dyld rejects at
/// launch, or a library of the wrong architecture.
///
/// Every other target has a directory of its own, `rust/target/<triple>/release/`,
/// where a cross build lands. Reading it is what lets a pull request run its
/// own Rust on a device: without it those targets could only ever load the last
/// released library, so a test on an emulator would pass over code the pull
/// request had replaced, or fail on bindings newer than the release.
///
/// The caller refuses whatever it finds here unless `make` stamped it with the
/// current crate version and lock file, and none of this reaches a consumer:
/// `rust/target/` is not in the published package.
///
/// Pure, and takes the host as arguments, so it is testable on any machine.
String? localBuildDirectory({
  required OS targetOS,
  required Architecture targetArchitecture,
  required IOSSdk? iosSdk,
  required OS hostOS,
  required Architecture hostArchitecture,
}) {
  if (targetOS == hostOS && targetArchitecture == hostArchitecture) {
    return 'rust/target/release/';
  }
  final triple = _rustTriple(targetOS, targetArchitecture, iosSdk);
  return triple == null ? null : 'rust/target/$triple/release/';
}

/// The Rust target this package's release builds for this target, or null when
/// it builds none. The same names as in `build-openmls.yml`.
String? _rustTriple(OS targetOS, Architecture targetArch, IOSSdk? iosSdk) {
  switch (targetOS) {
    case OS.android:
      if (targetArch == Architecture.arm64) return 'aarch64-linux-android';
      if (targetArch == Architecture.arm) return 'armv7-linux-androideabi';
      if (targetArch == Architecture.x64) return 'x86_64-linux-android';
      return null;
    case OS.iOS:
      if (iosSdk != IOSSdk.iPhoneSimulator) {
        return targetArch == Architecture.arm64 ? 'aarch64-apple-ios' : null;
      }
      if (targetArch == Architecture.arm64) return 'aarch64-apple-ios-sim';
      if (targetArch == Architecture.x64) return 'x86_64-apple-ios';
      return null;
    case OS.macOS:
      if (targetArch == Architecture.arm64) return 'aarch64-apple-darwin';
      if (targetArch == Architecture.x64) return 'x86_64-apple-darwin';
      return null;
    case OS.linux:
      if (targetArch == Architecture.arm64) return 'aarch64-unknown-linux-gnu';
      if (targetArch == Architecture.x64) return 'x86_64-unknown-linux-gnu';
      return null;
    case OS.windows:
      return targetArch == Architecture.x64 ? 'x86_64-pc-windows-msvc' : null;
    default:
      return null;
  }
}

/// The make command that rebuilds what is in [directory], one of
/// [localBuildDirectory]'s answers.
String _rebuildCommand(String directory, OS targetOS) {
  if (directory == 'rust/target/release/') return '`make build`';
  final triple = directory.split('/')[2];
  return switch (targetOS) {
    OS.android => '`make build-android ARGS="--target $triple"`',
    OS.iOS => '`make build-ios ARGS="--target $triple"`',
    _ => '`make build ARGS="--target $triple"`',
  };
}

/// Gets the library filename for the target OS.
String _getLibraryFileName(OS targetOS) {
  switch (targetOS) {
    case OS.linux:
    case OS.android:
      return 'lib$_crateName.so';
    case OS.macOS:
    case OS.iOS:
      return 'lib$_crateName.dylib';
    case OS.windows:
      return '$_crateName.dll';
    default:
      return 'lib$_crateName.so';
  }
}

/// Information about a native asset for a specific platform.
class _AssetInfo {
  const _AssetInfo({
    required this.downloadUrl,
    required this.archiveFileName,
    required this.fileName,
  });

  final String downloadUrl;
  final String archiveFileName;
  final String fileName;
}

/// Resolves asset information for the target platform.
_AssetInfo _resolveAssetInfo({
  required OS targetOS,
  required Architecture targetArch,
  required IOSSdk? iosSdk,
  required String version,
}) {
  final baseUrl =
      'https://github.com/$_githubRepo/releases/download/$_crateName-$version';

  final fileName = _getLibraryFileName(targetOS);
  final platformArch = _getPlatformArchName(targetOS, targetArch, iosSdk);

  final archiveFileName = '$_crateName-$version-$platformArch.tar.gz';

  return _AssetInfo(
    downloadUrl: '$baseUrl/$archiveFileName',
    archiveFileName: archiveFileName,
    fileName: fileName,
  );
}

/// Computes the subdirectory of the shared output directory in which a
/// downloaded library is cached.
///
/// The shared output directory is reused across build configurations
/// (`package:hooks` requires hooks to sub-key it by every config field that
/// influences their output). The returned key must therefore include every
/// input that changes which artifact is downloaded: the crate [version] and
/// the full platform variant — notably iOS device vs. simulator, which share
/// [targetOS] and [targetArchitecture] on Apple-silicon hosts.
///
/// Top-level and public so the hook tests can exercise it.
String downloadCacheSubdir({
  required String version,
  required OS targetOS,
  required Architecture targetArchitecture,
  IOSSdk? iosSdk,
}) {
  return '$version-${_getPlatformArchName(targetOS, targetArchitecture, iosSdk)}';
}

/// Gets platform-architecture name for download URL.
String _getPlatformArchName(
  OS targetOS,
  Architecture targetArch,
  IOSSdk? iosSdk,
) {
  switch (targetOS) {
    case OS.linux:
      return 'linux-${_archName(targetArch)}';
    case OS.macOS:
      return 'macos-${_archName(targetArch)}';
    case OS.windows:
      // Only x86_64 is released for Windows. Flutter builds an arm64 app on
      // Windows on Arm, which cannot load that library: refuse the build here,
      // as the other systems refuse an architecture they have no release for,
      // rather than let the running app fail to load it.
      if (targetArch != Architecture.x64) {
        throw HookException('Unsupported Windows architecture: $targetArch');
      }
      return 'windows-x86_64';
    case OS.android:
      return 'android-${_androidAbi(targetArch)}';
    case OS.iOS:
      if (iosSdk == IOSSdk.iPhoneSimulator) {
        return 'ios-simulator-${_archName(targetArch)}';
      }
      return 'ios-device-arm64';
    default:
      throw HookException('Unsupported OS: $targetOS');
  }
}

/// Converts Dart Architecture to architecture name (arm64/x86_64).
String _archName(Architecture arch) {
  switch (arch) {
    case Architecture.arm64:
      return 'arm64';
    case Architecture.x64:
      return 'x86_64';
    default:
      throw HookException('Unsupported architecture: $arch');
  }
}

/// Converts Dart Architecture to Android ABI name.
String _androidAbi(Architecture arch) {
  switch (arch) {
    case Architecture.arm64:
      return 'arm64-v8a';
    case Architecture.arm:
      return 'armeabi-v7a';
    case Architecture.x64:
      return 'x86_64';
    default:
      throw HookException('Unsupported Android architecture: $arch');
  }
}

// =============================================================================
// Download Support
// =============================================================================

/// Downloads and extracts the native library archive with SHA256 verification.
///
/// [expectedChecksum] is the expected SHA256 hash of the archive, which is
/// used only if it matches.
Future<void> _downloadAndExtract(
  String url,
  Uri outputDir,
  String archiveFileName,
  String libFileName, {
  required String expectedChecksum,
  List<Duration> delays = downloadRetryDelays,
}) async {
  final outDir = Directory.fromUri(outputDir);
  await outDir.create(recursive: true);

  // The completeness marker goes first, before anything in the entry is
  // replaced. An entry that had it and lost a file is downloaded again, and an
  // interruption from here on would otherwise leave a cut-short file under a
  // marker that vouches for it: the next build would take it as it is.
  _unmarkCacheComplete(outputDir);

  final archiveFile = File('${outDir.path}/$archiveFileName');

  // Download with retry
  await downloadWithRetry(url, archiveFile, delays: delays);

  await _verifyChecksum(archiveFile, expectedChecksum, archiveFileName);

  // Every release archive is a .tar.gz, Windows' included.
  await _extractTarGz(archiveFile, outDir);

  // Clean up archive
  if (archiveFile.existsSync()) {
    await archiveFile.delete();
  }

  // Verify extraction
  final libFile = File('${outDir.path}/$libFileName');
  if (!libFile.existsSync()) {
    throw HookException(
      'Extraction failed: $libFileName not found in archive from $url',
    );
  }

  // Mark the cache entry complete only now — after a verified, fully extracted
  // archive. A crash before this point leaves the marker absent, so the next
  // build re-provisions instead of reusing a truncated file.
  _markCacheComplete(outputDir);
}

/// Whether [cacheDir] holds a fully provisioned download (see
/// [_cacheCompleteMarker]).
bool _isCacheComplete(Uri cacheDir) =>
    File.fromUri(cacheDir.resolve(_cacheCompleteMarker)).existsSync();

/// Records that [cacheDir] was fully provisioned. Best-effort: a write failure
/// must not fail the build (the next run simply re-provisions).
void _markCacheComplete(Uri cacheDir) {
  try {
    File.fromUri(
      cacheDir.resolve(_cacheCompleteMarker),
    ).writeAsStringSync('ok\n');
  } catch (_) {
    // Non-fatal.
  }
}

/// Takes the completeness marker off [cacheDir] before its files are
/// replaced. Unlike writing it, this does not fail quietly: a marker left in
/// place would vouch for whatever an interrupted download leaves behind.
void _unmarkCacheComplete(Uri cacheDir) {
  final marker = File.fromUri(cacheDir.resolve(_cacheCompleteMarker));
  if (marker.existsSync()) marker.deleteSync();
}

/// How long the hook pauses before each retry of a download, in order: it
/// tries once, then once after each of these, with a minute of pauses in all.
/// A runner's DNS has been seen failing for longer than the six seconds three
/// tries used to span. Only a network failure, a server that stopped sending
/// ([downloadStallTimeout]) and a 5xx or 429 answer are retried; a 404, any
/// other answer, a certificate this machine does not trust and a failure to
/// write the file are not.
const downloadRetryDelays = [
  Duration(seconds: 2),
  Duration(seconds: 4),
  Duration(seconds: 8),
  Duration(seconds: 16),
  Duration(seconds: 30),
];

/// How long one attempt waits to connect. Without it the operating system's own
/// limit applies, over a minute on macOS and two on Linux, for each attempt.
const _connectionTimeout = Duration(seconds: 20);

/// How long one attempt waits for the server's answer once connected, and then
/// for each piece of the file. The connection timeout above covers the connect
/// alone: a server that accepted the connection and then sent nothing, or
/// stopped halfway through the file, held the build until someone killed it.
/// A stall is tried again like any network failure, so with every attempt
/// stalling the build now gives up after some minutes rather than never.
const downloadStallTimeout = Duration(seconds: 60);

/// Whether [error] says the server's TLS certificate is not one this machine
/// trusts. Dart 3.10.3 reports it as a `HandshakeException` whose OS error
/// reads `CERTIFICATE_VERIFY_FAILED` (measured against a self-signed server).
/// Another try meets the same certificate, so it is not retried. Pure;
/// exposed for testing.
bool isCertificateFailure(Object error) =>
    error is HandshakeException &&
    error.toString().contains('CERTIFICATE_VERIFY_FAILED');

/// Reads the rest of [response], whose status has already decided what comes
/// next, and gives up on it after a [stall]: a server that sends a 503's
/// headers and then nothing would otherwise hold the build here, as it did
/// before every read had a limit. Whatever the body does is ignored.
Future<void> _discard(HttpClientResponse response, Duration stall) =>
    response.timeout(stall).drain<void>().catchError((Object _) {});

/// What to tell a user whose machine does not trust the certificate [url]'s
/// host showed, [error].
String _certificateAdvice(String url, Object error) =>
    'The certificate ${Uri.parse(url).host} showed is not one this machine '
    'trusts: $error\nSomething between this machine and GitHub may be '
    'answering in its place with a certificate of its own, such as a proxy, or '
    "this machine's certificate store or clock may be wrong. Another try would "
    'meet the same certificate, so the build stops here.';

/// What [delays] add up to, for the message when every attempt failed.
String _retriesSpent(List<Duration> delays) {
  final paused = delays.fold(Duration.zero, (a, b) => a + b);
  return '${delays.length + 1} attempts, with ${paused.inSeconds} seconds of '
      'pauses between them';
}

/// What to tell a user when every attempt failed on the network.
const _networkAdvice =
    'The build needs to reach GitHub release downloads: check this machine '
    'can, and build again.';

/// Downloads [url] to [outputFile], trying again after each of [delays].
///
/// Public for its tests, which pass no delays and a short [stall].
Future<void> downloadWithRetry(
  String url,
  File outputFile, {
  List<Duration> delays = downloadRetryDelays,
  Duration stall = downloadStallTimeout,
}) async {
  final client = HttpClient()..connectionTimeout = _connectionTimeout;
  Object? lastError;
  final attempts = delays.length + 1;

  try {
    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        final request = await client.getUrl(Uri.parse(url));
        final response = await request.close().timeout(stall);

        if (response.statusCode == 200) {
          final sink = outputFile.openWrite();
          try {
            await response.timeout(stall).pipe(sink);
          } catch (_) {
            // `pipe` closes the file only when the body ends. Closed here too,
            // before the next attempt opens it again.
            await sink.close().catchError((Object _) {});
            rethrow;
          }
          return;
        } else if (response.statusCode == 404) {
          throw HookException(
            'Native library not found at $url (HTTP 404). '
            'Ensure GitHub Release exists with the correct version.',
          );
        } else if (response.statusCode >= 500 || response.statusCode == 429) {
          // Transient server-side/rate-limit response — let the retry loop
          // below handle it (plain Exception is caught and retried; a
          // HookException would be rethrown immediately and skip the retries).
          await _discard(response, stall);
          throw Exception('Transient HTTP ${response.statusCode} from $url');
        } else {
          throw HookException(
            'Failed to download from $url: HTTP ${response.statusCode}',
          );
        }
      } on HookException {
        rethrow;
      } on FileSystemException catch (e) {
        // This machine's, not the network's: another try cannot help.
        throw HookException('Could not write ${outputFile.path}: $e');
      } catch (e) {
        if (isCertificateFailure(e)) {
          throw HookException(_certificateAdvice(url, e));
        }
        lastError = e;
        if (attempt < attempts) {
          await Future<void>.delayed(delays[attempt - 1]);
        }
      }
    }
  } finally {
    // `force`: a connection a stalled server still holds would otherwise keep
    // the hook's process alive after the download was given up on.
    client.close(force: true);
  }

  throw HookException(
    'Failed to download from $url after ${_retriesSpent(delays)}. '
    'Last error: $lastError\n$_networkAdvice',
  );
}

/// Extracts a tar.gz archive.
Future<void> _extractTarGz(File archive, Directory outDir) async {
  final result = await Process.run('tar', [
    '-xzf',
    archive.path,
    '-C',
    outDir.path,
  ]);
  if (result.exitCode != 0) {
    throw HookException('Failed to extract tar.gz archive: ${result.stderr}');
  }
}

/// Resolves the expected SHA256 for [archiveFileName] from the release's
/// checksums file.
///
/// Fail-closed: throws a [HookException] if the checksums file cannot be
/// downloaded or has no entry for the archive, so an unverified binary is never
/// used. There is no override. The hook downloads only the release of its own
/// crate version, and every such release publishes the file.
///
/// Public for its tests, which pass no [delays] and a short [stall].
Future<String> resolveExpectedChecksum(
  String baseUrl,
  String version,
  String archiveFileName, {
  List<Duration> delays = downloadRetryDelays,
  Duration stall = downloadStallTimeout,
}) async {
  Map<String, String> checksums;
  try {
    checksums = await _downloadChecksums(baseUrl, version, delays, stall);
  } catch (e) {
    throw HookException(
      'Refusing to use an unverified native library: could not download the '
      'SHA256 checksums file for $_crateName-$version.\n'
      'Cause: $e\n'
      'The hook checks every library it downloads, and the check cannot be '
      'skipped.',
    );
  }

  final expected = checksums[archiveFileName];
  if (expected == null) {
    throw HookException(
      'Refusing to use an unverified native library: the checksums file for '
      '$_crateName-$version has no entry for $archiveFileName.\n'
      'Available entries: ${checksums.keys.join(', ')}\n'
      'That release is incomplete. Please report it at '
      'https://github.com/$_githubRepo/issues.',
    );
  }
  return expected;
}

/// Downloads and verifies checksums file from GitHub Release.
///
/// Returns a map of filename -> expected SHA256 hash.
Future<Map<String, String>> _downloadChecksums(
  String baseUrl,
  String version,
  List<Duration> delays,
  Duration stall,
) async {
  final checksumsUrl = '$baseUrl/$_crateName-$version-checksums.sha256';
  final client = HttpClient()..connectionTimeout = _connectionTimeout;
  Object? lastError;
  final attempts = delays.length + 1;

  try {
    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        final request = await client.getUrl(Uri.parse(checksumsUrl));
        final response = await request.close().timeout(stall);

        if (response.statusCode == 200) {
          final content = await response
              .timeout(stall)
              .transform(systemEncoding.decoder)
              .join();
          final checksums = _parseChecksums(content);
          if (checksums.isEmpty) {
            // A page from something between this machine and GitHub, such as
            // a proxy's or a captive portal's, rather than a checksums file.
            throw HookException(
              'What $checksumsUrl returned is not a checksums file: no line '
              'of it names a file. Something between this machine and GitHub '
              'may have answered in its place.',
            );
          }
          return checksums;
        }

        await _discard(response, stall);
        // 5xx/429 are transient — fall through to retry. Other codes (404, 4xx)
        // are permanent, so fail fast without burning retries.
        if (response.statusCode < 500 && response.statusCode != 429) {
          throw HookException(
            'Failed to download checksums from $checksumsUrl: '
            'HTTP ${response.statusCode}',
          );
        }
        lastError = 'HTTP ${response.statusCode}';
      } on HookException {
        rethrow;
      } catch (e) {
        if (isCertificateFailure(e)) {
          throw HookException(_certificateAdvice(checksumsUrl, e));
        }
        lastError = e;
      }

      if (attempt < attempts) {
        await Future<void>.delayed(delays[attempt - 1]);
      }
    }
  } finally {
    // `force`, for the reason [downloadWithRetry] gives.
    client.close(force: true);
  }

  throw HookException(
    'Failed to download checksums from $checksumsUrl after '
    '${_retriesSpent(delays)}. Last error: $lastError\n$_networkAdvice',
  );
}

/// Parses SHA256 checksums file content.
///
/// Expected format (standard sha256sum output):
/// ```
/// <hash>  <filename>
/// <hash>  <filename>
/// ```
Map<String, String> _parseChecksums(String content) {
  final checksums = <String, String>{};

  for (final line in content.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;

    // Format: "<hash>  <filename>" (two spaces between hash and filename)
    // Also support single space for compatibility
    final match = RegExp(r'^([a-fA-F0-9]{64})\s+(.+)$').firstMatch(trimmed);
    if (match != null) {
      final hash = match.group(1)!.toLowerCase();
      final filename = match.group(2)!;
      checksums[filename] = hash;
    }
  }

  return checksums;
}

/// Computes SHA256 hash of a file.
Future<String> _computeFileSha256(File file) async {
  final bytes = await file.readAsBytes();
  final digest = sha256.convert(bytes);
  return digest.toString();
}

/// Verifies file SHA256 hash against expected value.
///
/// Throws [HookException] if verification fails.
Future<void> _verifyChecksum(
  File file,
  String expectedHash,
  String filename,
) async {
  final actualHash = await _computeFileSha256(file);

  if (actualHash != expectedHash.toLowerCase()) {
    // Delete the corrupted/tampered file
    if (file.existsSync()) {
      await file.delete();
    }
    throw HookException(
      'SHA256 verification failed for $filename!\n'
      'Expected: $expectedHash\n'
      'Actual:   $actualHash\n'
      'This may indicate a corrupted download or supply chain attack. '
      'Please report this issue at https://github.com/$_githubRepo/issues',
    );
  }
}

/// Custom exception for hook errors.
class HookException implements Exception {
  HookException(this.message);

  final String message;

  @override
  String toString() => 'HookException: $message';
}
