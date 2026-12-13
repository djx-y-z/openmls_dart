// Release a new Dart package version (publish to pub.dev).
//
// This is the second of the two release stages (see CLAUDE.md):
//   1. openmls_frb native crate — `make release-frb` / release_frb.dart:
//      bump rust/Cargo.toml, tag `openmls_frb-<version>`, build + publish the
//      native binaries.
//   2. Dart package — THIS script: verify the stage-1 native binary exists,
//      was built from this tree's rust/ and lib/src/rust/, and passed the
//      integration tests, bump pubspec.yaml,
//      finalize the CHANGELOG `[Unreleased]` → `[X.Y.Z]`,
//      validate with a publish dry-run, then commit + tag `vX.Y.Z` + push. The
//      tag triggers publish.yml, which publishes to pub.dev (its build hook
//      downloads the stage-1 binary, which must already exist).
//
// The commit and the tag are signed via your git config. Because the git
// subprocesses inherit this terminal (stdio), you enter your signing passphrase
// interactively mid-run — no separate manual commit/tag step is needed.
library;

import 'dart:convert';
import 'dart:io';

import 'common.dart';
import 'frb_pins.dart';
import 'pub_limits.dart';
import 'release_common.dart';
import 'release_integration.dart';
import 'third_party_notices.dart';
import 'upstream_source.dart';

