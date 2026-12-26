import 'dart:io';

import 'package:test/test.dart';

/// `make check-targets` over a project made here, run as the command it is.
const _package = 'openmls';
const _workflow = '.github/workflows/build-$_package.yml';
const _ios = 'example/ios/Runner.xcodeproj/project.pbxproj';
const _macos = 'example/macos/Runner.xcodeproj/project.pbxproj';

void main() {
  late Directory dir;

  void write(String path, String text) => File('${dir.path}/$path')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);
  String read(String path) => File('${dir.path}/$path').readAsStringSync();

  String targets(String name, List<String> versions) =>
      versions.map((v) => '\t\t\t\t$name = $v;\n').join();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('check-targets-');
    write('pubspec.yaml', 'name: project\n');
    write('.copier-answers.yml', '''
android_min_sdk: '24'
ios_min_version: '13.0'
macos_min_version: '10.15'
''');
    write(_workflow, '''
          MACOSX_DEPLOYMENT_TARGET: '10.15'
          IPHONEOS_DEPLOYMENT_TARGET: '13.0'
''');
    write(
      'README.md',
      '| **Support** | SDK 24+ | 13.0+ | 10.15+ | arm64, x64 | x64     |\n',
    );
    // What Xcode 27 still builds, both newer than the library's own.
    write(_ios, targets('IPHONEOS_DEPLOYMENT_TARGET', ['15.0', '15.0']));
    write(_macos, targets('MACOSX_DEPLOYMENT_TARGET', ['12.0', '12.0']));
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<ProcessResult> check([List<String> args = const []]) =>
      Process.run(Platform.resolvedExecutable, [
        '${Directory.current.path}/scripts/check_deployment_targets.dart',
        '--ios',
        '--macos',
        ...args,
      ], workingDirectory: dir.path);

  test("the example's Xcode projects may name a newer target", () async {
    final result = await check();
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });

  test('an older one is refused, and --update raises that one alone', () async {
    write(
      _ios,
      targets('IPHONEOS_DEPLOYMENT_TARGET', ['15.0', '12.0', '13.0']),
    );
    write(_macos, targets('MACOSX_DEPLOYMENT_TARGET', ['10.9', '12.0']));
    expect((await check()).exitCode, 1);

    expect((await check(['--update'])).exitCode, 0);
    expect(
      read(_ios),
      targets('IPHONEOS_DEPLOYMENT_TARGET', ['15.0', '13.0', '13.0']),
    );
    expect(
      read(_macos),
      targets('MACOSX_DEPLOYMENT_TARGET', ['10.15', '12.0']),
    );
    expect((await check()).exitCode, 0);
  });

  test('what the library is built for has to match exactly', () async {
    final workflow = read(_workflow);
    write(_workflow, workflow.replaceFirst("'13.0'", "'14.0'"));
    expect((await check()).exitCode, 1);

    expect((await check(['--update'])).exitCode, 0);
    expect(read(_workflow), workflow);
  });

  test('--set moves the answer, the build and the README', () async {
    final result = await Process.run(Platform.resolvedExecutable, [
      '${Directory.current.path}/scripts/check_deployment_targets.dart',
      '--ios',
      '--set',
      '14.0',
    ], workingDirectory: dir.path);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(read('.copier-answers.yml'), contains("ios_min_version: '14.0'"));
    expect(read(_workflow), contains("IPHONEOS_DEPLOYMENT_TARGET: '14.0'"));
    expect(read('README.md'), contains('| 14.0+ | 10.15+ |'));
    expect(
      read(_ios),
      targets('IPHONEOS_DEPLOYMENT_TARGET', ['15.0', '15.0']),
      reason: 'newer already',
    );
  });
}
