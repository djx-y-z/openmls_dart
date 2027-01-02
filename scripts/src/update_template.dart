// Apply a copier template update and record it in CHANGELOG.md.
//
// This is the write half of the template automation; `check_template_updates`
// is the read half that decides whether there is anything to do. Everything
// here is driven by `.copier-answers.yml`, so nothing in this file names the
// project or its upstream library — it renders unchanged into any project
// generated from the same template.
//
// The three failure modes worth naming, because they are independent and only
// the first of them is loud:
//
//   * A **conflict** — copier could not merge a hunk and left the file with
//     both sides in it, and the path unmerged (`UU`) in the index. Conflicts
//     are not confined to any one file type: a single real update left them in
//     `Makefile`, `pubspec.yaml`, `rust/Cargo.toml`, `rust/src/frb_generated.rs`
//     and two Dart scripts. Some of those would eventually fall over in a
//     later gate, but the ones in `Makefile` and Markdown pass every gate this
//     project has, and none of them names the update as the cause. Detection
//     here is the only signal that points at the right thing.
//   * **`_commit` not landing** — copier applied files but left
//     `.copier-answers.yml` pointing at the old version. That one is quiet and
//     self-perpetuating: the next scheduled run sees the same update pending
//     and opens the same pull request again, forever.
//   * **Text merged in twice** — the same lines added on both sides of the
//     merge, in different places, which copier keeps twice without a
//     conflict. It is what happens when the template takes code from a project
//     and files it somewhere else. Nothing downstream notices: a duplicated
//     test runs twice and passes twice, and a repeated paragraph is still
//     valid Markdown.
//
// A conflict does not imply the second: verified against a real update where
// `_commit` moved to the new version while `CONTRIBUTING.md` was still
// unmerged. They are reported separately for that reason.
library;

import 'dart:convert';
import 'dart:io';

import 'ai_client.dart';
import 'check_template_updates.dart';
import 'common.dart';
import 'release.dart' show frbTreeExcluded;
import 'update_changelog.dart' show precedesChanged;

/// Marker copier writes at the start of the "before" side of a conflict.
///
/// Anchored at line start and matched with copier's own wording rather than a
/// bare `<<<<<<<`, so prose *about* conflicts — this repository documents the
/// update procedure, including how to grep for them — cannot register as one.
const _conflictMarker = '<<<<<<< ';

/// Outcome of applying a template update.
class TemplateUpdateResult {
  const TemplateUpdateResult({
    required this.fromVersion,
    required this.toVersion,
    required this.commitLanded,
    required this.conflicts,
    required this.changelogUpdated,
    this.conflictNotes = const {},
    this.duplicates = const [],
    this.duplicatesError = '',
    this.changelogError = '',
    this.aiProvider = '',
    this.partlyShown = const [],
    this.shippedPaths = const [],
    this.unrecordedData = const [],
  });

  /// Template version recorded before the update ran.
  final String fromVersion;

  /// Template version requested.
  final String toVersion;

  /// Whether `.copier-answers.yml` now records [toVersion].
  final bool commitLanded;

  /// Repository-relative paths copier could not merge, sorted.
  final List<String> conflicts;

  /// What the template's side offers in each of [conflicts], by path, as the
  /// model that wrote the entry put it. The entry itself leaves them out.
  final Map<String, String> conflictNotes;

  /// Files in which the merge put the same text in twice, sorted by path.
  final List<DuplicatedText> duplicates;

  /// Why the check for [duplicates] could not run, empty when it ran.
  final String duplicatesError;

  /// Whether a CHANGELOG entry was generated and inserted.
  final bool changelogUpdated;

  /// Why the CHANGELOG step did not run, when it did not.
  final String changelogError;

  /// `provider/model` that wrote the entry, empty when none did.
  ///
  /// Reported so a reviewer can tell which model's house style they are
  /// reading. Without it, a first provider that has quietly started failing
  /// shows up only as entries that drift in style, months later.
  final String aiProvider;

  /// The changed files whose patch the model read only the beginning of, see
  /// [UpdateDiff]. What the rest changes is missing from the entry, and only
  /// the pull request can say so: the entry is read long after it.
  final List<String> partlyShown;

  /// The changed files the package ships, see [pathsThatShip]: what to look at
  /// first for whether the entry belongs under `### For Users`.
  final List<String> shippedPaths;

  /// `--data` keys `.copier-answers.yml` does not record as given, sorted:
  /// answers the next update would render without. See [unrecordedData].
  final List<String> unrecordedData;

  bool get hasConflicts => conflicts.isNotEmpty;

  bool get hasDuplicates => duplicates.isNotEmpty;

  bool get duplicatesChecked => duplicatesError.isEmpty;

  Map<String, dynamic> toJson() => {
    'from_version': fromVersion,
    'to_version': toVersion,
    'commit_landed': commitLanded,
    'has_conflicts': hasConflicts,
    'conflicts': conflicts,
    'conflict_notes': conflictNotes,
    'has_duplicates': hasDuplicates,
    'duplicates': [for (final d in duplicates) d.toJson()],
    'duplicates_checked': duplicatesChecked,
    'duplicates_error': duplicatesError,
    'changelog_updated': changelogUpdated,
    'changelog_error': changelogError,
    'ai_provider': aiProvider,
    'partly_shown': partlyShown,
    'shipped_paths': shippedPaths,
    'unrecorded_data': unrecordedData,
  };
}

/// Parses the output of `git ls-files -u` into the set of unmerged paths.
///
/// That command prints one line per conflict *stage*, so a single unmerged
/// file appears up to three times (base, ours, theirs). Pure; exposed for
/// testing.
List<String> parseUnmergedPaths(String lsFilesOutput) {
  final paths = <String>{};
  for (final line in lsFilesOutput.split('\n')) {
    if (line.trim().isEmpty) continue;
    // `<mode> <sha> <stage>\t<path>` — the path is everything after the tab,
    // and is the only field that may itself contain whitespace.
    final tab = line.indexOf('\t');
    if (tab == -1) continue;
    final path = line.substring(tab + 1).trim();
    if (path.isNotEmpty) paths.add(path);
  }
  final sorted = paths.toList()..sort();
  return sorted;
}

/// Whether [content] carries a copier conflict marker. Pure; exposed for
/// testing.
bool hasConflictMarkers(String content) {
  for (final line in content.split('\n')) {
    if (line.startsWith(_conflictMarker)) return true;
  }
  return false;
}

/// Every path copier left in a conflicted state, from both signals.
///
/// The unmerged index is authoritative for a fresh update, but it is also
/// erasable — anything that stages the tree (`git add -A`, which the pull
/// request action runs) resolves the index while leaving the markers in the
/// file. Scanning tracked file content as well means a re-run over an already
/// staged tree still reports the conflict instead of declaring it merged.
Future<List<String>> findConflicts({String? workingDirectory}) async {
  final dir = workingDirectory ?? getPackageDir().path;

  final unmerged = await Process.run('git', [
    'ls-files',
    '-u',
  ], workingDirectory: dir);
  final found = <String>{
    if (unmerged.exitCode == 0)
      ...parseUnmergedPaths(unmerged.stdout as String),
  };

  // `git grep` searches tracked files only, which is what we want: build
  // output and dependencies are neither ours nor conflicted. `-I` skips
  // binary files, whose bytes could match the marker by coincidence.
  final grep = await Process.run('git', [
    'grep',
    '-lI',
    '-e',
    '^$_conflictMarker',
  ], workingDirectory: dir);
  // Exit 1 means "no matches", which is the good case, not an error.
  if (grep.exitCode == 0) {
    for (final line in (grep.stdout as String).split('\n')) {
      final path = line.trim();
      if (path.isNotEmpty) found.add(path);
    }
  }

  final sorted = found.toList()..sort();
  return sorted;
}