/// Cut a Dart package release for [version] (plain `X.Y.Z`).
///
/// Verifies the stage-1 native release exists, was built from this tree's
/// native sources and passed the integration tests
/// (`release_integration.dart`), runs `make publish-dry-run` (on the clean,
/// pre-bump tree),
/// bumps `pubspec.yaml`, finalizes the CHANGELOG,
/// measures the result against pub.dev's size limits, creates a signed commit +
/// signed tag `vX.Y.Z`, and (unless [push] is false)
/// pushes `main` and the tag. Prompts
/// for confirmation before committing unless [assumeYes]. Set [skipFrbCheck]
/// only if you have manually verified that the native binary exists *and* was
/// built from this tree — the flag skips both checks. Set
/// [skipIntegrationCheck] only if you have seen the integration tests pass on
/// that binary. [date] defaults
/// to today (YYYY-MM-DD) and is used for the CHANGELOG heading.
Future<void> releasePackage({
  required String version,
  bool push = true,
  bool assumeYes = false,
  bool skipFrbCheck = false,
  bool skipIntegrationCheck = false,
  String? date,
}) async {
  if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version)) {
    throw Exception('Version must be plain X.Y.Z (got "$version").');
  }

  final releaseDate = date ?? _today();
  final packageDir = getPackageDir();
  final tag = 'v$version';
  // The web's WASM module ships in the package, so a release commits the module
  // the native build released for its crate version, and the manifest that
  // records it (`make fetch-web`, below).
  const webModuleFiles = [
    'wasm/openmls_frb.js',
    'wasm/openmls_frb_bg.wasm',
    'web_module.json',
  ];
  const releaseFiles = ['pubspec.yaml', 'CHANGELOG.md', ...webModuleFiles];

  // ---- Preconditions -------------------------------------------------------
  await ensureGitRepo();

  final branch = await git(['rev-parse', '--abbrev-ref', 'HEAD']);
  if (branch != 'main') {
    throw Exception(
      'Not on main (on "$branch"). Package releases are cut from main; '
      'check it out and pull first.',
    );
  }

  final status = await gitStatus();
  final treeClean = status.isEmpty;
  if (!treeClean) {
    // Interrupting a run (Ctrl-C) between the bump and the commit leaves
    // exactly this release's own files modified — and kills the script before
    // it can say what to do about it, so say it here instead.
    // `make build-web` installs over the committed module, and the release
    // installs the released one itself. Untracked files count here: before
    // the first release, the module's files are new.
    final hint = _onlyTheseChanged(status, webModuleFiles)
        ? 'wasm/ holds a module that is not the committed one, such as a '
              'local build (`make build-web`); the release installs the '
              'released module itself. Put the committed one back with: '
              'make restore-web'
        : _onlyTheseChanged(status, releaseFiles)
        ? "Only this release's own files are modified, so an earlier run was "
              'probably interrupted before its commit. Discard it with: '
              'git restore --staged --worktree pubspec.yaml CHANGELOG.md '
              '&& make restore-web'
        : 'Commit or stash changes first.';
    throw Exception('Working tree is not clean. $hint');
  }

  // THIRD_PARTY_NOTICES.txt ships inside the published package, and a pub.dev
  // version cannot be replaced once published.
  logStep('Verifying third-party notices match the dependency graph...');
  assertNoticesCurrent();

  // ---- Resume an interrupted previous run ----------------------------------
  // A run that died between its commit and its tag — a Ctrl-C, a closed
  // terminal — already bumped, committed, and left nothing to tag with.
  // Recognise that exact state and continue from where it stopped, instead of
  // tripping the "must be greater" check below and leaving a manual
  // tag-and-push (or a commit to revert) as the only ways forward.
  final current = getPackageVersion();
  final commitSubject = 'chore: prepare release v$version';
  final resuming = isResumableRelease(
    requestedVersion: version,
    currentVersion: current,
    headSubject: await git(['log', '-1', '--pretty=%s']),
    expectedSubject: commitSubject,
    treeClean: treeClean,
  );

  if (resuming) {
    logWarn(
      'Resuming an interrupted release: "$commitSubject" is already the HEAD '
      'commit, so the version bump and the CHANGELOG edit are skipped.',
    );
  } else if (!isNewerVersion(version, current)) {
    throw Exception(
      'New version $version must be greater than the current '
      'pubspec version $current.',
    );
  }

  // A leftover tag is resumable only when it is this release's tag AND points
  // at the release commit; the same name on any other commit is a conflict this
  // must not push over.
  var tagCreated = false;
  if ((await git(['tag', '--list', tag])).isNotEmpty) {
    final tagged = await git(['rev-list', '-n', '1', tag]);
    if (resuming && tagged == await git(['rev-parse', 'HEAD'])) {
      tagCreated = true;
      logWarn('Tag $tag already exists on HEAD; skipping tag creation.');
    } else {
      throw Exception(
        'Tag $tag already exists locally, on ${tagged.substring(0, 7)}. '
        'Delete it (git tag -d $tag) or release a different version.',
      );
    }
  }

  logStep('Fetching origin...');
  // Fetch only origin/main (all the behind/ahead check below needs). Not tags:
  // the "tag already on origin?" check uses `git ls-remote` directly, so `--tags`
  // adds nothing — but one diverged tag in the namespace would abort the release.
  await git(['fetch', 'origin', 'main', '--no-tags', '--quiet']);
  if ((await git(['ls-remote', '--tags', 'origin', tag])).isNotEmpty) {
    throw Exception(
      'Tag $tag already exists on origin — v$version is already released. '
      'Release a higher version.',
    );
  }

  final behind = await git(['rev-list', '--count', 'HEAD..origin/main']);
  if (behind != '0') {
    throw Exception(
      'Local main is behind origin/main by $behind commit(s). '
      'Run: git pull --ff-only origin main',
    );
  }
  final ahead = await git(['rev-list', '--count', 'origin/main..HEAD']);
  if (ahead != '0') {
    logWarn(
      'Local main is ahead of origin/main by $ahead commit(s); these '
      'will be pushed together with the release commit.',
    );
  }

  // ---- Stage-1 prerequisite: the native binary must already exist ----------
  // The published package's build hook downloads `openmls_frb-<crate>`; if it
  // doesn't exist yet, consuming builds fail. Fail closed (block) unless the
  // release is explicitly told the check was done manually.
  final crateVersion = getCrateVersion();
  if (skipFrbCheck) {
    logWarn(
      '--skip-frb-check: NOT verifying that openmls_frb-$crateVersion '
      'exists, AND NOT verifying that it was built from this tree. Make sure '
      'stage 1 finished for THIS commit and that nothing under rust/ or '
      'lib/src/rust/ changed since its tag — a release left by an earlier '
      'cut carries the same version string and different bindings.',
    );
  } else {
    logStep(
      'Verifying the stage-1 native release openmls_frb-$crateVersion '
      'exists...',
    );
    final check = await _checkFrbRelease(crateVersion);
    switch (check.status) {
      case _FrbReleaseStatus.exists:
        logInfo('Found native release openmls_frb-$crateVersion.');
        await _verifyFrbReleaseIsCurrent(crateVersion);
      case _FrbReleaseStatus.missing:
        throw Exception(
          'Native release openmls_frb-$crateVersion does not exist yet. '
          'Run stage 1 first:\n'
          '  make release-frb ARGS="--version $crateVersion"\n'
          'and let its build finish, or pass --skip-frb-check if you have '
          'verified the binary exists manually.',
        );
      case _FrbReleaseStatus.inconclusive:
        throw Exception(
          'Could not verify the native release openmls_frb-$crateVersion '
          '(${check.detail}). Verify it exists on GitHub Releases, then '
          're-run with --skip-frb-check.',
        );
    }
  }

  // ---- Stage 1's integration tests must have passed ------------------------
  // publish.yml runs them again before its upload, but only once the tag is
  // pushed: a failure there leaves a tag with no version on pub.dev.
  final frbTag = 'openmls_frb-$crateVersion';
  if (skipIntegrationCheck) {
    logWarn(
      '--skip-integration-check: NOT verifying that the integration tests '
      'passed on the binaries of $frbTag. publish.yml runs them before its '
      'upload, after the tag: a failure there leaves the tag with no version '
      'on pub.dev.',
    );
  } else {
    logStep(
      'Verifying the integration tests passed on the binaries of $frbTag...',
    );
    await verifyIntegrationPassed(
      tag: frbTag,
      head: await git(['rev-parse', releaseBaseRev(resuming: resuming)]),
    );
  }

  // ---- Validate (pub.dev dry-run) ------------------------------------------
  // Runs on the CLEAN, pre-bump tree. `dart pub publish --dry-run` exits non-zero
  // (65) on ANY warning, and dry-running the bumped-but-uncommitted tree would
  // itself raise a "checked-in files are modified in git" warning — a
  // self-inflicted failure. The dry-run only validates package structure (files
  // present, archive size, pubspec validity), which a version bump / CHANGELOG
  // edit cannot change, so validating before the bump has identical catching
  // power. Nothing is modified yet, so there is nothing to revert on failure.
  logStep('Validating the package (make publish-dry-run)...');
  await runInherit('make', [
    'publish-dry-run',
  ], failMessage: 'publish-dry-run reported errors');

  // ---- Prepare files -------------------------------------------------------
  if (resuming) {
    logStep('Commit to be tagged:');
    await runInherit('git', ['--no-pager', 'log', '-1', '--oneline', '--stat']);
  } else {
    logStep('Bumping pubspec.yaml version: $current -> $version');
    _bumpPubspecVersion(packageDir, version);

    logStep(
      'Finalizing CHANGELOG: [Unreleased] -> [$version] - $releaseDate...',
    );
    _finalizeChangelogFile(packageDir, version, releaseDate);

    // The module the native build released for this crate version, checked
    // against the release's checksums file and its build attestation, and
    // recorded in web_module.json; unchanged files when it is already there.
    // The dry run above saw the module committed before this release, which
    // is why publish.yml checks the tagged module against the release again.
    logStep('Installing the released WASM module (make fetch-web)...');
    try {
      await runInherit('make', [
        'fetch-web',
      ], failMessage: 'make fetch-web failed');
    } catch (_) {
      await _revertReleaseFiles(packageDir, releaseFiles);
      rethrow;
    }
    // The dry run above ran before the module was installed, so on the first
    // release that installs one it had no module to look for. A .pubignore
    // rule that left it out would publish a package whose web build cannot
    // load, and only publish.yml would see it, after the tag.
    await _checkArchiveHoldsModule(packageDir, releaseFiles, webModuleFiles);

    logStep('Changes to be committed:');
    await runInherit('git', ['--no-pager', 'diff', '--stat', ...releaseFiles]);
    // `git diff` leaves out files git does not track yet: the module's, on the
    // first release that installs one.
    await runInherit('git', ['status', '--short', '--', ...webModuleFiles]);
  }

  // ---- pub.dev size limits -------------------------------------------------
  // pub.dev refuses a README, CHANGELOG, LICENSE or example over 256 KiB at
  // UPLOAD, and the dry-run above never measures them: the first sign would be
  // publish.yml failing after the tag, with the version spent. `make
  // publish-dry-run` ran the same check on the pre-bump tree; this one measures
  // the files this release commits, the finalized CHANGELOG included.
  logStep('Checking the file sizes pub.dev refuses at upload...');
  final sizes = collectPubLimitChecks(packageDir);
  for (final c in sizes.where((c) => c.status == PubLimitStatus.near)) {
    logWarn(
      '$c — past the ${pubContentWarnAt ~/ 1024} KiB warning line. '
      '${pubLimitAdvice(c)}',
    );
  }
  final overLimit = sizes.where((c) => c.status == PubLimitStatus.over);
  if (overLimit.isNotEmpty) {
    if (!resuming) await _revertReleaseFiles(packageDir, releaseFiles);
    throw Exception(
      'pub.dev would refuse this upload: ${overLimit.join('; ')}. '
      '${pubLimitAdvice(overLimit.first)}'
      "${resuming ? '' : " Reverted the release's files."}",
    );
  }

  // ---- Confirm -------------------------------------------------------------
  if (resuming && tagCreated && !push) {
    logSuccess('Nothing left to do: the commit and tag $tag already exist.');
    logInfo('When ready: git push origin main && git push origin $tag');
    return;
  }

  final steps = [
    if (!resuming) 'commit',
    if (!tagCreated) 'tag $tag',
    if (push) 'PUSH',
  ].join(' + ');
  final action = push
      ? '$steps (this triggers the pub.dev publish)'
      : '$steps (no push)';
  if (!assumeYes && !confirm('Proceed to $action?')) {
    if (resuming) {
      logWarn(
        'Aborted. The release commit${tagCreated ? " and tag $tag are" : " is"} '
        'left in place — re-run the same command to continue from here.',
      );
    } else {
      await _revertReleaseFiles(packageDir, releaseFiles);
      logWarn("Aborted. Reverted the release's files.");
    }
    return;
  }

  // ---- Commit + tag (signed; may prompt for your passphrase) ---------------
  // Every step past this point goes through `runInheritRetry`: a mistyped
  // passphrase is not re-prompted by the signing tool, and aborting here would
  // strand the release mid-sequence.
  if (!resuming) {
    // What is committed is what `make fetch-web` installed, nothing since.
    await runInherit('make', [
      'verify-web',
    ], failMessage: 'make verify-web failed');
    logStep('Committing (you may be prompted for your signing passphrase)...');
    await runInherit('git', ['add', ...releaseFiles]);
    await runInheritRetry(
      'git',
      ['commit', '-m', commitSubject],
      what: 'git commit',
      alreadyDone: () async =>
          await git(['log', '-1', '--pretty=%s']) == commitSubject,
      // A pre-commit hook may rewrite a staged file; re-stage so the retry
      // commits what the hook produced rather than failing the same way again.
      beforeRetry: () => runInherit('git', ['add', ...releaseFiles]),
      failMessage:
          'git commit failed (pre-commit checks or signing). The version bump '
          'is still staged — fix the issue and re-run `git commit`/`git tag` '
          'manually, or discard it with `git restore --staged --worktree '
          "${releaseFiles.join(' ')}` and re-run the release.",
    );
  }

  if (!tagCreated) {
    logStep('Creating signed tag $tag...');
    await runInheritRetry(
      'git',
      ['tag', '-s', tag, '-m', 'Release v$version'],
      what: 'git tag',
      alreadyDone: () async => (await git(['tag', '--list', tag])).isNotEmpty,
      failMessage:
          'git tag failed. The release commit exists but is not tagged. '
          'Re-run the same command to resume from here, or tag manually: '
          'git tag -s $tag -m "Release v$version"',
    );
  }

  // ---- Push ----------------------------------------------------------------
  if (!push) {
    logSuccess('Committed and tagged $tag locally (not pushed).');
    logInfo('When ready: git push origin main && git push origin $tag');
    return;
  }

  logStep('Pushing main and tag $tag...');
  await runInheritRetry(
    'git',
    ['push', 'origin', 'main'],
    what: 'git push origin main',
    failMessage:
        'git push origin main failed. The commit and tag $tag exist locally; '
        're-run the same command to resume from here.',
  );
  await runInheritRetry(
    'git',
    ['push', 'origin', tag],
    what: 'git push origin $tag',
    failMessage: 'git push tag failed. Push it manually: git push origin $tag',
  );

  logSuccess('Pushed. "Publish to pub.dev" will publish v$version.');
  logInfo('Watch it: gh run watch (or the Actions tab).');
}

