#!/usr/bin/env dart

/// Update `rust/Cargo.lock` for the manifest as it stands.
///
/// `cargo update --workspace`, and when the resolver refuses because the new
/// manifest needs a newer version of a crate the lock holds, that crate is
/// unlocked with `cargo update -p` and the update run again — see
/// [resolverConflict]. At most three crates, each once: a conflict that comes
/// back is one this cannot settle, and the run fails with cargo's own words.
///
/// Usage:
///   fvm dart scripts/update_lockfile.dart
///
/// Exit codes:
///   0 - The lock file was updated
///   1 - cargo refused, and unlocking did not settle it
library;

import 'dart:io';

import 'src/cargo_update.dart';

const _maxUnlocks = 3;

Future<void> main(List<String> args) async {
  Future<ProcessResult> cargo(List<String> args) async {
    stdout.writeln('\$ cargo ${args.join(' ')}');
    final result = await Process.run('cargo', args, workingDirectory: 'rust');
    stdout.write(result.stdout);
    stderr.write(result.stderr);
    return result;
  }

  final unlocked = <String>{};
  while (true) {
    final update = await cargo(['update', '--workspace']);
    if (update.exitCode == 0) {
      if (unlocked.isNotEmpty) {
        stdout.writeln('Unlocked to settle the update: ${unlocked.join(', ')}');
      }
      exit(0);
    }
    final conflict = resolverConflict(update.stderr as String);
    if (conflict == null ||
        unlocked.contains(conflict.crate) ||
        unlocked.length >= _maxUnlocks) {
      stderr.writeln(
        conflict == null
            ? 'cargo update failed, and not on a version it could not select.'
            : 'cargo update still cannot select a version for '
                  '`${conflict.crate}` after unlocking ${unlocked.join(', ')}.',
      );
      exit(1);
    }
    final spec = packageSpecFor(conflict);
    final unlock = await cargo(['update', '-p', spec]);
    if (unlock.exitCode != 0) {
      stderr.writeln('cargo update -p $spec failed.');
      exit(1);
    }
    unlocked.add(conflict.crate);
  }
}