/// Paths that make the working tree dirty, in `git status --porcelain` form.
///
/// Copier refuses to update a dirty destination, and its own message names
/// nothing: "Destination repository is dirty; cannot continue." Untracked files
/// count — verified with a tree whose only change was one new file, which
/// copier still refused. So this cannot be narrowed to modifications.
Future<List<String>> dirtyPaths({String? workingDirectory}) async {
  final dir = workingDirectory ?? getPackageDir().path;
  final status = await Process.run('git', [
    'status',
    '--porcelain',
  ], workingDirectory: dir);
  if (status.exitCode != 0) return const [];
  return (status.stdout as String)
      .split('\n')
      .map((l) => l.trimRight())
      .where((l) => l.isNotEmpty)
      .toList();
}

/// A question's name: the key a `--data` answer must have.
final _questionName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// Every `--data key=value` and `--data=key=value` in [args], in order, as the
/// answers [runCopierUpdate] hands to copier. A later answer to the same key
/// wins, as it would on copier's own command line. Pure; exposed for testing.
///
/// This is how an update answers what its version newly asks. `copier update`
/// runs with `--defaults`, so a question nobody answered takes its default:
/// `forbidden_features` did when 4.15.0 introduced it, and moving a project's
/// `upstream_source` to `crates_io` meant calling copier by hand.
///
/// Throws [FormatException] for a `--data` with nothing after it, or for a key
/// that cannot be a question's name (`upstream-source=…`, `=…`): copier would
/// take such a key as data no question reads, and the update would land as
/// though it had never been given.
Map<String, String> parseCopierData(List<String> args) {
  final data = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final String raw;
    if (args[i] == '--data') {
      if (i + 1 >= args.length) {
        throw const FormatException('--data needs a key=value after it');
      }
      raw = args[++i];
    } else if (args[i].startsWith('--data=')) {
      raw = args[i].substring('--data='.length);
    } else {
      continue;
    }
    final eq = raw.indexOf('=');
    if (eq < 0 || !_questionName.hasMatch(raw.substring(0, eq))) {
      throw FormatException(
        '--data takes key=value, with a question\'s name as the key; '
        'got "$raw"',
      );
    }
    data[raw.substring(0, eq)] = raw.substring(eq + 1);
  }
  return data;
}

/// The command line [runCopierUpdate] runs, after `copier`. Pure; exposed for
/// testing.
List<String> copierUpdateArguments({
  required String version,
  Map<String, String> data = const {},
}) => [
  'update',
  '--trust',
  '--defaults',
  '--skip-tasks',
  '--vcs-ref=$version',
  for (final answer in data.entries) ...[
    '--data',
    '${answer.key}=${answer.value}',
  ],
];

/// The keys of [data] that [answers], the text of `.copier-answers.yml` after
/// the update, does not record with the value given, sorted. Pure; exposed for
/// testing.
///
/// Copier records an answer only for a question it asked. A key that names no
/// question, or a question whose `when:` is false under the other answers,
/// never reaches the file — measured on this template: `version_tag_prefix` is
/// not recorded once `upstream_source` is `crates_io` — so the next update
/// renders without it, whatever this one did. The file is the one place that
/// says what an update will be repeated with, so that is what is checked.
///
/// Compared as text once YAML's quoting is taken off, which is how copier
/// writes the scalars these questions take. A value it had to write across
/// lines reads as unrecorded and is reported rather than assumed.
List<String> unrecordedData({
  required String answers,
  required Map<String, String> data,
}) {
  final recorded = <String, String>{};
  final line = RegExp(r'^([A-Za-z_][A-Za-z0-9_]*):(?: (.*))?$');
  for (final text in answers.split('\n')) {
    final m = line.firstMatch(text);
    if (m != null) recorded[m.group(1)!] = _unquoteYaml(m.group(2) ?? '');
  }
  return [
    for (final answer in data.entries)
      if (recorded[answer.key] != answer.value) answer.key,
  ]..sort();
}

String _unquoteYaml(String raw) {
  final value = raw.trim();
  if (value.length >= 2 && value.startsWith("'") && value.endsWith("'")) {
    return value.substring(1, value.length - 1).replaceAll("''", "'");
  }
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    return value.substring(1, value.length - 1);
  }
  return value;
}

/// Runs `copier update` for [version], streaming its output to this process.
///
/// [data] answers questions as `--data` does on copier's own command line —
/// see [parseCopierData].
///
/// `--defaults` is what makes the run non-interactive: without it copier
/// re-asks every question and blocks forever on a runner. `--trust` is still
/// required even though tasks are skipped, because the template also declares
/// `_jinja_extensions`, and because on an update copier inspects the *old*
/// template's `_tasks` too — neither is waived by `--skip-tasks`.
///
/// `--skip-tasks` is about cost and robustness, not correctness. A single
/// `copier update` renders the template three times — into a temporary copy of
/// the old version, into this working tree, and into a temporary copy of the
/// new one — and runs `_tasks` in every one of them. Those tasks exist to
/// *create* a project (`flutter create`, `dart create`, `dart pub get`,
/// `dart format .`); on a project that already exists they only redo work.
/// Measured on a freshly generated project, skipping them took the update from
/// 22s to 7s, and the gap widens with the size of the example apps.
///
/// It also closes the one way an update can damage this tree. Where a failing
/// task lands depends on where its trigger lives. One that fails identically
/// everywhere — `dart pub get` with no network — stops the run in the *first*
/// of the three renders, so this tree is never reached and stays clean with
/// `_commit` unmoved. One whose trigger lives in the **project** passes that
/// render and fails the next, which is this tree. `dart format .` over a
/// locally broken Dart file is that shape, and it was measured: it left the
/// template's version of a customized file in place of the project's, the
/// local change gone from the worktree, and `_commit` bumped as though the
/// update had succeeded. Copier renders here and runs the tasks before it
/// replays the project's diff, so a task dying in between leaves that gap.
///
/// What this is *not*: running the tasks does not eat local edits. Copier's
/// update replays the project's own diff over the freshly rendered tree, and a
/// task that overwrites `example/lib/main.dart` is undone by that replay — a
/// generate/edit/update cycle on this template preserved the edits, and where
/// the template had changed the same file the collision surfaced as an ordinary
/// merge conflict. Worth stating because the obvious "fix" is worse than the
/// problem: gating `_tasks` on
/// `when: "{{ _copier_operation == 'copy' }}"` in `copier.yml` makes the *first*
/// update after that release delete the task-generated example apps —
/// `example/lib`, `example/test`, `example/ios`, `example/android`,
/// `example/pubspec.yaml`, `example_cli/bin/main.dart` — from the tree. The
/// old template version still runs its tasks while the new one does not, so
/// the example apps exist in copier's render of the old version and not in its
/// render of the new one, and copier removes exactly that difference as files
/// the template dropped. Skip the tasks at the call site, where it applies to
/// all three renders at once; do not guard them in `copier.yml`.
Future<int> runCopierUpdate({
  required String version,
  Map<String, String> data = const {},
  String? workingDirectory,
}) async {
  await requireCommand('copier');
  final dir = workingDirectory ?? getPackageDir().path;

  logStep('Running copier update --vcs-ref=$version ...');
  for (final answer in data.entries) {
    logInfo('  answering ${answer.key}=${answer.value}');
  }
  final process = await Process.start(
    'copier',
    copierUpdateArguments(version: version, data: data),
    workingDirectory: dir,
    mode: ProcessStartMode.inheritStdio,
  );

  return process.exitCode;
}

