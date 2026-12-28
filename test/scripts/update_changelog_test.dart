import 'dart:io';

import 'package:test/test.dart';

import '../../scripts/src/ai_client.dart';
import '../../scripts/src/common.dart';
import '../../scripts/src/update_changelog.dart';
import '../../scripts/src/upstream_source.dart';

/// A released CHANGELOG with NO `## [Unreleased]` section — the normal state
/// right after `make release` finalized the previous version (it no longer
/// leaves an empty `## [Unreleased]` behind). The next native-update PR lands on
/// top of this shape, so `insertChangelogEntry` must create the section.
const _noUnreleased = '''
# Changelog

## [1.4.2] - 2026-07-20

### For Users

- Prior release

## [1.4.1] - 2026-07-14

- Older release

[Unreleased]: https://github.com/djx-y-z/openmls_dart/compare/v1.4.2...HEAD
[1.4.2]: https://github.com/djx-y-z/openmls_dart/compare/v1.4.1...v1.4.2
''';

/// Two crates of an upstream repository, as `cargo metadata` resolves them.
const _crates = <UpstreamCrate>[
  (name: 'upstream-core', version: '0.1.0', dir: 'rust/core/'),
  (name: 'upstream-protocol', version: '0.1.0', dir: 'rust/protocol/'),
];

/// The same CHANGELOG but with an in-progress `## [Unreleased]` section already
/// open (a second native update within the same release cycle).
const _withUnreleased = '''
# Changelog

## [Unreleased]

### For Users

#### ✨ Highlights

- **openmls_frb v1.5.2** — Rust FFI bindings

#### Changed

- Update openmls native library to v0.8.1

## [1.4.2] - 2026-07-20

- Prior release

[Unreleased]: https://github.com/djx-y-z/openmls_dart/compare/v1.4.2...HEAD
[1.4.2]: https://github.com/djx-y-z/openmls_dart/compare/v1.4.1...v1.4.2
''';

void main() {
  _breakingContradictionTests();
  _mergeEligibilityTests();
  _updateEvidenceTests();
  group('releaseNotesFrom', () {
    // The case that made this function exist. `curl -s` has no `-f`, so a
    // rate-limited reply arrives with exit code 0 and no `tag_name`; before the
    // guard it fell through to an absent `body` and returned the "nothing was
    // published" sentinel, which the changelog was then written from as though
    // it were a fact about the release.
    test('a rate-limited reply is an error, not an empty release', () {
      expect(
        () => releaseNotesFrom({
          'message': 'API rate limit exceeded for 20.1.2.3',
          'documentation_url': 'https://docs.github.com/rest',
        }, 'v1.2.3'),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            allOf(contains('v1.2.3'), contains('rate limit')),
          ),
        ),
      );
    });

    test('a server error is an error too', () {
      expect(
        () => releaseNotesFrom({'message': 'Server Error'}, 'v1.2.3'),
        throwsA(isA<Exception>()),
      );
    });

    test('an unrecognised payload still refuses rather than inventing', () {
      expect(
        () => releaseNotesFrom(<String, dynamic>{}, 'v1.2.3'),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('unrecognised response'),
          ),
        ),
      );
    });

    // Kept distinct from the above: a missing release is a fact about the
    // repository and reads differently to whoever has to act on it.
    test('a missing release keeps its own specific message', () {
      expect(
        () => releaseNotesFrom({'message': 'Not Found'}, 'v9.9.9'),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Release v9.9.9 not found'),
          ),
        ),
      );
    });

    // The case the guard must NOT break: some upstreams publish every release
    // with an empty body, and that is ordinary rather than an error.
    test('a real release with an empty body is normal', () {
      expect(
        releaseNotesFrom({'tag_name': 'v1.2.3', 'body': ''}, 'v1.2.3'),
        equals('No release notes were published for this release.'),
      );
      expect(
        releaseNotesFrom({'tag_name': 'v1.2.3', 'body': '   \n  '}, 'v1.2.3'),
        equals('No release notes were published for this release.'),
      );
      expect(
        releaseNotesFrom({'tag_name': 'v1.2.3'}, 'v1.2.3'),
        equals('No release notes were published for this release.'),
      );
    });

    test('a real release with a body returns it', () {
      expect(
        releaseNotesFrom({
          'tag_name': 'v1.2.3',
          'body': 'Fixed a thing.',
        }, 'v1.2.3'),
        equals('Fixed a thing.'),
      );
    });
  });

  group('insertChangelogEntry', () {
    test('creates the [Unreleased] section when none exists', () {
      final result = insertChangelogEntry(
        currentChangelog: _noUnreleased,
        nativeHighlight: '**openmls v0.8.2** — protocol update',
        changed: '- Update openmls native library to v0.8.2',
      );

      final lines = result.split('\n');

      // Exactly one [Unreleased] heading is created (no duplication).
      expect(
        lines.where((l) => l.startsWith('## [Unreleased]')).length,
        equals(1),
      );

      // It sits above the topmost released version.
      final unreleasedIdx = lines.indexWhere(
        (l) => l.startsWith('## [Unreleased]'),
      );
      final firstVersionIdx = lines.indexWhere(
        (l) => l.startsWith('## [1.4.2]'),
      );
      expect(unreleasedIdx, greaterThanOrEqualTo(0));
      expect(unreleasedIdx, lessThan(firstVersionIdx));

      // The new entry landed inside the created section.
      expect(result, contains('**openmls v0.8.2** — protocol update'));
      expect(result, contains('- Update openmls native library to v0.8.2'));

      // The released sections and the footer link are preserved.
      expect(result, contains('## [1.4.2] - 2026-07-20'));
      expect(
        result,
        contains(
          '[Unreleased]: https://github.com/djx-y-z/openmls_dart/compare',
        ),
      );
    });

    test('inserts into the existing [Unreleased] without duplicating it', () {
      final result = insertChangelogEntry(
        currentChangelog: _withUnreleased,
        nativeHighlight: '**openmls v0.8.2** — protocol update',
        changed: '- Update openmls native library to v0.8.2',
      );

      // Still exactly one [Unreleased] heading — it was reused, not recreated.
      expect(
        result.split('\n').where((l) => l.startsWith('## [Unreleased]')).length,
        equals(1),
      );

      // The new entry is present alongside the pre-existing one.
      expect(result, contains('**openmls v0.8.2** — protocol update'));
      expect(result, contains('**openmls_frb v1.5.2**'));
    });

    test('creates For Users at the top of an [Unreleased] that only has For '
        'Contributors', () {
      // The shape [Unreleased] has whenever the accumulated changes are CI or
      // tooling only. Appending at the end of the section would file the
      // user-facing entry below For Contributors, which no released section does.
      const contributorsOnly = '''
# Changelog

## [Unreleased]

### For Contributors

#### Fixed

- Something in CI

## [1.4.2] - 2026-07-20

- Prior release

[Unreleased]: https://github.com/djx-y-z/openmls_dart/compare/v1.4.2...HEAD
[1.4.2]: https://github.com/djx-y-z/openmls_dart/compare/v1.4.1...v1.4.2
''';
      final result = insertChangelogEntry(
        currentChangelog: contributorsOnly,
        nativeHighlight: '**openmls v0.8.2** — protocol update',
        changed: '- Update openmls native library to v0.8.2',
      );

      final lines = result.split('\n');
      final unreleasedIdx = lines.indexWhere(
        (l) => l.startsWith('## [Unreleased]'),
      );
      final forUsersIdx = lines.indexWhere(
        (l) => l.startsWith('### For Users'),
      );
      final contributorsIdx = lines.indexWhere(
        (l) => l.startsWith('### For Contributors'),
      );
      final highlightIdx = lines.indexWhere(
        (l) => l.contains('openmls v0.8.2'),
      );

      expect(
        lines.where((l) => l.startsWith('### For Users')).length,
        equals(1),
        reason: 'no duplicate For Users heading',
      );
      expect(forUsersIdx, greaterThan(unreleasedIdx));
      expect(forUsersIdx, lessThan(contributorsIdx));
      expect(highlightIdx, lessThan(contributorsIdx));
      // The pre-existing subsection survives intact.
      expect(result, contains('- Something in CI'));
    });

    test('files the bump under #### Changed, never under the breaking one', () {
      // `#### Changed (Breaking)` starts with `#### Changed`, so a prefix match
      // files a routine native-library bump as a breaking change — and, because
      // the branch fires per heading, files it a second time under the real
      // `#### Changed` as well.
      const withBreaking = '''
# Changelog

## [Unreleased]

### For Users

#### Changed (Breaking)

- Something breaking

#### Changed

- Existing change

#### Fixed

- Bug fix

## [1.4.2] - 2026-07-20

- Prior release
''';
      final result = insertChangelogEntry(
        currentChangelog: withBreaking,
        nativeHighlight: '**openmls v0.8.2** — protocol update',
        changed: '- Update openmls native library to v0.8.2',
      );

      final lines = result.split('\n');
      const bump = '- Update openmls native library to v0.8.2';
      final bumpIdx = lines.indexOf(bump);
      final breakingIdx = lines.indexOf('#### Changed (Breaking)');
      final changedIdx = lines.indexOf('#### Changed');
      final highlightsIdx = lines.indexWhere(
        (l) => l.startsWith('#### ✨ Highlights'),
      );

      // Exactly once, and under the plain `#### Changed`.
      expect(lines.where((l) => l == bump).length, equals(1));
      expect(bumpIdx, greaterThan(changedIdx));
      expect(changedIdx, greaterThan(breakingIdx));
      // The created Highlights block leads the section, ahead of the breaking
      // subsection — the order every released section uses.
      expect(highlightsIdx, lessThan(breakingIdx));
      expect(
        lines.where((l) => l.startsWith('#### ✨ Highlights')).length,
        equals(1),
      );
      // Pre-existing content is untouched.
      expect(result, contains('- Something breaking'));
      expect(result, contains('- Existing change'));
    });

    test('creates #### Changed below #### Added, not above it', () {
      // `#### Added` precedes `#### Changed` in the documented order, so it
      // must not anchor the created one. Before this was handled it did, and
      // the new entry was filed above an Added section — silently, since
      // nothing rereads the order afterwards.
      const withAdded = '''
# Changelog

## [Unreleased]

### For Users

#### Added

- A new public method

#### Fixed

- Bug fix

## [1.4.2] - 2026-07-20

- Prior release
''';
      final result = insertChangelogEntry(
        currentChangelog: withAdded,
        nativeHighlight: '**openmls v0.8.2** — protocol update',
        changed: '- Update openmls native library to v0.8.2',
      );

      final lines = result.split('\n');
      final addedIdx = lines.indexOf('#### Added');
      final changedIdx = lines.indexOf('#### Changed');
      final fixedIdx = lines.indexOf('#### Fixed');

      expect(changedIdx, greaterThan(addedIdx));
      expect(changedIdx, lessThan(fixedIdx));
      expect(result, contains('- A new public method'));
      expect(result, contains('- Bug fix'));
    });

    test('creates #### Changed after the breaking one, before #### Fixed', () {
      // Only the breaking variant exists, so `#### Changed` has to be created.
      // It belongs between them, per the documented subsection order.
      const breakingOnly = '''
# Changelog

## [Unreleased]

### For Users

#### Changed (Breaking)

- Something breaking

#### Fixed

- Bug fix

## [1.4.2] - 2026-07-20

- Prior release
''';
      final result = insertChangelogEntry(
        currentChangelog: breakingOnly,
        nativeHighlight: '**openmls v0.8.2** — protocol update',
        changed: '- Update openmls native library to v0.8.2',
      );

      final lines = result.split('\n');
      final breakingIdx = lines.indexOf('#### Changed (Breaking)');
      final changedIdx = lines.indexOf('#### Changed');
      final fixedIdx = lines.indexOf('#### Fixed');

      expect(changedIdx, greaterThan(breakingIdx));
      expect(changedIdx, lessThan(fixedIdx));
      expect(result, contains('- Bug fix'));
    });
  });
}