/// Whether every change `git status --porcelain` reports is to one of [files],
/// untracked files included.
bool _onlyTheseChanged(String porcelainStatus, List<String> files) {
  final lines = porcelainStatus
      .split('\n')
      .where((line) => line.trim().isNotEmpty)
      .toList();
  return lines.isNotEmpty &&
      lines.every(
        (line) => line.length > 3 && files.contains(line.substring(3)),
      );
}

/// Throws, after reverting [releaseFiles], when the archive `dart pub publish`
/// would upload lacks one of [moduleFiles]. Its exit status says nothing here:
/// the modified tree is a warning of its own.
Future<void> _checkArchiveHoldsModule(
  Directory packageDir,
  List<String> releaseFiles,
  List<String> moduleFiles,
) async {
  logStep('Checking that the package would hold the module...');
  final dryRun = await Process.run(Platform.resolvedExecutable, [
    'pub',
    'publish',
    '--dry-run',
  ], workingDirectory: packageDir.path);
  final listing = '${dryRun.stdout}${dryRun.stderr}';
  final missing = [
    for (final path in moduleFiles)
      if (!listing.contains(path.split('/').last)) path,
  ];
  if (missing.isEmpty) return;
  await _revertReleaseFiles(packageDir, releaseFiles);
  throw Exception(
    'The package would not hold ${missing.join(', ')}: a .pubignore or '
    ".gitignore rule leaves it out. Reverted the release's files.",
  );
}

