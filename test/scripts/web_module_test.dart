import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../scripts/src/web_module.dart';

const _crate = 'demo_frb';

List<int> _bytes(String text) => utf8.encode(text);

/// A loader script as `make build-web` leaves it, declaring [global].
List<int> _script(String global) =>
    _bytes('var $global = (function(exports) {\n})({ __proto__: null });\n');

/// The loader script of the module most tests use: it declares
/// flutter_rust_bridge's default global, which [moduleGlobalName] gives for a
/// directory with no bindings.
const _js =
    'var wasm_bindgen = (function(exports) {\n})({ __proto__: null });\n';

/// Writes bindings that read the module by [global], as `make codegen` does.
void _bindings(Directory dir, String global) =>
    (File('${dir.path}/lib/src/rust/frb_generated.dart')
          ..createSync(recursive: true))
        .writeAsStringSync("      wasmBindgenName: '$global',\n");

String _manifest({
  String crate = _crate,
  String version = '1.2.3',
  Map<String, String>? sha256,
}) => jsonEncode({
  'crate': crate,
  'version': version,
  'sha256':
      sha256 ??
      {
        '$_crate.js': sha256Hex(_bytes(_js)),
        '${_crate}_bg.wasm': sha256Hex(_bytes('wasm')),
      },
});