/// Applies the one generation task that has to run on an update as well.
///
/// `copier.yml`'s last `_task` is `dart format .`, and it is load-bearing
/// rather than tidiness. The template hard-wraps the Dart it emits, but whether
/// a rendered line fits in 80 columns depends on the *answers*:
/// `check_updates.dart` wraps one `RegExp` per upstream crate, and for a short
/// crate name the wrapped form is exactly what `dart format` collapses. The
/// same template source is therefore correctly formatted for one project and
/// not for another, and no better choice of wrap fixes it — three variants were
/// measured and each merely moved the range of crate-name lengths that comes
/// out wrong. Formatting the rendered tree is the only thing that settles it,
/// which is why the task exists.
///
/// `copier copy` runs it. `copier update` runs no tasks at all — deliberately,
/// and that must not change: see [runCopierUpdate]. So an update that
/// re-renders such a file lands it unformatted. What kept this invisible is
/// that `make format-check` used to *write*: the pull request's own gate
/// repaired the file, recorded `format=false` for it, and
/// `create-pull-request`'s `git add -A` then committed the repair — a reported
/// failure that cannot be reproduced from the branch it is reported on. The
/// gate no longer writes, so this has to.
///
/// Run here, after copier has returned, and not by dropping `--skip-tasks`:
/// copier runs tasks *between* rendering and replaying the project's diff, and
/// a task that dies in that window takes local changes with it — the
/// measurement [runCopierUpdate] records. By this point there is no such
/// window.
///
/// Never fatal. A file copier left conflicted cannot be parsed, so the
/// formatter reports it at length and exits non-zero while leaving it untouched
/// (measured) — expected here, and already reported by [findConflicts], so it
/// is summarised rather than repeated. A failure with nothing conflicted is a
/// different animal and its output is passed through verbatim, because this is
/// the only place it appears.
Future<void> formatAfterUpdate({
  Iterable<String> conflicts = const [],
  String? workingDirectory,
}) async {
  final dir = workingDirectory ?? getPackageDir().path;

  logStep('Formatting (the generation task copier skips on an update)...');

  // The SDK already running this script, so the result matches what the
  // project's own `make format` produces and no PATH lookup can disagree —
  // under FVM this is the pinned SDK, which is the whole point of pinning it.
  final result = await Process.run(Platform.resolvedExecutable, [
    'format',
    '.',
  ], workingDirectory: dir);

  for (final line in (result.stdout as String).split('\n')) {
    if (line.startsWith('Formatted ')) logInfo(line.trim());
  }

  if (result.exitCode == 0) return;

  if (conflicts.isNotEmpty) {
    logWarn(
      'Some files could not be parsed and were left unformatted — expected '
      'while ${conflicts.length} file(s) still carry conflict markers.',
    );
    return;
  }

  logWarn('dart format reported errors:');
  logWarn((result.stderr as String).trim());
}

/// Lines shorter than this, once trimmed, are never counted. Braces, `});`,
/// `- name:` and the like repeat all over every file, and say nothing about
/// where a block came from.
const _duplicateMinLength = 25;

/// A file in which the update put the same text in twice.
class DuplicatedText {
  const DuplicatedText({
    required this.path,
    required this.lines,
    required this.firstAt,
  });

  /// Repository-relative path.
  final String path;

  /// The repeated lines, without trailing whitespace, in the order the file
  /// first shows them.
  final List<String> lines;

  /// The 1-based line numbers at which the first of [lines] stands, so a
  /// reviewer can go straight to every copy.
  final List<int> firstAt;

  /// One line for a person to act on. The repeated text itself is left out:
  /// it is arbitrary, it goes into a pull-request body, and the line numbers
  /// are all anyone needs to find it.
  String describe() =>
      '`$path` — ${lines.length} line(s) repeated, the first at lines '
      '${firstAt.join(', ')}';

  Map<String, dynamic> toJson() => {
    'path': path,
    'lines': lines.length,
    'first_at': firstAt,
  };
}

/// [content] with every conflict block resolved both ways: once keeping the
/// side copier marks "before updating", once keeping "after updating". Pure;
/// exposed for testing.
///
/// For a file without conflicts both are the file itself. Copier writes the
/// two-way shape, `<<<<<<< before updating` / `=======` /
/// `>>>>>>> after updating` with no base section, and that is all this reads.
({List<String> before, List<String> after}) resolveConflictsBothWays(
  String content,
) {
  final before = <String>[];
  final after = <String>[];
  // 0 outside a block, 1 in its "before updating" side, 2 in the other.
  var side = 0;
  for (final line in content.split('\n')) {
    if (side == 0 && line.startsWith(_conflictMarker)) {
      side = 1;
    } else if (side == 1 && line == '=======') {
      side = 2;
    } else if (side == 2 && line.startsWith('>>>>>>> ')) {
      side = 0;
    } else {
      if (side != 2) before.add(line);
      if (side != 1) after.add(line);
    }
  }
  return (before: before, after: after);
}

/// Lines the update left in [updated] more often than both [before] (the file
/// at `HEAD`) and [rendered] (the same file in a fresh render of the new
/// template version) have them. Pure; exposed for testing.
///
/// This is the one way a 3-way merge goes wrong without a conflict. When both
/// sides added the same lines, but in different places, git sees two unrelated
/// additions and keeps both. It happens when the template takes code from a
/// project and files it elsewhere: measured on a real update, which put three
/// test groups into `release_test.dart` a second time. Every gate stayed green
/// — the tests just ran twice.
///
/// Hence the rule. A line counts only when both sides have it and the merge
/// has more copies than either. A line only one side has was added by that
/// side, and is a change rather than a duplicate. A line the template itself
/// repeats is repeated in the render too. Replayed over twelve adoptions that
/// people had resolved and three raw updates, it flagged the groups above and
/// one older merge that had put text in twice in two files, which people then
/// kept — and nothing else. A rule without the render, a block of five lines
/// that occurs more often after the update than at `HEAD`, raised fourteen
/// false alarms on the same adoptions, mostly workflows and tests in which the
/// template repeats a block on purpose.
///
/// In a conflicted file a line counts only when it is repeated whichever way
/// its conflicts are resolved. A line repeated one way only is a choice the
/// person resolving it will make, not something the merge has done.
List<String> findDuplicatedLines({
  required String before,
  required String updated,
  required String rendered,
}) {
  final atHead = _lineCounts(before.split('\n'));
  final inRender = _lineCounts(rendered.split('\n'));

  Set<String> repeated(List<String> lines) => {
    for (final MapEntry(key: line, value: count) in _lineCounts(lines).entries)
      if (count >= 2 &&
          (atHead[line] ?? 0) >= 1 &&
          (inRender[line] ?? 0) >= 1 &&
          count > atHead[line]! &&
          count > inRender[line]!)
        line,
  };

  final resolved = resolveConflictsBothWays(updated);
  final found = repeated(
    resolved.before,
  ).intersection(repeated(resolved.after));

  final ordered = <String>[];
  for (final line in updated.split('\n')) {
    final key = line.trimRight();
    if (found.remove(key)) ordered.add(key);
  }
  return ordered;
}

/// How often each line long enough to count occurs, keyed without trailing
/// whitespace. Indentation is kept: the same statement one level deeper is a
/// different line, and the duplicates this looks for keep theirs.
Map<String, int> _lineCounts(Iterable<String> lines) {
  final counts = <String, int>{};
  for (final line in lines) {
    if (line.trim().length < _duplicateMinLength) continue;
    final key = line.trimRight();
    counts[key] = (counts[key] ?? 0) + 1;
  }
  return counts;
}