/// Puts [files] back as HEAD has them, and deletes those HEAD does not
/// track: on the first release that installs the web module, its files are
/// new.
Future<void> _revertReleaseFiles(
  Directory packageDir,
  List<String> files,
) async {
  final tracked = (await git([
    'ls-files',
    '--',
    ...files,
  ])).split('\n').where((line) => line.isNotEmpty).toSet();
  if (tracked.isNotEmpty) await git(['checkout', '--', ...tracked]);
  for (final path in files.where((f) => !tracked.contains(f))) {
    final file = File('${packageDir.path}/$path');
    if (file.existsSync()) file.deleteSync();
  }
}

/// Rewrites the top-level `version:` in pubspec.yaml to [version].
void _bumpPubspecVersion(Directory packageDir, String version) {
  final file = File('${packageDir.path}/pubspec.yaml');
  final content = file.readAsStringSync();
  final pattern = RegExp(r'^(version:\s*).+$', multiLine: true);
  if (!pattern.hasMatch(content)) {
    throw Exception('Could not find a top-level `version:` in pubspec.yaml.');
  }
  file.writeAsStringSync(
    content.replaceFirstMapped(pattern, (m) => '${m.group(1)}$version'),
  );
}

/// Finalizes CHANGELOG.md on disk for [version] released on [date].
void _finalizeChangelogFile(Directory packageDir, String version, String date) {
  final file = File('${packageDir.path}/CHANGELOG.md');
  file.writeAsStringSync(
    finalizeChangelog(file.readAsStringSync(), version: version, date: date),
  );
}

