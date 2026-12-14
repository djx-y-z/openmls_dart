#!/usr/bin/env dart

/// The web's WASM module, committed in wasm/: install it, check it.
///
/// Usage (through make):
///   fvm dart scripts/web_module.dart fetch           # make fetch-web
///   fvm dart scripts/web_module.dart verify          # make verify-web
///   fvm dart scripts/web_module.dart verify --staged # make verify-web-staged
///   fvm dart scripts/web_module.dart verify-release  # make verify-web-release
///   fvm dart scripts/web_module.dart verify-release --current
///   fvm dart scripts/web_module.dart check           # make check-web
///
/// `fetch` downloads the module the native build released for the crate
/// version in rust/Cargo.toml, and `verify-release` the one released for the
/// version web_module.json names (with `--current`, it must be the crate
/// version, as publishing requires); both accept it only with a matching
/// checksum AND a build attestation for the release tag, and need an
/// authenticated `gh`. `verify` and `check` read nothing but the tree. See
/// `scripts/src/web_module.dart`.
library;

import 'dart:io';

import 'src/common.dart';
import 'src/web_module.dart';

Future<void> main(List<String> args) async {
  final current =
      args.length == 2 &&
      args.first == 'verify-release' &&
      args.last == '--current';
  final staged =
      args.length == 2 && args.first == 'verify' && args.last == '--staged';
  if ((args.length != 1 && !current && !staged) ||
      args.first == '--help' ||
      args.first == '-h') {
    print(
      'Usage: fvm dart scripts/web_module.dart '
      '<fetch|verify [--staged]|verify-release [--current]|check>',
    );
    exit(args.length == 1 ? 0 : 2);
  }
  final packageDir = getPackageDir();
  final crate = getCrateName();
  try {
    switch (args.first) {
      case 'fetch':
        final version = getCrateVersion();
        logStep('Fetching the released WASM module of $crate $version...');
        final work = Directory.systemTemp.createTempSync('web_module');
        try {
          final files = await downloadReleasedModule(
            crate: crate,
            version: version,
            workDir: work,
          );
          installReleasedModule(packageDir, crate, version, files);
        } finally {
          work.deleteSync(recursive: true);
        }
        logSuccess(
          'Installed in $webModuleDir/ and recorded in $webModuleManifestPath '
          '(checksum and build attestation verified).',
        );
      case 'verify':
        // --staged: what the next commit records (the pre-commit hook).
        final index = staged
            ? Directory.systemTemp.createTempSync('web_module_staged')
            : null;
        final WebModuleManifest? manifest;
        try {
          if (index != null) checkoutStaged(packageDir, index);
          manifest = verifyCommitted(packageDir, crate, moduleRoot: index);
        } finally {
          index?.deleteSync(recursive: true);
        }
        final which = staged ? 'staged' : 'committed';
        logSuccess(
          manifest == null
              ? 'No WASM module is $which yet: nothing to check.'
              : 'The $which WASM module is what $webModuleManifestPath '
                    'records (crate ${manifest.version}).',
        );
      case 'verify-release':
        logStep('Checking the committed WASM module against its release...');
        final version = await verifyAgainstRelease(
          packageDir,
          crate,
          current: current,
        );
        logSuccess(
          version == null
              ? 'No WASM module is committed yet: nothing to check.'
              : 'The committed WASM module is the released, attested one of '
                    'crate $version.',
        );
      case 'check':
        final which = checkWorkingModule(packageDir, crate);
        logSuccess('$webModuleDir/ holds $which.');
      default:
        logError('Unknown command: ${args.first}');
        exit(2);
    }
  } on WebModuleException catch (e) {
    logError(e.message);
    exit(1);
  }
}