void main() {
  group('the global the loader script declares', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('web_module'));
    tearDown(() => dir.deleteSync(recursive: true));

    test("is flutter_rust_bridge's default without bindings that name one", () {
      expect(moduleGlobalName(dir), 'wasm_bindgen');
    });

    test('is the one the generated bindings read the module by', () {
      _bindings(dir, '${_crate}_wasm_bindgen');
      expect(moduleGlobalName(dir), '${_crate}_wasm_bindgen');
    });

    test('is declared with var, which puts it on window', () {
      expect(
        moduleGlobalProblem(
          _bytes('let a_wasm_bindgen = (function(exports) {\n'),
          'a_wasm_bindgen',
        ),
        contains('`let a_wasm_bindgen`'),
      );
    });

    test('is what the script opens by declaring', () {
      expect(
        moduleGlobalProblem(_script('a_wasm_bindgen'), 'a_wasm_bindgen'),
        isNull,
      );
      expect(
        moduleGlobalProblem(_script('wasm_bindgen'), 'a_wasm_bindgen'),
        allOf(contains('`var wasm_bindgen`'), contains('`var a_wasm_bindgen`')),
      );
      expect(
        moduleGlobalProblem(_bytes('not a loader script'), 'a_wasm_bindgen'),
        contains('no global'),
      );
    });

    test('keeps out a released module that declares another one', () {
      _bindings(dir, '${_crate}_wasm_bindgen');
      expect(
        () => installReleasedModule(dir, _crate, '2.0.0', {
          '$_crate.js': _script('wasm_bindgen'),
          '${_crate}_bg.wasm': _bytes('wasm'),
        }),
        throwsA(
          isA<WebModuleException>().having(
            (e) => e.message,
            'message',
            contains('make release-frb'),
          ),
        ),
      );
      expect(Directory('${dir.path}/$webModuleDir').existsSync(), isFalse);
      expect(File('${dir.path}/$webModuleManifestPath').existsSync(), isFalse);
    });
  });

  group('the module', () {
    test("is wasm-bindgen's loader script and the module it loads", () {
      expect(webModuleFileNames(_crate), ['$_crate.js', '${_crate}_bg.wasm']);
    });

    test('comes from the crate release, as the native build names it', () {
      expect(webModuleReleaseTag(_crate, '1.2.3'), '$_crate-1.2.3');
      expect(
        webModuleArchiveName(_crate, '1.2.3'),
        '$_crate-1.2.3-wasm32.tar.gz',
      );
      expect(
        webModuleChecksumsName(_crate, '1.2.3'),
        '$_crate-1.2.3-checksums.sha256',
      );
    });

    test('is accepted only with an attestation for its tag and workflow', () {
      // Nothing here can call gh, so this pins the call itself: without both
      // flags any workflow of the repository, on any ref, would do.
      final source = File('scripts/src/web_module.dart').readAsStringSync();
      final call = source.substring(source.indexOf("'attestation',"));
      expect(
        call.substring(0, call.indexOf(']);')),
        allOf(
          contains("'verify',"),
          contains("'--source-ref',"),
          contains(r"'refs/tags/$tag',"),
          contains("'--signer-workflow',"),
          contains(r"'$webModuleRepository/$webModuleBuildWorkflow',"),
        ),
      );
    });

    test('is recorded outside the directory Flutter bundles', () {
      expect(webModuleManifestPath.startsWith('$webModuleDir/'), isFalse);
    });
  });

  group('the checksums file', () {
    test('is read as sha256sum writes it, binary marker included', () {
      final a = 'a' * 64;
      final b = 'B' * 64;
      expect(parseChecksums('$a  one.tar.gz\n$b *two.tar.gz\nnot a line\n'), {
        'one.tar.gz': a,
        'two.tar.gz': 'b' * 64,
      });
    });
  });

  group('the manifest', () {
    test('reads back what it writes', () {
      final written = WebModuleManifest(
        crate: _crate,
        version: '1.2.3',
        sha256: {
          '$_crate.js': sha256Hex(_bytes('js')),
          '${_crate}_bg.wasm': sha256Hex(_bytes('wasm')),
        },
      );
      final read = WebModuleManifest.parse(written.encode(), crate: _crate);
      expect(read.version, '1.2.3');
      expect(read.sha256, written.sha256);
    });

    for (final (what, text) in [
      ('not JSON', '{'),
      ('another crate', _manifest(crate: 'other_frb')),
      ('no version', _manifest(version: 'latest')),
      (
        'a file too many',
        _manifest(
          sha256: {
            '$_crate.js': 'a' * 64,
            '${_crate}_bg.wasm': 'a' * 64,
            'extra.js': 'a' * 64,
          },
        ),
      ),
      ('a file missing', _manifest(sha256: {'$_crate.js': 'a' * 64})),
      (
        'a SHA256 that is not one',
        _manifest(
          sha256: {'$_crate.js': 'a' * 63, '${_crate}_bg.wasm': 'a' * 64},
        ),
      ),
    ]) {
      test('refuses $what', () {
        expect(
          () => WebModuleManifest.parse(text, crate: _crate),
          throwsA(isA<WebModuleException>()),
        );
      });
    }

    test('names each file that differs from it, or is missing', () {
      final manifest = WebModuleManifest.parse(_manifest(), crate: _crate);
      expect(
        manifestMismatches(manifest, {
          '$_crate.js': _bytes(_js),
          '${_crate}_bg.wasm': _bytes('wasm'),
        }),
        isEmpty,
      );
      final problems = manifestMismatches(manifest, {
        '$_crate.js': _bytes('changed'),
        '${_crate}_bg.wasm': null,
      });
      expect(problems, hasLength(2));
      expect(problems.first, contains('$_crate.js'));
      expect(problems.last, contains('missing'));
    });
  });

  group('the module a run of an app used', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('web_module_run'));
    tearDown(() => dir.deleteSync(recursive: true));

    void module(String into, {String js = _js, String wasm = 'wasm'}) {
      Directory('${dir.path}/pkg/$into').createSync(recursive: true);
      File('${dir.path}/pkg/$into/$_crate.js').writeAsStringSync(js);
      File('${dir.path}/pkg/$into/${_crate}_bg.wasm').writeAsStringSync(wasm);
    }

    Directory pkg() => Directory('${dir.path}/pkg');

    test("is read from the package the app's package_config resolves", () {
      Directory('${dir.path}/app/.dart_tool').createSync(recursive: true);
      File('${dir.path}/app/.dart_tool/package_config.json').writeAsStringSync(
        jsonEncode({
          'configVersion': 2,
          'packages': [
            {'name': 'other', 'rootUri': '../../other'},
            {'name': 'demo', 'rootUri': '../../pkg'},
          ],
        }),
      );
      final root = packageRootFor(Directory('${dir.path}/app'), 'demo');
      expect(
        root?.uri.normalizePath().toFilePath(),
        startsWith(Directory('${dir.path}/pkg').uri.toFilePath()),
      );
      expect(packageRootFor(Directory('${dir.path}/app'), 'absent'), isNull);
    });

    test('is a release when the files match their manifest', () {
      module(webModuleDir);
      File(
        '${dir.path}/pkg/$webModuleManifestPath',
      ).writeAsStringSync(_manifest());
      expect(
        runModuleProblems(packageRoot: pkg(), crate: _crate, built: false),
        isEmpty,
      );
      expect(
        runModuleProblems(packageRoot: pkg(), crate: _crate, built: true),
        isNotEmpty,
      );
    });

    test('is a local build when the files are those of rust/target', () {
      module(webModuleDir, js: 'local js', wasm: 'local wasm');
      module(localWasmBuildDir, js: 'local js', wasm: 'local wasm');
      expect(
        runModuleProblems(packageRoot: pkg(), crate: _crate, built: true),
        isEmpty,
      );
      expect(
        runModuleProblems(packageRoot: pkg(), crate: _crate, built: false),
        isNotEmpty,
      );
    });

    test('is nothing when the package holds no module', () {
      Directory('${dir.path}/pkg').createSync();
      expect(
        runModuleProblems(packageRoot: pkg(), crate: _crate, built: false),
        isNotEmpty,
      );
    });
  });

  group('the committed module', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('web_module'));
    tearDown(() => dir.deleteSync(recursive: true));

    void files({String js = _js, String wasm = 'wasm', String into = 'wasm'}) {
      Directory('${dir.path}/$into').createSync(recursive: true);
      File('${dir.path}/$into/$_crate.js').writeAsStringSync(js);
      File('${dir.path}/$into/${_crate}_bg.wasm').writeAsStringSync(wasm);
    }

    void manifest([String version = '1.2.3', Map<String, String>? sha256]) =>
        File(
          '${dir.path}/$webModuleManifestPath',
        ).writeAsStringSync(_manifest(version: version, sha256: sha256));

    // What `make build-web` does after building: the module over wasm/.
    void installLocal() {
      if (!File('${dir.path}/$localWasmBuildDir/$_crate.js').existsSync()) {
        files(
          js: 'var wasm_bindgen = (function(exports) {\n// local\n})();\n',
          wasm: 'local wasm',
          into: localWasmBuildDir,
        );
      }
      for (final name in webModuleFileNames(_crate)) {
        File(
          '${dir.path}/$localWasmBuildDir/$name',
        ).copySync('${dir.path}/$webModuleDir/$name');
      }
    }

    test('is nothing to check before the first release', () {
      expect(verifyCommitted(dir, _crate), isNull);
    });

    test('is refused without a manifest to say which release it is', () {
      files();
      expect(
        () => verifyCommitted(dir, _crate),
        throwsA(isA<WebModuleException>()),
      );
    });

    test('passes when it is what the manifest records', () {
      files();
      manifest();
      expect(verifyCommitted(dir, _crate)?.version, '1.2.3');
    });

    test('is refused when a file was swapped', () {
      files(wasm: 'another module');
      manifest();
      expect(
        () => verifyCommitted(dir, _crate),
        throwsA(
          isA<WebModuleException>().having(
            (e) => e.message,
            'message',
            contains('restore-web'),
          ),
        ),
      );
    });

    test('is refused when the directory holds anything else', () {
      files();
      manifest();
      File('${dir.path}/$webModuleDir/page.html').writeAsStringSync('<html>');
      Directory('${dir.path}/$webModuleDir/sub').createSync();
      expect(
        () => verifyCommitted(dir, _crate),
        throwsA(
          isA<WebModuleException>().having(
            (e) => e.message,
            'message',
            allOf(contains('page.html'), contains('sub/')),
          ),
        ),
      );
    });

    test('allows an empty .gitkeep, and no other', () {
      files();
      manifest();
      final keep = File('${dir.path}/$webModuleDir/.gitkeep')..createSync();
      expect(() => verifyCommitted(dir, _crate), returnsNormally);
      keep.writeAsStringSync('not empty');
      expect(
        () => verifyCommitted(dir, _crate),
        throwsA(isA<WebModuleException>()),
      );
    });

    test('is refused when it declares another global than the bindings', () {
      files();
      manifest();
      _bindings(dir, '${_crate}_wasm_bindgen');
      expect(
        () => verifyCommitted(dir, _crate),
        throwsA(
          isA<WebModuleException>().having(
            (e) => e.message,
            'message',
            contains('`var ${_crate}_wasm_bindgen`'),
          ),
        ),
      );
    });

    group('as staged, the way the pre-commit hook checks it', () {
      void git(List<String> args) {
        final result = Process.runSync('git', [
          '-c',
          'user.name=test',
          '-c',
          'user.email=test@invalid',
          '-c',
          'commit.gpgsign=false',
          '-c',
          'core.hooksPath=/dev/null',
          ...args,
        ], workingDirectory: dir.path);
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }

      // As the CLI does it: the index written out to a new directory.
      WebModuleManifest? verifyStaged() {
        final staged = Directory.systemTemp.createTempSync('staged');
        try {
          checkoutStaged(dir, staged);
          return verifyCommitted(dir, _crate, moduleRoot: staged);
        } finally {
          staged.deleteSync(recursive: true);
        }
      }

      setUp(() {
        git(['init', '-q']);
        // As Windows has it by default, for every git command in the
        // repository, the check's own included. The check reads the blobs, so
        // the checkout's line endings must not matter, on any system.
        git(['config', 'core.autocrlf', 'true']);
        files();
        manifest();
        git(['add', '.']);
        git(['commit', '-q', '-m', 'release']);
      });

      test('reads the index, not the working tree', () {
        installLocal();
        expect(verifyStaged()?.version, '1.2.3');
        git(['add', webModuleDir]);
        expect(verifyStaged, throwsA(isA<WebModuleException>()));
      });

      test('lets a release through: the module and its manifest', () {
        files(js: 'var wasm_bindgen = (function(exports) {\n// 2\n})();\n');
        manifest('1.2.4', {
          '$_crate.js': sha256Hex(
            _bytes('var wasm_bindgen = (function(exports) {\n// 2\n})();\n'),
          ),
          '${_crate}_bg.wasm': sha256Hex(_bytes('wasm')),
        });
        git(['add', '.']);
        expect(verifyStaged()?.version, '1.2.4');
      });

      test('keeps out a local build staged with a fetched manifest', () {
        manifest('1.2.4');
        installLocal();
        git(['add', '.']);
        expect(verifyStaged, throwsA(isA<WebModuleException>()));
      });
    });

    test('is installed with the manifest of its release', () {
      installReleasedModule(dir, _crate, '2.0.0', {
        '$_crate.js': _script('wasm_bindgen'),
        '${_crate}_bg.wasm': _bytes('wasm'),
      });
      final read = readManifest(dir, _crate)!;
      expect(read.version, '2.0.0');
      expect(verifyCommitted(dir, _crate)?.version, '2.0.0');
    });

    group('as the module a web run loads', () {
      void localBuild({String stamp = '1.2.3', String lock = 'lock'}) {
        files(js: 'local js', wasm: 'local wasm', into: localWasmBuildDir);
        File(
          '${dir.path}/$localWasmBuildDir/.crate-version',
        ).writeAsStringSync('$stamp\n');
        File(
          '${dir.path}/$localWasmBuildDir/.cargo-lock',
        ).writeAsStringSync(lock);
        Directory('${dir.path}/rust').createSync(recursive: true);
        File('${dir.path}/rust/Cargo.lock').writeAsStringSync('lock');
      }

      String check() => checkWorkingModule(dir, _crate, crateVersion: '1.2.3');

      test('is the committed release of the crate version', () {
        files();
        manifest();
        expect(check(), contains('released module of crate 1.2.3'));
      });

      test('is refused when the release is of another crate version', () {
        files();
        manifest('1.2.2');
        expect(check, throwsA(isA<WebModuleException>()));
      });

      test('is a local build of this crate version and lock file', () {
        files();
        manifest();
        localBuild();
        installLocal();
        expect(check(), contains('local build of crate 1.2.3'));
      });

      test('is a local build even when it matches the release of another '
          'version byte for byte', () {
        files();
        manifest('1.2.2', {
          '$_crate.js': sha256Hex(_bytes('local js')),
          '${_crate}_bg.wasm': sha256Hex(_bytes('local wasm')),
        });
        localBuild();
        installLocal();
        expect(check(), contains('local build of crate 1.2.3'));
      });

      test('is refused as a local build of another crate version', () {
        files();
        manifest();
        localBuild(stamp: '1.2.2');
        installLocal();
        expect(check, throwsA(isA<WebModuleException>()));
      });

      test('is refused as a local build of another lock file', () {
        files();
        manifest();
        localBuild(lock: 'older lock');
        installLocal();
        expect(check, throwsA(isA<WebModuleException>()));
      });

      test('is refused when it is neither', () {
        manifest();
        localBuild();
        files(wasm: 'something else');
        expect(check, throwsA(isA<WebModuleException>()));
      });

      test('is refused when incomplete', () {
        Directory('${dir.path}/$webModuleDir').createSync();
        File('${dir.path}/$webModuleDir/$_crate.js').writeAsStringSync('js');
        expect(check, throwsA(isA<WebModuleException>()));
      });
    });
  });
}
