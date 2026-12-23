import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../../scripts/src/common.dart';

/// The make targets whose scripts call the GitHub API.
///
/// The scripts' own helpers (`githubApiGet`, `githubApiFetch`, the upstream
/// source's `upstreamHttp`) send `GITHUB_TOKEN` or `GH_TOKEN` when one is set
/// and otherwise go anonymous — 60 requests an hour per runner address, shared
/// with every other job on it — without failing: a refused call leaves out what
/// it would have read, a refused compare an update entry's whole range. So a
/// step that forgets the token degrades quietly rather than fails, which is how
/// the update entry's step ran without one. `fetch-web` and
/// `verify-web-release` call `gh`, which needs one of the two as well.
///
/// Add a target here when its script starts calling GitHub.
const githubTargetPattern =
    'check-new-[A-Za-z0-9_]+-version|check-upstream-advisories|'
    'check-exists-[A-Za-z0-9_]+-frb-release|check-template-updates|'
    'update-template|update-evidence|update-changelog|fetch-web|'
    'verify-web-release';

/// The targets of [githubTargetPattern] that [script] runs through `make`, in
/// order.
///
/// Read the way the shell reads the command: a line ending in a backslash goes
/// on into the next, and between `make` and the target may stand options
/// (`-s`, `-C .`), assignments (`ARGS=…`) and other targets, up to where the
/// command ends (`;`, `&`, `|`, `)` or a newline). A target that reaches
/// `make` through a variable or a function's arguments (`make "$t"`,
/// `make "$@"`, `make ${{ matrix.target }}`) is not seen, nor one a script
/// the step calls runs: only running them could tell what they name. A listed name among a command's other
/// words counts even where it is not a target, which can only ask for a
/// token that was not needed.
List<String> githubTargetsIn(String script) {
  final joined = script.replaceAll(RegExp(r'\\\r?\n'), ' ');
  final target = RegExp('(?<=[\\s"\'])($githubTargetPattern)(?![\\w-])');
  return [
    for (final command in RegExp(
      r'(?<![\w./-])make(?![\w-])([^;&|\n)]*)',
    ).allMatches(joined))
      for (final match in target.allMatches(command.group(1)!)) match.group(1)!,
  ];
}

/// The names [target]'s script takes its token from.
/// `check-exists-*-frb-release` reads `GITHUB_TOKEN` alone, and stops without
/// it; the others go through `common.dart`'s helpers or `gh`, which take
/// either.
List<String> tokenNamesFor(String target) => target.startsWith('check-exists-')
    ? const ['GITHUB_TOKEN']
    : const ['GITHUB_TOKEN', 'GH_TOKEN'];

/// The value [name] has in a step, in the order Actions applies: the step's
/// own `env:` over its job's over the workflow's, so an empty value in the
/// step hides a token set for the job. Null when it is set nowhere, and when
/// the `env:` that would decide cannot be read (an expression in place of a
/// map): the test fails on what it cannot read rather than passing it.
String? envValue(String name, List<Object?> levels) {
  for (final env in levels) {
    if (env == null) continue;
    if (env is! Map) return null;
    if (env.containsKey(name)) return '${env[name] ?? ''}';
  }
  return null;
}

/// What a step runs: its `run:`, and the `script:` it hands an action such as
/// the Android emulator's.
String scriptOf(Map<Object?, Object?> step) {
  final inputs = step['with'];
  return [
    if (step['run'] case final String run) run,
    if (inputs is Map && inputs['script'] is String) inputs['script'] as String,
  ].join('\n');
}