/// [bytes] as text, or null for anything that is not UTF-8 text.
String? _asText(List<int> bytes) {
  if (bytes.contains(0)) return null;
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return null;
  }
}

/// Paths the update modified, unmerged ones included, sorted.
///
/// Files the update added are not among them, and need not be: a file that did
/// not exist here was copied from the template whole, with nothing to merge.
Future<List<String>> modifiedPaths({String? workingDirectory}) async {
  final dir = workingDirectory ?? getPackageDir().path;
  // `-z`, because git quotes a path with unusual characters otherwise. `M`
  // covers the files a conflict left unmerged as well: compared with `HEAD`,
  // git reports them as modified and never as `U` (measured).
  final diff = await Process.run('git', [
    'diff',
    '--name-only',
    '-z',
    '--diff-filter=M',
    'HEAD',
  ], workingDirectory: dir);
  if (diff.exitCode != 0) {
    throw Exception('git diff failed: ${(diff.stderr as String).trim()}');
  }
  return (diff.stdout as String)
      .split('\x00')
      .where((p) => p.isNotEmpty)
      .toList()
    ..sort();
}

/// Every path the update changed, added or deleted, sorted.
Future<List<String>> changedPaths({String? workingDirectory}) async {
  final status = await Process.run('git', [
    'status',
    '--porcelain',
    '--untracked-files=all',
    '--no-renames',
    '-z',
  ], workingDirectory: workingDirectory ?? getPackageDir().path);
  if (status.exitCode != 0) {
    throw Exception('git status failed: ${(status.stderr as String).trim()}');
  }
  return [
    for (final entry in (status.stdout as String).split('\x00'))
      if (entry.length > 3) entry.substring(3),
  ]..sort();
}

/// Those of [paths] that the package ships and an app is built from: the
/// library and its hook, `pubspec.yaml`, and the sources of the native binary.
/// How that binary is built, in the `Makefile` and the release's workflow, can
/// reach a user as well and is not among them: most changes there do not, and
/// the path does not tell which. Pure; exposed for testing.
List<String> pathsThatShip(Iterable<String> paths) => [
  for (final path in paths)
    if (path == 'pubspec.yaml' ||
        path.startsWith('lib/') ||
        path.startsWith('hook/') ||
        path.startsWith('rust/') &&
            !frbTreeExcluded.any((e) => path == e || path.startsWith('$e/')))
      path,
];

/// Checks each of [paths] for text the update put in twice — see
/// [findDuplicatedLines]. [renderDirectory] holds a fresh render of the
/// version just applied.
Future<List<DuplicatedText>> findDuplicatedText({
  required List<String> paths,
  required String renderDirectory,
  String? workingDirectory,
}) async {
  final dir = workingDirectory ?? getPackageDir().path;
  final found = <DuplicatedText>[];

  for (final path in paths) {
    final rendered = File('$renderDirectory/$path');
    final updated = File('$dir/$path');
    if (!rendered.existsSync() || !updated.existsSync()) continue;

    final head = await Process.run(
      'git',
      ['show', 'HEAD:$path'],
      workingDirectory: dir,
      stdoutEncoding: null,
    );
    if (head.exitCode != 0) continue;

    final beforeText = _asText(head.stdout as List<int>);
    final updatedText = _asText(updated.readAsBytesSync());
    final renderedText = _asText(rendered.readAsBytesSync());
    if (beforeText == null || updatedText == null || renderedText == null) {
      continue;
    }

    final lines = findDuplicatedLines(
      before: beforeText,
      updated: updatedText,
      rendered: renderedText,
    );
    if (lines.isEmpty) continue;

    final fileLines = updatedText.split('\n');
    found.add(
      DuplicatedText(
        path: path,
        lines: lines,
        firstAt: [
          for (var i = 0; i < fileLines.length; i++)
            if (fileLines[i].trimRight() == lines.first) i + 1,
        ],
      ),
    );
  }
  return found;
}

/// The answers file as data for a fresh `copier copy`: every answer, without
/// the `_commit` and `_src_path` that copier keeps there for itself. Pure;
/// exposed for testing.
///
/// Line-based on purpose. Those two keys are written one line each, at the top
/// level, while an answer's continuation lines are indented — so dropping the
/// lines that start with `_` cannot cut a value in half.
String copierDataFromAnswers(String answers) => answers
    .split('\n')
    .where((line) => !line.startsWith('_') && !line.startsWith('#'))
    .join('\n');

/// Renders template [version] with this project's answers into a new
/// temporary directory, formatted as [formatAfterUpdate] formats the project,
/// and returns that directory; the render is its `render/`. The caller
/// deletes it.
///
/// This is what `copier update` itself compares against, and it is the only
/// way to have it: copier renders the new version into a temporary directory
/// of its own and deletes it before returning. Run after the update, because
/// the answers file then records what the update rendered with — new
/// questions answered by their defaults included. That is also why `--data`
/// answers are not passed again: the ones copier recorded are in the file, and
/// handing it the rest would render a value the update itself did not keep.
Future<Directory> renderTemplate({
  required String version,
  String? workingDirectory,
}) async {
  final dir = workingDirectory ?? getPackageDir().path;
  final answers = File('$dir/.copier-answers.yml').readAsStringSync();
  final source = RegExp(
    r'^_src_path:\s*(.+)$',
    multiLine: true,
  ).firstMatch(answers)?.group(1)?.trim();
  if (source == null || source.isEmpty) {
    throw Exception('_src_path not found in .copier-answers.yml');
  }

  final temp = Directory.systemTemp.createTempSync('template_render');
  try {
    final data = File('${temp.path}/answers.yml')
      ..writeAsStringSync(copierDataFromAnswers(answers));
    final render = '${temp.path}/render';
    final copy = await Process.run('copier', [
      'copy',
      '--trust',
      '--defaults',
      '--skip-tasks',
      '--quiet',
      '--vcs-ref=$version',
      '--data-file',
      data.path,
      source,
      render,
    ], workingDirectory: dir);
    if (copy.exitCode != 0) {
      throw Exception(
        'copier copy exited ${copy.exitCode}: '
        '${(copy.stderr as String).trim()}',
      );
    }
    await Process.run(Platform.resolvedExecutable, [
      'format',
      '.',
    ], workingDirectory: render);
    return temp;
  } catch (_) {
    temp.deleteSync(recursive: true);
    rethrow;
  }
}

/// Looks for text the update put in twice, in every file it modified.
///
/// Never fatal, and never silent about not having looked: a render that fails
/// — no network, a copier that cannot reach the template — comes back as the
/// reason, and the pull request says the check did not run rather than that it
/// found nothing.
Future<({List<DuplicatedText> found, String error})> checkDuplicatedText({
  required String version,
  String? workingDirectory,
}) async {
  final dir = workingDirectory ?? getPackageDir().path;
  logStep('Looking for text the merge put in twice...');

  Directory? temp;
  try {
    final paths = await modifiedPaths(workingDirectory: dir);
    if (paths.isEmpty) return (found: const <DuplicatedText>[], error: '');

    temp = await renderTemplate(version: version, workingDirectory: dir);
    final found = await findDuplicatedText(
      paths: paths,
      renderDirectory: '${temp.path}/render',
      workingDirectory: dir,
    );
    if (found.isEmpty) {
      logSuccess('No text was merged in twice.');
    } else {
      logWarn('The merge put text in twice in ${found.length} file(s):');
      for (final d in found) {
        logWarn(
          '  ${d.path} — ${d.lines.length} line(s), the first at lines '
          '${d.firstAt.join(', ')}',
        );
      }
    }
    return (found: found, error: '');
  } catch (e) {
    logWarn('Could not check for text merged in twice: $e');
    return (found: const <DuplicatedText>[], error: '$e');
  } finally {
    try {
      temp?.deleteSync(recursive: true);
    } on FileSystemException {
      // A leftover temporary directory is not worth failing the update over.
    }
  }
}

