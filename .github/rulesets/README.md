# Repository rulesets & release protection

This directory holds the GitHub **repository rulesets** as committed JSON — the
source of truth, visible and editable in-repo — plus this runbook. Apply them
with:

```bash
make setup-repo-protections
```

which reads every `*.json` here, creates it on GitHub (idempotent by ruleset
name — existing ones are skipped unless `--update`), makes a merged pull request
delete its branch, turns on Dependabot alerts (*Dependabot alerts* below), sets
two Actions settings (*Actions settings* below) and configures the two release
environments, `native-build` and `pub.dev` (*The release environments* below).

Rulesets and environments live **on GitHub**, not in a repo file — GitHub does
not apply this directory automatically. `make setup-repo-protections` (or the
manual `gh api` calls below) pushes them there, so run it **after the GitHub repo
exists** (first push). A wrong bypass actor can lock a maintainer out of
releasing, so review before applying. All commands assume the
[`gh`](https://cli.github.com) CLI authenticated as a repo **admin**; replace
`djx-y-z/openmls_dart` if you renamed the repo.

## Why this exists (the supply-chain gap)

The native binaries that every consumer downloads at build time
(`hook/build.dart` → GitHub Release `openmls_frb-<crate>`) are produced by
`.github/workflows/build-openmls.yml`, which publishes a release when
**either** a `openmls_frb-*` tag is pushed **or** it is started manually on a
tag (`workflow_dispatch`). Without protection, any collaborator with `write` could
push a `openmls_frb-*` / `v*` tag or dispatch the workflow and ship a native
binary to consumers with no review — a supply-chain risk for a native/crypto
library. By contrast the pub.dev publish (`publish.yml`) is gated by the `pub.dev`
environment's required reviewers. The rulesets + `native-build` environment below
bring the native build up to the same bar, for runs of the workflows as written;
*Residual risks* says what the gate does not hold against.

## The rulesets

Repository role referenced by `actor_id`: **Admin = 5**, the only one on any
bypass list here. (4 is **Write** — not Maintain, as this file used to say — and
sat on the tag ruleset's list in earlier versions of this template.) GitHub
names the role behind each id on the live rulesets:

```bash
gh api graphql -F owner='{owner}' -F name='{repo}' -f query='
  query($owner: String!, $name: String!) {
    repository(owner: $owner, name: $name) {
      rulesets(first: 20) { nodes { name bypassActors(first: 10) {
        nodes { repositoryRoleName repositoryRoleDatabaseId bypassMode } } } }
    }
  }' --jq '.data.repository.rulesets.nodes[]'
```

| File | Ruleset | Target | Rules | Bypass |
|------|---------|--------|-------|--------|
| `protect-main.json` | Protect main branch | `~DEFAULT_BRANCH` | pull_request (0 approvals), required_status_checks, non_fast_forward, deletion | Admin (5) |
| `signing-commit.json` | Signing commit | `~ALL` branches except `dependabot/**/*`, `update-openmls-*`, `update-template-v*` | required_signatures, non_fast_forward | none by default |
| `delete-branches.json` | Delete branches | `~ALL` branches except `dependabot/**/*` | deletion | Admin (5) |
| `protect-release-tags.json` | Protect release tags | all tags (`~ALL`) | creation, update, deletion, required_signatures | Admin (5) |

The load-bearing one is **Protect release tags**. It targets **all tags**
(`~ALL`), so `creation` restricts creating *any* tag to Admin, the only role on
its bypass list — which covers the release-triggering `openmls_frb-*`
(native build) and `v*` (pub.dev) tags and every other tag, so no `write`
collaborator can mint a tag that starts a publish. (Only
`openmls_frb-*`/`v*` actually trigger a workflow; the `~ALL` scope is
defense-in-depth so the rule never lags behind a new trigger pattern.)
`update`+`deletion` make tags immutable to everyone but Admin;
`required_signatures` is belt-and-suspenders (`make release-frb` /
`make release` already sign tags), and Admin bypasses it. If GitHub ever
rejects `required_signatures` on a tag target, drop that one rule.

⚠ **Earlier versions of this template also put Write (4) on the list.** They
mapped 4 to Maintain, but GitHub names it `write` (the query above, run on a
generated project on 2026-10-07), so anyone with `write` could create, move
and delete any tag, the release tags included, unsigned. A project that applied
that version keeps it until it re-applies this file; the single-ruleset `PUT`
under *Apply* does that and touches nothing else. No automation needs the role:
the workflows react to tags and create GitHub Releases for tags that already
exist, and GitHub Apps, Dependabot and `GITHUB_TOKEN` were never on the list.
A co-maintainer who has to cut releases needs the Admin role. Whoever pushes a
tag, a publish by these workflows still waits for the required reviewers of the
`native-build` and `pub.dev` environments.

### Required status checks

`protect-main.json` requires twelve checks — **`FRB bindings were regenerated`**,
the job in `codegen-guard.yml`, plus the whole test matrix except
`test / Type-check (iOS)`, which is new and not required yet:

```
FRB bindings were regenerated
test / Test (Linux x86_64)
test / Test (Linux ARM64)
test / Test (macOS ARM64)
test / Test (Windows x86_64)
test / Security Audit (Rust)
test / Dependency Policy (cargo-deny)
test / MSRV (rust-version from Cargo.toml)
test / Workflow Lint (actionlint)
test / Cross-compile (Android arm64-v8a)
test / Cross-compile (Android armeabi-v7a)
test / Cross-compile (Android x86_64)
```

#### The asymmetry the list rests on

A required check is satisfied by a check run reporting on the pull request's head
commit. There are two ways a job can fail to run and they are **not** equivalent:

- a job excluded by a **job-level `if:`** still reports, as `skipped`, and that
  counts as satisfied;
- a workflow excluded by a **workflow-level `paths:`** reports **nothing**, and
  the pull request then waits for it forever — no setting reads a missing check
  as passed.

That is why `test.yml`'s `pull_request` trigger carries no `paths:` filter, and
why it must not regain one: every `test / …` leg above would otherwise block —
permanently, and with nothing to fix — exactly the pull requests that touch only
documentation. The filter stays on `push`, where it guards the cache scope rather
than a gate. If the whole matrix on a docs-only pull request ever becomes a real
cost, the fix is a job-level `if:` on the expensive legs, never the path filter
back. `codegen-guard.yml` has never had one, for the same reason, and no
job-level condition on the job that reports.

#### Drop any leg this project finds flaky

A required check that fails by itself teaches people to merge past required
checks, which costs more than the leg is worth. Remove such a leg from
`protect-main.json` — leaving it in the workflow, where it still reports — and
put it back the moment it is fixed, not before.

Two cautions before deciding which leg that is. **Count, do not rank on
reputation** — a flake gets attached to one leg early and stays attached; count
isolated failures (one leg red, the rest green) over recent runs instead. Expect
the count to be small and to prove less than it looks: three events spread over
four legs cannot tell a platform problem from chance, and the plausible
explanations are worth checking against the numbers rather than assumed — "the
slowest runner flakes" is the usual one, and in the project this comes from it
was false, the slowest leg by wall clock being the one that never flaked.

**Choose by what the absence costs**, which is knowable even when the cause is
not: a leg whose platform another required leg already covers is cheap to drop,
while the only leg covering its platform is not, however often it flakes.
Diagnosing the flake beats either exclusion.

A leg that never got a runner is not a flake, and does not count. GitHub cancels
a job it could not give a runner after about a quarter of an hour ("The job was
not acquired by Runner of type hosted even after multiple attempts"). It happens
to macOS arm64 jobs above all, `test / Test (macOS ARM64)` included.
`rerun-unstarted.yml` runs such a job again by itself, five times at most, in a
release's runs too. It does so only when no job of that run failed after it had
started and no newer run of its branch has replaced it.

`test / Update Coverage Badge` belongs in neither list — it is skipped on pull
requests, so it would be satisfied without asserting anything.

`integration / Integration (…)`, from `integration.yml`, runs the package inside
the example app on every platform, and is the check the update bot's pull request
most needs. Not required yet: an emulator job has to prove itself stable first, by
the count above. Once it has, add its contexts here and to `protect-main.json`,
but not while `integration.yml` filters its `pull_request` trigger by path. A
workflow its paths leave out reports nothing, and a required context with no
report holds the pull request forever, with nothing to fix. A job-level `if:` is
no way around it here: the jobs are a reusable workflow's, and a skipped call
reports one `integration` context, not the `integration / Integration (…)` ones a
ruleset would require. So the filter goes first, or a job that runs whenever it
would skip reports each of those contexts as passed. `integration / Package (…)`
belongs in neither list: it runs on a release only, so it would be skipped on
every pull request.

`Browser tests (Firefox)` and `Browser tests (Safari)`, from `web-engines.yml`,
run the crate's browser tests in the engines `test / Test (Linux x86_64)` does
not. They are not required, and cannot be while that workflow filters its
`pull_request` trigger by path: one it leaves out reports nothing, and a required
context with no report holds the pull request forever.

#### Field notes

The `test / ` prefix is part of the context and comes from the **job id** in
`test.yml` that calls the reusable workflow; the half after it is the called
job's `name:` in `test-reusable.yml`, matrix legs included. Rename either and
every context here stops matching silently, which surfaces as "waiting for
status" rather than as an error.

`Workflow Lint (actionlint)` is worth requiring for a reason the other legs do
not share: it is the only check that reads the workflows themselves, so it is the
one that can still report on a pull request whose other jobs never start because
the file that defines them does not parse.

The three `Cross-compile (Android …)` contexts are the easiest to forget, because
nothing else in a generated project compiles every Android ABI: leaving them out
is how the gap they were added to close comes back with the ruleset saying CI is
required. They also run under `publish.yml`, which calls the same reusable
workflow — so they sit between "start publishing" and "published", not only on
pull requests.

`integration_id: 15368` is GitHub Actions. Without it the context is satisfied by
*any* status of that name, including one posted through the API by a token
holding `repo:status`.

`strict_required_status_checks_policy` is `false` deliberately: `true` requires
every open pull request to be re-tested against the tip of the default branch
after each merge, which against a weekly grouped Dependabot batch is a rebase
treadmill and not a safety property.

Read this rule together with `bypass_actors` above. Admin is `always`, so it
turns a red — or an unreported — check into something an admin has to click past
on purpose. Worth having, and worth knowing which way it cuts: this is not "red
CI can no longer merge", and a context that stops being reported is recoverable
rather than a lockout. `make release-frb` / `make release` push their commit to
`main` directly and pass on the same bypass.

#### Changing the list

Verify a context string against a real **pull request** before requiring it. A
name read off a push to `main` is not proof, because the two triggers do not
produce the same set of check runs — `test / Update Coverage Badge` is the
example, reporting on a push and `skipped` on a pull request — and it is the
pull-request set a merge gate is measured against.

```bash
SHA=$(gh api repos/djx-y-z/openmls_dart/pulls/<N> --jq .head.sha)
gh api "repos/djx-y-z/openmls_dart/commits/$SHA/check-runs" \
  --jq '.check_runs[].name' | sort
```

Then apply with `make setup-repo-protections ARGS="--update"`: plain
`make setup-repo-protections` **skips** a ruleset that already exists, so the
edit would land in the file and nowhere else. `--update` PUTs the whole ruleset,
so diff the live one against the file first (see *Verify / roll back* below) —
anything changed in the UI and not written back here is overwritten. GitHub adds
its own defaults to what it stores (`do_not_enforce_on_create`,
`required_reviewers`), so expect those two back in the response; they are not
UI edits.

### Why Dependabot branches are excluded

**Signing commit** and **Delete branches** target `~ALL` branches, and the former
has *no* bypass actors — so nobody, an Admin included, may force-push a branch,
and only an Admin may delete one. That silently breaks Dependabot: it refreshes
an open PR by force-pushing a rewritten commit, so `non_fast_forward` makes it
impossible for a grouped action-bump PR to ever be rebased onto a moved `main`
(it comments "because the branch … is protected it was unable to do so" and gives
up), and `deletion` blocks `@dependabot recreate` and post-merge branch cleanup.

Excluding `refs/heads/dependabot/**/*` costs nothing in practice: Dependabot's
commits carry a valid GitHub signature regardless of the rule, and the branches
still have to pass `~DEFAULT_BRANCH`'s `pull_request` gate plus `main`'s own
`required_signatures` to reach `main`. Scope this with `ref_name.exclude`, **not**
with a bypass actor — the rulesets target `~ALL`, so a bypass actor would also
be exempt on `main` itself, which is the opposite of what is wanted.

It is not what lets `refresh-notices.yml` work, though, and reading it that way
is the trap. That workflow regenerates `THIRD_PARTY_NOTICES.txt` on Dependabot's
cargo pull requests and creates the commit through the GraphQL
`createCommitOnBranch` mutation, which signs, then reads `verification.verified`
back and fails unless it is `true`. It has to sign whatever this exclusion says:
the exclusion decides only what may be **pushed** onto these branches, while
`main`'s own `required_signatures` still checks every commit of a pull request
when it is **merged**. An unsigned commit is accepted here and then leaves the
pull request `BLOCKED` with every required context green — measured while the
workflow still committed with a plain `git push`. So requiring signatures on
these branches again, keeping the force-push and deletion exclusions by moving
`required_signatures` into a ruleset of its own, would not break that workflow.
The only commits it would newly constrain are Dependabot's own, which Dependabot
signs today; anything else unsigned on these branches is unmergeable already.

Mind the pattern's trailing `/*`. These are `fnmatch` patterns in pathname mode,
where a bare `**` does **not** cross a `/`: `refs/heads/dependabot/**` matches
`dependabot/foo` but *not* `dependabot/github_actions/github-actions-1f84650690`,
which is the shape Dependabot actually uses (and it goes deeper still when a
config scopes updates to a directory). Only `**/*` matches at any depth. Verify a
change to these patterns against the real branch name rather than by eye:

```bash
gh api repos/djx-y-z/openmls_dart/rules/branches/dependabot%2Fgithub_actions%2Fsome-branch \
  --jq '[.[] | .type] | join(", ")'    # expect empty
gh api repos/djx-y-z/openmls_dart/rules/branches/main \
  --jq '[.[] | .type] | join(", ")'    # expect the full set, unchanged
```

### Why the update checkers' branches are excluded from Signing commit

`peter-evans/create-pull-request` refreshes a branch that already exists by
rebuilding it on `main` and moving the ref, which is a force-push. These
branches were left in at first, because each update arrives on a branch of its
own rather than refreshing an old one. That held for the scheduled path only:
`force_update`, the documented way to regenerate an open update pull request,
was measured failing in a generated project on 2026-10-20. The App created its
signed commit through the API (`verified: true`), and the ref update was then
refused: "Cannot force-push to this branch". A scheduled run takes the same
path whenever a version's branch outlives its pull request, because the
idempotency gate looks for an open pull request, not for the branch.

So `refs/heads/update-openmls-*` and `refs/heads/update-template-v*` are
excluded from **Signing commit**, as Dependabot's branches are and at the same
cost: on those branches a push may rewrite history and need not be signed. The
App signs regardless (`sign-commits: true`), whoever can rewrite them could
already push to them, and reaching `main` still takes its pull-request gate.

⚠ Keep it an `exclude`. **Signing commit** is also what stops anyone, an Admin
included, from force-pushing `main`: **Protect main branch** has its own
`non_fast_forward`, but with an Admin bypass. A bypass actor here would exempt
the App on `main` too (see above), and splitting `non_fast_forward` into a
ruleset of its own, to keep signatures required on these branches, has to keep
that one on `~ALL` with no bypass, or `main` loses its only unconditional ban.

The patterns are exact on purpose: `update-*` would exempt any branch someone
happens to name that way. The branches stay under **Delete branches**, so the
App cannot delete one; a branch left behind by a closed update pull request is
removed by an Admin. Verify it against a name of the real shape, as above:

```bash
gh api repos/djx-y-z/openmls_dart/rules/branches/update-template-v1.0.0 \
  --jq '[.[] | .type] | join(", ")'    # expect: deletion
```

## Apply

```bash
make setup-repo-protections                   # apply all (skips existing rulesets)
make setup-repo-protections ARGS="--update"   # overwrite existing rulesets (PUT)
make setup-repo-protections ARGS="--no-environment"   # all but the release environments
make setup-repo-protections ARGS="--dry-run"   # show what would change; change nothing
```

Manual equivalent (per file), if you can't use the script:

```bash
gh api --method POST repos/djx-y-z/openmls_dart/rulesets \
  --input .github/rulesets/protect-release-tags.json
```

To update one existing ruleset and nothing else, `PUT` its file to its ID (from
the listing below):

```bash
gh api --method PUT repos/djx-y-z/openmls_dart/rulesets/<ID> \
  --input .github/rulesets/protect-release-tags.json
```

`--update` sends every file, so compare before overwriting: anything changed in
the UI and not written back here is lost. A payload that leaves
`require_extra_approval_for_unattributed_changes` out gets `true` — a generated
project's live `Protect main branch` read `true` after an `--update` from a file
without it — so `protect-main.json` says `true` and means what GitHub enforces.
GitHub describes it as one more approving review for a pull request that Copilot
opened without a human collaborator, "if a non-zero approval count is required".

**Verify / roll back:**

```bash
gh api repos/djx-y-z/openmls_dart/rulesets --jq '.[] | "\(.id)\t\(.name)"'
gh api --method DELETE repos/djx-y-z/openmls_dart/rulesets/<ID>   # roll back one
```

Prefer a dry run? `make setup-repo-protections ARGS="--dry-run"` prints what it
would send. GitHub's own trial mode, `"enforcement": "evaluate"`, is only
available with GitHub Enterprise.

## Actions settings

`make setup-repo-protections` also sets two of the repository's Actions
settings, on every run, `--no-environment` included
(`scripts/src/repo_protections.dart` holds both requests):

| Setting | Value |
|---|---|
| Approval for running fork pull request workflows | every outside contributor |
| Default `GITHUB_TOKEN` permissions | read; cannot approve pull requests |

- **Every outside contributor waits.** GitHub's default asks only a
  first-time contributor, so once one pull request of an author has been
  merged, their next ones run unasked. In a public repository a run from a
  fork gets no secrets and a read-only token (a private repository can be set
  to send it both), but it runs the fork's code — its `Makefile`, build
  scripts and workflow files included — on this repository's runners. Read the
  diff, `.github/` and the build files first of all, before approving the run.
- **Read-only by default.** Every workflow here declares its own
  `permissions:`, so this decides only what a new one starts with; an older
  repository can still default to a token that writes.

The script reads each back after writing it and warns about whatever still
differs, and `--dry-run` shows both with the exact requests. GitHub can refuse
them — an organization's policy can fix them for its repositories — and the
script then warns and goes on: set them at Settings → Actions → General.

## Dependabot alerts

`make setup-repo-protections` turns them on, on every run. GitHub leaves them
off in a new repository unless its owner has ticked "Automatically enable for
new repositories" in the account's own settings. While they are off, an advisory
GitHub holds against a crate or a pub package used here is told to nobody:
`.github/dependabot.yml` moves versions on a schedule, and its pull requests do
not say which of them fixes a hole. The actions get no alert either way: GitHub
makes none for an action pinned by commit, as every one here is. Only people with
write access see the alerts. By hand: Settings → Advanced Security → "Dependabot
alerts".

## The release environments (approval gates)

The two jobs that publish each run in an environment: `build-openmls.yml`'s
`create-release` (the native binaries) in `native-build`, and `publish.yml`'s
`publish` (the package) in `pub.dev`. A tag ruleset does not cover
`workflow_dispatch`, so these are what stands between a started run and a
publish. `make setup-repo-protections` configures both the same way
(`scripts/src/repo_protections.dart` builds the requests):

| | `native-build` | `pub.dev` |
|---|---|---|
| may enter | `openmls_frb-*` tags | `v*` tags |
| required reviewer | you | you |
| admins bypass the review | no | no |
| approving one's own run | allowed | allowed |

- **Tags only.** Each environment's deployment policy lets in its release tags
  and nothing else, so GitHub refuses a run started from a branch, `main`
  included, before the job starts, and one mistaken approval can no longer
  publish from one. Only an Admin can create those tags (*Protect release
  tags* above). A run dispatched on a tag, to repeat a release build, still
  enters. Both publishing jobs also skip themselves on a branch
  (`github.ref_type == 'tag'`): `publish` because `validate-package` makes its
  dry run, and `create-release` so that an honest dispatch on a branch
  publishes nothing even before this policy is set. That condition is part of
  the workflow file on the dispatched ref, which whoever can push the ref can
  change, so it is no control against them. This policy is the control for
  the two jobs that name an environment; it does not bind a job that names
  none.
  `test/scripts/repo_protections_test.dart` keeps the condition from being
  lost by mistake.
- **No admin bypass,** so an Admin's run waits for the review too.
- **Approving one's own run is allowed:** with a single maintainer, whoever
  pushes the release tag is the only person who can approve it.
- A wrong pattern stops a real release at the publish job ("not allowed to
  deploy") without publishing anything: correct the policy, then re-run the
  job.

`make setup-repo-protections ARGS="--dry-run"` shows each environment's
settings, what would change and the exact requests, and changes nothing. A
re-run converges on the same settings; a deployment policy someone added is
reported and left in place.

> Environment protections are not expressible as a committed file, so the
> script sets them through the environments API and this section is their
> source of truth. In a private repository what GitHub allows depends on the
> plan; when it refuses, the script warns and goes on.

## Project-specific / optional fields

- **`signing-commit.json` bypass (empty by default).** If a GitHub App pushes
  commits (e.g. the `check-openmls-updates.yml` update bot), it needs
  a bypass entry only when it pushes *unsigned* refs. Find its Integration id by
  the name in the App's URL, `github.com/apps/<slug>`, and add it to
  `bypass_actors`:
  ```bash
  gh api apps/<slug> --jq .id
  ```
  ```json
  { "actor_id": <APP_ID>, "actor_type": "Integration", "bypass_mode": "always" }
  ```
  If the bot commits via the API with `sign-commits: true` (already signed), it
  needs no bypass — leave the array empty. And if what the bot actually needs is
  to *force-push* or *delete* its own branch, add its ref pattern to
  `ref_name.exclude` instead: this ruleset covers `~ALL` branches, so a bypass
  actor would be exempt on `main` too.

## Optional hardening (review, not required)

- **"Protect main" approvals.** With a solo maintainer, 0 required approvals is
  only a "use PRs" hygiene gate — the Admin bypasses it anyway. Once you add
  non-admin write collaborators, raise `required_approving_review_count` to 1 and
  enable `require_last_push_approval` in `protect-main.json`, then re-run with
  `--update`.

## Residual risks (out of scope for rulesets)

- **A collaborator with `write`.** The `native-build` approval gate binds only
  the jobs that name its environment, and a workflow file comes from the ref its
  run starts on, which whoever can push that ref can change. Against someone
  with `write`, then, the limit is who holds `write`, not the gate. They need no
  workflow to change what consumers download: `write` can edit a GitHub Release,
  so unless that release is immutable (a setting that covers only releases
  published after it is turned on), a published version's archives can be
  replaced together with the checksums file the build hook verifies them
  against. What still holds against them: the tag rulesets keep them from
  creating, moving or deleting a tag, so pub.dev, which takes a version only
  from a run on the tag its tag pattern names for that version, gets one only
  when an Admin pushes it. Which workflow that run is, pub.dev does not check.
  Without its *Require GitHub Actions environment* (*Setting up pub.dev
  Publishing* in `CONTRIBUTING.md`) any workflow run on that tag can publish;
  with it, any job that names the `pub.dev` environment, once a reviewer
  approves it. While `main` requires no approval (*Optional hardening* above),
  either can be a workflow of theirs, `publish.yml` itself included: with the
  requirement the reviewer's approval is then the only check left, and without
  it there is none.
- **Build-time code execution.** A run dispatched on a branch executes that
  branch's `build.rs` and proc-macros, its dependencies' included, in the build
  runners before the `create-release` approval gate. Keeping those jobs free of
  secrets bounds what a malicious build script can take. It does not bound
  whoever can push the branch: they can change the workflow file itself, and a
  job of theirs can read any repository or organization secret. Only the
  secrets of an environment that will not run their job — a tag-only policy, or
  a reviewer other than them — are out of their reach.
- **Binary authenticity.** Every native release is now attested with SLSA build
  provenance (`actions/attest-build-provenance`), with an offline-verifiable
  Sigstore bundle attached to the release — see `SECURITY.md → Supply Chain
  Security → Authenticity`. Known limitation: `hook/build.dart` itself still
  verifies downloads by SHA256 only; attestation verification is manual
  (`gh attestation verify`).
