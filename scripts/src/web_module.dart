/// The WASM module this package ships for the web.
///
/// It is committed in [webModuleDir] — the directory pubspec.yaml declares as
/// a web-only Flutter asset, which Flutter bundles into every web app that
/// depends on the package — and [webModuleManifestPath] records which release
/// it is: the crate version and the SHA256 of each file. A WASM diff cannot be
/// reviewed, so nothing here trusts the files because they are tracked:
///
/// - [verifyCommitted] (offline): the directory holds the module's two files
///   and nothing else, and they are what the manifest records.
/// - [verifyAgainstRelease] (`make verify-web-release`: every CI run, and
///   before publishing): ...and they are the module released for the crate
///   version the manifest names, build attestation included. A pull request
///   that swaps the module has to name, in the manifest, a release that holds
///   the new bytes, and the manifest is text, reviewed like any other.
///   Publishing also requires that release to be the crate version in
///   rust/Cargo.toml (`--current`).
/// - [downloadReleasedModule] (`make fetch-web`, `make release`, the check
///   above): the module the native build workflow released for a crate
///   version, accepted only when the archive matches the release's checksums
///   file AND its build attestation names the release tag and the build
///   workflow. The checksums file alone vouches for nothing: whoever can edit
///   the release can replace both. [installReleasedModule] also wants the
///   loader script to declare the global the bindings read the module by
///   ([moduleGlobalName]): a crate released before that name was set has to
///   be released again.
/// - [checkWorkingModule] (`make check-web`, run by `make test-example-web`):
///   the module a run will load is the committed release of the crate version
///   in rust/Cargo.toml, or a local build stamped with that version and lock
///   file (`make build-web` installs one over the committed files, which the
///   tree then shows as changed).
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'common.dart';

/// The directory of the package that holds the module.
const webModuleDir = 'wasm';

/// The manifest recording the committed module, at the package root: outside
/// [webModuleDir], so it is neither bundled into apps nor mistaken for part of
/// the module.
const webModuleManifestPath = 'web_module.json';

/// Where `make build-web` builds the module, with its stamps beside it.
const localWasmBuildDir = 'rust/target/wasm32';

/// The repository whose releases carry the module.
const webModuleRepository = 'djx-y-z/openmls_dart';

/// The workflow that builds and attests the released module.
const webModuleBuildWorkflow = '.github/workflows/build-openmls.yml';

/// The module's files: wasm-bindgen's `no-modules` loader script, and the
/// module it instantiates.
List<String> webModuleFileNames(String crate) => [
  '$crate.js',
  '${crate}_bg.wasm',
];

/// The release tag, the module's archive and the checksums file of [version].
String webModuleReleaseTag(String crate, String version) => '$crate-$version';
String webModuleArchiveName(String crate, String version) =>
    '$crate-$version-wasm32.tar.gz';
String webModuleChecksumsName(String crate, String version) =>
    '$crate-$version-checksums.sha256';

/// Thrown when the module is not what it has to be. The message says why and
/// what to run.
class WebModuleException implements Exception {
  WebModuleException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Which released module the committed files are.
class WebModuleManifest {
  WebModuleManifest({
    required this.crate,
    required this.version,
    required this.sha256,
  });