/// Reads the template version currently recorded in `.copier-answers.yml`.
String readRecordedTemplateVersion() => readCopierAnswers()['_commit']!;

/// What the update changed in this project, as the prompt reads it, and the
/// files whose patch it holds only the beginning of, sorted.
typedef UpdateDiff = ({String text, List<String> partlyShown});

/// What the update changed in this project, for the AI prompt: every path it
/// touched, as `git status` gives them, then each file's patch.
///
/// The patches are what the entry is written from. Given the paths and
/// `git diff --stat` alone, a model wrote the rest from the template's
/// changelog: on a real adoption it credited the update with changes two of
/// its files had received a release earlier, where this update only pinned
/// their actions by commit, and left out a tool pin the patches would have
/// shown. A file copier left conflicted shows both sides between its markers,
/// compared with `HEAD` whatever its index holds, and a file copier added
/// shows whole. [conflicts] go first, the update's own count of them.
Future<UpdateDiff> collectUpdateDiff({
  String? workingDirectory,
  List<String> conflicts = const [],
}) async {
  final dir = workingDirectory ?? getPackageDir().path;

  // `-z`, because git quotes a path with unusual characters otherwise.
  final status = await Process.run('git', [
    'status',
    '--porcelain',
    '--untracked-files=all',
    '-z',
  ], workingDirectory: dir);
  final entries = status.exitCode == 0
      ? (status.stdout as String).split('\x00').where((e) => e.isNotEmpty)
      : const <String>[];

  // One line of context, not three: most of an update is one-line changes,
  // and three lines around each made the release workflow's patch of a real
  // update too long to show whole, with the change the entry then left out
  // in the part cut off.
  final diff = await Process.run('git', [
    'diff',
    'HEAD',
    '--unified=1',
    '--no-color',
    '--no-ext-diff',
  ], workingDirectory: dir);
  final patches = diff.exitCode == 0
      ? splitPatches(diff.stdout as String)
      : <String, String>{};

  for (final entry in entries) {
    if (!entry.startsWith('?? ')) continue;
    final path = entry.substring(3);
    final file = File('$dir/$path');
    final text = file.existsSync() ? _asText(file.readAsBytesSync()) : null;
    patches[path] = text == null
        ? '(a new file, and not text)'
        : newFilePatch(path, text);
  }

  return describeUpdateDiff(
    status: entries.join('\n'),
    patches: patches,
    conflicts: conflicts,
  );
}

/// The patch of each file in [diff], the output of `git diff`, by its path:
/// the new one, or the old one for a file the diff deletes. Pure; exposed for
/// testing.
Map<String, String> splitPatches(String diff) {
  final patches = <String, String>{};
  final header = RegExp(r'^diff --git a/(.*) b/(.*)$');
  String? path;
  final lines = <String>[];
  void flush() {
    if (path != null) patches[path!] = lines.join('\n').trimRight();
    lines.clear();
  }

  for (final line in const LineSplitter().convert(diff)) {
    if (header.firstMatch(line) case final match?) {
      flush();
      path = match.group(2);
    }
    lines.add(line);
  }
  flush();
  return patches;
}

/// [text], a file the update added at [path], as a patch that adds it. Pure;
/// exposed for testing.
String newFilePatch(String path, String text) => [
  'new file $path',
  '--- /dev/null',
  '+++ b/$path',
  for (final line in const LineSplitter().convert(text)) '+$line',
].join('\n');

/// [status] and [patches] as the prompt reads them: the paths first, then each
/// patch, the [conflicts] ahead of the rest and the rest from the shortest.
///
/// Every patch is there. Where they come to more than [total] characters, the
/// longest are cut, at a line and all at the same length. They used to be left
/// out instead, and the longest patch is the largest change: an adoption whose
/// news was in two files got an entry that named the two and said nothing of
/// what changed in them. Of 50 adoptions of one project, all but two fit whole
/// into the default. Pure; exposed for testing.
UpdateDiff describeUpdateDiff({
  required String status,
  required Map<String, String> patches,
  List<String> conflicts = const [],
  int total = 200000,
}) {
  final buffer = StringBuffer()
    ..writeln('Paths the update touched (`git status --porcelain`):')
    ..writeln(status.trim().isEmpty ? '(none)' : status.trimRight());

  final paths = patches.keys.toList();
  final rest =
      [
        for (final path in paths)
          if (!conflicts.contains(path)) path,
      ]..sort((a, b) {
        final shorter = patches[a]!.length.compareTo(patches[b]!.length);
        // Patches of one length keep git's order: Dart's sort is not stable.
        return shorter != 0 ? shorter : paths.indexOf(a) - paths.indexOf(b);
      });
  final order = [...conflicts.where(patches.containsKey), ...rest];
  final limit = evenLimit([for (final p in patches.values) p.length], total);
  final partlyShown = <String>[];
  for (final path in order) {
    var body = patches[path]!;
    final cut = body.length > limit;
    if (cut) {
      final at = body.lastIndexOf('\n', limit);
      body = body.substring(0, at > 0 ? at : limit);
      partlyShown.add(path);
    }
    buffer
      ..writeln()
      ..writeln(
        '### $path${conflicts.contains(path) ? ' (conflicted: both sides '
                  'between the markers)' : ''}',
      )
      ..writeln('```diff')
      ..writeln(body)
      ..writeln('```');
    if (cut) {
      buffer.writeln('(cut at $limit characters; the rest is not shown)');
    }
  }
  return (
    text: buffer.toString().trimRight(),
    partlyShown: partlyShown..sort(),
  );
}

/// The length to cut texts of these [lengths] at, so that together they come to
/// no more than [total]: whatever the short ones leave of their equal share
/// goes to the long ones. The longest of [lengths] when all of them fit. Pure;
/// exposed for testing.
int evenLimit(List<int> lengths, int total) {
  final sorted = [...lengths]..sort();
  var left = total;
  for (final (i, length) in sorted.indexed) {
    final share = left ~/ (sorted.length - i);
    if (length > share) return share;
    left -= length;
  }
  return sorted.lastOrNull ?? total;
}

