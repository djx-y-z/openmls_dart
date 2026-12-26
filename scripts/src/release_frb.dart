// Release a new `openmls_frb` native crate version.
//
// This is the first of the two release stages (see CLAUDE.md):
//   1. openmls_frb native crate — THIS script: bump rust/Cargo.toml, stamp
//      the CHANGELOG Highlights line, commit, tag `openmls_frb-<version>`,
//      and push. The tag triggers `build-openmls.yml`, which builds and
//      publishes the native binaries.
//   2. Dart package — later, `make release` / the release-package skill: bump
//      pubspec, finalize CHANGELOG, tag `vX.Y.Z` → publish.yml (the native
//      binary from stage 1 already exists for the build hook to download).
//
// The commit and the tag are signed via your git config. Because the git
// subprocesses inherit this terminal (stdio), you enter your signing passphrase
// interactively mid-run — no separate manual commit/tag step is needed.
library;

import 'dart:io';

import 'common.dart';
import 'release_common.dart';
import 'third_party_notices.dart';
import 'update_changelog.dart';
import 'upstream_source.dart';

/// Cut a `openmls_frb` release for crate [version] (plain `X.Y.Z`).
///
/// Bumps `rust/Cargo.toml`, stamps the CHANGELOG `[Unreleased]` Highlights line,
/// creates a signed commit + signed tag `openmls_frb-<version>`, and (unless
/// [push] is false) pushes `main` and the tag. Prompts for confirmation before
/// committing unless [assumeYes].
Future<void> releaseFrb({
  required String version,
  bool push = true,
  bool assumeYes = false,
}) async {
  if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version)) {
    throw Exception('Version must be plain X.Y.Z (got "$version").');
  }

  final packageDir = getPackageDir();
  final tag = 'openmls_frb-$version';
  const releaseFiles = ['rust/Cargo.toml', 'rust/Cargo.lock', 'CHANGELOG.md'];

  // ---- Preconditions -------------------------------------------------------
  await ensureGitRepo();

  final branch = await git(['rev-parse', '--abbrev-ref', 'HEAD']);
  if (branch != 'main') {
    throw Exception(
      'Not on main (on "$branch"). frb releases are cut from '
      'main; check it out and pull first.',
    );
  }

  final status = await gitStatus();
  final treeClean = status.isEmpty;
  if (!treeClean) {
    // Interrupting a run (Ctrl-C) between the bump and the commit leaves
    // exactly this release's own files modified — and kills the script before
    // it can say what to do about it, so say it here instead.
    final hint = onlyTheseFilesDirty(status, releaseFiles)
        ? "Only this release's own files are modified, so an earlier run was "
              'probably interrupted before its commit. Discard it with: '
              "git restore --staged --worktree ${releaseFiles.join(' ')}"
        : onlyTheseFilesDirty(status, const [
            'wasm/openmls_frb.js',
            'wasm/openmls_frb_bg.wasm',
          ], untracked: true)
        ? 'Only the web module in wasm/ is modified: a local build (make '
              'build-web), which is never committed. Put the committed one '
              'back with: make restore-web'
        : 'Commit or stash changes first.';
    throw Exception('Working tree is not clean. $hint');
  }

  // Every archive built from this tag embeds THIRD_PARTY_NOTICES.txt, and a
  // pushed release tag cannot be taken back. Checked here rather than trusting
  // the last CI run, which may predate a local dependency change.
  logStep('Verifying third-party notices match the dependency graph...');
  assertNoticesCurrent();

  // ---- Resume an interrupted previous run ----------------------------------
  // A run that died between its commit and its tag — a Ctrl-C, a closed
  // terminal — already bumped, committed, and left nothing to tag with.
  // Recognise that exact state and continue from where it stopped, instead of
  // tripping the "must be greater" check below and leaving a manual
  // tag-and-push (or a commit to revert) as the only ways forward.
  final current = getCrateVersion();
  final commitSubject = 'chore(openmls_frb): release v$version';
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
      'crate version $current.',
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
      'Tag $tag already exists on origin — openmls_frb v$version is already '
      'released. Release a higher version.',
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

  // ---- Prepare files -------------------------------------------------------
  if (resuming) {
    logStep('Commit to be tagged:');
    await runInherit('git', ['--no-pager', 'log', '-1', '--oneline', '--stat']);
  } else {
    logStep('Bumping rust/Cargo.toml crate version: $current -> $version');
    _bumpCargoVersion(packageDir, version);

    // Keep rust/Cargo.lock's own crate stanza in sync. The pre-commit hook runs
    // `cargo check`, which rewrites this line whether we do or not — doing it
    // here first means the lock change is previewed, staged, and committed
    // instead of being silently left as a dirty, unstaged edit that blocks the
    // stage-2 clean-tree preflight.
    logStep('Syncing rust/Cargo.lock crate version...');
    _bumpCargoLockVersion(packageDir, getCrateName(), version);

    logStep('Stamping ${getCrateName()} highlight into CHANGELOG...');
    _stampFrbHighlight(packageDir, version);

    logStep('Changes to be committed:');
    await runInherit('git', ['--no-pager', 'diff', '--stat', ...releaseFiles]);

    await _listMovedCrates(packageDir, '${getCrateName()}-$current');
  }
  if (!tagCreated) await _compareRustWithTests();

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
      ? '$steps (this triggers the native build)'
      : '$steps (no push)';
  if (!assumeYes && !confirm('Proceed to $action?')) {
    if (resuming) {
      logWarn(
        'Aborted. The release commit${tagCreated ? " and tag $tag are" : " is"} '
        'left in place — re-run the same command to continue from here.',
      );
    } else {
      await git(['checkout', '--', ...releaseFiles]);
      logWarn(
        'Aborted. Reverted rust/Cargo.toml, rust/Cargo.lock and '
        'CHANGELOG.md.',
      );
    }
    return;
  }

  // ---- Commit + tag (signed; may prompt for your passphrase) ---------------
  // Every step past this point goes through `runInheritRetry`: a mistyped
  // passphrase is not re-prompted by the signing tool, and aborting here would
  // strand the release mid-sequence.
  if (!resuming) {
    logStep('Committing (you may be prompted for your signing passphrase)...');
    await runInherit('git', ['add', ...releaseFiles]);
    await runInheritRetry(
      'git',
      ['commit', '-m', commitSubject],
      what: 'git commit',
      alreadyDone: () async =>
          await git(['log', '-1', '--pretty=%s']) == commitSubject,
      // The pre-commit hook's `cargo check` rewrites rust/Cargo.lock; re-stage
      // so the retry commits what the hook produced rather than failing the
      // same way again.
      beforeRetry: () => runInherit('git', ['add', ...releaseFiles]),
      failMessage:
          'git commit failed (pre-commit checks or signing). The version bump '
          'is still staged — fix the issue and re-run `git commit`/`git tag` '
          'manually, or discard it with `git restore --staged --worktree '
          'rust/Cargo.toml rust/Cargo.lock CHANGELOG.md` and re-run the '
          'release.',
    );
  }

  if (!tagCreated) {
    logStep('Creating signed tag $tag...');
    await runInheritRetry(
      'git',
      ['tag', '-s', tag, '-m', 'openmls_frb v$version'],
      what: 'git tag',
      alreadyDone: () async => (await git(['tag', '--list', tag])).isNotEmpty,
      failMessage:
          'git tag failed. The release commit exists but is not tagged. '
          'Re-run the same command to resume from here, or tag manually: '
          'git tag -s $tag -m "openmls_frb v$version"',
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

  logSuccess(
    'Pushed. "Build openmls FRB Libraries" will build and publish '
    'openmls_frb-$version.',
  );
  logInfo('Watch it: gh run watch (or the Actions tab).');
  logInfo(
    'After the native build succeeds, cut the Dart package release '
    '(make release / release-package skill → tag vX.Y.Z).',
  );
}

/// Prints the crates that moved since the release tagged [lastTag] and that a
/// CHANGELOG entry may be owed for, and which of them `[Unreleased]` names.
///
/// Only a reminder, before the question that ends it: whether a move matters to
/// a user of the package is not something this can tell.
Future<void> _listMovedCrates(Directory packageDir, String lastTag) async {
  const path = 'rust/Cargo.lock';
  Future<ProcessResult> show() =>
      Process.run('git', ['show', '$lastTag:$path']);
  var before = await show();
  if (before.exitCode != 0) {
    // This one tag, by name: see the note at the fetch of origin/main.
    await Process.run('git', [
      'fetch',
      '--quiet',
      '--no-tags',
      'origin',
      'tag',
      lastTag,
    ]);
    before = await show();
  }
  if (before.exitCode != 0) {
    logInfo('No $lastTag to compare $path with, so no list of moved crates.');
    return;
  }
  final moves = releaseMovesFrom(
    before.stdout as String,
    File('${packageDir.path}/$path').readAsStringSync(),
    crateName: getCrateName(),
    upstream: {...upstreamSource.crates},
  );
  if (moves.total == 0) return;
  if (moves.notable.isEmpty) {
    logStep(
      'Crates that moved since $lastTag: ${moves.total}, none of them a '
      'direct dependency or C code.',
    );
    return;
  }
  logStep(
    'Of the ${moves.total} crates that moved since $lastTag, the direct '
    'dependencies and the ones that bring C code:',
  );
  final unreleased = unreleasedSection(
    File('${packageDir.path}/CHANGELOG.md').readAsStringSync(),
  );
  for (final (:name, :change) in moves.notable) {
    final named = changelogNames(unreleased, name);
    print('    $name $change${named ? '' : '   <- not in [Unreleased]'}');
  }
  logInfo('Is everything a user of the package should know in the CHANGELOG?');
}

/// The `## [Unreleased]` section of [changelog], without its heading; empty
/// when there is none. Exposed for testing.
String unreleasedSection(String changelog) {
  final lines = changelog.split('\n');
  final start = lines.indexWhere((l) => l.startsWith('## [Unreleased]'));
  if (start == -1) return '';
  final end = lines.indexWhere((l) => l.startsWith('## ['), start + 1);
  return lines.sublist(start + 1, end == -1 ? lines.length : end).join('\n');
}

/// Whether [section] names the crate [name], or the C library a `-src` or
/// `-sys` crate is called after: an entry says "OpenSSL 4.1", not
/// "openssl-src". Exposed for testing.
bool changelogNames(String section, String name) {
  final library = name.replaceFirst(RegExp(r'-(src|sys)$'), '');
  return RegExp(
    '(?<![a-z0-9_-])${RegExp.escape(library)}(?![a-z0-9_])',
    caseSensitive: false,
  ).hasMatch(section);
}

/// Warns when no green run of `Tests` on `main` has seen the Rust the native
/// build is about to install. Never stops the release: either date can be out
/// of reach, and the answer is a person's.
Future<void> _compareRustWithTests() async {
  final (released, tested) = await (
    _stableRustReleased(),
    _lastGreenTests(),
  ).wait;
  if (released == null || tested == null) {
    logInfo(
      'Could not compare the newest Rust with the last green Tests run on '
      'main (${released == null ? 'static.rust-lang.org' : 'gh'} gave no date).',
    );
    return;
  }
  final warning = untestedRustWarning(released: released, tested: tested);
  if (warning != null) logWarn(warning);
}

/// What to say when Rust's stable channel moved at [released] and the last
/// green run of `Tests` on `main` started at [tested], before it; null when
/// the tests are younger. Exposed for testing.
///
/// CI and the native build both install whatever `stable` is that day. So a
/// release cut on the day a Rust comes out can be the first to compile this
/// code with it, and a build that fails there has spent its crate version.
String? untestedRustWarning({
  required DateTime released,
  required DateTime tested,
}) {
  if (tested.isAfter(released)) return null;
  String minute(DateTime t) => '${t.toUtc()}'.substring(0, 16);
  return "Rust's stable channel moved on ${minute(released)} UTC, and the last "
      'green Tests run on main started before that (${minute(tested)} UTC). '
      'The native build installs the newest stable, so it would be the first '
      'to compile this code with it. Run the tests with it first: '
      'gh workflow run test.yml --ref main';
}

/// When Rust's stable channel last moved, or null when that cannot be read.
Future<DateTime?> _stableRustReleased() async {
  const limit = Duration(seconds: 10);
  final client = HttpClient()..connectionTimeout = limit;
  try {
    final request = await client.headUrl(
      Uri.https('static.rust-lang.org', '/dist/channel-rust-stable-date.txt'),
    );
    final response = await request.close().timeout(limit);
    final modified = response.headers.value(HttpHeaders.lastModifiedHeader);
    return response.statusCode == HttpStatus.ok && modified != null
        ? HttpDate.parse(modified)
        : null;
  } on Exception {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// When the last green run of `Tests` on `main` was made, or null when `gh`
/// cannot say. The latest of several, since GitHub does not always list the
/// newest first, and none of a pull request: a fork's branch can be called
/// `main` too.
Future<DateTime?> _lastGreenTests() async {
  if (!await commandExists('gh')) return null;
  final result = await Process.run('gh', [
    'run',
    'list',
    '--workflow',
    'test.yml',
    '--branch',
    'main',
    '--status',
    'success',
    '--limit',
    '20',
    '--json',
    'createdAt,event',
    '--jq',
    '[.[] | select(.event != "pull_request") | .createdAt] | max // empty',
  ]);
  return result.exitCode == 0
      ? DateTime.tryParse((result.stdout as String).trim())
      : null;
}

/// Rewrites the `[package]` version in rust/Cargo.toml to [version].
void _bumpCargoVersion(Directory packageDir, String version) {
  final file = File('${packageDir.path}/rust/Cargo.toml');
  final content = file.readAsStringSync();
  final pattern = RegExp(
    r'^(version\s*=\s*")(\d+\.\d+\.\d+)(")',
    multiLine: true,
  );
  if (!pattern.hasMatch(content)) {
    throw Exception(
      'Could not find a plain X.Y.Z [package] version in '
      'rust/Cargo.toml.',
    );
  }
  file.writeAsStringSync(
    content.replaceFirstMapped(
      pattern,
      (m) => '${m.group(1)}$version${m.group(3)}',
    ),
  );
}

/// Rewrites the `[[package]]` version stanza named [crateName] in
/// rust/Cargo.lock to [version] (reads and writes rust/Cargo.lock). No-op if the
/// lock does not exist.
void _bumpCargoLockVersion(
  Directory packageDir,
  String crateName,
  String version,
) {
  final file = File('${packageDir.path}/rust/Cargo.lock');
  if (!file.existsSync()) return;
  file.writeAsStringSync(
    bumpCargoLockVersion(file.readAsStringSync(), crateName, version),
  );
}

/// Pure form of [_bumpCargoLockVersion]: returns [content] (a Cargo.lock) with
/// the `version` of the `[[package]]` stanza named [crateName] set to [version].
/// Cargo rewrites this line whenever a workspace member's own version changes,
/// so the release stages the lock alongside Cargo.toml. Exposed for testing.
String bumpCargoLockVersion(String content, String crateName, String version) {
  final pattern = RegExp(
    '(name\\s*=\\s*"${RegExp.escape(crateName)}"\\r?\\nversion\\s*=\\s*")'
    r'(\d+\.\d+\.\d+)'
    '(")',
  );
  if (!pattern.hasMatch(content)) {
    throw Exception(
      'Could not find the [[package]] stanza for "$crateName" in '
      'rust/Cargo.lock.',
    );
  }
  return content.replaceFirstMapped(
    pattern,
    (m) => '${m.group(1)}$version${m.group(3)}',
  );
}

/// Inserts or updates the `**openmls_frb vX.Y.Z**` Highlights line inside the
/// CHANGELOG `[Unreleased]` section (reads and writes CHANGELOG.md).
void _stampFrbHighlight(Directory packageDir, String version) {
  final file = File('${packageDir.path}/CHANGELOG.md');
  file.writeAsStringSync(stampFrbHighlight(file.readAsStringSync(), version));
}

/// Pure form of [_stampFrbHighlight]: returns [content] with the
/// `**openmls_frb vX.Y.Z**` Highlights line inserted or updated inside the
/// `[Unreleased]` section. Exposed for testing.
String stampFrbHighlight(String content, String version) {
  final lines = content.split('\n');
  final frbLine = '- **openmls_frb v$version** — Rust FFI bindings';
  final frbPattern = RegExp(r'^\s*-\s*\*\*openmls_frb v');

  int firstVersionHeading() {
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].startsWith('## [') && !lines[i].contains('Unreleased')) {
        return i;
      }
    }
    return lines.length;
  }

  var start = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].startsWith('## [Unreleased]')) {
      start = i;
      break;
    }
  }

  if (start == -1) {
    // No [Unreleased] section yet — create a minimal one.
    lines.insertAll(firstVersionHeading(), [
      '## [Unreleased]',
      '',
      '### For Users',
      '',
      '#### ✨ Highlights',
      '',
      frbLine,
      '',
      '',
    ]);
    return lines.join('\n');
  }

  var end = lines.length;
  for (var i = start + 1; i < lines.length; i++) {
    if (lines[i].startsWith('## [')) {
      end = i;
      break;
    }
  }

  // Replace an existing frb highlight in the section.
  for (var i = start + 1; i < end; i++) {
    if (frbPattern.hasMatch(lines[i])) {
      // The stamp is one line, but the bullet it replaces need not be: anything
      // hand-edited into it wraps onto further lines, and overwriting only the
      // first line leaves those behind. They are then orphaned into whatever
      // follows — and once this release is cut, what follows is a released
      // section, which the changelog contract says is immutable. So the whole
      // bullet goes.
      //
      // Where the bullet ends: at the next bullet or heading, at a blank line,
      // or — because a highlight may carry a second indented paragraph — at a
      // blank line whose successor is not indented. An unindented line with no
      // blank line before it is a lazy continuation and still part of the
      // bullet.
      var bulletEnd = i + 1;
      while (bulletEnd < end) {
        final line = lines[bulletEnd];
        if (line.trim().isEmpty) {
          final next = bulletEnd + 1 < end ? lines[bulletEnd + 1] : '';
          if (next.startsWith(' ') && next.trim().isNotEmpty) {
            bulletEnd += 2;
            continue;
          }
          break;
        }
        if (line.trimLeft().startsWith('- ') || line.startsWith('#')) break;
        bulletEnd++;
      }
      lines.replaceRange(i, bulletEnd, [frbLine]);
      return lines.join('\n');
    }
  }

  // Find the Highlights subsection header within the section.
  var highlights = -1;
  for (var i = start + 1; i < end; i++) {
    if (lines[i].startsWith('####') && lines[i].contains('Highlights')) {
      highlights = i;
      break;
    }
  }

  if (highlights == -1) {
    // No Highlights subsection — add one under `### For Users`. If the section
    // has no `### For Users` audience heading yet (e.g. a bare `## [Unreleased]`
    // heading added by hand with no audience sections), create it too, so the
    // stamped Highlights block never ends up parentless (the CLAUDE.md changelog
    // contract requires every subsection to sit under an audience heading).
    var insertAt = start + 1;
    var hasForUsers = false;
    for (var i = start + 1; i < end; i++) {
      if (lines[i].startsWith('### For Users')) {
        insertAt = i + 1;
        hasForUsers = true;
        break;
      }
    }
    lines.insertAll(insertAt, [
      '',
      if (!hasForUsers) ...['### For Users', ''],
      '#### ✨ Highlights',
      '',
      frbLine,
    ]);
    return lines.join('\n');
  }

  // Append after the last existing bullet in the Highlights block.
  var blockEnd = end;
  for (var i = highlights + 1; i < end; i++) {
    final l = lines[i];
    if (l.startsWith('####') || l.startsWith('###') || l.startsWith('## [')) {
      blockEnd = i;
      break;
    }
  }
  var lastBullet = -1;
  for (var i = highlights + 1; i < blockEnd; i++) {
    if (lines[i].trimLeft().startsWith('- ')) lastBullet = i;
  }
  if (lastBullet != -1) {
    // A bullet can wrap over several lines, and its continuation lines are
    // indented rather than starting with `- `. Inserting at `lastBullet + 1`
    // therefore lands the stamp in the middle of the last bullet's sentence.
    // Everything between the last bullet and the end of the Highlights block
    // belongs to that bullet, so insert after the block's last non-blank line.
    var insertAt = blockEnd;
    while (insertAt > lastBullet + 1 && lines[insertAt - 1].trim().isEmpty) {
      insertAt--;
    }
    lines.insert(insertAt, frbLine);
  } else {
    lines.insert(highlights + 1, frbLine);
    lines.insert(highlights + 1, '');
  }
  return lines.join('\n');
}