  /// Parses [text], refusing anything that is not exactly a manifest for the
  /// module's two files.
  factory WebModuleManifest.parse(String text, {required String crate}) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException catch (e) {
      throw WebModuleException('$webModuleManifestPath is not JSON: $e');
    }
    if (json is! Map<String, Object?>) {
      throw WebModuleException('$webModuleManifestPath is not a JSON object.');
    }
    final name = json['crate'];
    final version = json['version'];
    final files = json['sha256'];
    if (name != crate) {
      throw WebModuleException(
        '$webModuleManifestPath names crate "$name", not "$crate".',
      );
    }
    if (version is! String ||
        !RegExp(r'^\d+\.\d+\.\d+([-+][0-9A-Za-z.-]+)?$').hasMatch(version)) {
      throw WebModuleException(
        '$webModuleManifestPath has no crate version: "$version".',
      );
    }
    if (files is! Map<String, Object?>) {
      throw WebModuleException('$webModuleManifestPath has no "sha256" map.');
    }
    final expected = webModuleFileNames(crate).toSet();
    if (files.keys.toSet().difference(expected).isNotEmpty ||
        expected.difference(files.keys.toSet()).isNotEmpty) {
      throw WebModuleException(
        '$webModuleManifestPath lists ${files.keys.toList()}, '
        'not ${expected.toList()}.',
      );
    }
    final sums = <String, String>{};
    for (final MapEntry(:key, :value) in files.entries) {
      if (value is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
        throw WebModuleException(
          '$webModuleManifestPath has no SHA256 for $key: "$value".',
        );
      }
      sums[key] = value;
    }
    return WebModuleManifest(crate: crate, version: version, sha256: sums);
  }

  /// The crate whose release the module is, and its version.
  final String crate;
  final String version;

  /// File name in [webModuleDir] → lowercase hex SHA256.
  final Map<String, String> sha256;

  /// The manifest as written to [webModuleManifestPath].
  String encode() =>
      '${const JsonEncoder.withIndent('  ').convert({
        'crate': crate,
        'version': version,
        'sha256': {for (final name in webModuleFileNames(crate)) name: sha256[name]},
      })}\n';
}

/// Lowercase hex SHA256 of [bytes].
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// What [files] (name → bytes) get wrong against [manifest]; empty when they
/// are exactly what it records.
List<String> manifestMismatches(
  WebModuleManifest manifest,
  Map<String, List<int>?> files,
) {
  final problems = <String>[];
  for (final name in webModuleFileNames(manifest.crate)) {
    final bytes = files[name];
    if (bytes == null) {
      problems.add('$webModuleDir/$name is missing');
    } else if (sha256Hex(bytes) != manifest.sha256[name]) {
      problems.add(
        '$webModuleDir/$name has SHA256 ${sha256Hex(bytes)}, '
        'the manifest records ${manifest.sha256[name]}',
      );
    }
  }
  return problems;
}

/// Parses a `sha256sum`-style checksums file into file name → lowercase hex.
Map<String, String> parseChecksums(String text) {
  final sums = <String, String>{};
  for (final line in const LineSplitter().convert(text)) {
    final match = RegExp(
      r'^([0-9a-fA-F]{64})\s+\*?(\S.*?)\s*$',
    ).firstMatch(line);
    if (match != null) sums[match.group(2)!] = match.group(1)!.toLowerCase();
  }
  return sums;
}

/// Reads the module's files from [dir]: name → bytes, or null when missing.
Map<String, List<int>?> readModuleFiles(Directory dir, String crate) => {
  for (final name in webModuleFileNames(crate))
    name: File('${dir.path}/$name').existsSync()
        ? File('${dir.path}/$name').readAsBytesSync()
        : null,
};

/// Reads the manifest at [packageDir], or null when there is none (a package
/// that has not released a module yet).
WebModuleManifest? readManifest(Directory packageDir, String crate) {
  final file = File('${packageDir.path}/$webModuleManifestPath');
  if (!file.existsSync()) return null;
  return WebModuleManifest.parse(file.readAsStringSync(), crate: crate);
}

/// What [dir] holds besides the module's files and an empty `.gitkeep`, sorted:
/// Flutter bundles every file of the directory into the apps that depend on
/// the package, and `.gitattributes` keeps its diffs out of sight.
List<String> strayEntries(Directory dir, String crate) {
  if (!dir.existsSync()) return const [];
  final allowed = webModuleFileNames(crate).toSet();
  return [
    for (final entry in dir.listSync(followLinks: false))
      if (entry is! File ||
          !(allowed.contains(_baseName(entry)) ||
              (_baseName(entry) == '.gitkeep' && entry.lengthSync() == 0)))
        '${_baseName(entry)}${entry is Directory ? '/' : ''}',
  ]..sort();
}