/// Inserts [entry] under `### For Contributors` → `#### Changed` in
/// `## [Unreleased]`, creating whichever headings are missing. Pure; exposed
/// for testing.
///
/// Adopting a template is a contributor-facing change: it moves CI, tooling
/// and developer setup, and every template adoption recorded in this project's
/// history lives in that subsection. When an adoption *does* change what the
/// published package does, that is a judgement the reviewer makes and moves —
/// the pull request body asks for exactly that — rather than something guessed
/// here from release notes.
///
/// A missing `#### Changed` goes where the order of the subsections puts it,
/// ahead of `#### Fixed` for one, as the upstream update files its own: see
/// [precedesChanged]. Nothing that is there already is moved.
String insertContributorChangelogEntry({
  required String currentChangelog,
  required String entry,
}) {
  // Wrapped here, in code: rule 2 of the prompt asks for 80 columns, and an
  // entry has come back one line per paragraph regardless. See [wrapListItem].
  // Its quotes are made straight first, as the upstream entry's are: a model
  // writes `’` whatever the CHANGELOG around it uses. See [withStraightQuotes].
  final item = wrapListItem(withStraightQuotes(entry));
  final lines = currentChangelog.split('\n');

  final unreleasedIdx = lines.indexWhere(
    (l) => l.startsWith('## [Unreleased]'),
  );
  if (unreleasedIdx == -1) {
    return _createUnreleasedWithEntry(lines, item);
  }

  // The Unreleased block runs to the next release heading, or to EOF.
  var unreleasedEnd = lines.length;
  for (var i = unreleasedIdx + 1; i < lines.length; i++) {
    if (lines[i].startsWith('## [') && !lines[i].contains('Unreleased')) {
      unreleasedEnd = i;
      break;
    }
  }

  final contributorsIdx = _indexIn(
    lines,
    unreleasedIdx + 1,
    unreleasedEnd,
    (l) => l.startsWith('### For Contributors'),
  );

  if (contributorsIdx == -1) {
    // No For Contributors block: create it at the end of Unreleased, which is
    // where the documented section order puts it — after For Users.
    final at = _trimmedEnd(lines, unreleasedEnd);
    return (List<String>.from(lines)..insertAll(at, [
          '',
          '### For Contributors',
          '',
          '#### Changed',
          '',
          item,
        ]))
        .join('\n');
  }

  // The For Contributors block runs to the next `###`/`##` heading.
  var contributorsEnd = unreleasedEnd;
  for (var i = contributorsIdx + 1; i < unreleasedEnd; i++) {
    if (lines[i].startsWith('## ') ||
        (lines[i].startsWith('### ') &&
            !lines[i].startsWith('### For Contributors'))) {
      contributorsEnd = i;
      break;
    }
  }

  // `#### Changed` matched exactly: `#### Changed (Breaking)` is a different
  // subsection, and a prefix match would file the entry under it.
  final changedIdx = _indexIn(
    lines,
    contributorsIdx + 1,
    contributorsEnd,
    (l) => l.trimRight() == '#### Changed',
  );

  if (changedIdx == -1) {
    final next = _indexIn(
      lines,
      contributorsIdx + 1,
      contributorsEnd,
      (l) => l.startsWith('#### ') && !precedesChanged(l),
    );
    final at = _trimmedEnd(lines, next == -1 ? contributorsEnd : next);
    return (List<String>.from(
      lines,
    )..insertAll(at, ['', '#### Changed', '', item])).join('\n');
  }

  // Insert at the top of the existing subsection, ahead of older entries,
  // spaced as they are: a blank line after the entry where they have one
  // between them, and where no item follows it at all. A blank line in a list
  // whose items have none makes it a loose list, each item a paragraph, and the
  // line was taken out by hand after an adoption.
  var at = changedIdx + 1;
  while (at < contributorsEnd && lines[at].trim().isEmpty) {
    at++;
  }
  final spaced =
      at >= contributorsEnd ||
      !lines[at].startsWith('- ') ||
      _itemsSpaced(lines, at, contributorsEnd);
  return (List<String>.from(
    lines,
  )..insertAll(at, [item, if (spaced) ''])).join('\n');
}

/// Whether the items of the list that starts at [start] are set apart by
/// blank lines, going by the first item that follows another before [end]:
/// false for a list of one, as the upstream update writes its entries.
bool _itemsSpaced(List<String> lines, int start, int end) {
  for (var i = start + 1; i < end && i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('- ')) return lines[i - 1].trim().isEmpty;
    // A blank or an indented line belongs to the item above.
    if (line.trim().isNotEmpty && !line.startsWith(' ')) return false;
  }
  return false;
}

/// Index of the first line in `[start, end)` satisfying [test], or -1.
int _indexIn(
  List<String> lines,
  int start,
  int end,
  bool Function(String) test,
) {
  for (var i = start; i < end && i < lines.length; i++) {
    if (test(lines[i])) return i;
  }
  return -1;
}

/// [end], backed up over trailing blank lines, so an insertion there keeps the
/// blank line that separates the block from whatever follows it.
int _trimmedEnd(List<String> lines, int end) {
  var at = end;
  while (at > 0 && lines[at - 1].trim().isEmpty) {
    at--;
  }
  return at;
}

/// Creates an `## [Unreleased]` section holding [entry], above the newest
/// release. Reached after a release, which deliberately leaves no empty
/// `## [Unreleased]` behind.
String _createUnreleasedWithEntry(List<String> lines, String entry) {
  var insertIndex = lines.length;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].startsWith('## [') && !lines[i].contains('Unreleased')) {
      insertIndex = i;
      break;
    }
  }

  return (List<String>.from(lines)..insertAll(insertIndex, [
        '## [Unreleased]',
        '',
        '### For Contributors',
        '',
        '#### Changed',
        '',
        entry,
        '',
      ]))
      .join('\n');
}

/// The field the model must return, and what it is.
///
/// Doubles as the schema every provider enforces natively, so the JSON contract
/// is checked by the provider rather than only asked for in the prompt.
const _templateEntryFields = <String, String>{
  'entry':
      'One top-level Markdown list item for "### For Contributors" → '
      '"#### Changed", with its indented continuation lines.',
  'conflicts':
      'One line for each file marked conflicted, "- `path`: " and what the '
      "template's side would change there. An empty string when none is.",
};

/// Asks the configured AI model to write the CHANGELOG entry for this adoption.
///
/// The prompt is given the template's own changelog *and* the diff the update
/// produced here. The second is what keeps the entry honest: a template
/// release describes everything it changed for every project generated from
/// it, while the diff shows the subset that actually landed in this one — the
/// rest arrives as a no-op and must not be announced as a change.
///
/// Returns what the model wrote, see [templateEntryFrom], and the model.
Future<({TemplateEntry written, AiModel model})>
generateTemplateChangelogEntry({
  required String fromVersion,
  required String toVersion,
  required String templateRepo,
  required String templateChangelog,
  required String updateDiff,
  required String currentChangelog,
  required List<ResolvedAiModel> models,
}) async {
  final compareUrl =
      'https://github.com/$templateRepo/compare/$fromVersion...$toVersion';

  final response = await callAi(
    models: models,
    prompt: templateEntryPrompt(
      fromVersion: fromVersion,
      toVersion: toVersion,
      templateChangelog: templateChangelog,
      updateDiff: updateDiff,
      currentChangelog: currentChangelog,
    ),
    jsonFields: _templateEntryFields,
  );

  return (
    written: templateEntryFrom(
      response.text,
      fallback:
          '- **copier template adopted: $fromVersion → $toVersion** — see the '
          'template changelog for this range ([compare]($compareUrl)). This '
          'entry was not generated automatically and needs writing.',
    ),
    model: response.model,
  );
}

/// What the model wrote of an adoption: the CHANGELOG entry, and what it says
/// of the conflicted files, see [conflictNotesFrom].
typedef TemplateEntry = ({String entry, String conflicts});

/// The [TemplateEntry] in a model's [answer], with [fallback] for an entry it
/// does not hold.
///
/// A fixed, honest entry beats a malformed one: the adoption is real even when
/// the model's output is not usable, and the entry itself says it needs
/// writing. Nothing is salvaged from the raw answer — a truncated or field-less
/// response reaching CHANGELOG.md verbatim is the failure this guards against.
/// Pure; exposed for testing.
TemplateEntry templateEntryFrom(String answer, {required String fallback}) {
  final fields = decodeAiJsonObject(answer);
  final entry = fields?['entry'];
  final conflicts = fields?['conflicts'];
  return (
    entry: entry is String && entry.trim().isNotEmpty
        ? entry.trimRight()
        : fallback,
    conflicts: conflicts is String ? conflicts : '',
  );
}

