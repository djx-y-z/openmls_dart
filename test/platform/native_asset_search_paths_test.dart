import 'dart:convert';
import 'dart:io';

import 'package:openmls/src/platform/platform_io.dart';
import 'package:test/test.dart';

/// The literal directory name flutter_tools installs code assets under, spelled
/// out per host rather than derived from `Platform.operatingSystem` — that is
/// the implementation's own expression, and reusing it would make the test pass
/// even if the token were wrong.
String hostAssetDir() {
  if (Platform.isMacOS) return 'macos';
  if (Platform.isLinux) return 'linux';
  if (Platform.isWindows) return 'windows';
  throw UnsupportedError('unexpected test host: ${Platform.operatingSystem}');
}

/// Through a constant, so that no line's length depends on the crate name and
/// `dart format` lays this file out the same in every project.
const _library = 'libopenmls_frb.so';

void main() {
  group('nativeAssetSearchPaths', () {
    test('probes the directory `flutter test` installs the library into', () {
      expect(
        nativeAssetSearchPaths(_library),
        contains('build/native_assets/${hostAssetDir()}/$_library'),
        reason:
            '`flutter test` installs the registered CodeAsset under '
            'build/native_assets/<os>/ and never creates .dart_tool/lib/. '
            'The asset id is not a path so it cannot be dlopen()ed, and on '
            "macOS and Linux nothing on flutter_tester's search path covers "
            'that directory - so dropping this entry makes init() fail in the '
            'unit tests of every Flutter package that depends on us.',
      );
    });

    test('probes the bundled locations before the working-directory one', () {
      final paths = nativeAssetSearchPaths('libx.so');

      expect(
        paths.first,
        '.dart_tool/lib/libx.so',
        reason:
            '`dart run`/`dart test` is the hot path and the only location the '
            'SDK itself provisions.',
      );
      expect(
        paths.where((p) => p.endsWith('/../lib/libx.so')),
        isNotEmpty,
        reason:
            'AOT bundles (`dart build cli`) put the library in lib/ next to '
            'the executable.',
      );
      expect(
        paths.last,
        'build/native_assets/${hostAssetDir()}/libx.so',
        reason:
            'This entry is relative to the working directory, so it must stay '
            'behind the AOT bundle.',
      );
    });

    test('a shipped program looks only in its own bundle', () async {
      final paths = nativeAssetSearchPaths(_library, shipped: true);
      final executableDir = File(Platform.resolvedExecutable).parent.path;

      expect(
        paths,
        [
          if (Platform.isWindows) '$executableDir/$_library',
          if (Platform.isLinux) '$executableDir/lib/$_library',
          '$executableDir/../lib/$_library',
        ],
        reason:
            'A compiled application can be started from any directory. One '
            'that looked there would run the code of whoever can write to it, '
            'instead of the library it shipped with. `../lib/` is outside the '
            'directory of a Flutter app, so the places of one go first.',
      );
      expect(
        paths.every((path) => File(path).isAbsolute),
        isTrue,
        reason: 'A relative path is one under the working directory.',
      );

      // What it opens after those: a place in its bundle, wherever the system
      // would look for a bare name in the working directory too.
      expect(shippedLibraryPath('x'), isNull);
      final then = shippedLibraryPath('x', shipped: true);
      if (Platform.isMacOS) {
        final contents = File(executableDir).parent.path;
        expect(then, '$contents/Frameworks/x.framework/x');
      } else if (Platform.isWindows) {
        expect(then, '$executableDir/x.dll');
      } else {
        expect(then, isNull);
      }

      // And a shipped program is recognized as one: the flag is a constant of
      // the compiler, so it takes a program compiled with it to see that the
      // search follows it. The bare VM (`--disable-dart-dev`) runs no hooks.
      final script = File.fromUri(
        Directory.current.uri.resolve(
          'test/platform/shipped_search_paths.dart',
        ),
      );
      for (final shipped in [true, false]) {
        final run = await Process.run(Platform.resolvedExecutable, [
          '--disable-dart-dev',
          if (shipped) '-Ddart.vm.product=true',
          script.path,
          _library,
        ]);
        expect(run.exitCode, 0, reason: '${run.stderr}');
        final last = shippedLibraryPath('x', shipped: shipped);
        expect(
          const LineSplitter().convert(run.stdout as String),
          [
            ...nativeAssetSearchPaths(_library, shipped: shipped),
            'then ${last ?? 'the default loader'}',
          ],
          reason: 'with dart.vm.product ${shipped ? 'set' : 'unset'}',
        );
      }
    });
  });
}