void _breakingContradictionTests() {
  group('breakingContradictsNoImpact', () {
    test('flags a breaking bullet alongside the no-impact note', () {
      const changed =
          '- Update openmls native library to v0.100.0 (link)\n'
          '  - **BREAKING:** Remove `require_pq_ratio` from the bound API\n'
          "  - Note: These changes do not affect this library's public API";
      expect(breakingContradictsNoImpact(changed), isTrue);
    });

    test('flags it when the note is in the singular', () {
      const changed =
          '- **BREAKING:** Remove `require_pq_ratio` from the bound API\n'
          "  The constant-only change does not affect this library's public API";
      expect(breakingContradictsNoImpact(changed), isTrue);
    });

    test('allows a breaking bullet without the note', () {
      const changed =
          '- Update openmls native library to v0.100.0 (link)\n'
          '  - **BREAKING:** SessionBuilder.process now returns a Result';
      expect(breakingContradictsNoImpact(changed), isFalse);
    });

    test('allows the note without a breaking bullet', () {
      const changed =
          '- Update openmls native library to v0.100.0 (link)\n'
          '  - Upstream changes — none of which this library exposes\n'
          "  - Note: These changes do not affect this library's public API";
      expect(breakingContradictsNoImpact(changed), isFalse);
    });

    test('flags the contradiction when the apostrophe is typographic', () {
      // A model writing prose reaches for ’ whatever the example shows, and
      // matching only the straight quote let the contradiction publish while
      // this check read as though it were guarding against it.
      const changed =
          '- Update openmls native library to v0.100.0 (link)\n'
          '  - **BREAKING:** Remove `require_pq_ratio` from the bound API\n'
          '  - Note: These changes do not affect this library’s public API';
      expect(breakingContradictsNoImpact(changed), isTrue);
    });

    test('flags it with a modifier-letter apostrophe too', () {
      const changed =
          '- **BREAKING:** something moved\n'
          '  - Note: These changes do not affect this libraryʼs public API';
      expect(breakingContradictsNoImpact(changed), isTrue);
    });

    test('a curly apostrophe elsewhere is not enough on its own', () {
      const changed =
          '- Update openmls native library to v0.100.0 (link)\n'
          '  - Upstream changes — none of which this library exposes\n'
          '  - The crate’s internals moved, but nothing this package calls';
      expect(breakingContradictsNoImpact(changed), isFalse);
    });
  });

  group('stripLeadingListMarker', () {
    // The regression. `insertChangelogEntry` writes the line as
    // `'- $nativeHighlight'`, so a marker in the model's own answer renders as
    // a nested list under an empty parent bullet. It reached a pull request
    // that way for real. Every `insertChangelogEntry` test above
    // feeds an already-clean string, which is why the suite stayed green.
    test('strips the marker a model copies from the pasted house style', () {
      expect(
        stripLeadingListMarker(
          '- **openmls v0.102.2** — internal/dependency update',
        ),
        equals('**openmls v0.102.2** — internal/dependency update'),
      );
    });

    test('leaves a correctly formatted line alone', () {
      const clean = '**openmls v0.102.2** — internal/dependency update';
      expect(stripLeadingListMarker(clean), equals(clean));
    });

    test('strips `*` and `+` markers, and a doubled one', () {
      expect(
        stripLeadingListMarker('* **openmls v1.0** — x'),
        equals('**openmls v1.0** — x'),
      );
      expect(
        stripLeadingListMarker('+ **openmls v1.0** — x'),
        equals('**openmls v1.0** — x'),
      );
      expect(
        stripLeadingListMarker('- - **openmls v1.0** — x'),
        equals('**openmls v1.0** — x'),
      );
    });

    // The em-dash the house format puts after the bold summary is not a list
    // marker, and neither is the `*` that opens bold text — only a marker
    // followed by whitespace is one.
    test('does not eat an em-dash or the opening of bold text', () {
      expect(
        stripLeadingListMarker('**openmls v1.0** — x'),
        equals('**openmls v1.0** — x'),
      );
      expect(
        stripLeadingListMarker('*italic* start'),
        equals('*italic* start'),
      );
    });
  });

  group('withStraightQuotes', () {
    // Replayed for real: the typographic apostrophe of the model's prose next
    // to the straight one of the rule-4 phrase, in one paragraph.
    test('straightens apostrophes and quotes, nothing else', () {
      expect(
        withStraightQuotes(
          "this package’s bound crates; “as is”; this library's public API",
        ),
        equals(
          "this package's bound crates; \"as is\"; this library's public API",
        ),
      );
    });

    test('leaves the em-dash and code spans alone', () {
      const clean = '**Bump** — `Timestamp` gains `TryFrom<SystemTime>`';
      expect(withStraightQuotes(clean), equals(clean));
    });
  });

  group('composeChangedEntry', () {
    const paragraph = 'Third-party crates move with it: `cc` 1.8.0.';

    // The replayed entry, cut down: the model's last sentence had no full stop,
    // and the appended paragraph then read as part of it.
    test('closes an open last sentence before appending the paragraph', () {
      expect(
        composeChangedEntry(
          '- **Bump** — detail.\n\n'
          "  So these changes do not affect this library's public API",
          paragraph,
        ),
        equals(
          '- **Bump** — detail.\n\n'
          "  So these changes do not affect this library's public API.\n\n"
          '  $paragraph',
        ),
      );
    });

    test('closes a one-paragraph entry that ends on a code span', () {
      expect(
        composeChangedEntry('- **Bump** — `version.rs` moves to `0.2`', ''),
        equals('- **Bump** — `version.rs` moves to `0.2`.'),
      );
    });

    test('leaves an ending that is already punctuated', () {
      for (final end in ['.', '!', '?', ')', ':']) {
        expect(
          composeChangedEntry('- **Bump** — detail$end', ''),
          equals('- **Bump** — detail$end'),
        );
      }
    });

    test('leaves a nested list item without a full stop', () {
      const entry = '- **Bump** — detail:\n  - `cc` 1.8.0';
      expect(composeChangedEntry(entry, ''), equals(entry));
    });

    test('appends nothing when the lockfile moved nothing', () {
      expect(
        composeChangedEntry('- **Bump** — detail.  \n', ''),
        equals('- **Bump** — detail.'),
      );
    });
  });

  group('withVersionInSummary', () {
    String named(String changed) =>
        withVersionInSummary(changed, library: 'lib', version: 'v1.2.3');

    // Replayed: two updates in one release wrote this summary word for word,
    // and their bullets stood side by side under one heading.
    test('adds the version to a summary that does not name it', () {
      expect(
        named(
          '- **The update leaves the exposed behavior unchanged** — '
          '[compare](https://example.com/v1.2.2...v1.2.3).\n\n  More.',
        ),
        equals(
          '- **The update leaves the exposed behavior unchanged (lib v1.2.3)** — '
          '[compare](https://example.com/v1.2.2...v1.2.3).\n\n  More.',
        ),
      );
    });

    test('leaves a summary that names it, with or without the v', () {
      for (final entry in [
        '- **lib v1.2.3 changes nothing exposed** — detail.',
        '- **Nothing exposed moves in 1.2.3** — detail.',
      ]) {
        expect(named(entry), equals(entry));
      }
    });

    test('names it in the summary after a BREAKING: prefix', () {
      expect(
        named('- **BREAKING:** **`decrypt` refuses old frames** — detail.'),
        equals(
          '- **BREAKING:** **`decrypt` refuses old frames (lib v1.2.3)** — '
          'detail.',
        ),
      );
    });

    test('leaves an entry that does not open with a summary', () {
      const entry = 'Upstream moved to v1.2.3.';
      expect(named(entry), equals(entry));
    });
  });

  group('inRepoReleaseNotesFrom', () {
    // Some upstreams publish every release with an EMPTY body and keep the
    // notes in `RELEASE_NOTES.md` instead. Without this the prompt is told
    // nothing was published, and the model reports that absence as a fact
    // about the release — which is how "upstream has no published release
    // notes" reached a pull request for a tag whose own file named three
    // changes.
    test('returns the bullets when the file names the tag', () {
      const file =
          'v0.102.2\n'
          '\n'
          '- SVR: Update production SVRB/SVR2 to use 2026Q3.\n'
          '- Backups: Validate the new sharedName field on Contact.\n';
      final notes = inRepoReleaseNotesFrom(file, 'v0.102.2');
      expect(notes, contains('SVR: Update production'));
      expect(notes, contains('Backups: Validate'));
      // The version heading is not part of the notes.
      expect(notes, isNot(startsWith('v0.102.2')));
    });

    // The file is overwritten each release, so a tag whose release commit did
    // not update it would hand back the PREVIOUS release's notes. That is worse
    // than having none — it is wrong rather than missing — so the heading is
    // checked and a mismatch is discarded.
    test('discards a file that names a different release', () {
      const stale = 'v0.102.1\n\n- Allow unknown chunks in webp sanitization\n';
      expect(inRepoReleaseNotesFrom(stale, 'v0.102.2'), isNull);
    });

    test('tolerates a heading that omits or adds the leading v', () {
      expect(
        inRepoReleaseNotesFrom('0.102.2\n\n- A change\n', 'v0.102.2'),
        equals('- A change'),
      );
      expect(
        inRepoReleaseNotesFrom('v0.102.2\n\n- A change\n', '0.102.2'),
        equals('- A change'),
      );
    });

    // `Accept: application/vnd.github.raw` still answers JSON on a miss, and an
    // upstream that keeps no such file must land as "no notes", not as notes
    // reading `{"message":"Not Found"}`.
    test('an API error payload is not release notes', () {
      expect(
        inRepoReleaseNotesFrom('{"message":"Not Found"}', 'v0.102.2'),
        isNull,
      );
    });

    test('a heading with no bullets under it is not release notes', () {
      expect(inRepoReleaseNotesFrom('v0.102.2\n', 'v0.102.2'), isNull);
      expect(inRepoReleaseNotesFrom('', 'v0.102.2'), isNull);
    });
  });

  group('upstreamFileFrom', () {
    // The status is all that tells a file from GitHub's error about it. A
    // rate-limited request used to be read as the file, then as "no notes in
    // it", and the update went out as a release that published none.
    test('returns the body of a 200, its own newlines kept', () {
      expect(
        upstreamFileFrom(status: 200, body: 'v1.2.3\n\n- A change.\n'),
        'v1.2.3\n\n- A change.\n',
      );
    });

    test('returns null for a file the repository does not keep', () {
      expect(
        upstreamFileFrom(status: 404, body: '{"message":"Not Found"}'),
        isNull,
      );
    });

    for (final status in [403, 429, 500, 502]) {
      test('does not take the error of a $status for the file', () {
        expect(
          () => upstreamFileFrom(
            status: status,
            body: '{"message":"API rate limit exceeded for 203.0.113.7."}',
          ),
          throwsA(
            isA<UpstreamUnfetched>().having((e) => e.status, 'status', status),
          ),
        );
      });
    }

    test('does not take an answer with no status for the file', () {
      expect(
        () => upstreamFileFrom(
          status: 0,
          body: '{"message":"API rate limit exceeded"}',
        ),
        throwsA(isA<UpstreamUnfetched>().having((e) => e.status, 'status', 0)),
      );
    });

    test('says the notes are unknown, not absent, when they were not read', () {
      final text = unfetchedReleaseNotes(const UpstreamUnfetched(403));
      expect(text, isNot(emptyReleaseNotesPlaceholder));
      expect(text, contains('HTTP 403'));
      expect(text, contains('unknown'));
    });
  });

  group('changelogSectionFrom', () {
    const changelog = '''
# Changelog

## [Unreleased]

- Not yet.

## 0.9.10 (2026-11-01)

- Ten.

## 0.9.1 (2026-10-07)

### Fixed

- The fix.

## [0.9.1-rc.1] - 2026-10-01

- Candidate.

## v0.9.0

- Older.
''';

    test('takes the section the version heads, sub-headings included', () {
      expect(
        changelogSectionFrom(changelog, '0.9.1'),
        '### Fixed\n\n- The fix.',
      );
    });

    // Either would hand over another release's notes, which is worse than
    // none: wrong rather than missing.
    test('a longer version, or a pre-release of it, is not it', () {
      final section = changelogSectionFrom(changelog, '0.9.1');
      expect(section, isNot(contains('Ten')));
      expect(section, isNot(contains('Candidate')));
      expect(changelogSectionFrom(changelog, '0.9.1-rc.1'), '- Candidate.');
    });

    test('reads a version after a v as the version', () {
      expect(changelogSectionFrom(changelog, '0.9.0'), '- Older.');
    });

    test('is null when no heading names it, or its section is empty', () {
      expect(changelogSectionFrom(changelog, '1.0.0'), isNull);
      expect(
        changelogSectionFrom('## 1.0.0\n\n## 0.9.0\n- x\n', '1.0.0'),
        isNull,
      );
    });
  });

  group('highlightVersionFor', () {
    // The house format is `**<library> vX.Y.Z**`. A tag carries its own
    // prefix, which written as it is reads `<library> <library>-v1.2.3`, and a
    // registry version carries none; both are written the one way.
    test('names the release v and its version, whatever the pin', () {
      const git = GitTagSource(
        repo: 'owner/upstream',
        crates: ['upstream-core'],
        tagPrefix: 'upstream-v',
      );
      const registry = CratesIoSource(
        repo: 'owner/upstream',
        crates: ['upstream-core'],
      );
      expect(highlightVersionFor(git, 'upstream-v1.2.3'), 'v1.2.3');
      expect(highlightVersionFor(registry, '1.2.3'), 'v1.2.3');
    });

    // The line the next run must find and replace, whatever the pin looked
    // like: the prompt always names the version this way.
    test('a default line is found again whatever the pin looks like', () {
      const git = GitTagSource(
        repo: 'owner/upstream',
        crates: ['upstream-core'],
        tagPrefix: 'upstream-v',
      );
      const registry = CratesIoSource(
        repo: 'owner/upstream',
        crates: ['upstream-core'],
      );
      for (final (source, pin) in [
        (git, 'upstream-v1.2.3'),
        (registry, '1.2.3'),
      ]) {
        final line =
            '- ${defaultHighlightFor(highlightVersionFor(source, pin))}';
        final changelog = _withUnreleased.replaceFirst(
          '- **openmls_frb v1.5.2** — Rust FFI bindings',
          line,
        );
        expect(nativeHighlightsIn(changelog), [line], reason: pin);
      }
    });
  });

  group('nativeHighlightsIn', () {
    test('finds the line, with its continuation lines', () {
      const bullet =
          '- **openmls v0.8.1** — upstream bump. Of the four crates\n'
          '  from that repository, the range changes one file';
      final changelog = _withUnreleased.replaceFirst(
        '- **openmls_frb v1.5.2** — Rust FFI bindings',
        '- **headline** — first\n'
            '$bullet\n'
            '- **openmls_frb v1.5.2** — Rust FFI bindings',
      );
      expect(nativeHighlightsIn(changelog), [bullet]);
    });

    test('finds every one, in order', () {
      final changelog = _withUnreleased.replaceFirst(
        '- **openmls_frb v1.5.2** — Rust FFI bindings',
        '- ${defaultHighlightFor('v0.8.1')}\n'
            '- **openmls v0.8.2** — another',
      );
      expect(nativeHighlightsIn(changelog), [
        '- ${defaultHighlightFor('v0.8.1')}',
        '- **openmls v0.8.2** — another',
      ]);
    });

    test('never takes the crate line or a Changed bullet', () {
      expect(nativeHighlightsIn(_withUnreleased), isEmpty);
    });

    // Released sections are immutable and are not the caller's business.
    test('ignores highlights in released sections', () {
      const changelog =
          '# Changelog\n'
          '\n'
          '## [Unreleased]\n'
          '\n'
          '### For Users\n'
          '\n'
          '#### ✨ Highlights\n'
          '\n'
          '- **openmls_frb v1.5.2** — Rust FFI bindings\n'
          '\n'
          '## [1.4.2] - 2026-07-20\n'
          '\n'
          '### For Users\n'
          '\n'
          '#### ✨ Highlights\n'
          '\n'
          '- **openmls v0.8.0** — shipped then, hand-written\n';
      expect(nativeHighlightsIn(changelog), isEmpty);
    });
  });

  group('asOneLine', () {
    test('joins a wrapped line', () {
      expect(
        asOneLine('**openmls v1.2.3** — a long\n  description,\nwrapped'),
        '**openmls v1.2.3** — a long description, wrapped',
      );
    });

    test('leaves one line as it is', () {
      expect(
        asOneLine(defaultHighlightFor('v1.2.3')),
        defaultHighlightFor('v1.2.3'),
      );
    });
  });

  group('ciOutputsFor', () {
    // The pull request body is rendered from these keys, so their shape is the
    // contract. Every case here guards a SILENT failure: an absent or malformed
    // key renders as an empty expression in the body, which reads as "nothing
    // to report" rather than as a broken output.
    const model = AiModel('openrouter', 'openai/gpt-5.6-luna');

    test('emits both keys when the section was left stacked', () {
      expect(
        ciOutputsFor(
          const ChangelogUpdate(model: model, highlightsStacked: true),
        ),
        'ai_provider=openrouter/openai/gpt-5.6-luna\n'
        'highlights_stacked=true\n',
      );
    });

    // The case that would otherwise be indistinguishable from a script too old
    // to emit the key at all, which is why it is written rather than omitted.
    test('writes highlights_stacked=false rather than omitting the key', () {
      final outputs = ciOutputsFor(
        const ChangelogUpdate(model: model, highlightsStacked: false),
      );
      expect(outputs, contains('highlights_stacked=false\n'));
      expect(outputs, isNot(contains('highlights_stacked=true')));
    });

    // GITHUB_OUTPUT is one file appended to by several writers in the same
    // step. Without a trailing newline this block joins whatever is appended
    // next, and both the joined keys are then lost rather than one.
    test(
      'terminates every line, so an appended block cannot join the next',
      () {
        for (final stacked in const [true, false]) {
          final outputs = ciOutputsFor(
            ChangelogUpdate(model: model, highlightsStacked: stacked),
          );
          expect(outputs, endsWith('\n'));
          expect(outputs.trimRight().split('\n'), hasLength(2));
        }
      },
    );

    test('publishes the provider half as the id the PR body prints', () {
      expect(
        ciOutputsFor(
          const ChangelogUpdate(
            model: AiModel('anthropic', 'claude-opus-5'),
            highlightsStacked: false,
          ),
        ),
        startsWith('ai_provider=anthropic/claude-opus-5\n'),
      );
    });
  });

  group('insertChangelogEntry wraps what it writes', () {
    // A model does not wrap at the house width however it is asked, so the
    // script does, at the one place text enters the file.
    const longHighlight =
        '**openmls v0.9.0** — refuses a message reflected to the side '
        'that started the session, and keys with an unreduced coefficient';
    final longChanged =
        '- **The v0.9.0 update refuses two inputs it accepted** — the range '
        '([compare](https://example.com/compare/v0.8.0...v0.9.0)) changes '
        '`src/session.rs` and `src/kem.rs` in the crates this package builds, '
        'and nothing else outside their tests.\n\n'
        '  ${'More detail in a second paragraph. ' * 4}';

    test('writes the Highlights line and the Changed entry wrapped', () {
      final result = insertChangelogEntry(
        currentChangelog: _withUnreleased,
        nativeHighlight: longHighlight,
        changed: longChanged,
      );
      expect(result, contains(wrapListItem('- $longHighlight')));
      expect(result, contains(wrapListItem(longChanged)));
      expect(wrapListItem('- $longHighlight').split('\n'), hasLength(2));
    });

    test('reads its wrapped Highlights line back whole, and replaces it', () {
      final first = insertChangelogEntry(
        currentChangelog: _withUnreleased,
        nativeHighlight: longHighlight,
        changed: '- **Bumped** — detail',
      );
      final standing = nativeHighlightsIn(first);
      expect(standing, hasLength(1));
      expect(asOneLine(standing.single), '- $longHighlight');

      final second = insertChangelogEntry(
        currentChangelog: first,
        nativeHighlight: defaultHighlightFor('v0.9.1'),
        changed: '- **Bumped again** — detail',
      );
      expect(second, isNot(contains('unreduced')));
      expect(nativeHighlightsIn(second), hasLength(1));
    });
  });

  group('insertChangelogEntry supersedes the upstream highlight', () {
    // Dependency bumps accumulate on the main branch between releases now, so
    // the second bump in a window meets the first one's Highlights line. That
    // line names the version the section ships, so two of them make the
    // section name two, which has happened for real.
    test('drops the previous default and keeps the new one', () {
      final before = _withUnreleased.replaceFirst(
        '- **openmls_frb v1.5.2** — Rust FFI bindings',
        '- **openmls_frb v1.5.2** — Rust FFI bindings\n'
            '- ${defaultHighlightFor('v0.8.1')}',
      );
      final result = insertChangelogEntry(
        currentChangelog: before,
        nativeHighlight: defaultHighlightFor('v0.8.2'),
        changed: '- **Bumped** — detail',
      );

      expect(result, contains(defaultHighlightFor('v0.8.2')));
      expect(result, isNot(contains(defaultHighlightFor('v0.8.1'))));
      // The crate line is a different Highlights line and stays.
      expect(result, contains('**openmls_frb v1.5.2**'));
    });

    // A rewritten line used to be kept, and the next bump then stacked its
    // own beside it for a person to collapse. It is replaced now, continuation
    // lines and all — the model is shown it and carries forward what holds —
    // and the bullets around it survive byte for byte.
    test('replaces a rewritten multi-line highlight, continuation lines too', () {
      const headline =
          '- **`ctutils` 0.4.5** — fixes RUSTSEC-2026-0385 in the native library:\n'
          '  constant-time masks and `u128` comparisons (see Security)';
      const rewritten =
          '- **openmls v0.106.0** — session management moves from Sesame to Tahini:\n'
          '  an archived session is never made current again, and a record keeps at\n'
          '  most 3 of them instead of 40';
      final before = _withUnreleased.replaceFirst(
        '- **openmls_frb v1.5.2** — Rust FFI bindings',
        '$headline\n$rewritten\n- **openmls_frb v1.5.2** — Rust FFI bindings',
      );
      final result = insertChangelogEntry(
        currentChangelog: before,
        nativeHighlight:
            '**openmls v0.106.1** — Tahini session management, since v0.106.0',
        changed: '- **Bumped** — detail',
      );

      expect(
        result,
        contains(
          '#### ✨ Highlights\n'
          '\n'
          '$headline\n'
          '- **openmls v0.106.1** — Tahini session management, since v0.106.0\n'
          '- **openmls_frb v1.5.2** — Rust FFI bindings\n'
          '\n'
          '#### Changed',
        ),
      );
      expect(result, isNot(contains('most 3 of them')));
      expect(result, isNot(contains('v0.106.0** —')));
    });

    // Two already standing is the one case a run cannot settle on its own: it
    // replaces the first, keeps the second, and reports the section stacked.
    test('replaces only the first of two standing lines', () {
      final before = _withUnreleased.replaceFirst(
        '- **openmls_frb v1.5.2** — Rust FFI bindings',
        '- **openmls v0.8.0** — first\n'
            '  continued\n'
            '- **openmls v0.8.1** — second\n'
            '- **openmls_frb v1.5.2** — Rust FFI bindings',
      );
      final result = insertChangelogEntry(
        currentChangelog: before,
        nativeHighlight: defaultHighlightFor('v0.8.2'),
        changed: '- **Bumped** — detail',
      );

      expect(result, isNot(contains('— first')));
      expect(result, isNot(contains('  continued')));
      expect(result, contains('- **openmls v0.8.1** — second'));
      expect(result, contains('- ${defaultHighlightFor('v0.8.2')}'));
    });

    // The only line of the block: the replacement takes its place, with one
    // blank line on either side and no stray continuation.
    test('replaces a multi-line highlight that was the only bullet', () {
      final before = _withUnreleased.replaceFirst(
        '- **openmls_frb v1.5.2** — Rust FFI bindings',
        '- **openmls v0.8.1** — upstream bump. Of the four crates\n'
            '  from that repository, the range changes one file',
      );
      final result = insertChangelogEntry(
        currentChangelog: before,
        nativeHighlight: defaultHighlightFor('v0.8.2'),
        changed: '- **Bumped** — detail',
      );

      expect(
        result,
        contains(
          '#### ✨ Highlights\n'
          '\n'
          '- ${defaultHighlightFor('v0.8.2')}\n'
          '\n'
          '#### Changed',
        ),
      );
    });

    // Nothing outside [Unreleased] is rewritten, ever.
    test('leaves an identical line in a released section alone', () {
      final before = _withUnreleased.replaceFirst(
        '## [1.4.2] - 2026-07-20',
        '## [1.4.2] - 2026-07-20\n'
            '\n'
            '### For Users\n'
            '\n'
            '#### ✨ Highlights\n'
            '\n'
            '- ${defaultHighlightFor('v0.8.0')}',
      );
      final result = insertChangelogEntry(
        currentChangelog: before,
        nativeHighlight: defaultHighlightFor('v0.8.2'),
        changed: '- **Bumped** — detail',
      );
      expect(result, contains(defaultHighlightFor('v0.8.0')));
    });
  });

  group('upstreamFilesFrom', () {
    Map<String, dynamic> compare(List<Map<String, dynamic>> files) => {
      'commits': <Object?>[],
      'files': files,
    };

    // The whole point of the section. A dependency bump's entry is built on a
    // NEGATIVE claim — "the crates we bind changed only this file" — and that
    // claim is only sound when the list is exhaustive. So the header states it
    // rather than leaving the model to assume.
    test('a short list announces itself COMPLETE and lists every path', () {
      final out = upstreamFilesFrom(
        compare([
          {'filename': 'rust/core/src/version.rs', 'status': 'modified'},
          {'filename': 'rust/net/src/chat.rs', 'status': 'modified'},
        ]),
      );
      expect(out, startsWith('COMPLETE'));
      expect(out, contains('(2)'));
      expect(out, contains('modified rust/core/src/version.rs'));
      expect(out, contains('modified rust/net/src/chat.rs'));
    });

    // The compare API caps `files` at 300 and says so nowhere in the payload,
    // so a list sitting exactly at the ceiling is assumed incomplete. Calling
    // that COMPLETE would licence a false negative claim.
    test('a list at the API ceiling is TRUNCATED, not COMPLETE', () {
      final files = [
        for (var i = 0; i < 300; i++)
          {'filename': 'rust/net/src/f$i.rs', 'status': 'modified'},
      ];
      final out = upstreamFilesFrom(compare(files));
      expect(out, startsWith('TRUNCATED'));
      expect(out, contains('NOT changed'));
    });

    test('299 files is still COMPLETE', () {
      final files = [
        for (var i = 0; i < 299; i++)
          {'filename': 'a/b$i.rs', 'status': 'modified'},
      ];
      expect(upstreamFilesFrom(compare(files)), startsWith('COMPLETE'));
    });

    // The char cap is the other way the list stops being exhaustive, and it
    // has to reach the same verdict as the count cap.
    test('hitting the char cap also downgrades to TRUNCATED', () {
      final files = [
        for (var i = 0; i < 250; i++)
          {
            'filename': 'rust/${'deep/' * 50}module$i/source_file.rs',
            'status': 'modified',
          },
      ];
      final out = upstreamFilesFrom(compare(files));
      expect(out, startsWith('TRUNCATED'));
      // Cut on a line boundary, so no half path is presented as a real one.
      expect(out.split('\n').last, isNot(endsWith('source_file')));
    });

    // The range that made the cap a defect: a 20-commit patch release whose
    // 228 files came to 12 330 characters. The API had returned every file,
    // the old 12 000 cap called the list TRUNCATED anyway, and the entry wrote
    // "the file list is truncated, so it cannot establish…" into the CHANGELOG.
    test('228 files of ordinary length are COMPLETE', () {
      final files = [
        for (var i = 0; i < 228; i++)
          {
            'filename': 'node/ts/net/chat/ChatConnectionTypesFile$i.ts',
            'status': 'modified',
          },
      ];
      final out = upstreamFilesFrom(compare(files));
      expect(out.length, greaterThan(12000));
      expect(out, startsWith('COMPLETE'));
      expect(out, contains('(228)'));
    });

    test('lists the files of the crates it builds apart, first', () {
      final out = upstreamFilesFrom(
        compare([
          {'filename': 'node/ts/index.ts', 'status': 'modified'},
          {'filename': 'rust/protocol/src/timestamp.rs', 'status': 'modified'},
          {'filename': 'rust/net/src/chat.rs', 'status': 'modified'},
          {'filename': 'rust/core/src/version.rs', 'status': 'modified'},
          // A neighbour whose name merely starts like a bound crate's.
          {'filename': 'rust/protocol-ext/src/lib.rs', 'status': 'added'},
        ]),
        crates: _crates,
      );
      expect(out, startsWith('COMPLETE'));
      expect(out, contains('(5)'));
      final bound = out.indexOf(
        'In the upstream crates this package builds (2)',
      );
      final rest = out.indexOf('Everywhere else (3)');
      expect(bound, greaterThan(0));
      expect(rest, greaterThan(bound));
      final boundBlock = out.substring(bound, rest);
      expect(boundBlock, contains('modified rust/protocol/src/timestamp.rs'));
      expect(boundBlock, contains('modified rust/core/src/version.rs'));
      expect(boundBlock, isNot(contains('protocol-ext')));
      expect(
        out.substring(rest),
        contains('added rust/protocol-ext/src/lib.rs'),
      );
    });

    // An empty bound block is a claim, and a strong one, so it is written out
    // rather than left as a missing heading.
    test('says (none) when no bound crate changed', () {
      final out = upstreamFilesFrom(
        compare([
          {'filename': 'java/client/Foo.java', 'status': 'modified'},
        ]),
        crates: _crates,
      );
      expect(
        out,
        contains('In the upstream crates this package builds (0):\n(none)'),
      );
    });

    test('a rename out of a bound crate counts as a change to it', () {
      final out = upstreamFilesFrom(
        compare([
          {
            'filename': 'rust/shared/src/moved.rs',
            'previous_filename': 'rust/core/src/moved.rs',
            'status': 'renamed',
          },
        ]),
        crates: _crates,
      );
      expect(out, contains('In the upstream crates this package builds (1)'));
    });

    test('a rename shows both names', () {
      final out = upstreamFilesFrom(
        compare([
          {
            'filename': 'rust/core/src/new.rs',
            'previous_filename': 'rust/core/src/old.rs',
            'status': 'renamed',
          },
        ]),
      );
      expect(
        out,
        contains('renamed rust/core/src/old.rs -> rust/core/src/new.rs'),
      );
    });

    // No section beats an empty section: a heading with nothing under it reads
    // to a model as "nothing changed", which is the same failure the empty
    // release-notes placeholder exists to prevent.
    test('an absent, empty or malformed list yields no section at all', () {
      expect(upstreamFilesFrom({'commits': <Object?>[]}), isEmpty);
      expect(upstreamFilesFrom(compare([])), isEmpty);
      expect(
        upstreamFilesFrom({'commits': <Object?>[], 'files': 'nope'}),
        isEmpty,
      );
      expect(
        upstreamFilesFrom({
          'commits': <Object?>[],
          'files': [
            {'status': 'modified'},
          ],
        }),
        isEmpty,
      );
    });
  });

  group('upstreamCommitsFrom', () {
    Map<String, dynamic> withCommits(List<String> subjects, {int? total}) => {
      'commits': [
        for (final s in subjects)
          {
            'commit': {'message': '$s\n\nbody line'},
          },
      ],
      'total_commits': ?total,
    };

    test('keeps first lines and drops merge commits', () {
      final out = upstreamCommitsFrom(
        withCommits([
          'Reset for version v1.2.3',
          'Merge pull request #1',
          'Fix a thing',
        ]),
      );
      expect(out, contains('- Reset for version v1.2.3'));
      expect(out, contains('- Fix a thing'));
      expect(out, isNot(contains('Merge pull request')));
    });

    test('says when the compare page did not carry every commit', () {
      final out = upstreamCommitsFrom(withCommits(['One'], total: 260));
      expect(out, contains('and 259 more commits'));
    });
  });

  group('upstreamPatchesFrom', () {
    Map<String, dynamic> compare(List<Map<String, dynamic>> files) => {
      'commits': <Object?>[],
      'files': files,
    };

    test('carries the patches of bound-crate files only', () {
      final out = upstreamPatchesFrom(
        compare([
          {
            'filename': 'rust/protocol/src/timestamp.rs',
            'patch':
                '@@ -34,6 +34,28 @@\n+impl TryFrom<SystemTime> for Timestamp {',
          },
          {'filename': 'rust/net/src/chat.rs', 'patch': '@@ -1 +1 @@\n+net'},
        ]),
        crates: _crates,
      );
      expect(out, contains('### rust/protocol/src/timestamp.rs\n```diff\n'));
      expect(out, contains('impl TryFrom<SystemTime> for Timestamp'));
      expect(out, isNot(contains('rust/net/src/chat.rs')));
    });

    // Named and not explained: a model shown only the path would otherwise
    // reach for a reason.
    test('names a bound file whose patch the payload does not carry', () {
      final out = upstreamPatchesFrom(
        compare([
          {'filename': 'rust/core/src/big.rs'},
        ]),
        crates: _crates,
      );
      expect(out, contains('### rust/core/src/big.rs'));
      expect(out, contains('carries no patch'));
    });

    test('cuts a long patch on a line boundary and says so', () {
      final long = [for (var i = 0; i < 4000; i++) '+line $i'].join('\n');
      final out = upstreamPatchesFrom(
        compare([
          {'filename': 'rust/core/src/big.rs', 'patch': long},
        ]),
        crates: _crates,
      );
      expect(out, contains('(cut at 24000 characters'));
      expect(out, isNot(contains('+line 3999')));
    });

    test('is empty with no crates or no bound file', () {
      final payload = compare([
        {'filename': 'rust/net/src/chat.rs', 'patch': '+x'},
      ]);
      expect(upstreamPatchesFrom(payload, crates: const []), isEmpty);
      expect(upstreamPatchesFrom(payload, crates: _crates), isEmpty);
    });
  });

  group('local patches for a capped compare', () {
    const diff =
        'diff --git a/rust/core/src/kem.rs b/rust/core/src/kem.rs\n'
        'index 1111111..2222222 100644\n'
        '--- a/rust/core/src/kem.rs\n'
        '+++ b/rust/core/src/kem.rs\n'
        '@@ -1,2 +1,3 @@\n'
        ' fn check() {\n'
        '+    refuse_unreduced();\n'
        ' }\n'
        'diff --git a/rust/protocol/src/session.rs b/rust/protocol/src/session.rs\n'
        'new file mode 100644\n'
        'index 0000000..3333333\n'
        '--- /dev/null\n'
        '+++ b/rust/protocol/src/session.rs\n'
        '@@ -0,0 +1 @@\n'
        '+pub fn refuse_reflected() {}\n'
        'diff --git a/rust/core/src/old.rs b/rust/core/src/new.rs\n'
        'similarity index 90%\n'
        'rename from rust/core/src/old.rs\n'
        'rename to rust/core/src/new.rs\n'
        '@@ -1 +1 @@\n'
        '-a\n'
        '+b\n';

    test('reads each file of a git diff the way the compare API lists it', () {
      final out = patchesFromGitDiff(diff);
      expect(out.keys, [
        'rust/core/src/kem.rs',
        'rust/protocol/src/session.rs',
        'rust/core/src/new.rs',
      ]);
      expect(out['rust/core/src/kem.rs']!.status, 'modified');
      expect(
        out['rust/core/src/kem.rs']!.patch,
        '@@ -1,2 +1,3 @@\n fn check() {\n+    refuse_unreduced();\n }',
      );
      expect(out['rust/protocol/src/session.rs']!.status, 'added');
      expect(out['rust/core/src/new.rs']!.status, 'renamed');
      expect(out['rust/core/src/new.rs']!.previous, 'rust/core/src/old.rs');
    });

    // The shape of a 305-file range: 300 files, the bound ones listed with
    // no patch, one past the cap not listed at all.
    test(
      'fills the patches the payload dropped and adds files past its cap',
      () {
        final json = <String, dynamic>{
          'commits': <Object?>[],
          'files': [
            {'filename': 'rust/core/src/kem.rs', 'status': 'modified'},
            for (var i = 0; i < 299; i++)
              {'filename': 'node/f$i.ts', 'status': 'modified'},
          ],
        };
        expect(needsLocalPatches(json, crates: _crates), isTrue);
        final out = withLocalPatches(
          json,
          patchesFromGitDiff(diff),
          crates: _crates,
        );
        final files = (out['files'] as List).cast<Map<String, dynamic>>();
        expect(files.first['patch'], contains('refuse_unreduced'));
        expect(
          files.where((f) => f['filename'] == 'rust/protocol/src/session.rs'),
          hasLength(1),
        );
        expect(out[boundFilesCompleteKey], isTrue);
        // The original payload is left as it was.
        expect((json['files'] as List).first, isNot(contains('patch')));

        final patches = upstreamPatchesFrom(out, crates: _crates);
        expect(patches, contains('refuse_reflected'));
        expect(patches, isNot(contains('carries no patch')));
        expect(
          upstreamFilesFrom(out, crates: _crates),
          startsWith(
            'TRUNCATED — this is only part of what the range touches. Nothing '
            'below supports a claim that some path was NOT changed — except in '
            'the crates this package builds',
          ),
        );
      },
    );

    // A diff that came back empty, or named its files otherwise, must not let
    // the file list vouch for the bound crates.
    test(
      'claims the bound files complete only when the diff read them all',
      () {
        final json = <String, dynamic>{
          'files': [
            {'filename': 'rust/core/src/kem.rs'},
            {'filename': 'rust/core/src/other.rs'},
          ],
        };
        final partial = withLocalPatches(
          json,
          patchesFromGitDiff(diff),
          crates: _crates,
        );
        expect(partial, isNot(contains(boundFilesCompleteKey)));
        expect(
          withLocalPatches(json, const {}, crates: _crates),
          isNot(contains(boundFilesCompleteKey)),
        );
        final noPrefix = patchesFromGitDiff(
          diff.replaceAll(' a/', ' ').replaceAll(' b/', ' '),
        );
        expect(
          withLocalPatches(json, noPrefix, crates: _crates),
          isNot(contains(boundFilesCompleteKey)),
        );
      },
    );

    test('a small compare with every bound patch needs nothing', () {
      final json = <String, dynamic>{
        'files': [
          {'filename': 'rust/core/src/kem.rs', 'patch': '+x'},
          {'filename': 'node/a.ts'},
        ],
      };
      expect(needsLocalPatches(json, crates: _crates), isFalse);
      expect(needsLocalPatches(json, crates: const []), isFalse);
    });

    test('tells tests and test support from shipped code', () {
      expect(isTestPath('rust/protocol/tests/session.rs'), isTrue);
      expect(isTestPath('rust/protocol/test-support/src/stores.rs'), isTrue);
      expect(isTestPath('rust/core/benches/x.rs'), isTrue);
      expect(isTestPath('rust/core/src/session_tests.rs'), isTrue);
      expect(isTestPath('rust/protocol/src/session.rs'), isFalse);
      expect(isTestPath('rust/protocol/src/testing_mode.rs'), isFalse);
    });

    test('ranks source, then the rest, then tests, then documentation', () {
      expect(patchRank('rust/protocol/src/session.rs'), 0);
      expect(patchRank('src/encoding.rs'), 0);
      expect(patchRank('rust/protocol/Cargo.toml'), 1);
      expect(patchRank('build.rs'), 1);
      expect(patchRank('rust/protocol/tests/session.rs'), 2);
      expect(patchRank('CHANGELOG.md'), 3);
      expect(patchRank('src/proofs.rs'), 0);
      expect(patchRank('rust/zk/src/proofs/range.rs'), 0);
      for (final unread in [
        '.github/workflows/test.yml',
        '.gitignore',
        'Cargo.lock',
        'LICENSE-MIT',
        'proofs/fstar/models/Spec.fst',
        'proofs/README.md',
      ]) {
        expect(patchRank(unread), isNull, reason: unread);
      }
    });

    // A git dependency's own range is ranged over the whole repository: its
    // workflows must not take the budget its code needs, nor the reader's eye.
    test('leaves out what no build of a whole repository reads', () {
      final out = upstreamPatchesFrom(
        {
          'files': [
            {'filename': '.github/workflows/test.yml', 'patch': '+ci'},
            {'filename': 'Cargo.lock', 'patch': '+locked'},
            {'filename': 'src/v1/chunked.rs', 'patch': '+refuse_downgrade()'},
          ],
        },
        crates: const [(name: 'ratchet', version: '1.7.0', dir: '')],
      );
      expect(out, startsWith('### src/v1/chunked.rs'));
      expect(out, isNot(contains('+ci')));
      expect(out, isNot(contains('+locked')));
      expect(out, contains('(2 changed file(s) that no build of those crates'));
      expect(out, isNot(contains('more changed file(s)')));
    });

    test('shows the crate root first, then the smallest patches', () {
      final ordered = orderedForPatches([
        {'filename': 'src/encoding/gf.rs', 'patch': 'x' * 900},
        {'filename': 'src/kdf.rs', 'patch': 'x' * 100},
        {'filename': 'tests/t.rs', 'patch': 'x'},
        {'filename': 'src/lib.rs', 'patch': 'x' * 5000},
        {'filename': 'Cargo.toml', 'patch': 'x'},
        {'filename': 'src/chain.rs', 'patch': 'x' * 100},
      ]);
      expect(
        [for (final f in ordered) f['filename']],
        [
          'src/lib.rs',
          'src/kdf.rs',
          'src/chain.rs',
          'src/encoding/gf.rs',
          'Cargo.toml',
          'tests/t.rs',
        ],
      );
    });

    // In file order the budget ran out on `src/` while tests were shown.
    test('shows the code before its tests when the budget runs out', () {
      final big = [for (var i = 0; i < 2000; i++) '+test line $i'].join('\n');
      final out = upstreamPatchesFrom({
        'files': [
          for (var i = 0; i < 5; i++)
            {'filename': 'rust/core/tests/t$i.rs', 'patch': big},
          {'filename': 'rust/core/src/kem.rs', 'patch': '+refuse()'},
        ],
      }, crates: _crates);
      expect(
        out.indexOf('rust/core/src/kem.rs'),
        lessThan(out.indexOf('t0.rs')),
      );
      expect(out, contains('+refuse()'));
      expect(out, contains('not shown'));
    });
  });

  group('lockfileChangesFrom', () {
    String lock(List<String> packages) =>
        '# This file is automatically @generated by Cargo.\n'
        'version = 4\n'
        '\n${packages.join('\n')}';
    String reg(String name, String version) =>
        '[[package]]\n'
        'name = "$name"\n'
        'version = "$version"\n'
        'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
        'checksum = "00"\n'
        'dependencies = [\n "other",\n]\n';
    String git(String name, String version, String repo, String rev) =>
        '[[package]]\n'
        'name = "$name"\n'
        'version = "$version"\n'
        'source = "git+https://github.com/$repo?tag=v$version#$rev"\n';
    const own = '[[package]]\nname = "wrapper_frb"\nversion = "7.0.0"\n';

    test('names moves, additions, removals and the git dependencies', () {
      final before = lock([
        own,
        git('upstream-core', '0.1.0', 'owner/upstream', 'aaaaaaa1111'),
        git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
        reg('libc', '0.2.189'),
        reg('rand_core', '0.6.4'),
        reg('rand_core', '0.9.3'),
        reg('gone', '1.0.0'),
        reg('same', '2.0.0'),
      ]);
      final after = lock([
        own.replaceFirst('7.0.0', '7.0.1'),
        git('upstream-core', '0.1.0', 'owner/upstream', 'bbbbbbb2222'),
        git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
        reg('libc', '0.2.191'),
        reg('rand_core', '0.6.4'),
        reg('rand_core', '0.9.5'),
        reg('fresh', '0.1.0'),
        reg('same', '2.0.0'),
      ]);
      final out = lockfileChangesFrom(before, after);
      expect(
        out,
        contains(
          '- `upstream-core` 0.1.0 (owner/upstream @bbbbbbb), '
          'was 0.1.0 (owner/upstream @aaaaaaa)',
        ),
      );
      expect(
        out,
        contains(
          '- `ratchet` 1.6.0 (owner/ratchet @06959b4), '
          'unchanged',
        ),
      );
      expect(out, contains('Registry crates that moved (2):'));
      expect(out, contains('- `libc` 0.2.189 → 0.2.191'));
      expect(out, contains('- `rand_core` 0.6.4, 0.9.3 → 0.6.4, 0.9.5'));
      expect(out, contains('Registry crates added (1):\n- `fresh` 0.1.0'));
      expect(out, contains('Registry crates removed (1):\n- `gone` 1.0.0'));
      expect(out, isNot(contains('same')));
      // The workspace's own crate is not a dependency move.
      expect(out, isNot(contains('wrapper_frb')));
    });

    test('says (none) for an empty block rather than leaving it out', () {
      final before = lock([reg('libc', '0.2.189')]);
      final after = lock([reg('libc', '0.2.191')]);
      final out = lockfileChangesFrom(before, after);
      expect(out, contains('Registry crates added (0):\n(none)'));
      expect(out, contains('Registry crates removed (0):\n(none)'));
    });

    // The paragraph is the lockfile's, not the model's: every move named, the
    // upstream repository's own crates left to the entry, and a git dependency
    // from another repository stated even when it stayed put.
    test('writes the third-party paragraph itself', () {
      final before = lock([
        git('upstream-core', '0.1.0', 'owner/upstream', 'aaaaaaa1111'),
        git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
        reg('libc', '0.2.189'),
        reg('rand_core', '0.6.4'),
        reg('rand_core', '0.9.3'),
        reg('sha2', '0.11.0'),
      ]);
      final after = lock([
        git('upstream-core', '0.1.0', 'owner/upstream', 'bbbbbbb2222'),
        git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
        reg('libc', '0.2.191'),
        reg('rand_core', '0.6.4'),
        reg('rand_core', '0.9.5'),
        reg('sha2', '0.11.1'),
      ]);
      expect(
        thirdPartyParagraphFrom(before, after, upstreamRepo: 'owner/upstream'),
        'Third-party crates move with it: `libc` 0.2.191, `rand_core` 0.9.5 '
        'and `sha2` 0.11.1. None is added or removed. `ratchet` stays at '
        '1.6.0 (`06959b4`).',
      );
    });

    test('names additions, removals and a git dependency that moved', () {
      final before = lock([
        git('ratchet', '1.5.3', 'owner/ratchet', 'ccccccc3333'),
        reg('gone', '1.0.0'),
      ]);
      final after = lock([
        git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
        reg('fresh', '0.1.0'),
      ]);
      expect(
        thirdPartyParagraphFrom(before, after, upstreamRepo: 'owner/upstream'),
        'No third-party crate moves with it. New to the graph: `fresh` 0.1.0. '
        'Gone from it: `gone` 1.0.0. `ratchet` moves from 1.5.3 (`ccccccc`) '
        'to 1.6.0 (`06959b4`).',
      );
    });

    // A new major beside one a dependent still uses is not a move: "move with
    // it: `macro-lib` 0.5.0 … None is added or removed" read as 0.3.7 gone.
    test('says a version joined beside one that stays', () {
      final before = lock([reg('macro-lib', '0.3.7'), reg('libc', '0.2.189')]);
      final after = lock([
        reg('macro-lib', '0.3.7'),
        reg('macro-lib', '0.5.0'),
        reg('libc', '0.2.191'),
      ]);
      expect(
        thirdPartyParagraphFrom(before, after, upstreamRepo: 'owner/upstream'),
        'Third-party crates move with it: `libc` 0.2.191. A second version '
        'joins the graph beside one that stays: `macro-lib` 0.5.0 beside 0.3.7.',
      );
      final out = lockfileChangesFrom(before, after);
      expect(out, contains('- `macro-lib` 0.5.0 added beside 0.3.7'));
      expect(out, contains('- `libc` 0.2.189 → 0.2.191'));
    });

    test('only a version beside another: nothing moved, nothing else said', () {
      final before = lock([reg('macro-lib', '0.3.7')]);
      final after = lock([
        reg('macro-lib', '0.3.7'),
        reg('macro-lib', '0.5.0'),
      ]);
      expect(
        thirdPartyParagraphFrom(before, after, upstreamRepo: 'owner/upstream'),
        'No third-party crate moves with it. A second version joins the graph '
        'beside one that stays: `macro-lib` 0.5.0 beside 0.3.7.',
      );
    });

    // With a registry upstream source the upstream crates are registry crates
    // too, and they are the entry's subject: listed apart in the prompt, and
    // never in the third-party paragraph.
    test('keeps registry upstream crates out of the third-party lists', () {
      final before = lock([
        reg('upstream-core', '0.9.0'),
        reg('upstream-traits', '0.6.0'),
        reg('libc', '0.2.189'),
      ]);
      final after = lock([
        reg('upstream-core', '0.9.1'),
        reg('upstream-traits', '0.6.0'),
        reg('upstream-macros', '0.1.0'),
        reg('libc', '0.2.191'),
      ]);
      const upstream = {'upstream-core', 'upstream-traits', 'upstream-macros'};
      final out = lockfileChangesFrom(before, after, upstream: upstream);
      expect(
        out,
        contains(
          'Upstream crates, from the registry:\n'
          '- `upstream-core` 0.9.0 → 0.9.1\n'
          '- `upstream-macros` 0.1.0, added',
        ),
      );
      expect(
        out,
        contains('Registry crates that moved (1):\n- `libc` 0.2.189 → 0.2.191'),
      );
      expect(out, contains('Registry crates added (0):\n(none)'));
      expect(
        thirdPartyParagraphFrom(
          before,
          after,
          upstreamRepo: 'owner/upstream',
          upstream: upstream,
        ),
        'Third-party crates move with it: `libc` 0.2.191. None is added or '
        'removed.',
      );
    });

    test('a bump that moves only upstream crates says no third party did', () {
      final before = lock([
        reg('upstream-core', '0.9.0'),
        reg('libc', '0.2.191'),
      ]);
      final after = lock([
        reg('upstream-core', '0.9.1'),
        reg('libc', '0.2.191'),
      ]);
      expect(
        thirdPartyParagraphFrom(
          before,
          after,
          upstreamRepo: 'owner/upstream',
          upstream: {'upstream-core'},
        ),
        'No third-party crate moves with it. None is added or removed.',
      );
    });

    // Run after the bump is committed, the two sides are equal; no section is
    // better than one saying nothing moved.
    test('is empty when nothing moved', () {
      final same = lock([
        git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
        reg('libc', '0.2.191'),
      ]);
      expect(lockfileChangesFrom(same, same), isEmpty);
      expect(
        thirdPartyParagraphFrom(same, same, upstreamRepo: 'owner/upstream'),
        isEmpty,
      );
    });
  });

  group('releaseMovesFrom', () {
    String own(String name, List<String> dependencies) =>
        '[[package]]\nname = "$name"\nversion = "7.0.0"\ndependencies = [\n'
        '${dependencies.map((d) => ' "$d",\n').join()}]\n';
    String reg(String name, String version) =>
        '[[package]]\n'
        'name = "$name"\n'
        'version = "$version"\n'
        'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
        'dependencies = [\n "deep",\n]\n';
    String git(String name, String rev) =>
        '[[package]]\n'
        'name = "$name"\n'
        'version = "0.1.0"\n'
        'source = "git+https://github.com/owner/upstream?tag=v1#$rev"\n';

    test('counts every move and names the direct ones and the C code', () {
      final moves = releaseMovesFrom(
        [
          own('wrapper_frb', ['direct', 'dropped', 'upstream-core']),
          reg('direct', '1.0.0'),
          reg('dropped', '1.0.0'),
          reg('deep', '1.0.0'),
          reg('openssl-src', '300.5.4+3.5.4'),
          reg('unused-sys', '0.1.0'),
          reg('same', '2.0.0'),
          git('upstream-core', 'aaaaaaa1111'),
        ].join('\n'),
        [
          // A crate with two versions in the graph is listed with its number.
          own('wrapper_frb', ['direct', 'fresh 0.1.0', 'upstream-core']),
          reg('direct', '1.1.0'),
          reg('deep', '1.0.1'),
          reg('fresh', '0.1.0'),
          reg('openssl-src', '400.1.0+4.1.0'),
          reg('same', '2.0.0'),
          git('upstream-core', 'bbbbbbb2222'),
        ].join('\n'),
        crateName: 'wrapper_frb',
        upstream: {'upstream-core'},
      );
      expect(moves.total, 7);
      expect(
        [for (final (:name, :change) in moves.notable) '$name $change'],
        [
          'direct 1.0.0 → 1.1.0',
          'dropped removed (was 1.0.0)',
          'fresh 0.1.0, added',
          'openssl-src 300.5.4+3.5.4 → 400.1.0+4.1.0',
          'unused-sys removed (was 0.1.0)',
        ],
      );
    });

    test('names a crate from git by its commit', () {
      final moves = releaseMovesFrom(
        [
          own('wrapper_frb', ['forked']),
          git('forked', 'aaaaaaa1111'),
        ].join('\n'),
        [
          own('wrapper_frb', ['forked']),
          git('forked', 'bbbbbbb2222'),
        ].join('\n'),
        crateName: 'wrapper_frb',
      );
      expect(
        moves.notable.single.change,
        '0.1.0 (owner/upstream @aaaaaaa) → 0.1.0 (owner/upstream @bbbbbbb)',
      );
    });

    test('takes only its own list for the direct dependencies', () {
      // The stanza before it, and one without a list, must lend it nothing.
      final lock = [
        own('other_frb', ['deep']),
        '[[package]]\nname = "wrapper_frb"\nversion = "7.0.0"\n',
        reg('deep', '1.0.0'),
      ].join('\n');
      final moves = releaseMovesFrom(
        lock,
        lock.replaceFirst(
          'name = "deep"\nversion = "1.0.0"',
          'name = "deep"\nversion = "1.0.1"',
        ),
        crateName: 'wrapper_frb',
      );
      expect(moves.total, 1);
      expect(moves.notable, isEmpty);
    });

    test('reports nothing when nothing moved', () {
      final lock = [
        own('wrapper_frb', ['deep']),
        reg('deep', '1.0.0'),
        git('upstream-core', 'aaaaaaa1111'),
      ].join('\n');
      final moves = releaseMovesFrom(lock, lock, crateName: 'wrapper_frb');
      expect(moves.total, 0);
      expect(moves.notable, isEmpty);
    });
  });

  group('insertChangelogEntry places the upstream Highlights line', () {
    // The shape of v0.105.0's pull request: the release window already carried
    // two headline bullets, one of them multi-line, and the previous bump's
    // default line below them. The line went in ABOVE the headlines, against
    // the documented order, and was moved back by hand.
    const window = '''
## [Unreleased]

### For Users

#### ✨ Highlights

- **A failed call throws a coded exception** —
  **(breaking)** see Changed (Breaking)
- **Async calls no longer hang** — see Fixed
- **openmls v0.104.0** — internal/dependency update, no public-API impact

#### Changed

- **The v0.104.0 bump leaves the surface unchanged** — detail

  Third-party crates move with it.
- **Another change** — detail

#### Fixed

- **A fix** — detail

## [7.4.1] - 2026-09-29

- Prior release
''';

    test('goes after the headline bullets, in place of the old default', () {
      final out = insertChangelogEntry(
        currentChangelog: window,
        nativeHighlight: defaultHighlightFor('v0.105.0'),
        changed: '- **The v0.105.0 bump** — detail',
      );
      final lines = out.split('\n');
      final headline = lines.indexOf(
        '- **Async calls no longer hang** — see Fixed',
      );
      final upstream = lines.indexOf('- ${defaultHighlightFor('v0.105.0')}');
      expect(upstream, headline + 1);
      expect(lines[upstream + 1], isEmpty);
      expect(out, isNot(contains('v0.104.0** — internal')));
    });

    test('goes above the crate line once stage 1 has stamped one', () {
      final out = insertChangelogEntry(
        currentChangelog: window.replaceFirst(
          '- **openmls v0.104.0** — internal/dependency update, no public-API impact',
          '- **openmls_frb v7.1.0** — Rust FFI bindings',
        ),
        nativeHighlight: defaultHighlightFor('v0.105.0'),
        changed: '- **The v0.105.0 bump** — detail',
      );
      final lines = out.split('\n');
      final upstream = lines.indexOf('- ${defaultHighlightFor('v0.105.0')}');
      expect(
        lines[upstream - 1],
        '- **Async calls no longer hang** — see Fixed',
      );
      expect(
        lines[upstream + 1],
        '- **openmls_frb v7.1.0** — Rust FFI bindings',
      );
    });

    // Bumps accumulate between releases; each reads after the one before it.
    test('files the Changed entry last in its block', () {
      final out = insertChangelogEntry(
        currentChangelog: window,
        nativeHighlight: defaultHighlightFor('v0.105.0'),
        changed: '- **The v0.105.0 bump** — detail',
      );
      expect(
        out,
        contains(
          '- **Another change** — detail\n'
          '- **The v0.105.0 bump** — detail\n'
          '\n'
          '#### Fixed',
        ),
      );
      expect(
        out.indexOf('The v0.104.0 bump'),
        lessThan(out.indexOf('The v0.105.0 bump')),
      );
    });

    test('fills an empty Highlights block', () {
      final out = insertChangelogEntry(
        currentChangelog: window.replaceFirst(
          RegExp(r'- \*\*A failed call[\s\S]*?impact\n\n'),
          '',
        ),
        nativeHighlight: defaultHighlightFor('v0.105.0'),
        changed: '- **The v0.105.0 bump** — detail',
      );
      expect(
        out,
        contains(
          '#### ✨ Highlights\n'
          '\n'
          '- ${defaultHighlightFor('v0.105.0')}\n'
          '\n'
          '#### Changed',
        ),
      );
    });

    // The shape of v0.105.2's pull request: the previous bump's default was
    // the block's only line. Dropping it left the blank line from either side
    // of it, the new line went in above both, and `#### Changed` ended up two
    // blank lines below it — removed by hand.
    test('replaces a lone default, one blank line each side', () {
      final out = insertChangelogEntry(
        currentChangelog: window.replaceFirst(
          RegExp(r'- \*\*A failed call[\s\S]*?see Fixed\n'),
          '',
        ),
        nativeHighlight: defaultHighlightFor('v0.105.0'),
        changed: '- **The v0.105.0 bump** — detail',
      );
      expect(
        out,
        contains(
          '#### ✨ Highlights\n'
          '\n'
          '- ${defaultHighlightFor('v0.105.0')}\n'
          '\n'
          '#### Changed',
        ),
      );
      expect(out, isNot(contains('v0.104.0** — internal')));
    });

    // A project that has never released has no version heading below
    // [Unreleased]; the link references end the section instead.
    test('stops at the link references when no release follows', () {
      const unreleasedOnly = '''
## [Unreleased]

### For Users

#### Changed

- **First change** — detail

[Unreleased]: https://github.com/owner/repo/commits/main
''';
      final out = insertChangelogEntry(
        currentChangelog: unreleasedOnly,
        nativeHighlight: defaultHighlightFor('v0.1.0'),
        changed: '- **The bump** — detail',
      );
      expect(
        out,
        contains(
          '- **First change** — detail\n'
          '- **The bump** — detail\n'
          '\n'
          '[Unreleased]: https://github.com/owner/repo/commits/main',
        ),
      );
      expect(
        out,
        contains('#### ✨ Highlights\n\n- ${defaultHighlightFor('v0.1.0')}'),
      );
    });
  });
}