/// What the model is asked for the adoption's CHANGELOG entry: the template's
/// changelog for the range, [updateDiff] as [collectUpdateDiff] gives it, and
/// the head of [currentChangelog] for its style. Pure; exposed for testing.
String templateEntryPrompt({
  required String fromVersion,
  required String toVersion,
  required String templateChangelog,
  required String updateDiff,
  required String currentChangelog,
}) {
  final styleContext = currentChangelog.split('\n').take(200).join('\n');
  return '''
You are writing one CHANGELOG.md entry for a Dart package that is generated
from a copier template. The project just adopted template $fromVersion → $toVersion.

## The template's own changelog for this range:
$templateChangelog

## What this update changed in THIS project: the paths, then each file's patch
$updateDiff

## Existing CHANGELOG.md, for tone and formatting:
$styleContext

## Your task
Return a JSON object with EXACTLY TWO string fields:
- "entry": a single Markdown list item to file under "### For Contributors" →
  "#### Changed".
- "conflicts": for the person who resolves the conflicts, one line for each file
  marked conflicted, "- `path`: " and one sentence on what the template's side
  would change there. Empty when no file is marked conflicted.

## Rules for the entry
1. The first line must start exactly with:
   "- **copier template adopted: $fromVersion → $toVersion** — "
   using a real em-dash, then a short summary of what the adoption changes here.
2. Wrap lines at 80 characters. Continuation lines are indented by two spaces.
3. Say only what a patch above shows. The template's changelog describes the
   template, for every project generated from it: use it to explain WHY a
   change was made, never as evidence that it was made here. A change it names
   that no patch above shows did not land here — this project had it already,
   or does not render that file — so leave it out, or say plainly that it was
   already here. A change a patch shows is described from the patch, whether
   the template's changelog mentions it or not. Claiming what did not land here
   is the single most common failure of this step.
4. A file whose patch is cut short is described only as far as its patch goes.
   Leave out that it was cut: the reader of the entry has nothing of what you
   were given, and the pull request names those files.
5. A file marked conflicted holds both sides between copier's markers: this
   project's lines between "<<<<<<< before updating" and "=======", the
   template's between "=======" and ">>>>>>> after updating". Neither side is
   the outcome: a person resolves the file before this merges, and the entry is
   read long after that. So the entry says nothing of what stands between the
   markers, and does not say that a file was conflicted. That goes into
   "conflicts". What the same patch changes outside the markers did land here.
6. Name concrete files and settings, in backticks. Explain WHY a change matters,
   not just what moved — match the density of the existing entries above.
7. No headings, no nested bullet list, no trailing blank line. One list item.
8. Do not invent verification you did not see, and do not use the words
   "verified" or "tested" about anything not visible in the patches.

Return ONLY valid JSON, no markdown code fences.
''';
}

/// What the model says of each of the [conflicts], by path, from its lines
/// "- `path`: …" in [text]. A line about any other path is dropped: the pull
/// request lists the files copier left conflicted, and those alone. Pure;
/// exposed for testing.
Map<String, String> conflictNotesFrom(String text, List<String> conflicts) {
  final notes = <String, String>{};
  final item = RegExp(r'^\s*[-*]\s+`([^`]+)`\s*(?::|—|-)\s*(.*)$');
  String? path;
  for (final line in const LineSplitter().convert(text)) {
    final match = item.firstMatch(line);
    if (match != null) {
      path = conflicts.contains(match[1]) ? match[1] : null;
      if (path != null) notes[path] = match[2]!.trim();
    } else if (path != null && line.trim().isNotEmpty) {
      notes[path] = '${notes[path]} ${line.trim()}'.trim();
    }
  }
  return notes..removeWhere((_, note) => note.isEmpty);
}

/// A model's [prose] as Markdown that stays prose in the description of a pull
/// request: no tag that hides the rest, no mention, and no `#12`, which after a
/// word like "closes" would close that issue at the merge. Code spans are left
/// as they are: a run of backticks up to the next one of the same length. Pure;
/// exposed for testing.
String inertMarkdown(String prose) => prose.replaceAllMapped(
  RegExp(r'(?<![\\`])(`+)(?!`)[^\n]*?(?<!`)\1(?!`)|&|<|@(?=\w)|#(?=\d)'),
  (match) => switch (match[0]!) {
    '&' => '&amp;',
    '<' => '&lt;',
    '@' => '&#64;',
    '#' => '&#35;',
    final code => code,
  },
);

