import 'dart:io';

import 'package:test/test.dart';

/// On a line of its own, so that no other line's length depends on it.
const _packageName = 'openmls';

/// [path], with the line endings a Windows checkout gives it made LF.
String _readLf(String path) =>
    File(path).readAsStringSync().replaceAll('\r\n', '\n');

/// The `Install NDK` step of the workflow at [path], from its name to the
/// blank line that ends it.
String _installNdk(String path) {
  const name = '      - name: Install NDK\n';
  final workflow = _readLf(path);
  final start = workflow.indexOf(name);
  expect(start, isNot(-1), reason: 'no Install NDK step in $path');
  return workflow.substring(start).split('\n\n').first;
}

void main() {
  group('the NDK', () {
    String release() =>
        _installNdk('.github/workflows/build-$_packageName.yml');

    test('is installed by the release as by the tests', () {
      // A test of a library built with another NDK is a test of that one.
      expect(release(), _installNdk('.github/workflows/test-reusable.yml'));
    });

    test('is tried again, and named to cargo-ndk before the first try', () {
      final step = release();
      expect(step, contains('for try in 1 2 3; do'));
      // Written once the tries are under way, a failure to write it would not
      // stop the step, and cargo-ndk would take the image's own NDK.
      expect(
        step.indexOf(r'>> "$GITHUB_ENV"'),
        allOf(isNot(-1), lessThan(step.indexOf('set +e'))),
      );
    });
  });
}
