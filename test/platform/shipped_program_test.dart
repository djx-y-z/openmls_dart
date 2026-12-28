// A shipped program, started from a directory somebody else can write to, runs
// the library it shipped with or none.
//
// native_asset_search_paths_test.dart pins the places `Openmls.init` looks at.
// This one builds a program and starts it, because the system has places of its
// own: asked for a library by a bare name, macOS and Windows look for it in the
// working directory.
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:openmls/src/platform/platform_io.dart';
import 'package:test/test.dart';

/// The crate's name: what the library is called without a platform's prefix and
/// extension.
const _stem = 'openmls_frb';

/// Says whether the library was loaded, from the path given or from where
/// `Openmls.init` finds it.
const _program = r'''
import 'package:openmls/openmls.dart';

Future<void> main(List<String> args) async {
  try {
    await Openmls.init(libraryPath: args.firstOrNull);
    print('LOADED');
  } catch (e) {
    print('REFUSED $e');
  }
}
''';

void main() {
  final library = getLibraryName();
  late Directory work;

  /// The directory the program is started from. It holds a copy of the library
  /// under every name that this package, flutter_rust_bridge or the system
  /// could ask for there.
  late Directory planted;

  /// The two parts of the program, as `dart build cli` made them.
  late File executable;
  late File ownLibrary;

  Future<ProcessResult> run(String program, List<String> args, Directory cwd) =>
      Process.run(program, args, workingDirectory: cwd.path);

  Future<void> check(String program, List<String> args, Directory cwd) async {
    final result = await run(program, args, cwd);
    if (result.exitCode != 0) {
      fail('$program ${args.join(' ')}\n${result.stdout}\n${result.stderr}');
    }
  }

  setUpAll(() async {
    work = Directory(
      Directory.systemTemp
          .createTempSync('shipped_')
          .resolveSymbolicLinksSync(),
    );
    final package = Directory('${work.path}/package/bin')
      ..createSync(recursive: true);
    File('${package.path}/shipped.dart').writeAsStringSync(_program);
    File('${package.parent.path}/pubspec.yaml').writeAsStringSync('''
name: shipped
environment:
  sdk: ^3.10.0
dependencies:
  openmls:
    path: ${jsonEncode(Directory.current.path)}
''');
    final dart = Platform.resolvedExecutable;
    await check(dart, ['pub', 'get', '--offline'], package.parent);
    // A directory of its own: the build deletes the one it is given first.
    final built = '${work.path}/built';
    await check(dart, ['build', 'cli', '-o', built], package.parent);

    final suffix = Platform.isWindows ? '.exe' : '';
    executable = File('$built/bundle/bin/shipped$suffix');
    ownLibrary = File('$built/bundle/lib/$library');

    planted = Directory('${work.path}/planted')..createSync();
    for (final name in [
      '.dart_tool/lib/$library',
      'build/native_assets/${Platform.operatingSystem}/$library',
      'rust/target/release/$library',
      library,
      if (Platform.isMacOS) ...[
        '$_stem.framework/$_stem',
        'rust_builder.framework/rust_builder',
      ],
    ]) {
      final copy = File('${planted.path}/$name')
        ..parent.createSync(recursive: true);
      ownLibrary.copySync(copy.path);
    }
  });

  tearDownAll(() {
    try {
      work.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows keeps a file for a moment after the program that used it.
    }
  });

  /// Starts [program] in [planted] and returns what it printed.
  Future<String> start(File program, [List<String> args = const []]) async {
    final result = await run(program.path, args, planted);
    return '${result.stdout}${result.stderr}'.trim();
  }

  /// The program in a directory of its own, with its library at [libraryPath]
  /// there, or without one.
  File layOut(String directory, String executablePath, String? libraryPath) {
    final copy = File('${work.path}/$directory/$executablePath')
      ..parent.createSync(recursive: true);
    executable.copySync(copy.path);
    if (libraryPath != null) {
      final libraryCopy = File('${work.path}/$directory/$libraryPath')
        ..parent.createSync(recursive: true);
      ownLibrary.copySync(libraryCopy.path);
    }
    return copy;
  }

  test('finds the library `dart build cli` bundled', () async {
    expect(await start(executable), 'LOADED');
  });

  test('finds the library where a Flutter app bundles it', () async {
    final name = executable.uri.pathSegments.last;
    final program = switch (Platform.operatingSystem) {
      'windows' => layOut('flutter_app', name, library),
      'linux' => layOut('flutter_app', name, 'lib/$library'),
      _ => layOut(
        'app.app/Contents',
        'MacOS/$name',
        'Frameworks/$_stem.framework/$_stem',
      ),
    };

    expect(await start(program), 'LOADED');
  });

  test('without its library, runs none from the working directory', () async {
    final program = layOut(
      'alone',
      'bin/${executable.uri.pathSegments.last}',
      null,
    );

    expect(
      await start(program, ['${planted.path}/$library']),
      'LOADED',
      reason: 'The copies can be loaded, or refusing them would prove nothing.',
    );
    expect(
      await start(program),
      startsWith('REFUSED'),
      reason:
          'Whoever can write to the directory a program is started from would '
          'choose the code it runs.',
    );
  });
}
