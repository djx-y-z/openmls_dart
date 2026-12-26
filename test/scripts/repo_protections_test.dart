import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../../scripts/src/common.dart';
import '../../scripts/src/repo_protections.dart';

/// An environment as `GET repos/<slug>/environments/<name>` returns it once
/// setup_repo_protections.dart has configured it, trimmed to the fields read.
Map<String, Object?> configured({int reviewerId = 42}) => {
  'name': 'native-build',
  'can_admins_bypass': false,
  'protection_rules': [
    {
      'id': 1,
      'type': 'required_reviewers',
      'prevent_self_review': false,
      'reviewers': [
        {
          'type': 'User',
          'reviewer': {'login': 'maintainer', 'id': reviewerId},
        },
      ],
    },
    {'id': 2, 'type': 'branch_policy'},
  ],
  'deployment_branch_policy': {
    'protected_branches': false,
    'custom_branch_policies': true,
  },
};

const tagPolicy = {'id': 7, 'name': 'libfoo_frb-*', 'type': 'tag'};

void main() {
  group('releaseEnvironments', () {
    test('native-build takes the crate tags, pub.dev the package tags', () {
      expect(
        [
          for (final env in releaseEnvironments('libfoo_frb'))
            (env.name, env.tagPattern, env.job),
        ],
        [
          ('native-build', 'libfoo_frb-*', 'create-release'),
          ('pub.dev', 'v*', 'publish'),
        ],
      );
    });
  });

  group('environmentBody', () {
    test('sends every setting, the reviewer by numeric id', () {
      expect(
        jsonEncode(environmentBody(42)),
        jsonEncode({
          'wait_timer': 0,
          'prevent_self_review': false,
          'reviewers': [
            {'type': 'User', 'id': 42},
          ],
          'can_admins_bypass': false,
          'deployment_branch_policy': {
            'protected_branches': false,
            'custom_branch_policies': true,
          },
        }),
      );
    });

    test('lets in only the listed policies, never protected branches', () {
      final policy =
          environmentBody(1)['deployment_branch_policy']!
              as Map<String, Object?>;
      // GitHub requires exactly one of the two to be true.
      expect(policy['custom_branch_policies'], isTrue);
      expect(policy['protected_branches'], isFalse);
    });
  });

  test('tagPolicyBody names a tag policy, not a branch one', () {
    expect(tagPolicyBody('v*'), {'name': 'v*', 'type': 'tag'});
  });

  group('planTagPolicy', () {
    test('creates the policy when there is none', () {
      final plan = planTagPolicy(const [], 'libfoo_frb-*');
      expect(plan.create, isTrue);
      expect(plan.extra, isEmpty);
    });

    test('does not create it twice', () {
      final plan = planTagPolicy(const [tagPolicy], 'libfoo_frb-*');
      expect(plan.create, isFalse);
      expect(plan.extra, isEmpty);
    });

    test('a branch policy of the same name is not the tag policy', () {
      const branch = {'id': 8, 'name': 'libfoo_frb-*', 'type': 'branch'};
      final plan = planTagPolicy(const [branch], 'libfoo_frb-*');
      expect(plan.create, isTrue);
      expect(plan.extra, [branch]);
    });

    test('a policy without a type is a branch policy', () {
      const untyped = {'id': 9, 'name': 'libfoo_frb-*'};
      final plan = planTagPolicy(const [untyped], 'libfoo_frb-*');
      expect(plan.create, isTrue);
      expect(plan.extra, [untyped]);
    });

    test('reports every other policy and keeps it', () {
      const main = {'id': 10, 'name': 'main', 'type': 'branch'};
      const other = {'id': 11, 'name': 'v*', 'type': 'tag'};
      final plan = planTagPolicy(const [
        main,
        tagPolicy,
        other,
      ], 'libfoo_frb-*');
      expect(plan.create, isFalse);
      expect(plan.extra, [main, other]);
    });
  });

  group('environmentMismatches', () {
    List<String> check(
      Map<String, Object?> live, [
      List<Map<String, Object?>> policies = const [tagPolicy],
    ]) => environmentMismatches(
      live,
      policies,
      reviewerId: 42,
      tagPattern: 'libfoo_frb-*',
    );

    test('none for the environment the script sets up', () {
      expect(check(configured()), isEmpty);
    });

    test('an admin bypass', () {
      expect(check({...configured(), 'can_admins_bypass': true}), [
        contains('can_admins_bypass is true'),
      ]);
    });

    test('every branch allowed, which GitHub reports as a null policy', () {
      expect(check({...configured(), 'deployment_branch_policy': null}), [
        contains('deployment_branch_policy is null'),
      ]);
    });

    test('protected branches instead of the listed policies', () {
      expect(
        check({
          ...configured(),
          'deployment_branch_policy': {
            'protected_branches': true,
            'custom_branch_policies': false,
          },
        }),
        [contains('not custom policies only')],
      );
    });

    test('no required reviewers at all', () {
      expect(check({...configured(), 'protection_rules': const []}), [
        contains('no required reviewers'),
      ]);
    });

    test('someone else as the reviewer', () {
      expect(check(configured(reviewerId: 7)), [
        contains('user 42 is not a required reviewer'),
      ]);
    });

    test('self-review prevented', () {
      final live = configured();
      final rule = (live['protection_rules']! as List).first as Map;
      rule['prevent_self_review'] = true;
      expect(check(live), [contains('prevent_self_review is true')]);
    });

    test('a wait timer', () {
      final live = configured();
      (live['protection_rules']! as List).add({
        'type': 'wait_timer',
        'wait_timer': 5,
      });
      expect(check(live), [contains('wait timer')]);
    });

    test('the tag policy missing, and another policy present', () {
      expect(
        check(configured(), const [
          {'id': 3, 'name': 'main'},
        ]),
        [
          contains('no deployment policy for libfoo_frb-* tags'),
          allOf(contains('branch "main"'), contains('policy id 3')),
        ],
      );
    });
  });

  group('actionsSettings', () {
    ActionsSetting named(String path) =>
        actionsSettings.singleWhere((s) => s.path == path);

    test("makes every outside contributor's fork pull request wait", () {
      // GitHub's default, `first_time_contributors`, stops asking once an
      // author has had one pull request merged.
      expect(named('fork-pr-contributor-approval').body, {
        'approval_policy': 'all_external_contributors',
      });
    });

    test('gives a workflow without permissions a read-only token', () {
      expect(named('workflow').body, {
        'default_workflow_permissions': 'read',
        'can_approve_pull_request_reviews': false,
      });
    });

    test('sends each endpoint once', () {
      final paths = [for (final s in actionsSettings) s.path];
      expect(paths.toSet(), hasLength(paths.length));
    });
  });

  group('actionsSettingMismatches', () {
    final workflow = actionsSettings.singleWhere((s) => s.path == 'workflow');

    test('is empty when the read-back holds every field', () {
      expect(
        actionsSettingMismatches(workflow, {
          'default_workflow_permissions': 'read',
          'can_approve_pull_request_reviews': false,
          'extra': 'ignored',
        }),
        isEmpty,
      );
    });

    test('names each field that differs, with both values', () {
      expect(
        actionsSettingMismatches(workflow, {
          'default_workflow_permissions': 'write',
          'can_approve_pull_request_reviews': true,
        }),
        [
          'default_workflow_permissions is "write", not "read"',
          'can_approve_pull_request_reviews is true, not false',
        ],
      );
    });

    test('takes a field GitHub left out for a difference', () {
      final approval = actionsSettings.singleWhere(
        (s) => s.path == 'fork-pr-contributor-approval',
      );
      expect(actionsSettingMismatches(approval, {}), [
        'approval_policy is null, not "all_external_contributors"',
      ]);
    });
  });

  group('vulnerabilityAlertsOn', () {
    test('on when the request succeeds: there is no body to read', () {
      expect(vulnerabilityAlertsOn(exitCode: 0, stderr: ''), isTrue);
    });

    test('off when GitHub says so', () {
      expect(
        vulnerabilityAlertsOn(
          exitCode: 1,
          stderr: 'gh: Vulnerability alerts are disabled. (HTTP 404)\n',
        ),
        isFalse,
      );
    });

    test('unknown on any other answer, a 404 without that message too', () {
      for (final stderr in [
        'gh: Not Found (HTTP 404)',
        'gh: Bad credentials (HTTP 401)',
        'error connecting to api.github.com',
      ]) {
        expect(vulnerabilityAlertsOn(exitCode: 1, stderr: stderr), isNull);
      }
    });
  });

  group('pushTagPatterns', () {
    test('reads the tags under on: push:, quoted or not, comments dropped', () {
      const workflow = '''
name: Release

on:
  workflow_dispatch:
    inputs:
      dry-run:
        type: boolean
  push:
    # Release tags only.
    tags:
      - 'v*'  # v1.0.0, v1.0.1, ...
      - "release-*"
      - plain-*
    branches:
      - main

jobs:
  push:
    tags:
      - 'not-a-trigger'
''';
      expect(pushTagPatterns(workflow), ['v*', 'release-*', 'plain-*']);
    });

    test('nothing when the workflow is not pushed by tags', () {
      expect(pushTagPatterns('on:\n  workflow_dispatch:\njobs: {}\n'), isEmpty);
    });
  });

  // What this script sends is only right while the release workflows still
  // trigger on these tags and run their publishing job in these environments.
  group("this project's release workflows", () {
    final workflows = Directory('${getPackageDir().path}/.github/workflows');
    String read(String name) =>
        File('${workflows.path}/$name').readAsStringSync();
    final environments = {
      for (final env in releaseEnvironments(getCrateName())) env.name: env,
    };

    test('publish.yml is pushed by the pub.dev tags and runs in pub.dev', () {
      final publish = read('publish.yml');
      expect(pushTagPatterns(publish), [environments['pub.dev']!.tagPattern]);
      expect(publish, contains('environment: pub.dev'));
    });

    test(
      'the native build is pushed by the crate tags and runs in native-build',
      () {
        final builds = [
          for (final file in workflows.listSync().whereType<File>())
            if (RegExp(r'[/\\]build-[^/\\]+\.yml$').hasMatch(file.path) &&
                file.readAsStringSync().contains('environment: native-build'))
              file,
        ];
        expect(builds, hasLength(1), reason: 'one build workflow publishes');
        expect(pushTagPatterns(builds.single.readAsStringSync()), [
          environments['native-build']!.tagPattern,
        ]);
      },
    );

    // A job that publishes from a branch would ship that branch under the
    // version its files name. For these jobs, the environments' tag-only
    // policy refuses such a run. This condition is part of the workflow file
    // on the dispatched ref, so whoever can push that ref can change it, and
    // this test with it: what the test guards against is losing the condition
    // by mistake, in the files this project ships.
    test('every job in a release environment runs only on a tag', () {
      final jobs = [
        for (final file in workflows.listSync().whereType<File>())
          if (RegExp(r'\.ya?ml$').hasMatch(file.path))
            ...releaseEnvironmentJobs(file.readAsStringSync(), {
              for (final env in environments.values) env.name.toLowerCase(),
            }),
      ];
      expect(
        {for (final job in jobs) job.environment: job.name},
        {
          for (final env in environments.values)
            env.name.toLowerCase(): env.job,
        },
        reason: 'one job per release environment, the one set up for it',
      );
      expect(jobs, hasLength(environments.length));
      for (final job in jobs) {
        expect(
          requiresTag(job.condition),
          isTrue,
          reason:
              '${job.name} runs in ${job.environment} with if: '
              '${job.condition}',
        );
      }
    });
  });

  group('reading a workflow for its release jobs', () {
    const envs = {'native-build', 'pub.dev'};
    ({String name, String environment, String? condition}) only(String y) =>
        releaseEnvironmentJobs(y, envs).single;

    test('a flat && chain with the tag check runs only on a tag', () {
      expect(requiresTag("a != 'true' && github.ref_type == 'tag'"), isTrue);
      expect(
        requiresTag("github.ref_type == 'tag' && !inputs.dry-run"),
        isTrue,
      );
    });

    test('anything else is refused rather than read', () {
      expect(requiresTag(null), isFalse);
      expect(requiresTag("a != 'true'"), isFalse);
      expect(requiresTag("a && github.ref_type != 'tag'"), isFalse);
      expect(requiresTag("a && github.ref_type == 'tag' || b"), isFalse);
      expect(requiresTag("!(a && github.ref_type == 'tag')"), isFalse);
      expect(requiresTag(r"${{ a }} && github.ref_type == 'tag'"), isFalse);
      expect(requiresTag(r"${{ a && github.ref_type == 'tag' }}"), isFalse);
      expect(
        requiresTag(r"${{ a != 'true' }} && github.ref_type == 'tag' }}"),
        isFalse,
      );
    });

    test('a condition commented out is no condition', () {
      final job = only('''
jobs:
  create-release:
    if: a != 'true' # && github.ref_type == 'tag'
    environment: native-build
''');
      expect(job.condition, "a != 'true'");
      expect(requiresTag(job.condition), isFalse);
    });

    test('a condition continued on the next line is read whole', () {
      final job = only('''
jobs:
  create-release:
    if: a != 'true' && github.ref_type == 'tag'
      || github.event_name == 'workflow_dispatch'
    environment: native-build
''');
      expect(requiresTag(job.condition), isFalse);
    });

    test('a condition wrapped in a block scalar is refused', () {
      // The value ends in a newline, and with anything around `${{ }}` the
      // condition is a string, which actionlint reports as always true.
      final job = only(r'''
jobs:
  create-release:
    if: |
      ${{ github.ref_type == 'tag' }}
    environment: native-build
''');
      expect(job.condition, endsWith('\n'));
      expect(requiresTag(job.condition), isFalse);
    });

    test('a merge key is refused, not read past', () {
      expect(
        () => releaseEnvironmentJobs('''
jobs:
  create-release: &release
    if: github.ref_type == 'tag'
    environment: native-build
  mirror:
    <<: *release
    if: always
''', envs),
        throwsFormatException,
      );
    });

    test('a folded condition is read whole', () {
      final job = only('''
jobs:
  create-release:
    if: >-
      a != 'true' &&
      github.ref_type == 'tag'
    environment: native-build
''');
      expect(requiresTag(job.condition), isTrue);
    });

    test('every way of naming the environment finds the job', () {
      for (final environment in [
        'native-build',
        'Native-Build',
        "'native-build' # the binaries",
        '{name: native-build, url: https://example.com}',
        '\n      name: native-build',
      ]) {
        final job = only('''
jobs:
  "create-release":
    if: github.ref_type == 'tag'
    environment: $environment
''');
        expect(job.environment, 'native-build', reason: environment);
      }
    });

    test('a second job in the environment is found', () {
      final jobs = releaseEnvironmentJobs('''
jobs:
  create-release:
    if: github.ref_type == 'tag'
    environment: native-build
  other:
    environment: native-build
''', envs);
      expect(jobs.map((job) => job.name), ['create-release', 'other']);
      expect(requiresTag(jobs.last.condition), isFalse);
    });

    test('jobs in no release environment are left out', () {
      expect(
        releaseEnvironmentJobs('''
jobs:
  build:
    runs-on: ubuntu-latest
  deploy:
    environment: staging
''', envs),
        isEmpty,
      );
    });

    test('what cannot be read as a name or a condition fails', () {
      for (final workflow in [
        'jobs:\n  a:\n    environment: \${{ inputs.env }}\n',
        'jobs:\n  a:\n    environment: {url: https://example.com}\n',
        'jobs:\n  a:\n    environment: native-build\n    if: true\n',
        'jobs: [a]\n',
        '- not a workflow\n',
      ]) {
        expect(
          () => releaseEnvironmentJobs(workflow, envs),
          throwsFormatException,
          reason: workflow,
        );
      }
    });
  });
}