/// Every step of [workflow] that runs one of [githubTargetPattern]'s targets,
/// as `job / step` with whether a token reaches it: a value that is not empty,
/// under a name each of its targets reads (see [envValue], [tokenNamesFor]).
List<({String step, bool token})> githubSteps(String workflow) {
  final doc = loadYaml(workflow);
  if (doc is! Map) return const [];
  final steps = <({String step, bool token})>[];
  final jobs = doc['jobs'];
  if (jobs is! Map) return const [];
  for (final MapEntry(key: jobName, value: job) in jobs.entries) {
    if (job is! Map) continue;
    final list = job['steps'];
    if (list is! List) continue;
    for (final (index, step) in list.indexed) {
      if (step is! Map) continue;
      final targets = githubTargetsIn(scriptOf(step));
      if (targets.isEmpty) continue;
      final levels = [step['env'], job['env'], doc['env']];
      bool carries(String name) =>
          (envValue(name, levels) ?? '').trim().isNotEmpty;
      steps.add((
        step: '$jobName / ${step['name'] ?? 'step ${index + 1}'}',
        token: targets.every((t) => tokenNamesFor(t).any(carries)),
      ));
    }
  }
  return steps;
}

/// The steps of a composite [action] that run one of [githubTargetPattern]'s
/// targets. Such a step takes its environment from the step that uses the
/// action, in another file, which this test does not follow; so none may
/// exist, and a target that calls GitHub runs in a workflow's own step.
List<String> githubActionSteps(String action) {
  final doc = loadYaml(action);
  final runs = doc is Map ? doc['runs'] : null;
  final list = runs is Map ? runs['steps'] : null;
  if (list is! List) return const [];
  return [
    for (final (index, step) in list.indexed)
      if (step is Map && githubTargetsIn(scriptOf(step)).isNotEmpty)
        '${step['name'] ?? 'step ${index + 1}'}',
  ];
}