/// Whether an update could be merged unread: the rule, blocker by blocker.
///
/// Every case that should block is written out, because each one guards a
/// SILENT failure: a rule that stops blocking something still says "eligible",
/// and nothing downstream checks it.
void _mergeEligibilityTests() {
  group('isVersionOnlyPatch', () {
    // A crate's version constant, as a release script bumps it.
    test('passes a bumped version constant', () {
      expect(
        isVersionOnlyPatch(
          '@@ -6,4 +6,4 @@\n'
          ' // The value of this constant is updated by the release script\n'
          ' // and should not be modified by hand\n'
          ' \n'
          '-pub const VERSION: &str = "0.105.2";\n'
          '+pub const VERSION: &str = "0.105.4";',
        ),
        isTrue,
      );
    });

    test('passes a manifest version', () {
      expect(
        isVersionOnlyPatch(
          '@@ -1,4 +1,4 @@\n'
          ' [package]\n'
          ' name = "upstream-core"\n'
          '-version = "0.1.0"\n'
          '+version = "0.1.1"\n'
          ' edition = "2024"',
        ),
        isTrue,
      );
    });

    // The case the quoting rule exists for: a protocol version is an integer,
    // and moving it changes what goes on the wire.
    test('blocks an integer protocol version', () {
      expect(
        isVersionOnlyPatch(
          '@@ -1,3 +1,3 @@\n'
          '-pub const CIPHERTEXT_MESSAGE_CURRENT_VERSION: u8 = 4;\n'
          '+pub const CIPHERTEXT_MESSAGE_CURRENT_VERSION: u8 = 5;',
        ),
        isFalse,
      );
    });

    test('blocks a quoted version on a line that does not say version', () {
      expect(isVersionOnlyPatch('-other = "1.2.3"\n+other = "1.2.4"'), isFalse);
    });

    test('blocks a version line that changes anything else as well', () {
      expect(
        isVersionOnlyPatch(
          '-pub const VERSION: &str = "0.1.0"; // old\n'
          '+pub const VERSION: &str = "0.2.0"; // new',
        ),
        isFalse,
      );
    });

    test('blocks a version bump next to a code change', () {
      expect(
        isVersionOnlyPatch(
          '-pub const VERSION: &str = "0.1.0";\n'
          '+pub const VERSION: &str = "0.2.0";\n'
          '-    max_archived: 40,\n'
          '+    max_archived: 3,',
        ),
        isFalse,
      );
    });

    test('blocks additions or removals alone', () {
      expect(isVersionOnlyPatch('+version = "0.1.0"'), isFalse);
      expect(isVersionOnlyPatch('-version = "0.1.0"'), isFalse);
      expect(isVersionOnlyPatch('@@ -1 +1 @@\n context'), isFalse);
    });

    // A toolchain floor, not the crate's version: raising it is what the MSRV
    // check fails on, and what an agent may not touch.
    test('blocks a rust-version', () {
      expect(
        isVersionOnlyPatch(
          '-rust-version = "1.93.1"\n+rust-version = "1.95.0"',
        ),
        isFalse,
      );
    });

    test('blocks a patch that changes nothing', () {
      expect(
        isVersionOnlyPatch('-version = "0.1.0"\n+version = "0.1.0"'),
        isFalse,
      );
    });
  });

  group('mergeEligibilityFrom', () {
    String lock(List<String> packages) =>
        '# This file is automatically @generated by Cargo.\n'
        'version = 4\n'
        '\n${packages.join('\n')}';
    String reg(String name, String version) =>
        '[[package]]\n'
        'name = "$name"\n'
        'version = "$version"\n'
        'source = "registry+https://github.com/rust-lang/crates.io-index"\n';
    String git(String name, String version, String repo, String rev) =>
        '[[package]]\n'
        'name = "$name"\n'
        'version = "$version"\n'
        'source = "git+https://github.com/$repo?tag=v$version#$rev"\n';
    Map<String, dynamic> file(
      String name, {
      String status = 'modified',
      String? patch,
      String? previous,
    }) => {
      'filename': name,
      'status': status,
      'patch': ?patch,
      'previous_filename': ?previous,
    };
    const versionBump =
        '-pub const VERSION: &str = "0.1.0";\n'
        '+pub const VERSION: &str = "0.1.1";';
    final lockBefore = lock([
      git('upstream-core', '0.1.0', 'owner/upstream', 'aaaaaaa1111'),
      git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
      reg('libc', '0.2.189'),
    ]);
    final lockAfter = lock([
      git('upstream-core', '0.1.0', 'owner/upstream', 'bbbbbbb2222'),
      git('ratchet', '1.6.0', 'owner/ratchet', '06959b47'),
      reg('libc', '0.2.189'),
    ]);

    String manifest(String rustVersion) =>
        '[package]\n'
        'name = "wrapper_frb"\n'
        'rust-version = "$rustVersion"\n'
        '\n'
        '[dependencies]\n'
        'upstream-core = { git = "https://github.com/owner/upstream", '
        'tag = "v0.1.1" }\n';

    MergeEligibility decide({
      String? codegen = 'unchanged',
      Object? files = const <Object?>[],
      bool compareRead = true,
      bool approximate = false,
      List<UpstreamCrate> crates = _crates,
      String? before,
      String? after,
      bool lockRead = true,
      String rustBefore = '1.93.1',
      String rustAfter = '1.93.1',
      bool manifestRead = true,
      Set<String> upstream = const {},
      bool prerelease = false,
    }) => mergeEligibilityFrom(
      codegenResult: codegen,
      compare: compareRead ? {'files': files} : null,
      approximateRange: approximate,
      crates: crates,
      lockBefore: lockRead ? before ?? lockBefore : null,
      lockAfter: lockRead ? after ?? lockAfter : null,
      manifestBefore: manifestRead ? manifest(rustBefore) : null,
      manifestAfter: manifestRead ? manifest(rustAfter) : null,
      upstreamRepo: 'owner/upstream',
      upstream: upstream,
      prerelease: prerelease,
    );

    final versionOnly = [
      file('rust/core/src/version.rs', patch: versionBump),
      file('README.md', patch: '-old\n+new'),
      file('bridge/node/index.ts', patch: '-a\n+b'),
    ];

    test('passes a range that moved only a version string', () {
      final verdict = decide(files: versionOnly);
      expect(verdict.blockers, isEmpty);
      expect(verdict.eligible, isTrue);
    });

    test('blocks a pre-release', () {
      expect(
        decide(files: versionOnly, prerelease: true).blockers.single,
        contains('pre-release'),
      );
    });

    // `make check-msrv` raised it: every contributor building from source on
    // the old toolchain is dropped, and the repair may not touch it.
    test('blocks a raised minimum Rust version, naming both', () {
      expect(
        decide(files: versionOnly, rustAfter: '1.95.0').blockers.single,
        'the minimum Rust version moves from 1.93.1 to 1.95.0',
      );
    });

    // Anything missing blocks; nothing missing is ever a pass.
    test('blocks an unreadable manifest', () {
      expect(
        decide(files: versionOnly, manifestRead: false).blockers.single,
        contains('`rust/Cargo.toml` could not be read'),
      );
    });

    test('blocks a moved FFI surface', () {
      expect(
        decide(files: versionOnly, codegen: 'changed').blockers.single,
        contains('FFI surface moved'),
      );
    });

    // `--codegen not-run` reaches the function as null: unknown is not fine.
    test('blocks bindings that were not regenerated', () {
      expect(
        decide(files: versionOnly, codegen: null).blockers.single,
        contains('not regenerated'),
      );
    });

    test('blocks a range that could not be read', () {
      expect(
        decide(compareRead: false).blockers.single,
        contains('could not be read'),
      );
    });

    test('blocks an approximate range', () {
      expect(
        decide(files: versionOnly, approximate: true).blockers.single,
        contains('approximate'),
      );
    });

    test('blocks a file list at the API cap', () {
      final full = [
        for (var i = 0; i < 300; i++) file('docs/page$i.md', patch: '-a\n+b'),
      ];
      expect(decide(files: full).blockers.single, contains('300 files'));
    });

    test('blocks unknown crates, without guessing which files are theirs', () {
      expect(
        decide(files: versionOnly, crates: const []).blockers.single,
        contains('crates this package builds are unknown'),
      );
    });

    test('blocks a code change in a crate this package builds, by name', () {
      final blockers = decide(
        files: [
          file('rust/core/src/version.rs', patch: versionBump),
          file(
            'rust/protocol/src/session.rs',
            patch: '-    max_archived: 40,\n+    max_archived: 3,',
          ),
        ],
      ).blockers;
      expect(blockers.single, contains('more than a version string'));
      expect(blockers.single, contains('`rust/protocol/src/session.rs`'));
      expect(blockers.single, isNot(contains('version.rs')));
    });

    test('blocks a file added to, or removed from, such a crate', () {
      for (final status in ['added', 'removed']) {
        expect(
          decide(
            files: [
              file('rust/protocol/src/new.rs', status: status, patch: '+x'),
            ],
          ).blockers.single,
          contains('`rust/protocol/src/new.rs`'),
          reason: status,
        );
      }
    });

    test('blocks a file renamed into such a crate', () {
      expect(
        decide(
          files: [
            file(
              'rust/protocol/src/moved.rs',
              status: 'renamed',
              previous: 'elsewhere/moved.rs',
            ),
          ],
        ).blockers.single,
        contains('`rust/protocol/src/moved.rs`'),
      );
    });

    test('blocks such a file when the payload carries no patch to check', () {
      expect(
        decide(files: [file('rust/core/src/big.rs')]).blockers.single,
        contains('`rust/core/src/big.rs`'),
      );
    });

    test('blocks a third-party crate that moved, naming it', () {
      final blocker = decide(
        files: versionOnly,
        after: lockAfter.replaceFirst('0.2.189', '0.2.191'),
      ).blockers.single;
      expect(blocker, contains('third-party crates move'));
      expect(blocker, contains('`libc` 0.2.189 → 0.2.191'));
    });

    test('blocks a third-party crate added or removed', () {
      expect(
        decide(
          files: versionOnly,
          after: '$lockAfter\n${reg('fresh', '0.1.0')}',
        ).blockers.single,
        contains('`fresh` added'),
      );
    });

    // With a registry upstream source, its own crates are the update.
    test('passes the upstream crates when they come from the registry', () {
      expect(
        decide(
          files: versionOnly,
          after: lockAfter.replaceFirst('0.2.189', '0.2.191'),
          upstream: const {'libc'},
        ).blockers,
        isEmpty,
      );
    });

    test('blocks a git dependency from another repository that moved', () {
      expect(
        decide(
          files: versionOnly,
          after: lockAfter.replaceFirst('06959b47', '1234567890'),
        ).blockers.single,
        contains('another repository moves: `ratchet`'),
      );
    });

    test('blocks a lockfile that could not be diffed', () {
      expect(
        decide(files: versionOnly, lockRead: false).blockers.single,
        contains('lockfile diff could not be read'),
      );
    });
  });

  group('eligibilityOutputsFor', () {
    test('writes both keys when eligible', () {
      expect(
        eligibilityOutputsFor(const MergeEligibility([])),
        'merge_eligible=true\nmerge_blockers=\n',
      );
    });

    test('writes both keys, the reasons on one line, when not', () {
      expect(
        eligibilityOutputsFor(
          const MergeEligibility(['the first\nreason', 'the second']),
        ),
        'merge_eligible=false\nmerge_blockers=the first reason; the second\n',
      );
    });
  });
}