String _baseName(FileSystemEntity entity) =>
    entity.uri.pathSegments.lastWhere((segment) => segment.isNotEmpty);

/// Offline: [webModuleDir] holds the module's files and nothing else, they
/// are what the manifest records, and the loader script declares the global
/// the bindings read it by. Returns that manifest, or null when there is
/// neither a manifest nor files: nothing to check (no release yet). The module
/// and the manifest are read under [moduleRoot] ([packageDir] by default; see
/// [checkoutStaged]), the bindings under [packageDir].
WebModuleManifest? verifyCommitted(
  Directory packageDir,
  String crate, {
  Directory? moduleRoot,
}) {
  final root = moduleRoot ?? packageDir;
  final strays = strayEntries(Directory('${root.path}/$webModuleDir'), crate);
  if (strays.isNotEmpty) {
    throw WebModuleException(
      '$webModuleDir/ holds ${strays.join(', ')}, which is not the module. '
      'Flutter bundles every file there into the apps that depend on the '
      "package, so it holds the module's two files and an empty .gitkeep, "
      'nothing else.',
    );
  }
  final files = readModuleFiles(Directory('${root.path}/$webModuleDir'), crate);
  final manifest = readManifest(root, crate);
  if (manifest == null) {
    if (files.values.any((bytes) => bytes != null)) {
      throw WebModuleException(
        '$webModuleDir/ holds module files but there is no '
        '$webModuleManifestPath to say which release they are. Run '
        '`make fetch-web` to install the released module with its manifest.',
      );
    }
    return null;
  }
  final problems = manifestMismatches(manifest, files);
  if (problems.isNotEmpty) {
    throw WebModuleException(
      'The module in $webModuleDir/ is not the one $webModuleManifestPath '
      'records (crate ${manifest.version}):\n  ${problems.join('\n  ')}\n'
      'A local build (`make build-web`) is never committed: `make restore-web` '
      'puts the committed module back, `make fetch-web` installs the released '
      'one with its manifest.',
    );
  }
  final global = moduleGlobalProblem(
    files['$crate.js']!,
    moduleGlobalName(packageDir),
  );
  if (global != null) {
    throw WebModuleException(
      'The committed module (crate ${manifest.version}) does not fit the '
      'bindings: $global. A module released before they named it needs a new '
      'crate release and `make fetch-web`; bindings older than it need '
      '`make codegen`.',
    );
  }
  return manifest;
}

/// Writes [webModuleDir] and [webModuleManifestPath] as the index holds them,
/// which is what the next commit records, under [into] for [verifyCommitted]:
/// each blob byte for byte. `git checkout-index` would apply the checkout's
/// line-ending conversion, and under `core.autocrlf=true` (Windows' default) a
/// loader script with no `binary` attribute would no longer match its manifest.
void checkoutStaged(Directory packageDir, Directory into) {
  final listed = Process.runSync('git', [
    'ls-files',
    '-z',
    '--',
    webModuleDir,
    webModuleManifestPath,
  ], workingDirectory: packageDir.path);
  if (listed.exitCode != 0) {
    throw WebModuleException('git ls-files failed: ${listed.stderr}');
  }
  final paths = (listed.stdout as String)
      .split('\u0000')
      .where((path) => path.isNotEmpty);
  for (final path in paths) {
    final blob = Process.runSync(
      'git',
      ['cat-file', 'blob', ':$path'],
      workingDirectory: packageDir.path,
      stdoutEncoding: null,
    );
    if (blob.exitCode != 0) {
      throw WebModuleException(
        'git cat-file blob :$path failed: ${blob.stderr}',
      );
    }
    File('${into.path}/$path')
      ..createSync(recursive: true)
      ..writeAsBytesSync(blob.stdout as List<int>);
  }
}

