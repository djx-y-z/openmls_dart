# openmls Scripts

Development scripts for managing the openmls Dart package.

> **Important:** Always use `make` commands instead of calling scripts directly.
> The Makefile provides the correct environment and arguments.

## Scripts

| Script | Description | Makefile Command |
|--------|-------------|------------------|
| `check_new_upstream_version.dart` | Check for new upstream openmls version | `make check-new-openmls-version` |
| `update_lockfile.dart` | Update `rust/Cargo.lock` | `make rust-update` |
| `update_evidence.dart` | Collect what an upstream update changed | `make update-evidence` |
| `update_changelog.dart` | Write the CHANGELOG entry of an update with AI | `make update-changelog` |
| `check_upstream_advisories.dart` | Hold openmls/openmls's own advisories against `rust/Cargo.lock` | `make check-upstream-advisories` |
| `check_msrv.dart` | Check or raise the minimum Rust version | `make check-msrv` |
| `check_deployment_targets.dart` | Check or set the iOS, macOS and Android targets | `make check-targets` |
| `get_android_min_sdk.dart` | Read the Android minSdk from `.copier-answers.yml` | `make build-android` |
| `generate_third_party_notices.dart` | Write or check `THIRD_PARTY_NOTICES.txt` | `make third-party-notices`, `make verify-third-party-notices` |
| `verify_frb_pins.dart` | Check that every file names the same flutter_rust_bridge version | `make verify-frb-pins` |
| `verify_feature_graph.dart` | Check that no forbidden cargo feature is enabled | `make verify-feature-graph` |
| `check_template_updates.dart` | Check for new copier template version | `make check-template-updates` |
| `update_template.dart` | Apply a template update | `make update-template` |
| `generate_rust_api_web.dart` | List the functions that free an object on the web, from the bindings | `make codegen` |
| `web_module.dart` | Install and check the web module committed in `wasm/` | `make fetch-web`, `make verify-web`, `make verify-web-release`, `make check-web` |
| `verify_example_coverage.dart` | Fail on a bridged function the example's integration tests never call | `make verify-example-coverage` |
| `verify_example_library.dart` | Check the integration tests ran on the library they meant to | `make verify-example-library` |
| `test_example_ci.dart` | Run the integration tests as CI does: a failed test fails at once, a run that never got that far runs again | `make test-example-ci` |
| `verify_android_alignment.py` | Check that the Android libraries are 16 KB-aligned | `make verify-android-alignment` |
| `verify_library_loads.py` | Load a built library and check that the FRB runtime is in it | `make verify-library-loads` |
| `verify_release_artifacts.py` | Check that the release archives hold what their names say | `make verify-release-artifacts` |
| `verify_pub_limits.dart` | Check the package against pub.dev's upload limits | `make verify-pub-limits` |
| `check_exists_frb_release.dart` | Check if FRB release exists on GitHub | `make check-exists-openmls-frb-release` |
| `release_frb.dart` | Release the native crate (stage 1) | `make release-frb` |
| `release.dart` | Release the Dart package (stage 2) | `make release` |
| `setup_repo_protections.dart` | Apply the rulesets, repository settings and release environments | `make setup-repo-protections` |
| `get_version.dart` | Show the package and crate versions | `make version` |
| `get_flutter_version.dart` | Read the pinned Flutter version | `make setup-fvm` |

What they share is in `src/`.

## Checking for Upstream Updates

Check for new openmls releases and optionally update rust/Cargo.toml:

```bash
# Just check for updates
make check-new-openmls-version

# Check and update rust/Cargo.toml
make check-new-openmls-version ARGS="--update"

# Update to specific version
make check-new-openmls-version ARGS="--update --version X.Y.Z"

# Force update even if versions match
make check-new-openmls-version ARGS="--update --force"

# Output JSON for CI integration
make check-new-openmls-version ARGS="--json"
```

This script is used by both local development and the `check-openmls-updates.yml` workflow.

## Checking for Template Updates

Check for new versions of the copier template:

```bash
# Just check for updates
make check-template-updates

# Check against specific version
make check-template-updates ARGS="--version v1.7.0"

# Output JSON for scripting
make check-template-updates ARGS="--json"

# CI mode (write outputs to file)
make check-template-updates ARGS="--ci-output /path/to/output"
```

This script is used by the `check-template-updates.yml` workflow, which applies the update with `copier update` and opens a pull request carrying the result — a draft when copier could not merge something, when it merged the same lines in twice, or when the new version did not land in `.copier-answers.yml`.

## Regenerating FRB Bindings

When modifying Rust API code in `rust/src/api/`:

```bash
# Regenerate Flutter Rust Bridge bindings
make codegen

# Build the library the tests load
make build

# Test
make test
```

When updating the openmls version by hand (a daily workflow does it by itself):

```bash
# The version, in every file that names it
make check-new-openmls-version ARGS="--update"

# Cargo.lock (also regenerates THIRD_PARTY_NOTICES.txt)
make rust-update

# The bindings: no difference means the FFI surface did not move
make codegen

# Build the library the tests load
make build

# Test
make test
```

## Build System

Native libraries are managed via **native assets** (Dart 3.10+).

- **End users**: Precompiled binaries are downloaded from GitHub Releases (no Rust needed)
- **Developers**: Local build from source (requires Rust + protoc) takes priority

The build hook (`hook/build.dart`) handles library resolution:
1. Takes a local Rust build: `rust/target/release/` for this machine,
   `rust/target/<triple>/release/` for any other target. The make targets below
   stamp a build with the crate version and the lock file, and the hook stops
   with an error at one whose stamp is missing or does not match the tree
2. Without a local build, downloads the precompiled binary of the crate version
   from GitHub Releases
3. Checks its SHA256, and refuses a library whose checksum it cannot get

The web needs no hook: the module in `wasm/` reaches an app as a Flutter asset.

For local development:
```bash
# Build library from source (creates rust/target/release/)
make build

# Build for specific target (cross-compilation)
make build ARGS="--target aarch64-apple-ios"

# Build for Android (requires cargo-ndk + Android NDK)
make build-android ARGS="--target aarch64-linux-android"

# Build WASM for web (requires wasm-pack), installed over the committed wasm/
make build-web
make restore-web    # back to the committed module

# The committed module (scripts/web_module.dart)
make fetch-web             # the released module of the crate version (rewrites wasm/; gh)
make verify-web            # wasm/ against web_module.json, offline
make verify-web-release    # ...and against the attested release (gh)
make check-web             # wasm/ fits this tree, before a web run

# Run tests (uses local build)
make test
```

## CI Integration

The `check-openmls-updates.yml` workflow:
1. Runs daily to check for new openmls releases
2. Compares with current version in `rust/Cargo.toml`
3. Creates a PR if update available, with a CHANGELOG entry written by AI
4. The PR runs the whole test matrix. When it is red, `repair-build.yml` tries to
   repair it on the same branch

The `check-template-updates.yml` workflow:
1. Runs daily to check for new copier template versions
2. Compares with current version in `.copier-answers.yml`
3. Applies the update with `copier update` and reports what it could not merge
4. Runs the same three gates the pre-commit hook runs, and records the results
5. Opens a PR with the applied update — a draft when it needs a human to finish it
