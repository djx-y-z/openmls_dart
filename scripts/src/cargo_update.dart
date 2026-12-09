/// Reading cargo's resolver errors for `make rust-update`.
library;

/// What `cargo update --workspace` refused to move: the crate the resolver
/// could not select a version for, and the version the lock file holds it at.
typedef ResolverConflict = ({String crate, String? locked});

final _ansi = RegExp('\x1B\\[[0-9;]*m');
final _crateName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$');
final _version = RegExp(r'^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.+-]*)?$');

/// The [ResolverConflict] in [stderr], cargo's error output, or null when it
/// holds none this can act on. Pure; exposed for testing.
///
/// `cargo update --workspace` moves only the workspace's own entries, so when
/// an upstream bump requires a newer version of a crate the lock file already
/// holds — one asked for a curve crate's 5.1 with 5.0.0 locked — it fails
/// with "failed to select a version for `<crate>`", and
/// `cargo update -p <crate>@5.0.0` is what unlocks it. The name and
/// the version go on a command line, so each is held to its shape: anything
/// else is no conflict.
ResolverConflict? resolverConflict(String stderr) {
  final text = stderr.replaceAll(_ansi, '');
  final crate = RegExp(
    r'failed to select a version for `([^`]+)`',
  ).firstMatch(text)?[1];
  if (crate == null || !_crateName.hasMatch(crate)) return null;
  final locked = RegExp(
    r'versions that meet the requirements `[^`]*` \(locked to ([^)]+)\)',
  ).firstMatch(text)?[1];
  return (
    crate: crate,
    locked: locked != null && _version.hasMatch(locked) ? locked : null,
  );
}

/// The `-p` argument that unlocks [conflict]: `name@version` when the locked
/// version is known, which also names one of two versions of a crate the
/// graph holds side by side; the bare name otherwise. Pure; exposed for
/// testing.
String packageSpecFor(ResolverConflict conflict) => conflict.locked == null
    ? conflict.crate
    : '${conflict.crate}@${conflict.locked}';