/// Downloads the module released for [version], checked against the
/// release's checksums file and its build attestation, into [workDir]; returns
/// its files' bytes. Needs an authenticated `gh` (GH_TOKEN in CI).
Future<Map<String, List<int>>> downloadReleasedModule({
  required String crate,
  required String version,
  required Directory workDir,
}) async {
  await requireCommand('gh');
  final tag = webModuleReleaseTag(crate, version);
  final archiveName = webModuleArchiveName(crate, version);
  final checksumsName = webModuleChecksumsName(crate, version);
  final download = await runCommand('gh', [
    'release',
    'download',
    tag,
    '--repo',
    webModuleRepository,
    '--pattern',
    archiveName,
    '--pattern',
    checksumsName,
    '--dir',
    workDir.path,
    '--clobber',
  ]);
  if (download.exitCode != 0) {
    throw WebModuleException(
      'Could not download $archiveName and $checksumsName from release $tag '
      'of $webModuleRepository: ${download.stderr.toString().trim()}\n'
      'The module of crate $version exists only once the native build of tag '
      '$tag has published its release.',
    );
  }
  final archive = File('${workDir.path}/$archiveName');
  final expected = parseChecksums(
    File('${workDir.path}/$checksumsName').readAsStringSync(),
  )[archiveName];
  if (expected == null) {
    throw WebModuleException('$checksumsName of $tag lists no $archiveName.');
  }
  final actual = sha256Hex(archive.readAsBytesSync());
  if (actual != expected) {
    throw WebModuleException(
      '$archiveName from $tag has SHA256 $actual, its checksums file says '
      '$expected.',
    );
  }
  // The checksums file comes from the same release: whoever can edit the
  // release can replace both. The attestation does not: it names the
  // workflow that built the archive and the ref it ran on.
  final attested = await runCommand('gh', [
    'attestation',
    'verify',
    archive.path,
    '--repo',
    webModuleRepository,
    '--source-ref',
    'refs/tags/$tag',
    '--signer-workflow',
    '$webModuleRepository/$webModuleBuildWorkflow',
  ]);
  if (attested.exitCode != 0) {
    throw WebModuleException(
      '$archiveName from $tag could not be verified as built by '
      '$webModuleBuildWorkflow on refs/tags/$tag (gh attestation verify; it '
      'also fails for a gh too old for --source-ref, or not logged in):\n'
      '${'${attested.stdout}\n${attested.stderr}'.trim()}',
    );
  }
  final extractDir = Directory('${workDir.path}/module')..createSync();
  final names = webModuleFileNames(crate);
  final untar = await runCommand('tar', [
    '-xzf',
    archive.path,
    '-C',
    extractDir.path,
    ...names,
  ]);
  if (untar.exitCode != 0) {
    throw WebModuleException(
      '$archiveName does not hold ${names.join(' and ')}: '
      '${untar.stderr.toString().trim()}',
    );
  }
  return {
    for (final name in names)
      name: File('${extractDir.path}/$name').readAsBytesSync(),
  };
}

/// The global the module's loader script has to declare: the name the
/// generated bindings read the module by (`wasmBindgenName` in
/// lib/src/rust/frb_generated.dart, which `make codegen` takes from
/// `wasm_bindgen_name` in flutter_rust_bridge.yaml), or flutter_rust_bridge's
/// default without one. `make build-web` gives the script this name.
String moduleGlobalName(Directory packageDir) {
  final bindings =
      readIfPresent(
        File('${packageDir.path}/lib/src/rust/frb_generated.dart'),
      ) ??
      '';
  return RegExp(
        r"wasmBindgenName: '([A-Za-z_$][\w$]*)'",
      ).firstMatch(bindings)?.group(1) ??
      'wasm_bindgen';
}

/// Null when [script], the module's loader script, opens by declaring
/// [global] with `var`, as `make build-web` writes it; otherwise what it
/// declares instead.
String? moduleGlobalProblem(List<int> script, String global) {
  final firstLine = utf8.decode(script, allowMalformed: true).split('\n').first;
  final declared = RegExp(
    r'^(let|var) ([A-Za-z_$][\w$]*) = ',
  ).firstMatch(firstLine);
  if (declared?.group(1) == 'var' && declared?.group(2) == global) return null;
  return 'its loader script declares '
      '${declared == null ? 'no global' : '`${declared.group(1)} ${declared.group(2)}`'}, '
      'not `var $global`, the global the bindings read it by';
}