/// Applies the update end to end and returns what happened.
///
/// Ordering is load-bearing in two places. The current version is read *before*
/// copier runs, because copier rewrites the answers file that holds it. The
/// diff is collected before the CHANGELOG is edited, so the prompt describes
/// the update rather than this function's own edit.
Future<TemplateUpdateResult> applyTemplateUpdate({
  required String toVersion,
  List<ResolvedAiModel> models = const [],
  bool skipChangelog = false,
  Map<String, String> data = const {},
}) async {
  final packageDir = getPackageDir().path;

  final fromVersion = readRecordedTemplateVersion();
  logInfo('Current template version: $fromVersion');
  logInfo('Updating to: $toVersion');

  if (fromVersion == toVersion) {
    logWarn('Template already records $toVersion — running copier anyway.');
  }

  // Checked here rather than left to copier, which names nothing it objected
  // to. In CI this is also the tripwire for anything that dirties the tree
  // before this step: `fvm install` used to rewrite `.fvmrc` on every run,
  // which would have blocked every automated update outright.
  final dirty = await dirtyPaths(workingDirectory: packageDir);
  if (dirty.isNotEmpty) {
    throw Exception(
      'Working tree is not clean — copier refuses to update a dirty '
      'destination, including for untracked files.\n'
      '${dirty.map((l) => '  $l').join('\n')}\n'
      'Commit or stash these and retry.',
    );
  }

  // Fetched before the update, while the answers file still names the version
  // this project is coming from.
  var templateChangelog = '';
  var templateRepo = extractGitHubRepo(readCopierAnswers()['_src_path']!);
  try {
    final check = await checkForTemplateUpdates(
      targetVersion: toVersion,
      silent: true,
    );
    templateChangelog = check.changelog;
    templateRepo = check.templateRepo;
  } catch (e) {
    logWarn('Could not fetch the template changelog: $e');
  }

  final exitCode = await runCopierUpdate(
    version: toVersion,
    data: data,
    workingDirectory: packageDir,
  );
  if (exitCode != 0) {
    throw Exception('copier update failed with exit code $exitCode');
  }

  // Read before anything else here touches the answers file. An answer it does
  // not record is one the next update renders without.
  final unrecorded = unrecordedData(
    answers: File('$packageDir/.copier-answers.yml').readAsStringSync(),
    data: data,
  );
  for (final key in unrecorded) {
    logWarn(
      '.copier-answers.yml does not record --data $key=${data[key]}: no '
      'question by that name was asked in this version.',
    );
  }

  final conflicts = await findConflicts(workingDirectory: packageDir);
  if (conflicts.isEmpty) {
    logSuccess('copier merged everything cleanly.');
  } else {
    logWarn('copier left ${conflicts.length} file(s) conflicted:');
    for (final path in conflicts) {
      logWarn('  $path');
    }
  }

  // After the conflicts are known, so an unparseable file can be told apart
  // from a real formatter failure, and before the CHANGELOG entry is written
  // off the diff.
  await formatAfterUpdate(conflicts: conflicts, workingDirectory: packageDir);

  // After formatting, so the comparison sees what will be committed, and
  // before the CHANGELOG entry, which is this script's own text rather than
  // the merge's.
  final duplicateCheck = await checkDuplicatedText(
    version: toVersion,
    workingDirectory: packageDir,
  );

  final shippedPaths = pathsThatShip(
    await changedPaths(workingDirectory: packageDir),
  );

  final recorded = readRecordedTemplateVersion();
  final commitLanded = recorded == toVersion;
  if (!commitLanded) {
    logError(
      '.copier-answers.yml still records "$recorded", not "$toVersion". '
      'Without the bump the next run repeats this same update.',
    );
  }

  var changelogUpdated = false;
  var changelogError = '';
  var aiProvider = '';
  var partlyShown = const <String>[];
  var conflictNotes = const <String, String>{};

  if (skipChangelog) {
    changelogError = 'skipped by request';
  } else if (models.isEmpty) {
    changelogError = 'no AI model has a key';
    logWarn('No AI model has a key — skipping the CHANGELOG entry.');
  } else if (conflicts.contains('CHANGELOG.md')) {
    // Editing a file that still holds both sides of a conflict would bury the
    // markers inside a new entry and make the resolution harder to see.
    changelogError = 'CHANGELOG.md is conflicted';
    logWarn('CHANGELOG.md is conflicted — leaving it alone.');
  } else {
    try {
      final updateDiff = await collectUpdateDiff(
        workingDirectory: packageDir,
        conflicts: conflicts,
      );
      final changelogFile = File('$packageDir/CHANGELOG.md');
      final currentChangelog = changelogFile.readAsStringSync();

      logStep('Generating the CHANGELOG entry...');
      final generated = await generateTemplateChangelogEntry(
        fromVersion: fromVersion,
        toVersion: toVersion,
        templateRepo: templateRepo,
        templateChangelog: templateChangelog,
        updateDiff: updateDiff.text,
        currentChangelog: currentChangelog,
        models: models,
      );
      aiProvider = generated.model.id;
      partlyShown = updateDiff.partlyShown;
      conflictNotes = conflictNotesFrom(generated.written.conflicts, conflicts);

      changelogFile.writeAsStringSync(
        insertContributorChangelogEntry(
          currentChangelog: currentChangelog,
          entry: generated.written.entry,
        ),
      );
      changelogUpdated = true;
      logSuccess('CHANGELOG.md updated.');
    } catch (e) {
      changelogError = '$e';
      logWarn('CHANGELOG entry failed: $e');
    }
  }

  return TemplateUpdateResult(
    fromVersion: fromVersion,
    toVersion: toVersion,
    commitLanded: commitLanded,
    conflicts: conflicts,
    conflictNotes: conflictNotes,
    duplicates: duplicateCheck.found,
    duplicatesError: duplicateCheck.error,
    changelogUpdated: changelogUpdated,
    changelogError: changelogError,
    aiProvider: aiProvider,
    partlyShown: partlyShown,
    shippedPaths: shippedPaths,
    unrecordedData: unrecorded,
  );
}

/// Appends the result to a GitHub Actions outputs file.
void writeUpdateGitHubOutputs({
  required TemplateUpdateResult result,
  required String outputPath,
}) {
  final buffer = StringBuffer()
    ..writeln('from_version=${result.fromVersion}')
    ..writeln('to_version=${result.toVersion}')
    ..writeln('commit_landed=${result.commitLanded}')
    ..writeln('has_conflicts=${result.hasConflicts}')
    ..writeln('conflict_count=${result.conflicts.length}')
    ..writeln('has_duplicates=${result.hasDuplicates}')
    ..writeln('duplicate_count=${result.duplicates.length}')
    ..writeln('duplicates_checked=${result.duplicatesChecked}')
    ..writeln(
      'duplicates_error=${result.duplicatesError.replaceAll('\n', ' ')}',
    )
    ..writeln('changelog_updated=${result.changelogUpdated}')
    ..writeln('changelog_error=${result.changelogError.replaceAll('\n', ' ')}')
    ..writeln('ai_provider=${result.aiProvider}')
    ..writeln('partly_shown=${_asCode(result.partlyShown)}')
    ..writeln('shipped_paths=${_asCode(result.shippedPaths)}');

  if (result.conflicts.isEmpty) {
    buffer.writeln('conflict_files=');
  } else {
    buffer
      ..writeln('conflict_files<<CONFLICTS_EOF')
      ..writeln(
        [
          for (final path in result.conflicts)
            if (result.conflictNotes[path] case final note?)
              '- `$path`: ${inertMarkdown(note)}'
            else
              '- `$path`',
        ].join('\n'),
      );
    if (result.conflictNotes.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln(
          'After a path: what the template offers there, in the words of '
          '`${result.aiProvider}`. The CHANGELOG entry leaves it out.',
        );
    }
    buffer.writeln('CONFLICTS_EOF');
  }

  if (result.duplicates.isEmpty) {
    buffer.writeln('duplicate_files=');
  } else {
    buffer
      ..writeln('duplicate_files<<DUPLICATES_EOF')
      ..writeln(result.duplicates.map((d) => '- ${d.describe()}').join('\n'))
      ..writeln('DUPLICATES_EOF');
  }

  File(outputPath).writeAsStringSync(buffer.toString(), mode: FileMode.append);
}

/// [paths] as one line of code spans.
String _asCode(List<String> paths) => paths.map((p) => '`$p`').join(', ');

/// Prints a human-readable summary of the update.
void printUpdateSummary({required TemplateUpdateResult result}) {
  print('');
  print('========================================');
  print('  Template Update Applied');
  print('========================================');
  print('');
  print('  From:            ${result.fromVersion}');
  print('  To:              ${result.toVersion}');
  print(
    '  _commit landed:  ${result.commitLanded ? Colors.colorize('yes', Colors.green) : Colors.colorize('NO', Colors.red)}',
  );
  print(
    '  Conflicts:       ${result.conflicts.isEmpty ? Colors.colorize('none', Colors.green) : Colors.colorize('${result.conflicts.length}', Colors.red)}',
  );
  for (final path in result.conflicts) {
    print('                     $path');
  }
  if (result.unrecordedData.isNotEmpty) {
    print(
      '  Not recorded:    '
      '${Colors.colorize(result.unrecordedData.join(', '), Colors.yellow)}',
    );
  }
  print(
    '  Duplicates:      ${!result.duplicatesChecked
        ? Colors.colorize('not checked (${result.duplicatesError})', Colors.yellow)
        : result.duplicates.isEmpty
        ? Colors.colorize('none', Colors.green)
        : Colors.colorize('${result.duplicates.length}', Colors.red)}',
  );
  for (final d in result.duplicates) {
    print(
      '                     ${d.path} — ${d.lines.length} line(s), the first '
      'at lines ${d.firstAt.join(', ')}',
    );
  }
  print(
    '  CHANGELOG:       ${result.changelogUpdated ? Colors.colorize('updated', Colors.green) : 'not updated (${result.changelogError})'}',
  );
  if (result.aiProvider.isNotEmpty) {
    print('  Written by:      ${result.aiProvider}');
  }
  if (result.partlyShown.isNotEmpty) {
    print('  From the beginning only of:');
    for (final path in result.partlyShown) {
      print('                     $path');
    }
  }
  if (result.shippedPaths.isNotEmpty) {
    print('  Changed in what the package ships:');
    for (final path in result.shippedPaths) {
      print('                     $path');
    }
  }
  print('');
}