/// Returns [content] with the CHANGELOG finalized for releasing [version] on
/// [date] (YYYY-MM-DD). Pure; exposed for testing.
///
/// Three edits:
///  1. Renames the `## [Unreleased]` heading to `## [version] - date` in place
///     (in-progress content becomes the released section). No empty
///     `## [Unreleased]` is left behind — the next unreleased change recreates it
///     (`stampFrbHighlight` / the native-update PR both create it when absent).
///  2. Rewrites the bottom `[Unreleased]:` compare link to span
///     `v<version>...HEAD`.
///  3. Inserts a `[version]:` compare link spanning `v<previous>...v<version>`.
///
/// The previous version and the repo base URL are read from the existing
/// `[Unreleased]:` link — the single source of truth for the compare range — so
/// the function needs no repo slug. That footer `[Unreleased]:` link is
/// intentionally retained even though no `## [Unreleased]` heading references it
/// between releases: it is load-bearing (this function and the section-creating
/// scripts read it), so do NOT delete it as "stale". Throws if the CHANGELOG
/// lacks a `## [Unreleased]` heading or an `[Unreleased]:` compare link, holds
/// more than one such link or one above a release's heading, or already has a
/// `## [version]` section.
String finalizeChangelog(
  String content, {
  required String version,
  required String date,
}) {
  if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version)) {
    throw Exception('Version must be plain X.Y.Z (got "$version").');
  }
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) {
    throw Exception('Date must be YYYY-MM-DD (got "$date").');
  }

  final lines = content.split('\n');

  // Guard: already finalized for this version?
  if (lines.any((l) => l.startsWith('## [$version]'))) {
    throw Exception('CHANGELOG already has a "## [$version]" section.');
  }

  // 1. Locate the `## [Unreleased]` heading.
  final unreleasedIdx = lines.indexWhere(
    (l) => l.startsWith('## [Unreleased]'),
  );
  if (unreleasedIdx == -1) {
    throw Exception('No "## [Unreleased]" heading found in CHANGELOG.');
  }

  // 2. Locate + parse the `[Unreleased]:` compare link (base URL + previous
  //    version). Its left side is, by construction, the last released version.
  //    It has to be the footer's: one line, below every release heading. The
  //    first match from the top used to be taken, so an entry quoting the link
  //    at the start of a line would have been rewritten instead, the new
  //    compare link inserted into that entry and the footer left stale.
  final linkPattern = RegExp(
    r'^\[Unreleased\]:\s*(\S+?)/compare/v(\d+\.\d+\.\d+)\.\.\.HEAD\s*$',
  );
  final linkIdxs = [
    for (var i = 0; i < lines.length; i++)
      if (linkPattern.hasMatch(lines[i])) i,
  ];
  if (linkIdxs.isEmpty) {
    throw Exception(
      'No "[Unreleased]: <base>/compare/vX.Y.Z...HEAD" link found at the '
      'bottom of the CHANGELOG.',
    );
  }
  if (linkIdxs.length > 1) {
    throw Exception(
      'The CHANGELOG has ${linkIdxs.length} "[Unreleased]: <base>/compare/'
      'vX.Y.Z...HEAD" lines (${linkIdxs.map((i) => 'line ${i + 1}').join(', ')}); '
      'only the footer may — indent or reword the others.',
    );
  }
  final linkIdx = linkIdxs.single;
  final lastHeading = lines.lastIndexWhere((l) => l.startsWith('## ['));
  if (linkIdx < lastHeading) {
    throw Exception(
      'The "[Unreleased]:" link on line ${linkIdx + 1} sits above the '
      '"${lines[lastHeading]}" heading, not in the footer below every release.',
    );
  }
  final link = linkPattern.firstMatch(lines[linkIdx])!;
  final base = link.group(1);
  final previous = link.group(2);

  // Rewrite the compare links first (they sit below the heading, so editing
  // them by value is unaffected by the heading edit that follows).
  lines[linkIdx] = '[Unreleased]: $base/compare/v$version...HEAD';
  lines.insert(linkIdx + 1, '[$version]: $base/compare/v$previous...v$version');

  // Rename the `## [Unreleased]` heading to the finalized `## [version] - date`
  // heading in place. No fresh empty [Unreleased] is emitted — the next
  // unreleased change recreates it (the footer `[Unreleased]:` link stays).
  lines[unreleasedIdx] = '## [$version] - $date';

  return lines.join('\n');
}

