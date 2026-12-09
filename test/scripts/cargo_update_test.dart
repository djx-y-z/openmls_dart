import 'package:test/test.dart';

import '../../scripts/src/cargo_update.dart';

void main() {
  group('resolverConflict', () {
    // What `cargo update --workspace` printed in CI on the update that needed
    // a newer curve crate than the lock held, colour codes and all.
    const refused =
        '\x1B[1m\x1B[92m    Updating\x1B[0m crates.io index\n'
        '\x1B[1m\x1B[91merror\x1B[0m: failed to select a version for '
        '`curve-dalek`.\n'
        '    ... required by package `x-dalek v3.0.0`\n'
        '    ... which satisfies dependency `x-dalek = "^3.0"` (locked to '
        '3.0.0) of package `upstream-core v0.1.0`\n'
        'versions that meet the requirements `^5.0.0` (locked to 5.0.0) '
        'are: 5.0.0\n'
        '\n'
        'all possible versions conflict with previously selected packages\n'
        '\n'
        '  previously selected package `curve-dalek v5.1.0`\n'
        'failed to select a version for `curve-dalek` which could resolve '
        'this conflict\n';

    test('names the crate and the version the lock holds it at', () {
      final conflict = resolverConflict(refused);
      expect(conflict, (crate: 'curve-dalek', locked: '5.0.0'));
      expect(packageSpecFor(conflict!), 'curve-dalek@5.0.0');
    });

    test('takes the bare name when no locked version is given', () {
      const text = 'error: failed to select a version for `some_crate`.\n';
      final conflict = resolverConflict(text);
      expect(conflict, (crate: 'some_crate', locked: null));
      expect(packageSpecFor(conflict!), 'some_crate');
    });

    // Both reach a command line; anything not shaped like a crate name or a
    // version is no conflict at all.
    test('refuses a name or a version not shaped like one', () {
      expect(
        resolverConflict('failed to select a version for `a; rm -rf /`.'),
        isNull,
      );
      expect(
        resolverConflict(
          'failed to select a version for `ok`.\n'
          'versions that meet the requirements `^1` (locked to 1.0.0 x) '
          'are: 1.0.0',
        ),
        (crate: 'ok', locked: null),
      );
    });

    test('is null for any other failure', () {
      expect(resolverConflict('error: no matching package named `x`'), isNull);
      expect(resolverConflict(''), isNull);
    });
  });
}