/// Installs [files] in [webModuleDir] and records them as release [version],
/// once its loader script declares the global the bindings read it by.
void installReleasedModule(
  Directory packageDir,
  String crate,
  String version,
  Map<String, List<int>> files,
) {
  final problem = moduleGlobalProblem(
    files['$crate.js'] ?? const [],
    moduleGlobalName(packageDir),
  );
  if (problem != null) {
    throw WebModuleException(
      'The released module of crate $version does not fit this tree: '
      '$problem. A module built before the bindings named it needs a new '
      'crate release (`make release-frb`), then this; bindings older than the '
      'module need `make codegen`.',
    );
  }
  final dir = Directory('${packageDir.path}/$webModuleDir')
    ..createSync(recursive: true);
  for (final MapEntry(:key, :value) in files.entries) {
    File('${dir.path}/$key').writeAsBytesSync(value);
  }
  File('${packageDir.path}/$webModuleManifestPath').writeAsStringSync(
    WebModuleManifest(
      crate: crate,
      version: version,
      sha256: {for (final e in files.entries) e.key: sha256Hex(e.value)},
    ).encode(),
  );
}

/// The committed module is, byte for byte, the one released for the crate
/// version [webModuleManifestPath] names, build attestation included; with
/// [current], that version must also be the one in rust/Cargo.toml, as
/// publishing requires. Returns the version, or null when no module is
/// committed yet (an error with [current]).
Future<String?> verifyAgainstRelease(
  Directory packageDir,
  String crate, {
  bool current = false,
}) async {
  final manifest = verifyCommitted(packageDir, crate);
  if (manifest == null) {
    if (!current) return null;
    throw WebModuleException(
      'There is no $webModuleManifestPath: the package has no web module to '
      'publish. `make fetch-web` installs the released one.',
    );
  }
  if (current) {
    final version = getCrateVersion();
    if (manifest.version != version) {
      throw WebModuleException(
        'The committed module is crate ${manifest.version}, rust/Cargo.toml is '
        'at $version. `make fetch-web` installs the module of $version.',
      );
    }
  }
  final work = Directory.systemTemp.createTempSync('web_module');
  try {
    final released = await downloadReleasedModule(
      crate: crate,
      version: manifest.version,
      workDir: work,
    );
    final problems = manifestMismatches(manifest, released);
    if (problems.isNotEmpty) {
      throw WebModuleException(
        'The committed module is not the one released for crate '
        '${manifest.version}:\n  ${problems.join('\n  ')}',
      );
    }
  } finally {
    work.deleteSync(recursive: true);
  }
  return manifest.version;
}