/// Whether the stage-1 native release for the crate version exists.
enum _FrbReleaseStatus { exists, missing, inconclusive }

/// Outcome of a native-release existence check.
class _FrbCheck {
  _FrbCheck(this.status, [this.detail = '']);
  final _FrbReleaseStatus status;
  final String detail;
}

/// Checks whether the GitHub Release `openmls_frb-<crateVersion>` exists,
/// using the `gh` CLI (which auto-resolves the repo from the git remote).
///
/// Distinguishes a definite "missing" (gh reports "release not found") from an
/// "inconclusive" result (gh absent, not authenticated, or a network/API
/// error) so the caller can fail closed on both while giving a useful message.
Future<_FrbCheck> _checkFrbRelease(String crateVersion) async {
  final tag = 'openmls_frb-$crateVersion';

  if (!await commandExists('gh')) {
    return _FrbCheck(
      _FrbReleaseStatus.inconclusive,
      'the `gh` CLI is not installed',
    );
  }

  final result = await Process.run('gh', [
    'release',
    'view',
    tag,
    '--json',
    'tagName',
  ]);
  if (result.exitCode == 0) {
    return _FrbCheck(_FrbReleaseStatus.exists);
  }

  final stderr = (result.stderr as String).trim();
  if (stderr.toLowerCase().contains('release not found')) {
    return _FrbCheck(_FrbReleaseStatus.missing);
  }
  return _FrbCheck(
    _FrbReleaseStatus.inconclusive,
    stderr.isEmpty ? 'gh release view exited ${result.exitCode}' : stderr,
  );
}

/// Reads one file out of the repository at [ref], via the GitHub API.
///
/// Deliberately not `git show <ref>:<path>`: the tag need not exist locally,
/// and fetching tags to make it exist is the thing that already aborted a
/// release once when one of them had diverged.
Future<String?> _fileAtRef(String ref, String path) async {
  final result = await Process.run('gh', [
    'api',
    '-H',
    'Accept: application/vnd.github.raw',
    'repos/{owner}/{repo}/contents/$path?ref=$ref',
  ]);
  return result.exitCode == 0 ? result.stdout as String : null;
}