/// The jobs of [workflow] that run in one of [environments] (given in lower
/// case), each with its job-level `if:`, null when it has none. Environment
/// names are compared as GitHub compares them, without case.
///
/// Parsed as YAML, so comments, continued lines, quoting and the map form of
/// `environment:` read as GitHub reads them. What cannot be read as a literal
/// — an environment named by an expression or a map without a name, an `if:`
/// that is not a string, a file that is not a mapping — throws: it could be
/// one of [environments], and a check that cannot tell must not pass.
List<({String name, String environment, String? condition})>
releaseEnvironmentJobs(String workflow, Set<String> environments) {
  final document = loadYaml(workflow);
  if (document is! YamlMap) {
    throw const FormatException('A workflow is a mapping.');
  }
  final jobs = document['jobs'];
  if (jobs == null) return const [];
  if (jobs is! YamlMap) throw const FormatException('jobs: is not a mapping.');
  if (jobs.containsKey('<<')) {
    throw const FormatException('jobs: a merge key is not read.');
  }
  final found = <({String name, String environment, String? condition})>[];
  for (final MapEntry(:key, :value) in jobs.entries) {
    if (value is! YamlMap) throw FormatException('Job $key is not a mapping.');
    // A merge key would hide what it merges from this reading.
    if (value.containsKey('<<')) {
      throw FormatException('Job $key: a merge key is not read.');
    }
    final environment = value['environment'];
    if (environment == null) continue;
    final name = switch (environment) {
      final String literal => literal,
      final YamlMap map when map['name'] is String => map['name'] as String,
      _ => throw FormatException('Job $key: environment has no literal name.'),
    };
    if (name.contains(r'${{')) {
      throw FormatException('Job $key: environment is an expression.');
    }
    if (!environments.contains(name.toLowerCase())) continue;
    final condition = value['if'];
    if (condition != null && condition is! String) {
      throw FormatException('Job $key: if: is not a string.');
    }
    found.add((
      name: '$key',
      environment: name.toLowerCase(),
      condition: condition as String?,
    ));
  }
  return found;
}

/// Whether [condition] can hold only on a tag: a flat chain of `&&` with
/// `github.ref_type == 'tag'` as one of its links. `||`, parentheses, `${{`
/// and `}}` are refused rather than read. An alternative or a negated group
/// could hold off a tag, and a job's `if:` is an expression already, so it
/// needs no `${{ }}`: anything around one, such as a second wrapper or the
/// newline a block scalar ends in, makes the condition a string, which
/// actionlint reports as always true.
bool requiresTag(String? condition) {
  if (condition == null) return false;
  if (RegExp(r'\|\||[()]|\$\{\{|\}\}').hasMatch(condition)) return false;
  return condition
      .split('&&')
      .map((link) => link.trim())
      .contains("github.ref_type == 'tag'");
}