/// The module a web run of the example will load is right for this tree: the
/// committed release of the crate version, or a local build of that version
/// and lock file. Returns which, for the log.
String checkWorkingModule(
  Directory packageDir,
  String crate, {
  String? crateVersion,
}) {
  final version = crateVersion ?? getCrateVersion();
  final files = readModuleFiles(
    Directory('${packageDir.path}/$webModuleDir'),
    crate,
  );
  if (files.values.any((bytes) => bytes == null)) {
    throw WebModuleException(
      '$webModuleDir/ holds no complete module. Run `make build-web` for '
      "this tree's Rust, or `make fetch-web` for the release of crate "
      '$version.',
    );
  }
  // The committed release of the crate version, or else a local build of it.
  // A local build can match the committed module of another version byte for
  // byte (Rust that did not change), so that is not refused before it is
  // compared.
  final manifest = readManifest(packageDir, crate);
  final release =
      manifest != null && manifestMismatches(manifest, files).isEmpty
      ? manifest
      : null;
  if (release != null && release.version == version) {
    return 'the released module of crate $version';
  }
  final local = Directory('${packageDir.path}/$localWasmBuildDir');
  final built = readModuleFiles(local, crate);
  final sameBytes = webModuleFileNames(crate).every(
    (name) =>
        built[name] != null &&
        sha256Hex(built[name]!) == sha256Hex(files[name]!),
  );
  if (!sameBytes) {
    throw WebModuleException(
      release != null
          ? '$webModuleDir/ holds the released module of crate '
                '${release.version}, but rust/Cargo.toml is at $version: the '
                'bindings and the module can disagree. Run `make build-web`, '
                'or `make fetch-web` once $version is released.'
          : '$webModuleDir/ holds neither the committed module nor the last '
                'local build in $localWasmBuildDir/. Run `make build-web`, or '
                '`make restore-web` for the committed module.',
    );
  }
  final stamp = readIfPresent(File('${local.path}/.crate-version'))?.trim();
  if (stamp != version) {
    throw WebModuleException(
      'The local build in $webModuleDir/ was made from crate '
      '${stamp ?? 'an unknown version'}, but rust/Cargo.toml is at $version. '
      'Run `make build-web` again.',
    );
  }
  final lock = readIfPresent(File('${local.path}/.cargo-lock'));
  final current = readIfPresent(File('${packageDir.path}/rust/Cargo.lock'));
  if (lock == null || lock != current) {
    throw WebModuleException(
      'The local build in $webModuleDir/ was made from another rust/Cargo.lock '
      'than the one in the tree. Run `make build-web` again.',
    );
  }
  return 'a local build of crate $version';
}

/// The root of the package [name] as the app in [app] resolves it, from the
/// app's package_config.json; null when the app does not depend on it.
Directory? packageRootFor(Directory app, String name) {
  final config = File('${app.path}/.dart_tool/package_config.json');
  if (!config.existsSync()) return null;
  final json = jsonDecode(config.readAsStringSync());
  if (json is! Map<String, Object?>) return null;
  final packages = json['packages'];
  if (packages is! List<Object?>) return null;
  for (final entry in packages) {
    if (entry is Map<String, Object?> && entry['name'] == name) {
      final rootUri = entry['rootUri'];
      if (rootUri is! String) return null;
      return Directory.fromUri(config.uri.resolve(rootUri));
    }
  }
  return null;
}

/// What is wrong with the module a run of an app used: the one in the
/// [webModuleDir] of the package the app resolves, at [packageRoot], for a run
/// meant to test a local build ([built]) or a release. Empty when nothing is.
List<String> runModuleProblems({
  required Directory packageRoot,
  required String crate,
  required bool built,
}) {
  final dir = '${packageRoot.path}/$webModuleDir';
  final files = readModuleFiles(Directory(dir), crate);
  if (files.values.any((bytes) => bytes == null)) {
    return ['$dir/ holds no complete module, so the run loaded none.'];
  }
  const elsewhere = 'the run tested something other than what it says.';
  if (built) {
    final local = readModuleFiles(
      Directory('${packageRoot.path}/$localWasmBuildDir'),
      crate,
    );
    final same = webModuleFileNames(crate).every(
      (name) =>
          local[name] != null &&
          sha256Hex(local[name]!) == sha256Hex(files[name]!),
    );
    final problem =
        'The module in $dir/ is not the local build in $localWasmBuildDir/: '
        '$elsewhere';
    return same ? const [] : [problem];
  }
  final WebModuleManifest? manifest;
  try {
    manifest = readManifest(packageRoot, crate);
  } on WebModuleException catch (e) {
    return [e.message];
  }
  if (manifest == null) {
    final problem =
        'There is no $webModuleManifestPath beside $dir/: the run loaded no '
        'released module.';
    return [problem];
  }
  final mismatches = manifestMismatches(manifest, files);
  final problem =
      'The module in $dir/ is not the release $webModuleManifestPath records '
      '(${mismatches.join('; ')}): $elsewhere';
  return mismatches.isEmpty ? const [] : [problem];
}

/// The contents of [file], or null when it does not exist.
String? readIfPresent(File file) =>
    file.existsSync() ? file.readAsStringSync() : null;