/// Refuses a stage-2 release whose stage-1 binary was built from a different
/// tree, rather than merely from a release carrying the same version string.
///
/// The existence check above is keyed on the crate version alone, so a release
/// left over from an earlier cut satisfies it — and the crate version does not
/// move until stage 1 runs. Running `make release` on its own therefore passes
/// that check and publishes bindings against whatever binary the last stage 1
/// happened to leave behind.
///
/// Neither runtime net catches the result. `rustContentHash` hashes only the
/// names of the bridged functions, which neither an FRB upgrade nor a change
/// of argument, return or error types need move, and the codegen assert
/// compares the bindings against the flutter_rust_bridge *runtime package*,
/// never against the native library. The failure is then a wire mismatch
/// inside a consumer's app.
///
/// So the binary's sources are compared as a whole — every entry of `rust/`
/// except [frbTreeExcluded], and `lib/src/rust/` — with [describeFrbTreeDrift],
/// and the codegen version and upstream pin are also compared by value, with
/// [describeFrbReleaseDrift], which names them precisely. Any commit touching
/// those sources after stage 1 therefore needs a new crate.
///
/// Fails closed, including when the comparison cannot be made;
/// `--skip-frb-check` is the escape hatch.
Future<void> _verifyFrbReleaseIsCurrent(String crateVersion) async {
  final tag = 'openmls_frb-$crateVersion';
  logStep('Verifying $tag was built from this tree...');

  final theirBindings = await _fileAtRef(
    tag,
    'lib/src/rust/frb_generated.dart',
  );
  final theirCargo = await _fileAtRef(tag, 'rust/Cargo.toml');
  final theirTree = await remoteFrbTree(tag);
  if (theirBindings == null || theirCargo == null || theirTree == null) {
    throw Exception(
      'Could not read rust/ and lib/src/rust/ at $tag, so it cannot be '
      'confirmed that the native binary matches this tree. Re-run when the API '
      'is reachable, or pass --skip-frb-check if you have verified the binary '
      'by hand.',
    );
  }

  final packageDir = getPackageDir().path;
  final drift = [
    ...describeFrbReleaseDrift(
      tag: tag,
      ourBindings: File(
        '$packageDir/lib/src/rust/frb_generated.dart',
      ).readAsStringSync(),
      theirBindings: theirBindings,
      ourCargo: File('$packageDir/rust/Cargo.toml').readAsStringSync(),
      theirCargo: theirCargo,
    ),
    // HEAD, not the working tree: the tree is clean by now, and HEAD is what
    // the release commit is made on.
    ...describeFrbTreeDrift(
      tag: tag,
      ours: await localFrbTree('HEAD'),
      theirs: theirTree,
    ),
  ];

  if (drift.isNotEmpty) {
    throw Exception(
      'The native release $tag exists but was NOT built from this tree:\n'
      '  - ${drift.join('\n  - ')}\n'
      'Publishing now would ship these bindings against that binary. Cut a new '
      'native crate first:\n'
      '  make release-frb ARGS="--version <higher than $crateVersion>"\n'
      'and let its build finish. Pass --skip-frb-check only if you have '
      'verified the binary by hand.',
    );
  }
  logInfo('$tag matches this tree.');
}

/// Names every way the tree behind [tag] differs from the working tree in a
/// respect the native binary depends on. Empty means the binary is current.
///
/// Takes strings rather than paths so the rule is testable without a fixture
/// tree or a network, the way `frb_pins.dart` splits every reader from the
/// disk. Two inputs are compared by value, so that a mismatch in either is
/// named precisely: the codegen version, which fixes the argument marshalling
/// on both sides of the FFI, and the upstream pin, which is the source the
/// binary was built from. [describeFrbTreeDrift] compares the binary's sources
/// as a whole; outside them the two trees are free to differ, because stage 2
/// legitimately adds commits on top of the stage-1 tag.
List<String> describeFrbReleaseDrift({
  required String tag,
  required String ourBindings,
  required String theirBindings,
  required String ourCargo,
  required String theirCargo,
}) {
  final drift = <String>[];

  final ourCodegen = frbVersionFromGeneratedBindings(ourBindings);
  final theirCodegen = frbVersionFromGeneratedBindings(theirBindings);
  if (ourCodegen != theirCodegen) {
    drift.add(
      'flutter_rust_bridge codegen: this tree generates $ourCodegen, '
      '$tag was generated by $theirCodegen',
    );
  }

  // This tree's pin must be readable: a tree that cannot name its upstream
  // is not one to publish from. The one at [tag] may predate a change of
  // upstream source, and is then drift in its own right rather than a crash.
  final ourUpstream = upstreamSource.pinFrom(ourCargo);
  String? theirUpstream;
  try {
    theirUpstream = upstreamSource.pinFrom(theirCargo);
  } on FormatException catch (e) {
    drift.add(
      '${upstreamSource.primary}: this tree pins $ourUpstream, and the pin at '
      '$tag cannot be read as one: ${e.message}',
    );
  }
  if (theirUpstream != null && ourUpstream != theirUpstream) {
    drift.add(
      '${upstreamSource.primary}: this tree pins $ourUpstream, '
      '$tag was built against $theirUpstream',
    );
  }

  return drift;
}

/// The paths under `rust/` that put nothing into the native binary, left out
/// of [describeFrbTreeDrift]: the fuzz crate is a package of its own, and
/// `deny.toml` is dependency policy.
const frbTreeExcluded = {'rust/fuzz', 'rust/deny.toml'};