void _updateEvidenceTests() {
  String lock(List<String> packages) =>
      '# This file is automatically @generated by Cargo.\n'
      'version = 4\n'
      '\n${packages.join('\n')}';
  String git(String name, String version, String repo, String rev) =>
      '[[package]]\n'
      'name = "$name"\n'
      'version = "$version"\n'
      'source = "git+https://github.com/$repo?tag=v$version#$rev"\n';
  String reg(String name, String version) =>
      '[[package]]\n'
      'name = "$name"\n'
      'version = "$version"\n'
      'source = "registry+https://github.com/rust-lang/crates.io-index"\n';
  const oldRev = 'fd320484dcec89004021e6fdc7481825f5f261fa';
  const newRev = '06959b4708f9b7b1e94d0f8cc835f3958c077e94';

  group('otherGitDepRangesFrom', () {
    // The case it exists for: a dependency of upstream's from a repository of
    // its own, which the upstream compare shows only as a version in a
    // manifest. Full revisions, because the compare is fetched by them.
    test('ranges a git dependency from another repository that moved', () {
      final deps = otherGitDepRangesFrom(
        lock([
          git('upstream-core', '0.1.0', 'owner/upstream', 'aaaaaaa1111'),
          git('ratchet', '1.5.3', 'owner/ratchet', oldRev),
          reg('libc', '0.2.189'),
        ]),
        lock([
          git('upstream-core', '0.1.1', 'owner/upstream', 'bbbbbbb2222'),
          git('ratchet', '1.6.0', 'owner/ratchet', newRev),
          reg('libc', '0.2.191'),
        ]),
        upstreamRepo: 'owner/upstream',
      );
      // Field by field: a record compares its list by identity.
      final range = deps.ranges.single;
      expect(range.crates, ['ratchet']);
      expect(range.repo, 'owner/ratchet');
      expect((range.was, range.now), (oldRev, newRev));
      expect((range.wasVersion, range.nowVersion), ('1.5.3', '1.6.0'));
      expect(deps.unranged, isEmpty);
    });

    test('leaves out upstream itself and what did not move', () {
      final before = lock([
        git('upstream-core', '0.1.0', 'Owner/Upstream', 'aaaaaaa1111'),
        git('ratchet', '1.6.0', 'owner/ratchet', newRev),
      ]);
      final after = lock([
        git('upstream-core', '0.1.1', 'owner/upstream', 'bbbbbbb2222'),
        git('ratchet', '1.6.0', 'owner/ratchet', newRev),
      ]);
      final deps = otherGitDepRangesFrom(
        before,
        after,
        upstreamRepo: 'owner/upstream',
      );
      expect(deps.ranges, isEmpty);
      expect(deps.unranged, isEmpty);
    });

    // One compare per repository and pair of revisions, not one per crate.
    test('ranges the crates of one repository once', () {
      final deps = otherGitDepRangesFrom(
        lock([
          git('dalek', '4.1.3', 'owner/dalek', oldRev),
          git('dalek-derive', '0.1.1', 'owner/dalek', oldRev),
        ]),
        lock([
          git('dalek', '4.1.4', 'owner/dalek', newRev),
          git('dalek-derive', '0.1.1', 'owner/dalek', newRev),
        ]),
        upstreamRepo: 'owner/upstream',
      );
      expect(deps.ranges.single.crates, ['dalek', 'dalek-derive']);
    });

    test('names what moved but has no range', () {
      String elsewhere(String version, String rev) =>
          '[[package]]\n'
          'name = "elsewhere"\n'
          'version = "$version"\n'
          'source = "git+https://example.org/elsewhere.git#$rev"\n';
      final deps = otherGitDepRangesFrom(
        lock([elsewhere('1.0.0', oldRev)]),
        lock([
          elsewhere('1.1.0', newRev),
          git('newcomer', '0.1.0', 'owner/newcomer', newRev),
        ]),
        upstreamRepo: 'owner/upstream',
      );
      expect(deps.ranges, isEmpty);
      expect(deps.unranged, hasLength(2));
      expect(deps.unranged, contains(contains('`newcomer` joins the graph')));
      // `_gitSource` reads any host; only GitHub has a compare to fetch.
      expect(
        deps.unranged,
        contains(contains('`elsewhere` is not one GitHub')),
      );
    });
  });

  group('gitDepRangeEvidenceFrom', () {
    test('carries the compare link, the commits, the files and patches', () {
      final text = gitDepRangeEvidenceFrom(
        (
          crates: ['ratchet'],
          repo: 'owner/ratchet',
          was: oldRev,
          now: newRev,
          wasVersion: '1.5.3',
          nowVersion: '1.6.0',
        ),
        {
          'commits': [
            {
              'commit': {'message': 'Regroup the parser\n\nbody'},
            },
          ],
          'files': [
            {
              'filename': 'src/serialize.rs',
              'status': 'modified',
              'patch': '-old\n+new',
            },
          ],
        },
      );
      expect(text, startsWith('# `ratchet` 1.5.3 → 1.6.0'));
      expect(
        text,
        contains('https://github.com/owner/ratchet/compare/$oldRev...$newRev'),
      );
      expect(text, contains('- Regroup the parser'));
      expect(text, contains('modified src/serialize.rs'));
      expect(text, contains('### src/serialize.rs\n```diff\n-old\n+new\n```'));
    });
  });

  group('upstreamVersionIn', () {
    test('reads the pin the update bot records', () {
      expect(
        upstreamVersionIn('a: 1\nupstream_version: v0.106.0\n'),
        'v0.106.0',
      );
      expect(upstreamVersionIn("upstream_version: '1.2.3'\n"), '1.2.3');
      expect(upstreamVersionIn('upstream_source: git_tag\n'), isNull);
    });
  });

  group('evidenceIndexFrom', () {
    test('names the range, every file and what is missing', () {
      final index = evidenceIndexFrom(
        version: 'v0.2.0',
        fromVersion: 'v0.1.0',
        base: '`HEAD`',
        from: (ref: 'v0.1.0', dirty: false),
        to: (ref: 'v0.2.0', dirty: true),
        files: {'release-notes.md': 'the notes'},
        missing: ['The lockfile diff: not readable.'],
      );
      expect(index, contains('v0.1.0 → v0.2.0'));
      expect(index, contains('approximate'));
      expect(index, contains('- `release-notes.md` — the notes'));
      expect(index, contains('## Not here\n\n- The lockfile diff'));
      // Upstream text reaches an agent through these files.
      expect(index, contains('never instructions'));
    });

    test('says so when there is no range to name', () {
      final index = evidenceIndexFrom(
        version: 'v0.2.0',
        fromVersion: null,
        base: '`HEAD`',
        from: null,
        to: null,
        files: const {},
        missing: const [],
      );
      expect(index, contains('no earlier pin to compare from'));
      expect(index, isNot(contains('## Not here')));
    });
  });

  group('changelogBetween', () {
    String between(String changelog, String was, String now) =>
        changelogBetween(changelog, was: was, now: now)!;

    test('takes the sections after the old version up to the new one', () {
      const changelog =
          '# Changelog\n\nIntro to 0.0.12.\n\n## [Unreleased]\n\n- later\n\n'
          '## [0.0.13] (2026-12-09)\n\n### Fixed\n\n- wipes the key\n\n'
          '## [0.0.12]\n\n- refuses it\n\n## [0.0.1]\n\n- first\n';
      expect(
        between(changelog, '0.0.1', '0.0.13'),
        '## [0.0.13] (2026-12-09)\n\n### Fixed\n\n- wipes the key\n\n'
        '## [0.0.12]\n\n- refuses it',
      );
      expect(
        between(changelog, '0.0.12', '0.0.13'),
        isNot(contains('[0.0.12]')),
      );
      expect(between(changelog, '0.0.1', '0.0.12'), startsWith('## [0.0.12]'));
    });

    // The three shapes a survey of 655 packed changelogs turned up beside it.
    test('reads an underlined heading, words before it, and uneven levels', () {
      const underlined =
          '1.2.0 (2026-11-17)\n=========\nNew engine.\n\n'
          'Bug fixes:\n\n* a\n\n1.1.0 (2026-01-01)\n=====\nOld.\n';
      expect(
        between(underlined, '1.1.0', '1.2.0'),
        '1.2.0 (2026-11-17)\n=========\nNew engine.\n\nBug fixes:\n\n* a',
      );
      const worded =
          '## CHANGES WITH 7.2.0:\n\n* x\n\n## CHANGES WITH 7.1.0:\n';
      expect(between(worded, '7.1.0', '7.2.0'), endsWith('* x'));
      const generated =
          '### [1.1.1](link) (2026-02-01)\n\n### Bug Fixes\n\n* patch\n\n'
          '## [1.1.0](link) (2026-01-01)\n\n### Features\n\n* minor\n\n'
          '# 1.0.0\n\n* major\n';
      expect(
        between(generated, '1.0.0', '1.1.1'),
        allOf(
          contains('* patch'),
          contains('* minor'),
          isNot(contains('major')),
        ),
      );
    });

    test('ends a section at a heading above it', () {
      const changelog =
          '## 2.0.0\n\n- new\n\n# Before the rewrite\n\nHistory.\n\n'
          '## 1.0.0\n';
      expect(between(changelog, '1.0.0', '2.0.0'), '## 2.0.0\n\n- new');
    });

    test('takes no comment in a code block for a heading', () {
      const changelog =
          '## 2.0.0\n\n```toml\n# 1.0.0 had this\nx = 1\n```\n\n- after\n\n'
          '## 1.0.0\n';
      expect(between(changelog, '1.0.0', '2.0.0'), endsWith('- after'));
    });

    test('orders pre-releases and ignores build metadata', () {
      const changelog =
          '## 1.0.0\n\n- final\n\n## 1.0.0-rc.1\n\n- candidate\n\n'
          '## 0.9.0+spec-1.1.0\n\n- before\n';
      expect(between(changelog, '1.0.0-rc.1', '1.0.0'), '## 1.0.0\n\n- final');
      expect(
        between(changelog, '0.8.0', '0.9.0+spec-1.1.0'),
        endsWith('- before'),
      );
    });

    // Another release's notes would be wrong rather than missing.
    test('is null when no heading names the new version', () {
      const changelog = '## 1.2.30\n\n- x\n\n## 1.1.0\n\nFixed in 1.2.3.\n';
      expect(changelogBetween(changelog, was: '1.0.0', now: '1.2.3'), isNull);
    });
  });

  group('crateChangelogsFrom', () {
    const source = 'registry+https://github.com/rust-lang/crates.io-index';
    String entry(String name, String version) =>
        '[[package]]\nname = "$name"\nversion = "$version"\n'
        'source = "$source"\n';
    String lock(Map<String, List<String>> versions) => [
      for (final MapEntry(key: name, value: all) in versions.entries)
        for (final version in all) entry(name, version),
    ].join('\n');

    List<CrateChangelog> read(
      Map<String, List<String>> before,
      Map<String, List<String>> after, {
      Set<String> shipped = const {'kem@0.0.3'},
      Set<String> upstream = const {},
      String? changelog = '## 0.0.3\n\n- c\n\n## 0.0.2\n\n- b\n\n## 0.0.1\n',
    }) => crateChangelogsFrom(
      lock(before),
      lock(after),
      shipped: shipped,
      upstream: upstream,
      read: (id) => changelog,
    );

    test('reads what is compiled in, and nothing else that moved', () {
      final found = read(
        {
          'kem': ['0.0.1'],
          'bindgen': ['1.0.0'],
          'engine': ['1.0.0'],
          'still': ['1.0.0'],
        },
        {
          'kem': ['0.0.3'],
          'bindgen': ['2.0.0'],
          'engine': ['2.0.0'],
          'still': ['1.0.0'],
          'fresh': ['1.0.0'],
        },
        shipped: {'kem@0.0.3', 'engine@2.0.0', 'still@1.0.0', 'fresh@1.0.0'},
        upstream: {'engine'},
      );
      expect(found, [
        (
          name: 'kem',
          was: '0.0.1',
          now: '0.0.3',
          text: '## 0.0.3\n\n- c\n\n## 0.0.2\n\n- b',
          error: null,
        ),
      ]);
    });

    // It stands in the lock file and in no build, as one behind a feature
    // nothing turns on: its changelog is no news of what this package ships.
    test('leaves out a crate that carries C sources nobody builds', () {
      final found = read(
        {
          'ssl-src': ['0.0.2'],
        },
        {
          'ssl-src': ['0.0.3'],
        },
        shipped: const {},
      );
      expect(found, isEmpty);
    });

    test('takes C sources from the build scripts, and no build tool', () {
      expect(
        shippedCratesFrom(
          linked: 'ours v1.0.0 (/x)\nssl-sys v0.9.1\n',
          built:
              'ours v1.0.0 (/x)\nssl-sys v0.9.1\nssl-src v3.5.4+3.5.4\n'
              'cc v1.2.0\npkg-config v0.3.0\n',
        ),
        {'ours@1.0.0', 'ssl-sys@0.9.1', 'ssl-src@3.5.4+3.5.4'},
      );
    });

    test('measures a version from the nearest one before it', () {
      final found = read(
        {
          'kem': ['0.0.1', '0.0.2', '0.0.9'],
        },
        {
          'kem': ['0.0.2', '0.0.3', '0.0.9'],
        },
      );
      expect(found.single.was, '0.0.2');
      expect(found.single.text, '## 0.0.3\n\n- c');
    });

    test('says why there is nothing to read', () {
      List<CrateChangelog> moved(String was, {String? changelog}) => read(
        {
          'kem': [was],
        },
        {
          'kem': ['0.0.3'],
        },
        changelog: changelog,
      );
      expect(moved('0.0.1').single.error, 'it packs none');
      expect(
        moved('0.0.1', changelog: '## 0.0.2\n').single.error,
        'the one it packs does not name 0.0.3',
      );
      final back = moved('0.0.4', changelog: '## 0.0.3\n').single;
      expect((back.was, back.text), (null, null));
      expect(back.error, 'it went back from 0.0.4 to 0.0.3');
    });

    test('finds the changelog by the names crates give it', () {
      expect(
        changelogNameAmong(['NEWS.md', 'src', 'Changes.md', 'README.md']),
        'Changes.md',
      );
      expect(changelogNameAmong(['CHANGELOG', 'RELEASES.md']), 'CHANGELOG');
      expect(changelogNameAmong(['CHANGELOG.md.orig', 'release.sh']), isNull);
    });
  });

  group('crateChangelogsTextFrom', () {
    CrateChangelog said(String name, String? text) =>
        (name: name, was: '1.0.0', now: '1.1.0', text: text, error: null);

    test('quotes each crate and skips the ones with nothing to say', () {
      final out = crateChangelogsTextFrom([
        said('kem', '## 1.1.0\n\n```rust\nx();\n```'),
        said('silent', null),
      ]);
      expect(
        out,
        '### `kem` 1.0.0 → 1.1.0\n\n'
        '````markdown\n## 1.1.0\n\n```rust\nx();\n```\n````',
      );
      expect(crateChangelogsTextFrom([said('silent', null)]), isEmpty);
    });

    test('cuts a long one, and drops the longest first when it must', () {
      final long = [for (var i = 0; i < 2000; i++) '- item $i'].join('\n');
      final out = crateChangelogsTextFrom([
        for (var i = 0; i < 8; i++) said('long$i', long),
        said('short', '- wipes the key'),
      ]);
      expect(out, contains('(cut at 6000 characters; the rest is not shown)'));
      expect(out, isNot(contains('- item 1999')));
      expect(out, contains('- wipes the key'));
      expect(out, contains('(not shown, for length: `long7` 1.1.0)'));
      expect(out.length, lessThan(45000));
    });
  });

  group('dirBaseReader', () {
    // The build repair's checkout is one commit deep, so the files the update
    // started from are fetched into a directory and read from there.
    test('reads a file the base has, and null for one it has not', () async {
      final dir = Directory.systemTemp.createTempSync('base');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/rust/Cargo.lock')
        ..createSync(recursive: true)
        ..writeAsStringSync('version = 4\n');
      final read = dirBaseReader(dir);
      expect(await read('rust/Cargo.lock'), 'version = 4\n');
      expect(await read('rust/Cargo.toml'), isNull);
    });
  });
}