void main() {
  group('githubSteps', () {
    String workflow({
      String top = '',
      String job = '',
      String step = '',
      String run = 'make update-changelog ARGS="--ci"',
    }) =>
        '''
$top
jobs:
  update:
    runs-on: ubuntu-latest
$job
    steps:
      - name: Write the entry
$step
        run: $run
      - name: Something else
        run: make test
''';

    test('finds the step, and the token in its own env', () {
      expect(
        githubSteps(
          workflow(
            step: r'''
        env:
          GITHUB_TOKEN: ${{ github.token }}''',
          ),
        ),
        [(step: 'update / Write the entry', token: true)],
      );
    });

    test("takes the job's env and the workflow's, and GH_TOKEN", () {
      expect(
        githubSteps(
          workflow(
            job: r'''
    env:
      GH_TOKEN: ${{ github.token }}''',
          ),
        ).single.token,
        isTrue,
      );
      expect(
        githubSteps(
          workflow(
            top: r'''
env:
  GITHUB_TOKEN: ${{ github.token }}''',
          ),
        ).single.token,
        isTrue,
      );
    });

    test('a step with other keys only has no token', () {
      expect(
        githubSteps(
          workflow(
            step: r'''
        env:
          AI_MODELS: ${{ vars.AI_MODELS }}''',
          ),
        ).single.token,
        isFalse,
      );
    });

    test('an empty value, or an env it cannot read, is no token', () {
      expect(
        githubSteps(
          workflow(
            step: '''
        env:
          GITHUB_TOKEN: ""''',
          ),
        ).single.token,
        isFalse,
      );
      expect(
        githubSteps(
          workflow(
            step: r'''
        env: ${{ fromJSON(inputs.env) }}''',
          ),
        ).single.token,
        isFalse,
      );
    });

    test("an empty value in the step hides the job's token", () {
      expect(
        githubSteps(
          workflow(
            job: r'''
    env:
      GITHUB_TOKEN: ${{ github.token }}''',
            step: '''
        env:
          GITHUB_TOKEN: ""''',
          ),
        ).single.token,
        isFalse,
      );
      expect(
        githubSteps(
          workflow(
            top: r'''
env:
  GH_TOKEN: ${{ github.token }}''',
            job: '''
    env:
      GH_TOKEN: ""''',
          ),
        ).single.token,
        isFalse,
      );
    });

    test('takes only GITHUB_TOKEN for the release check', () {
      String withToken(String name) => workflow(
        run: 'make check-exists-pkg-frb-release ARGS="--ci"',
        step: '''
        env:
          $name: \${{ github.token }}''',
      );
      expect(githubSteps(withToken('GH_TOKEN')).single.token, isFalse);
      expect(githubSteps(withToken('GITHUB_TOKEN')).single.token, isTrue);
    });

    test("reads the script an action's step is handed", () {
      expect(
        githubSteps('''
jobs:
  android:
    runs-on: ubuntu-latest
    steps:
      - name: Run on the emulator
        uses: some/emulator-runner@v2
        with:
          script: make fetch-web
'''),
        [(step: 'android / Run on the emulator', token: false)],
      );
    });
  });

  group('githubTargetsIn', () {
    test('names each target, and no other', () {
      for (final run in [
        'make check-new-upstream-version ARGS="--ci"',
        'make check-upstream-advisories',
        'make check-exists-pkg-frb-release ARGS="--ci"',
        'make check-template-updates',
        'make update-template ARGS="--version v1.2.3"',
        'make update-evidence ARGS="--out x"',
        'if make update-changelog ARGS="--ci"; then',
        r'${{ matrix.prefix }} make fetch-web',
        'make verify-web-release ARGS=--current',
      ]) {
        expect(githubTargetsIn(run), hasLength(1), reason: run);
      }
      for (final run in [
        'make test',
        'make check-web',
        'make verify-web',
        'make update-changelog-notes',
        'make check-template-updates-later',
        'cmake update-changelog',
        'remake update-changelog',
        'make test; echo update-changelog',
        'make test && ./update-changelog',
        'make\nupdate-changelog',
      ]) {
        expect(githubTargetsIn(run), isEmpty, reason: run);
      }
    });

    test('finds the target past options, assignments and other targets', () {
      for (final run in [
        'make -s update-changelog',
        'make --no-print-directory update-changelog',
        'make -C . update-changelog',
        'make ARGS="--ci" update-changelog',
        'make get update-changelog',
        'make "update-changelog"',
        'make \\\n  update-changelog ARGS="--ci"',
        r'out=$(make update-changelog)',
      ]) {
        expect(githubTargetsIn(run), ['update-changelog'], reason: run);
      }
    });

    test('finds every target of a script, each in its command', () {
      expect(
        githubTargetsIn(
          'make get\n'
          'make check-upstream-advisories || true\n'
          'make test && make fetch-web',
        ),
        ['check-upstream-advisories', 'fetch-web'],
      );
    });
  });

  test('a composite action that runs a target is named', () {
    expect(
      githubActionSteps('''
runs:
  using: composite
  steps:
    - name: Fetch it
      shell: bash
      run: make fetch-web
    - name: Something else
      shell: bash
      run: make get
'''),
      ['Fetch it'],
    );
  });

  test('every step of this project that calls GitHub carries a token', () {
    final workflows = Directory('${getPackageDir().path}/.github/workflows');
    final steps = [
      for (final file in workflows.listSync().whereType<File>())
        if (RegExp(r'\.ya?ml$').hasMatch(file.path))
          for (final step in githubSteps(file.readAsStringSync()))
            (file: file.uri.pathSegments.last, step: step),
    ];
    // The update entry's step is in every project, so a pattern that stopped
    // matching it would pass everything else by finding nothing.
    expect(
      steps.map((s) => s.step.step),
      contains(endsWith('/ Update CHANGELOG.md')),
    );
    expect(
      [
        for (final s in steps)
          if (!s.step.token) '${s.file}: ${s.step.step}',
      ],
      isEmpty,
      reason: 'these steps call the GitHub API without a token',
    );
  });

  test(
    'no composite action of this project runs a target that calls GitHub',
    () {
      final actions = Directory('${getPackageDir().path}/.github/actions');
      final found = [
        if (actions.existsSync())
          for (final file
              in actions.listSync(recursive: true).whereType<File>())
            if (RegExp(r'(^|/)action\.ya?ml$').hasMatch(file.path))
              for (final step in githubActionSteps(file.readAsStringSync()))
                '${file.parent.path.split('/').last}: $step',
      ];
      expect(
        found,
        isEmpty,
        reason:
            "a composite action's step takes its token from the step that uses "
            'it, which this test cannot follow: run the target from a workflow',
      );
    },
  );
}