/// Names every source of the native binary whose content differs between the
/// tree behind [tag] ([theirs]) and the tree being released ([ours]). Empty
/// means the stage-1 binary was built from exactly these sources.
///
/// Both maps hold git objects as `<type> <sha>`, keyed by path: every entry of
/// `rust/`, and the `lib/src/rust` tree, as [localFrbTree] and [remoteFrbTree]
/// read them. A git object's sha is a hash of its content, so equal entries
/// mean equal files, and a changed one names its directory without a single
/// file being read. This is the case [describeFrbReleaseDrift] cannot see: a
/// commit to `rust/src` between the two stages moves neither the codegen
/// version nor the upstream pin. Paths in [excluded] are skipped.
List<String> describeFrbTreeDrift({
  required String tag,
  required Map<String, String> ours,
  required Map<String, String> theirs,
  Set<String> excluded = frbTreeExcluded,
}) {
  final paths = {...ours.keys, ...theirs.keys}.difference(excluded).toList()
    ..sort();
  return [
    for (final path in paths)
      if (!theirs.containsKey(path))
        '$path: added since $tag'
      else if (!ours.containsKey(path))
        '$path: removed since $tag'
      else if (ours[path] != theirs[path])
        '$path: changed since $tag',
  ];
}

/// Parses `git ls-tree` output into path → `<type> <sha>`. Pure; exposed for
/// testing.
Map<String, String> parseLsTree(String output) {
  final entries = <String, String>{};
  for (final line in output.split('\n')) {
    // `<mode> SP <type> SP <sha> TAB <path>`
    final tab = line.indexOf('\t');
    if (tab == -1) continue;
    final fields = line.substring(0, tab).split(' ');
    if (fields.length != 3) continue;
    entries[line.substring(tab + 1)] = '${fields[1]} ${fields[2]}';
  }
  return entries;
}

/// Parses a GitHub contents-API directory listing into path → `<type> <sha>`,
/// spelling the API's `dir` and `file` as git's `tree` and `blob` so that it
/// compares with [parseLsTree]. Null when [json] is not such a listing, so the
/// caller can fail closed. Pure; exposed for testing.
Map<String, String>? parseContentsListing(String json) {
  const gitTypes = {
    'dir': 'tree',
    'file': 'blob',
    'symlink': 'blob',
    'submodule': 'commit',
  };
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    return null;
  }
  if (decoded is! List) return null;
  final entries = <String, String>{};
  for (final item in decoded) {
    if (item is! Map) return null;
    final path = item['path'];
    final type = gitTypes[item['type']];
    final sha = item['sha'];
    if (path is! String || type == null || sha is! String) return null;
    entries[path] = '$type $sha';
  }
  return entries;
}

/// The sources of the native binary at [ref] in this repository — every entry
/// of `rust/` and the `lib/src/rust` tree — as [describeFrbTreeDrift] takes
/// them. Throws when either is missing, so that the check fails closed.
Future<Map<String, String>> localFrbTree(String ref) async {
  final rust = parseLsTree(await git(['ls-tree', ref, 'rust/']));
  final bindings = parseLsTree(await git(['ls-tree', ref, 'lib/src/rust']));
  if (rust.isEmpty || !bindings.containsKey('lib/src/rust')) {
    throw Exception(
      'rust/ or lib/src/rust is missing at $ref, so the native sources cannot '
      'be compared. Pass --skip-frb-check only if you have verified the binary '
      'by hand.',
    );
  }
  return {...rust, 'lib/src/rust': bindings['lib/src/rust']!};
}

/// The same entries as [localFrbTree], read at [ref] on GitHub, for the reason
/// [_fileAtRef] gives. Null when either listing cannot be read or lacks them.
Future<Map<String, String>?> remoteFrbTree(String ref) async {
  Future<Map<String, String>?> listing(String dir) async {
    final result = await Process.run('gh', [
      'api',
      'repos/{owner}/{repo}/contents/$dir?ref=$ref',
    ]);
    return result.exitCode == 0
        ? parseContentsListing(result.stdout as String)
        : null;
  }

  final rust = await listing('rust');
  final bindings = (await listing('lib/src'))?['lib/src/rust'];
  if (rust == null || rust.isEmpty || bindings == null) return null;
  return {...rust, 'lib/src/rust': bindings};
}

/// Today's date as `YYYY-MM-DD` (local time).
String _today() {
  final now = DateTime.now();
  String pad(int v, [int width = 2]) => v.toString().padLeft(width, '0');
  return '${pad(now.year, 4)}-${pad(now.month)}-${pad(now.day)}';
}
