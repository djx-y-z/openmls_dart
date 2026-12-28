# Security

## Architecture Overview

This library uses **Flutter Rust Bridge (FRB)** with the **OpenMLS** Rust crate.

**Key security properties:**

- **Memory safety** is handled by Rust's ownership system
- **Cryptographic operations** are implemented in OpenMLS, with RustCrypto for every ciphersuite but X-Wing (0x004D), which uses libcrux
- **No manual memory management** in Dart - what Rust holds for a Dart object is freed once Dart's garbage collector has collected the object
- **To release secrets at a known time, say so**: `MlsEngine.close()` for the database key, `dispose()` for an `MlsSignatureKeyPair` or `SecureBytes`

## Security Scope

### In Scope

This package provides Dart bindings to openmls via Flutter Rust Bridge. The security scope covers:

- **Memory safety** of the FRB wrapper and the hand-written Rust in `rust/src/api/`
- **Correct API usage** of the underlying openmls primitives
- **Secret handling** across the FFI boundary (deterministic `dispose()`, keeping secrets in Rust where possible)
- **Supply-chain integrity** of the prebuilt native binaries (build pipeline, fail-closed download verification, release/tag protections)

### Out of Scope

The core cryptography / functionality is implemented and maintained upstream in openmls — the algorithm implementations, their constant-time / side-channel resistance, and protocol design. Report those to the upstream project (see **Upstream Security** below).

### Threat Model Limitations

Out of scope for this wrapper:

- **Physical side-channels** (power analysis, electromagnetic emissions)
- **Fault injection** (Rowhammer, voltage/clock glitching)
- **Hardware vulnerabilities**
- **Compromised host** — secrets that cross into Dart's GC heap cannot be reliably erased

## Security Considerations

### A: Memory Safety (Rust-handled)

With FRB, memory management is handled automatically:

```dart
// FRB Architecture - no cleanup needed
final keyPair = MlsSignatureKeyPair.generate(ciphersuite: ciphersuite);
final signerBytes = serializeSigner(
  ciphersuite: ciphersuite,
  privateKey: keyPair.privateKey(),
  publicKey: keyPair.publicKey(),
);
// keyPair is freed at some point after it is no longer referenced,
// or at once with keyPair.dispose()
```

Rust's ownership system ensures:
- No use-after-free
- No double-free

### B: Key Material Handling

Never expose key material in logs or errors:

```dart
// WRONG - exposes key material
print('Signer key: $signerBytes');
throw Exception('Failed with key: $keyBytes');

// CORRECT - no key material in logs
print('Generated new signing key pair');
throw Exception('Key operation failed');
```

### C: Encrypted Storage (MlsEngine)

`MlsEngine` stores all MLS state in an encrypted database. Encryption is handled automatically:

| Platform | Backend | Encryption |
|----------|---------|------------|
| Native | SQLCipher | AES-256 full-database encryption |
| Web (WASM) | IndexedDB | AES-256-GCM via `crypto.subtle`, each value for the entry it is stored under |

```dart
// Provide a 32-byte encryption key. Store it in platform secure storage
// (Keychain, Android Keystore, flutter_secure_storage).
final engine = await MlsEngine.create(
  dbPath: 'mls_data.db',    // file path on native, IDB name on web
  encryptionKey: myKey,       // 32-byte AES-256 key
);

// ":memory:" is for tests: lost on drop on native, but not on the web (Known Limitations #2)
final testEngine = await MlsEngine.create(
  dbPath: ':memory:',
  encryptionKey: testKey,
);
```

**Engine lifecycle:**

```dart
// Close the engine to release the DB connection and encryption key resources.
// After close, all operations fail immediately with "MlsEngine is closed".
await engine.close();
assert(engine.isClosed()); // synchronous check

// Re-create from platform secure storage on unlock
engine = await MlsEngine.create(dbPath: 'mls_data.db', encryptionKey: myKey);
```

`close()` is idempotent (safe to call multiple times) and provides deterministic resource release — the app controls exactly when the DB connection is closed, rather than relying on Dart's garbage collector. This is useful for screen lock / app background scenarios where encryption key material should be released from memory as soon as possible.

**Note:** `close()` does not guarantee cryptographic zeroization of key material. On native, SQLCipher manages its own key memory; on WASM, the `CryptoKey` becomes eligible for browser GC. See [Known Limitations](#known-limitations).

**Key management requirements:**

- **Secure key storage** - the 32-byte encryption key must be stored in platform secure storage, not in plain files
- **Access control** - only the app should read/write MLS state
- **Backup considerations** - MLS state includes forward-secrecy keys; restoring old state breaks protocol guarantees

**Native hardening (SQLCipher).** Every connection is opened with:

| Setting | Why |
|---------|-----|
| raw key `x'<hex>'` | your 32 bytes are the AES key — no PBKDF2 pass over a passphrase |
| `cipher_memory_security = ON` | SQLCipher wipes its own working buffers on free and keeps them out of swap; those buffers hold MLS plaintext while it is being encrypted |
| `journal_mode = DELETE` | never WAL — a WAL side file holds committed data that a file-level backup or crash can drop |
| `journal_size_limit = 0` | empties the journal file with every commit; without it, the pages as they were before the last operations would stay there, deleted secrets included (#24) |
| `synchronous = FULL` | fsync on every commit |
| `locking_mode = EXCLUSIVE` | single writer, see below |
| file mode `0600` (Unix) | the file is created owner-only rather than with the process umask default (typically world-readable on desktops) |

`fullfsync` is deliberately **off**. On Apple platforms it additionally flushes the drive's own write cache, which measured **16 ms per MLS operation** against about half a millisecond without it — paid on every message sent and received. `synchronous = FULL` still fsyncs each commit, so the residual exposure is a power cut with data in a volatile drive cache, costing at most the last operation.

The wrapper zeroizes its own copies of stored values and of the hex-encoded key; the 32-byte key you pass in from Dart still lives in Dart's heap, and the buffer that carries it across is not wiped (see [Known Limitations](#known-limitations) #1 and #10).

**One engine per database file.** The database is locked exclusively: a second `MlsEngine` on the same file — another instance, isolate, or process — is refused with *"Database is already open by another connection or process"* instead of silently overwriting the first one's group state. `close()` releases the lock, and a second opener waits out a 5-second timeout before failing, which covers a brief overlap while the previous engine tears down. Do not share one database file between an app and an extension or background process. (An app-group shared container is doubly unsuitable on iOS: the system terminates a suspended app that still holds a lock on a file there — exception code `0xdead10cc`.)

Two mechanisms hold that lock, because on Unix neither is sufficient alone:

| mechanism | what it covers |
|---|---|
| `locking_mode = EXCLUSIVE` + a write transaction at open | SQLite's own locks, taken immediately so a second opener fails at `create()` rather than colliding on a later write |
| `<db_path>.lock`, held with `flock` for the engine's lifetime | keeps other engines out **across processes**, for as long as this one lives — which SQLite's locks alone do not |

The lock file exists because SQLite's locks are POSIX advisory (`fcntl`) locks, and POSIX releases *every* advisory lock a process holds on a file the moment that process closes *any* descriptor for it. SQLite compensates for descriptors it opened itself, but it cannot know about anyone else's. So a single ordinary read of the database file from elsewhere in your app — a backup copy, an integrity check, a crash reporter attaching the file — silently drops the exclusive lock while the engine is still running, with no error anywhere, and another process can then open the same database. A lock on a separate file is immune to that: `flock` binds the lock to one open file description rather than to the process, and nothing else ever opens that file.

What the lock file restores is precisely that **no second `MlsEngine` can open the database**. It does not put SQLite's own lock back: after such a read the engine keeps writing with no lock held on the database file itself, so a *non-engine* SQLite writer that has the key — a migration script, a `sqlite3` shell, a SQLite-based backup tool — is not excluded either before or after this change. Do not point one at a database an engine currently holds.

Consequences worth knowing:

- **An empty `<db_path>.lock` appears beside every database** on Unix (`0600`). The engine creates it and never deletes it — unlinking it would let the next opener create a fresh inode and lock that instead, which guards nothing. It holds no data, so it needs no special handling in backups; it is safe to delete only when no engine is running. Deleting it while one is running lets a second engine open the same database.
- **`":memory:"` databases take no lock file.** Each is private to its engine, so several may run at once.
- **A `file:` URI is rejected**, because the path it resolves to cannot be identified without parsing the URI's query parameters — such a database would silently get neither owner-only permissions nor a lock file. Pass a plain path.
- **Windows is not affected by the underlying defect** (its locks are mandatory and tied to the handle), and takes no lock file.

**Holding one engine open is fine.** The exclusive lock costs nothing while a single engine owns the file, and releasing it does not require lifecycle handling. Measured on macOS with an engine that is deliberately never closed: a Flutter hot restart drops the previous engine as the isolate tears down, and the next open completes in tens of milliseconds rather than waiting out the busy timeout; a `SIGKILL`ed process leaves no lock behind, because the operating system releases file locks when a process exits. It does leave the journal file, `<db_path>-journal`: empty, or, if the process died in the middle of an operation, with what the next open needs to undo that operation. `close()` earns its keep in three places — handing the file to another engine, releasing the encryption key at screen lock, and switching accounts — not as a routine per-operation step.

**One writer per database on the Web.** Browser tabs make this a different problem. Every tab of an origin runs its own WASM instance with its own `MlsEngine`, and they all address one IndexedDB database — so the engine-wide mutex that serializes overlapping calls, which is per instance, cannot see them. Two tabs could load the same snapshot, operate on it, and write back in turn, the later write-back dropping what the earlier one saved: a merged commit, an advanced ratchet, a stored proposal, and with it the group's synchronization.

A tab is opened and closed by the person using the application rather than by the application, so refusing the second one — what native does to a second process — would break something ordinary. Instead every load → operate → save cycle takes an **exclusive Web Lock** named after the IndexedDB database, and the tabs of an origin queue behind each other. (An engine needs a page: it cannot be created in a web worker.) An operation that cannot get in within 5 seconds — the native busy timeout, mirrored — fails with *"Database is busy"* rather than waiting behind a wedged tab forever. The lock is taken before any state is read, so that failure is retryable: the operation has loaded nothing and holds nothing.

- **It needs Web Locks**, which browsers have since Chrome 69, Firefox 96 and Safari 15.4. In an older one operations run without the cross-tab guarantee instead of failing, which is where the Web build stood before the lock existed. A page served over plain `http` from anywhere but `localhost` has no Web Locks either, but there no engine can be created at all (*Secure Context Requirement*).
- **A tab that dies releases the lock.** The browser owns it, so a crashed or closed tab cannot strand the database the way a stale lock file could.
- **A panic does not.** wasm32 aborts on panic (see [Known Limitations](#known-limitations) #12), so `Drop` never runs and the promise holding the lock stays pending — while the instance itself keeps working. Until the page is reloaded, later operations on that database then fail with *"Database is busy"*, or, on the engine that panicked, may never return. Reloading is the escape; retrying is not. On native the same panic unwinds and releases the lock.
- **It does not exclude a non-engine writer.** Anything else with the key that opens the same IndexedDB database is outside the lock — the same statement as `sqlite3` on native.

**The upgrade of a Web database.** `openmls_frb` 3.1.0 (package 5.1.0) encrypts every value for the place it is stored in, the database and the entry, and `MlsEngine.create` upgrades a database that an earlier release made. All of it is one transaction of IndexedDB's, together with the number of the database: every entry is decrypted, encrypted again, checked and read back before the transaction ends, and anything that goes wrong on the way, the end of the browser included, leaves the database as it was. The engine then works in the old format, says why in the browser's console, and the next one tries again; `schemaVersion()` returns 2 with the protection and 1 without. If another tab, or other code in the page, keeps the database open for 30 seconds, there is no engine: the browser then lets nobody else have it, and `create` fails and says so. It also does if an upgrade did not succeed and the browser goes on giving the database the new number, as old versions of Chrome do while other code keeps it open. Earlier releases cannot open an upgraded database, so a tab that still runs one can neither read it nor write to it. What an application has to know about this is in [README.md](README.md).

**Anti-rollback storage (deployment requirement).** Encryption at rest does not protect *freshness*. Anyone who can replace the database file with an older copy of itself — a snapshot restore, a backup rollback, a filesystem-level attacker — makes the engine reuse MLS state it has already spent.

- Put the database on rollback-protected storage: a hardware monotonic counter, TPM 2.0 NV storage, or Android StrongBox, and refuse to run when the counter and the database disagree.
- **Sealing the key in hardware is not a fix.** Secure Enclave / StrongBox / TPM protect confidentiality; the same key still decrypts the stale copy.
- MLS is not defenceless: every application message carries a fresh random `reuse_guard` (RFC 9420 §6.3.2), so a single rollback produces a rejected message rather than a repeated keystream. But the guard is 32 bits — across a large or repeated rollback the birthday bound (~2¹⁶ messages under one key) makes an actual collision, and with it keystream reuse, plausible.
- **iOS provides no app-accessible monotonic counter**, so on iOS this cannot be fully closed today; it is an accepted limitation.
- **On the web a single entry can be put back, not only the whole database.** Each entry is encrypted on its own. In an upgraded database its value opens in no other place, but nothing says how old it is. So whoever can write to the site's IndexedDB can still do this without the encryption key:
  - put an older value of an entry back in its place, without touching the rest;
  - delete entries, or the database;
  - put back a copy of the database from before the upgrade, also one in which values were swapped (*Known Limitations*, #26). It is upgraded like any other;
  - keep a database from being upgraded, by holding it open or by making the upgrade fail.
- **On the web the names of the entries are not encrypted, only their values.** Whoever can read the site's IndexedDB sees, without the encryption key, which groups are stored, by their IDs, and how many entries of which kind and size there are. So put nothing confidential into a group ID you choose.

### D: Initialization

Always initialize the library before use:

```dart
void main() async {
  await Openmls.init();  // Initialize FRB runtime
  runApp(MyApp());
}
```

### E: Group State Integrity

MLS group state must be consistent. Avoid:

- Processing the same message twice (replay)
- Skipping messages (causes epoch mismatch)
- Restoring old group state from backup (breaks forward secrecy)

The library returns errors for protocol violations. Handle them appropriately rather than silently ignoring.

**Past epoch secrets are retained material, and retaining them is a choice.** A
group keeps none by default (`maxPastEpochs: 0`). Above that — and unboundedly
under `setPastEpochDeletionPolicyKeepAll` — the secrets of past epochs stay in
the encrypted store, and they decrypt every application message of those
epochs, including traffic an attacker recorded before the commit that ended
them. That is what buys tolerance for a delivery service that reorders or
delays messages across a commit; it is paid for in forward secrecy. Keep the
number as low as the delivery service allows, and pair `keepAll` with a
retention schedule of your own (`deletePastEpochSecretsOlderThan`) — nothing
deletes them for you while it is set.

**A kept epoch also keeps its members as senders.** A member removed since an
epoch that is still kept can write a new application message with that epoch's
secrets, and the engine accepts it: that is what accepting a past epoch means.
`senderIndex` is the sender's leaf in the message's epoch, and a member added
later may hold that leaf now. Read who sent a message from `senderCredential`,
and whether it comes from an earlier epoch from `messageEpoch` — an application
that shows the sender, or decides on it, must not look `senderIndex` up in the
current group.

**A member that has been removed keeps the last epoch's secrets until
`deleteGroup`.** The engine decrypts nothing with them any more, not even a late
message of that epoch, but they stay in the encrypted database, where
`groupEpochAuthenticator` and `getPastResumptionPsk` still read them. Once the
application has read what it still needs (`groupMembers`), delete the group.

Secrets recorded by a version of this package built on OpenMLS 0.8.1 or earlier
carry no timestamp, so time-based deletion skips them in silence.
`deletePastEpochSecretsWithoutTimestamps` clears those; a deployment that kept
past epochs across that upgrade should run it once.

Concurrent Dart calls on one `MlsEngine` are safe: each operation loads its snapshot, runs, and writes back under an engine-wide lock, so overlapping calls queue instead of overwriting each other's state. Ordering across the *protocol* is still yours to get right — the lock decides who goes first, not what the correct order is.

## Supply Chain Security

- **SHA256 Checksums (fail-closed)**: pre-built native libraries are verified against a checksums file published in the same GitHub Release. Verification is **fail-closed** — if the checksums cannot be fetched or lack an entry for the archive, the build hook (`hook/build.dart`) **aborts** rather than loading an unverified binary. Each download is tried six times first, with a minute of pauses in all. There is **no override**: the hook downloads only the release of its own crate version, and every such release publishes the file. The `OPENMLS_ALLOW_UNVERIFIED_DOWNLOAD` that earlier versions of the hook read never took effect: Dart's and Flutter's hook runners give a hook only a fixed list of environment variables (`HOME`, `PATH`, `TMPDIR` and a few more). An override would have to be a pubspec user-define, and none is offered.
- **Dependency Auditing**: `cargo audit` (`make rust-audit`) and `cargo deny` (`make rust-deny`) run in CI. `cargo-deny` enforces RustSec advisories, an allowed-license list, and a source allow-list restricted to crates.io and explicitly-listed git repositories (see `rust/deny.toml`).

- **Build Provenance (authenticity)**: SHA256 verifies *integrity* but not *authenticity* — the checksums file ships in the same release as the archive. To break that self-trust, every release archive is attested with [GitHub Artifact Attestations](https://docs.github.com/en/actions/security-for-github-actions/using-artifact-attestations) (Sigstore, SLSA Build L2): CI signs a provenance statement proving each archive was built by this repository's tag-triggered `build-openmls.yml` workflow from a specific commit. Verify a downloaded archive with `gh attestation verify openmls_frb-<version>-<platform>.tar.gz --repo djx-y-z/openmls_dart --source-ref refs/tags/openmls_frb-<version> --signer-workflow djx-y-z/openmls_dart/.github/workflows/build-openmls.yml`: `--repo` alone accepts an attestation that any workflow of the repository made, a branch's included, while the other two hold it to the build of that version's tag; for fully offline verification use the attached `openmls_frb-<version>.sigstore.jsonl` bundle with `--bundle` and a pre-fetched `gh attestation trusted-root` with `--custom-trusted-root`, keeping `--source-ref` and `--signer-workflow`: the bundle comes from the release too.
- **The web's WASM module ships inside the package** (`wasm/`, a Flutter web asset), so a web build downloads nothing: what an app runs is what its `pubspec.lock` pins, by the published archive's SHA256. The module in that archive is the one the release workflow built and attested, checked three times: `make release` installs it only after comparing the release archive with its checksums file **and** verifying its build attestation (bound to the release tag and `build-openmls.yml`, as above), and commits it with `web_module.json`, which records its SHA256; every CI run checks that `wasm/` holds the files that manifest records and nothing else, and that they are the module released for the crate version the manifest names, attestation included, so a pull request that swaps the module — a binary diff nobody can review — has to change the manifest as well, which is text; and publish.yml checks that the tagged files are the attested release of the crate version being published, before the upload. Unlike a release asset, a published pub.dev version cannot be replaced.

> **Known limitation:** attestation verification of the native libraries is manual (the web module's, above, is not) — the build hook verifies the SHA256 and no attestation. Checking one means X.509 path validation and transparency-log proofs. The Dart team's [`sigstore`](https://pub.dev/packages/sigstore) package has them, but in a native library of its own, which the hook would have to download and load before it could check ours. Automatic (opt-in) verification via an installed `gh` CLI is a possible future hardening step.

### Load-time resolution is not re-verified

The checksum and attestation guarantees above cover the **download**. The file
that is actually `dlopen`ed is a *copy* the Dart SDK or flutter_tools placed
somewhere for the running toolchain, and `Openmls.init()` searches for it.
Where it looks, in this order, depends on how the program was built:

| Program | Places |
|---|---|
| Run from its project: `dart run`, `dart test`, `flutter test`, a Flutter app in debug or profile mode | `.dart_tool/lib/`, `../lib/` relative to the executable, `build/native_assets/<os>/`, `rust/target/release/`, then the system's search by name |
| Shipped for a desktop: built with `dart build`, or a Flutter app in release mode | its own bundle: the executable's directory (Windows) or `lib/` in it (Linux), `../lib/` relative to the executable, and the app's `Frameworks/` (macOS). On Linux, the system's search by name comes last |
| An Android or iOS app in release mode | `../lib/` relative to the executable, then the system's search by name, which finds the copy in the app |

Those copies are **not** hashed or otherwise re-verified at load time. `dlopen`
also runs a library's initializers before any check could inspect it, so a check
performed after opening would be too late in any case.

Practical consequences:

- In the first row every place but `../lib/` is relative to the current working
  directory, so anyone who can write to the project can supply the native code it
  runs. That is the same trust boundary as the source tree itself. A **shipped
  program** can be started from any directory, a download folder or a shared one
  included, so it looks at none of them. Nor does it ask macOS or Windows for the
  library by a bare name, because both look for one in the working directory as
  well.
- The step that asks the system comes from flutter_rust_bridge's loader, which
  first tries the directory named by the environment variable
  `FRB_DART_LOAD_EXTERNAL_LIBRARY_NATIVE_LIB_DIR`, in a shipped program on Linux
  too.
- A stale but loadable build in one of those directories is not detected.
  FRB's content-hash check covers only the *names* of the bridged functions —
  not their argument, return or error types, and not the openmls version —
  so an older binary built from the same set of function names loads silently
  even when what crosses the bridge has changed.

For a hardened deployment, pin the library explicitly and skip probing
entirely:

```dart
await Openmls.init(libraryPath: '/opt/myapp/lib/libopenmls_frb.so');
```

A pinned library is no more checked than a probed one, so replace it whenever
you upgrade this package, with a build of the `openmls_frb` version that
release's build hook downloads: the `version` in the package's
`rust/Cargo.toml`.

### Release & build-trigger protection

The native binaries above are published by `build-openmls.yml`, triggered by a `openmls_frb-*` tag push or by manual dispatch. Two controls guard a publish by that workflow, mirroring the `pub.dev` environment that gates `publish.yml`'s publish job:

- **Tag protection** — a repository ruleset reserves creating, moving, and deleting **all tags** to repository Admins, so a `write` collaborator cannot mint a release tag (`openmls_frb-*` / `v*`) or any other tag. Admins bypass it, its signature rule included; the release scripts sign their tags.
- **Approval gate** — the publishing job runs in the `native-build` environment, whose required reviewers must approve before that job releases a binary. Unlike the tag ruleset, this also covers the `workflow_dispatch` path.

The approval gate binds only the job that names its environment, and a workflow file comes from the ref its run starts on: against a collaborator with `write` access, the limit is who holds that access. Such a collaborator needs no workflow at all to change what the build hook downloads: `write` can edit a GitHub Release, so unless that release is immutable (a setting that covers only releases published after it is turned on), a published version's archives can be replaced together with the checksums file they are verified against. The attestation check above, with all three of its options, is the one that does not come from the release itself.

Setup, the exact `gh` commands to apply / verify / roll back, and residual risks are in [`.github/rulesets/README.md`](.github/rulesets/README.md).

CI workflows run with a least-privilege `GITHUB_TOKEN` (`contents: read` by default; the jobs that publish a release get the writes that takes, and three that start or re-run other workflows get `actions: write`), third-party actions are pinned to commit SHAs, and pub.dev publishing uses OIDC — no long-lived publishing tokens exist.

## Build Security

- **Automated Builds**: CI builds the released binaries from the tagged source, with pinned dependencies, and attests where they come from. That two builds give the same bytes is not checked
- **Minimal Dependencies**: We keep dependencies minimal and well-audited
- **LTO and Stripping**: Release builds use Link-Time Optimization and symbol stripping
- **Hardened profile**: the wrapper crate is compiled with `overflow-checks` (integer overflow panics instead of wrapping) and `unsafe_code = "deny"` on hand-written code
- **Static Analysis**: Dart (`dart analyze --fatal-infos`) and Rust (`cargo clippy`, warnings treated as errors) run in CI

## What's Handled by Rust/FRB

These concerns are handled automatically by the architecture:

| Concern | Handled By |
|---------|------------|
| FFI pointer management | Rust ownership |
| Resource cleanup | Rust drop semantics |
| Double-free prevention | Rust borrow checker |
| Buffer overflow prevention | Rust bounds checking |
| Use-after-free | Rust ownership |
| Cryptographic operations | OpenMLS + RustCrypto (libcrux for X-Wing) |
| Key zeroization | Rust (zeroize crate) |
| Encryption at rest (native) | SQLCipher |
| Encryption at rest (WASM) | Web Crypto API (`crypto.subtle`) |
| Key protection (WASM) | Non-extractable `CryptoKey` |

## Zeroing Sensitive Data

### SecureBytes wrapper (automatic zeroing)

```dart
// Wrap takes ownership - no extra copy
final secureData = SecureBytes.wrap(sensitiveBytes);
try {
  // ... use secureData.bytes ...
} finally {
  secureData.dispose(); // Immediate zeroing (recommended)
}

// Copy constructor - original NOT zeroed (caller responsible)
final secureCopy = SecureBytes(sensitiveBytes);
sensitiveBytes.zeroize(); // Zero the original yourself
```

### Manual zeroing extension

```dart
final sensitiveList = Uint8List.fromList([...]);
try {
  // ... use sensitiveList ...
} finally {
  sensitiveList.zeroize(); // Zero all bytes
}
```

### APIs that Return Sensitive Data

The following APIs return data that should be zeroized after use (via `SecureBytes.wrap()` or `.zeroize()`):

| API | Returns | Sensitivity |
|-----|---------|-------------|
| `MlsSignatureKeyPair.privateKey()` | Private signing key | HIGH — long-term key material |
| `serializeSigner()` | JSON with private key | HIGH — contains private key bytes |
| `engine.exportSecret()` | MLS exporter secret | HIGH — derived secret |
| `engine.exportWelcomeSecret()` | MLS exporter secret, before joining | HIGH — bit-for-bit the value `exportSecret` returns for that epoch |
| `engine.getPastResumptionPsk()` | Resumption PSK | HIGH — pre-shared key |

These return `Uint8List` or `List<int>` due to FRB signature constraints. Callers must zeroize.

### Limitations

- Dart's garbage collector may copy data before zeroing occurs
- These utilities provide defence-in-depth, not absolute security guarantees
- For critical secrets, prefer keeping them in Rust (opaque types with `zeroize` crate)

## Web (WASM) Security

### Web Crypto API

On WASM, the database encryption key is imported as a **non-extractable `CryptoKey`** via `crypto.subtle.importKey()`. The engine zeroizes its copies of the raw key immediately after the import, the one it hands to the browser included. `MlsEngine.create` also expands the key into a cipher of its own, which the upgrade of an old database needs, and wipes that before it returns. The buffer in which the key crossed from Dart is freed without that, so a copy can stay in WASM memory until something overwrites it (*Known Limitations*, #10).

**What this protects against:**
- Key extraction via `WebAssembly.Memory` inspection, once that copy is overwritten (the `CryptoKey` is not in WASM linear memory)
- Key extraction via JavaScript API (`crypto.subtle.exportKey()` fails for non-extractable keys)

**What this does NOT protect against:**
- Monkey-patching `crypto.subtle.encrypt/decrypt` to intercept plaintext (requires XSS)
- Browser extensions with page access
- Browser-level attacks (compromised browser binary)

### Web Deployment Recommendations

Since `crypto.subtle` protects the key but not the plaintext at the API boundary, preventing XSS is critical:

1. **Content Security Policy (CSP)** - Enable strict CSP headers:
   ```
   Content-Security-Policy: script-src 'self' 'wasm-unsafe-eval'; object-src 'none';
   ```
   `'wasm-unsafe-eval'` allows compiling WebAssembly, which `init()` needs, and no `eval` of JavaScript.
2. **HTTPS** - Required for `crypto.subtle` (also works on `localhost` for development)
3. **Minimize third-party scripts** - Each script on the page is a potential attack vector
4. **Subresource Integrity (SRI)** - Pin hashes of loaded scripts

### Secure Context Requirement

`crypto.subtle` requires a [secure context](https://developer.mozilla.org/en-US/docs/Web/Security/Secure_Contexts) (HTTPS or localhost). On any other page `MlsEngine.create` fails with *"crypto.subtle requires a secure context (HTTPS or localhost)"*.

## Known Limitations

1. **Dart VM memory:** Dart's garbage collector may copy data before Rust can zero it. This is a platform limitation. OpenMLS uses the `zeroize` crate for sensitive data on the Rust side.

2. **In-memory storage:** `MlsEngine.create(dbPath: ':memory:', ...)` creates an ephemeral in-memory database. All state is lost when the engine is dropped. Use a file path in production. On the web nothing is ephemeral about it: the name stands for a new, randomly named IndexedDB database, which stays in the browser, encrypted with the key you passed, until the site's data is cleared.

3. **Minimal `unsafe` code:** `unsafe_code = "deny"` covers the crate, with exactly two opt-outs. The hand-written one is the `Send + Sync` impl for `WasmCryptoKey` (wrapping `web_sys::CryptoKey`), sound because `wasm32-unknown-unknown` is single-threaded. The other is `rust/src/frb_generated.rs`, the flutter_rust_bridge-generated bridge — it ships inside this crate rather than in a dependency, is machine-generated rather than reviewed line by line, and carries its own `#[allow(unsafe_code)]`. Beyond those two, `unsafe` is in dependencies, the flutter_rust_bridge runtime, `rusqlite` and `web-sys` among them; OpenMLS itself forbids it. The native libraries also contain SQLCipher and OpenSSL, which are written in C.

4. **Concurrency:** Operations on one `MlsEngine` are serialized internally — each load → operate → save runs under an engine-wide async lock — and a second connection to the same database file is refused, so concurrent calls cannot lose each other's state. What the library cannot decide for you is *protocol* order: handing `processMessage` messages out of order still breaks the group's epoch sequence.

5. **Storage atomicity:** Each operation's write-back is a single SQL transaction (native) or IDB transaction (WASM) — including `deleteGroup`, which deletes the group's state and whatever else is filed under the group together — so a crash cannot apply half of one operation. Durability is `synchronous = FULL` without `fullfsync` (see Section C), so a power cut can still lose the last committed operation on Apple hardware. On the web, releases up to `openmls_frb` 3.0.0 (package 5.0.0) leave it to the browser when a transaction reaches the disk, and by default it may report one as saved before that, so a power cut can lose the last operations there too. Later releases ask for `durability: "strict"`: the browser hands the data to the disk first. Browsers know that since Chrome 83, Firefox 126 and Safari 15, and on Apple hardware not all of them ask for `fullfsync`. Database **migrations** are transactional — each runs in its own transaction with the version written atomically inside it, and a failed migration is fully rolled back.

    Every page of the native database carries an authentication code, so a page that a failing disk or someone with access to the file has changed is refused rather than read. Up to `openmls_frb` 2.6.1 (package 4.2.0) only the calls that need such a page fail. In later releases the first of them stops the engine: calls for every group fail from then on, until the engine is closed and created again, and only reads that SQLite still answers from memory succeed. An older copy of a page, put back in its place, carries a valid code and is read: against a rollback the code does not help (*Anti-rollback storage*, Section C).

6. **`test-utils` feature dependency:** The `openmls_basic_credential` crate — and only that crate — is compiled with its `test-utils` feature. It is required for `SignatureKeyPair::private()`, which powers the `privateKey()` API, and it gates nothing but that accessor. `openmls`'s own feature of the same name is **not** enabled, and must not be: it implies `openmls/backtrace`, under which `LibraryError::custom()` formats a symbolized Rust backtrace — build-machine paths, symbol names, crate layout — into an error that reaches the Dart caller through the ordinary error channel, with no panic involved. So the claim that this feature activates no production code path holds for `openmls_basic_credential` but never held for `openmls`. It was dropped once openmls 0.9.0 made `MlsGroup::public_group()` public, which covers everything the wrapper had used it for.

7. **Commit merging and refusal:** `processMessage` and `processMessageWithInspect` automatically merge staged commits after processing. To judge a commit first, call `inspectMessage`, which reports what the commit would do — each proposal with its authenticated sender (members, external senders, new members), the credential and keys an Update or Add introduces, the members it removes, the group context it leads to with every extension (`ExternalSenders` decoded) — and changes nothing; then process the same bytes only if the commit is acceptable. Limits an application must design for:
   - **A refusal is local.** It keeps the refusing member in its current epoch; it binds no one else. If any other member accepts the commit, the refuser is the one left behind and cannot read what follows. Which commit becomes the next epoch is decided by the delivery service. A policy is only enforced if every member applies it, or the delivery service does.
   - **A delivery service can fork a group** by delivering different commits for the same epoch to different members. MLS does not prevent this; it makes it detectable. Compare `groupEpochAuthenticator` between members (in-band or out of band) to detect it.
   - **Reported credentials are claims.** MLS authenticates who *signed* a message, not that a credential belongs to the identity it names. OpenMLS does not check that an Update keeps the proposer's identity, which is why `StagedProposalInfo` reports the new leaf next to the member it replaces. Verify every credential against the application's own trust source.
   - **An external commit can remove a member, and nothing checks which.** A commit from outside the group (`sender.kind` is `newMemberCommit`) may carry a Remove proposal. RFC 9420 §12.4.3.2 leaves it to the application to check that the removed member is one the joiner may replace, and OpenMLS does not check it. A client that joins again removes its own earlier leaf and no other, so compare both with the member it removes, the `affectedMember` of the Remove proposal: `stagedCommitInfo.committerSignatureKey`, because anyone can put another's name in a credential, and `stagedCommitInfo.committerCredential`, because a member can come back on its own key under another name. If either is new, only the application can tell whether it is right. Without that check, anyone who can obtain a GroupInfo that admits external joins can remove any member.
   - **Inspection consumes nothing.** An application message inspected is decrypted but its key stays in storage until it is processed; an inspection is not a delivery record, a replay check or a forward-secrecy step.
   - **Own messages cannot be inspected.** Under the default ciphertext wire format, a member cannot decrypt its own messages, its own pending commit included; apply an own commit the delivery service accepted with `mergePendingCommit`.
   - **Send a Welcome only after the delivery service accepted the commit** that creates it. A Welcome sent first can admit its recipients into an epoch that never happens.

8. **Unconditional proposal acceptance:** every call that makes a commit takes up all pending proposals, whoever sent them (`flexibleCommit` does so with `consumePendingProposals: true`), except a ReInit: applying a commit that carries one closes the group for good, and this package has no call that creates the successor group. Another member's commit can still carry one; `inspectMessage` reports it before it is applied. Applications should validate proposals at the application layer before calling commit operations — `inspectMessage` on a proposal message reports what it proposes before it is stored, so an unwanted one need not be processed at all. `clearPendingProposals` drops every pending proposal, but in this member's store alone: if another member commits one of them, this client cannot process that commit until it has read the proposal's message once more. An encrypted message cannot be read twice, so after one of those it has to join the group anew. `removePendingProposal` is no way to reject a received proposal: the engine returns a reference (`ProposalResult.proposalRef`) only for a proposal of this member's, and withdrawing even that one is safe only before its message is sent, since the other members keep their copy and may commit it. `flexibleCommit` refuses to run while a commit of this member is pending (`FlexibleCommitOptions.keepPending`): replacing a commit other members may already have applied would fork the group.

   **A pre-shared key proposal can stop a member, and split a group.** While one is pending, a member that does not have the key can neither send a message nor commit, except with `flexibleCommit` and `consumePendingProposals: false`, which leaves the pending proposals out. And a commit that takes it up can be processed only by the members that have the key: the others stay behind. Any member can send such a proposal, and after `openmls_frb` 2.6.1 (package 4.2.0) so can an external sender the group lists. It can name an external key under an ID nobody knows, or a resumption key, which MLS derives from an epoch of the group: a client has those of a group it created or joined by external commit, and of one it joined by a Welcome only with `numberOfResumptionPsks` above zero, which is not the default. It can also carry a nonce of the wrong length, which OpenMLS notices only when a commit takes it up. So take up only a pre-shared key your members agreed on. `inspectMessage` reports a proposal before it is stored, and `groupPendingProposals` afterwards; both give the ID of an external key (`externalPskId`), and none for a resumption key. To be rid of a pending one, commit without the pending proposals, or drop them with `clearPendingProposals`; a missing external key can also be stored with `storeExternalPsk`. Up to `openmls_frb` 2.6.1 no call stores such a key: with those releases, look for a `preSharedKey` in `groupPendingProposals` before every commit, and call `clearPendingProposals` first if there is one.

9. **X.509 certificate chain validation:** The `MlsCredential.x509()` function does not validate certificate chains (expiration, signatures, revocation, trust anchors). The application layer must validate X.509 chains before use.

10. **Intermediate buffers:** During signer serialization/deserialization, `serde_json` creates temporary `Vec<u8>` buffers containing sensitive data. flutter_rust_bridge does the same for every call: all its arguments and its result cross between Dart and Rust in such a buffer, the database key, signer bytes, pre-shared keys and plaintext included. A value on its way into the database passes through such buffers too, and SQLite takes small pieces of memory from a pool of its own that `cipher_memory_security` does not cover. These are dropped without zeroization. This is a platform limitation — Rust's allocator does not guarantee memory is not copied, so zeroizing every intermediate buffer provides limited benefit. On native platforms SQLite also keeps recently used pages of the database decrypted in memory for as long as the engine is open; `close()` wipes them.

11. **Web Crypto plaintext visibility:** On WASM, while the encryption key is protected as a non-extractable `CryptoKey`, plaintext is briefly visible during `crypto.subtle.encrypt/decrypt` calls. An attacker with XSS could monkey-patch these methods. Mitigate with strict CSP headers (see [Web Deployment Recommendations](#web-deployment-recommendations)).

12. **Panics skip zeroization on the web:** `wasm32-unknown-unknown` compiles with `panic = "abort"` by target default, and the release profile does not override it. A Rust panic there traps the WebAssembly instance instead of unwinding, so destructors never run and the zeroize-on-Drop a native build still performs — the snapshot's plaintext `HashMap`s and the database key material — is skipped, leaving that plaintext in the module's linear memory until the page drops it (typically a reload). Native targets unwind: `[profile.release]` deliberately carries no `panic` key, and a test asserts it stays that way. Ordinary, non-panicking operation zeroizes on both platforms; this gap opens only on the panic path.

13. **The post-quantum ciphersuites are experimental:** ten of the fourteen suites `supportedCiphersuites()` returns sit on provisional code points that are **not registered with IANA** and may be renumbered, changed or withdrawn — eight that [draft-ietf-mls-pq-ciphersuites](https://datatracker.ietf.org/doc/draft-ietf-mls-pq-ciphersuites) proposes, 0x0906, which that draft dropped, and X-Wing (0x004D) from an expired individual draft. It has happened: the releases after `openmls_frb` 2.6.1 (package 4.2.0) renumber the eight and derive keys differently on all nine ML-KEM suites, so [groups of earlier releases on the eight do not carry over, and one on 0x0906 only with all its members](README.md#post-quantum-groups-from-package-420-and-earlier). Several are pure ML-KEM/ML-DSA with no classical component to fall back on if the lattice assumptions break. Their implementations are pre-1.0: RustCrypto for nine of them, and [libcrux](https://github.com/cryspen/libcrux) for X-Wing — formally verified at the source level for ML-KEM, but with no side-channel-resistance verification of compiled binaries, and its maintainers advise consultation before production use.

    Up to `openmls_frb` 2.6.1 (package 4.2.0) they are also advertised by default: a leaf made without `capabilities`, or with an empty `MlsCapabilities.ciphersuites`, lists every suite, the experimental ones included. Later releases list the one suite the leaf is made for. A leaf made earlier keeps its list after the upgrade, until `proposeSelfUpdate` with `leafNodeCapabilities` replaces it. If you cannot upgrade, pass an explicit list of raw code points (`[0x0001, 0x0002, 0x0003]`, and the suite the leaf is for if it is another one) to `createGroupWithBuilder`, `proposeSelfUpdate` and `createKeyPackageWithOptions`.

    Exactly one suite uses the libcrux provider, and whether an advisory about the crates behind it matters here is judged over that bound; three tests in `rust/src/hybrid_crypto.rs` enforce it, and a change to crypto routing that leaves them green has not been reviewed. The bound does not cover `libcrux-sha3`: every post-quantum suite derives the key pairs of a commit with it, so an advisory about that crate concerns all ten. See [Post-Quantum Support](README.md#post-quantum-support-experimental) for the full suite table.

    **Up to `openmls_frb` 2.3.1 (package 3.2.1), X-Wing has a peer-triggerable denial of service** ([RUSTSEC-2026-0331](https://rustsec.org/advisories/RUSTSEC-2026-0331)). The `libcrux-kem` in those native libraries (0.0.7 in `openmls_frb` 1.5.0 to 2.0.1, 0.0.9 from 2.1.0) panics when it decodes an X-Wing public key shorter than 1184 bytes, and it decodes the recipient's key every time it encrypts to one. So a peer that supplies a malformed key — as the init key of a key package you add, as a member's leaf key that one of your commits encrypts to, or in the `GroupInfo` you join by external commit — makes that operation of yours panic. The peer learns nothing and forges nothing. Native builds surface the panic as a `PanicException` and save nothing; on the web it aborts (#12) with the engine's locks still held, so that database stays unusable until the page is reloaded (*A panic does not.*, Section C). Only clients working on 0x004D are affected — no other suite uses `libcrux-kem`. In later releases the same input fails with an ordinary error: up to `openmls_frb` 2.6.1 because this package checks the key's length before libcrux sees it, and after that because `libcrux-kem` 0.0.12 checks it itself. If you cannot upgrade, keep 0x004D away from peers you do not trust: create key packages and groups on other suites, and remember that an external join takes its suite from the `GroupInfo`.

14. **Up to `openmls_frb` 2.3.1 (package 3.2.1), any peer can crash the application with nested extensions** ([GHSA-gc79-23g3-8g52](https://github.com/openmls/openmls/security/advisories/GHSA-gc79-23g3-8g52)). The OpenMLS in those native libraries (0.8.0 to 0.9.0) decodes an extension's body before checking that its type is allowed where it appears, so input that nests extensions inside one another is decoded to whatever depth it specifies, until the stack runs out. Anyone who can send you messages can send it — the delivery service or any other user — whatever the ciphersuite: an incoming message (`processMessage`, `processMessageWithInspect` and the synchronous `mlsMessageExtractGroupId`, `mlsMessageExtractEpoch` and `mlsMessageContentType`), a `Welcome` you join or only inspect (`inspectWelcome`, `exportWelcomeSecret`), the `GroupInfo` and ratchet tree of a join, and key packages (`addMembers`, `proposeAdd`, `keyPackageLifetime` and the rest). Running out of stack is not a panic, so no `PanicException` stands in for it. In most environments the process ends; through a C FFI, as here, or in WebAssembly, the advisory says the outcome depends on the environment and linker configuration, at worst memory corruption. Neither was measured here. Later releases carry OpenMLS 0.9.1 or later, which checks the type first, so the same input fails with an ordinary error. If you cannot upgrade, the advisory suggests bounding the size of the messages you decode: that bounds the nesting depth too and may reduce exposure, though a cap also turns away the legitimately large ratchet trees and `GroupInfo`s of big groups.

15. **Up to `openmls_frb` 2.6.1 (package 4.2.0), the P-256 and P-384 suites rest on code that is meant to be constant-time and is not known to be** ([RUSTSEC-2026-0387](https://rustsec.org/advisories/RUSTSEC-2026-0387)). Those native libraries and WebAssembly modules carry the RustCrypto `crypto-bigint` 0.5.5, whose operations meant to run in constant time could, depending on the compiler and target CPU, compile to branches on secret values. Three of their thirteen suites are affected. On `mls128DhkemP256Aes128GcmSha256P256` (0x0002) and `mls128Mlkem768Aes256GcmSha384P256`, every signature computes with the private key and the signing nonce through crypto-bigint's modular addition and subtraction, which turn a borrow into a mask with no optimization barrier — the construct the fixed release guards. On `mls192Mlkem1024Aes256GcmSha384P384` the arithmetic is fiat-crypto, and crypto-bigint only range-checks, zero-checks and encodes the secrets. Whether this package's compiled code actually branches there was not measured, and the advisory leaves practical exploitability to the compiler, the CPU and an attacker who can observe a timing or microarchitectural side channel on the device. The other ten suites, 0x0001 and 0x0003 among them, do not run it on secret data: if you cannot upgrade and timing side channels are in your threat model, use those. Later releases carry `crypto-bigint` 0.7.12, past the fix in 0.7.6. Separately, `openmls_frb` 2.1.0 to 2.3.1 carry `ctutils` 0.4.2 ([RUSTSEC-2026-0385](https://rustsec.org/advisories/RUSTSEC-2026-0385)), whose constant-time masks could compile to branches on common platforms, and its `u128` comparisons on 32-bit targets; RustCrypto's ML-KEM decapsulation and ML-DSA signing, which every post-quantum suite but X-Wing (0x004D) runs on secret data, select and compare with it. Later releases carry 0.4.5 or later, which fixes it.

16. **Up to `openmls_frb` 2.3.1 (package 3.2.1), a member an external commit removes can stay in the group** ([GHSA-94v4-rg25-x625](https://github.com/openmls/openmls/security/advisories/GHSA-94v4-rg25-x625)). When an external commit removes a member, the removal truncates the ratchet tree and the joiner's own leaf extends it again, the OpenMLS in those native libraries (0.8.0 to 0.9.0) restores the removed leaf, and some parent nodes, from the tree as it was before the commit. A resync does that — `joinGroupExternalCommit` and `joinGroupExternalCommitV2` remove any member that has the joiner's signature key — and so does another client's external commit that includes a SelfRemove proposal (`leaveGroupViaSelfRemove`) by reference. The committer and every member that processes the commit compute the same tree, so nothing diverges, but the restored leaf keeps its encryption key and later commits keep encrypting path secrets to it: a party that holds the removed client's state and keeps processing the group's handshake messages can derive the secrets of every later epoch, so a resync no longer shuts out a client whose state was lost or is no longer trusted, and a member who left with SelfRemove keeps access. While two leaves share a signature key, no new member can join, by Welcome or by external commit — yet the commit that adds one still goes through for the members already in the group, leaving a leaf whose owner never joined. Only groups that accept external commits are affected. Later releases carry OpenMLS 0.9.2 or later, which leaves the regrown part of the tree blank, but upgrading does not repair a tree that was already written, and every epoch until the repair stays exposed to the holder of the removed client's state. To repair — once after upgrading, and after every external commit while you cannot — compare `groupMembers` with your own record of who belongs in the group and remove the leaves that do not with `removeMembers`, an ordinary commit that every version accepts. A member added while two leaves shared a key belongs in the group but never joined it: remove that leaf too, and add the member again once the duplicate is gone. A `signatureKey` listed twice marks the resync case, the restored copy usually at the higher `index`; its absence proves nothing, after a SelfRemove for one.

17. **Up to `openmls_frb` 2.4.0 (package 3.3.0), a Welcome can replace a group the client is in.** `joinGroupFromWelcome` and `joinGroupFromWelcomeWithOptions` accept a Welcome whose group ID the engine already stores, and write the group it describes over the stored one: OpenMLS checks that a joiner's group ID is unique among its groups (RFC 9420 §12.4.3.1) against storage, and those releases showed it only the part of storage that holds no group. Anyone who can deliver a Welcome to the client and knows the ID of a group it is in — the delivery service sees every group's ID, and every member knows its own group's — can create a group of their own under that ID and invite the client, which from then on shows that group's members under the old ID and encrypts its next messages to the group in that group's epoch. `createGroup` and `createGroupWithBuilder` overwrite the same way when given a `groupId` that is already stored, and so do `joinGroupExternalCommit` and `joinGroupExternalCommitV2`, which a client also calls to rejoin a group whose state it lost track of. A join that writes over a stored group keeps part of it: the proposals the client had pending, and the key pairs of the epoch the client was in. While those proposals are pending, OpenMLS refuses the client's application messages (`createMessage` fails), and the client's next commit takes them up — failing with "Duplicate signature key in proposals and group" when the group has applied one already. Later releases refuse the Welcome and the create, and an external join unless `replaceStoredGroup` is true, which then deletes every entry stored under the group ID in the write that stores the new group; a refused call writes nothing. Upgrading does not repair a group an affected release has already joined over: its old proposals stay pending until the client processes a commit from another member, and until then `createMessage` fails for it. For such a group, call `clearPendingProposals`, or resync it by external commit with `replaceStoredGroup: true`, which also removes the old key pairs. If you cannot upgrade, check before joining a Welcome: read its group ID with `inspectWelcome`, and if `groupEpoch` succeeds for that ID, the engine already stores a group under it. Joining that Welcome replaces the stored group — an affected release needs no `deleteGroup` for that, and on the Web must not call it (#18) — so join it only when that is what you want, such as accepting an invitation back into a group this client was removed from. After such a join, and after an external join into a group the engine stores, call `clearPendingProposals` for the group before anything else: measured against the code of an affected release, the client then commits again and the other members process it. Later releases refuse such a Welcome until the stored group has been deleted with `deleteGroup`, and such an external join until it passes `replaceStoredGroup: true`.

18. **Up to `openmls_frb` 2.4.0 (package 3.3.0), `deleteGroup` on the Web deletes every group.** Once OpenMLS has deleted a group's state, the engine purges whatever entries of the group are left, and on the Web — whose IndexedDB keys carry no group column — those releases took every entry that was not global for one of them. Deleting one group therefore loses the state of every other group in the same database; key packages and signature keys stay. An application that deletes a group when the client is removed from it hands this to anyone who can remove the client from a single group. Native platforms are not affected. Later releases purge only the group's own entries. State that is already lost cannot be restored: rejoin those groups as after any loss of state, by an external commit or a new Welcome. If you cannot upgrade, do not call `deleteGroup` on the Web — a group that stays stored only takes up space.

19. **Up to `openmls_frb` 2.6.1 (package 4.2.0), a native library you build yourself with a nightly Rust compiler can contain code an advisory names; the released libraries do not** ([RUSTSEC-2026-0620](https://rustsec.org/advisories/RUSTSEC-2026-0620)). On the AVX-512 backend of `curve25519-dalek` before 5.1.0, a scalar multiplication on an attacker-chosen Edwards or Ristretto point could give a wrong result; the advisory names a valid Ed25519 signature read as invalid as the worst case for `ed25519-dalek`, and X25519 as not affected. Those versions build on `curve25519-dalek` 4.1.3, which compiles that backend only with a nightly compiler, and every released native library is built with stable Rust: on x86_64 they carry the AVX2 and serial backends alone, and the other architectures and the WebAssembly module never had that backend. A library built with a nightly compiler does contain it, and uses it on a CPU with AVX-512 IFMA. Later releases carry 5.1.0 alone.

20. **Up to `openmls_frb` 2.5.0 (package 4.0.0), a processed message does not say which epoch it was sent in or whose it is, and a removed member's message can be read as another member's.** Reachable only in a group that keeps past epochs (`maxPastEpochs` above zero, or `setPastEpochDeletionPolicyKeepAll`); the default keeps none. `processMessage`, `processMessageWithInspect` and `inspectMessage` report `epoch`, which is the epoch the group is in, and `senderIndex`, which is the sender's leaf in the epoch the message was sent in. A member removed from the group still holds the secrets of the epochs it was in, so while one of those is kept it can write a new application message that the engine accepts. If its leaf has since been given to a new member, the result carries that leaf's index and the current epoch, and `groupMemberAt` with that index returns the new member: an application that names a message's sender that way attributes the removed member's message to the new one. Every release since 1.0.0 behaves so. Later releases add `messageEpoch` and `senderCredential`, which come from the epoch the message was sent in, and `senderMember` for a proposal a commit carries; `senderIndex` and `epoch` keep their meaning. If you cannot upgrade, keep no past epochs, or treat a `senderIndex` as unreliable for any message processed after a commit that removed a member: such releases give no way to tell a message of a past epoch from one of the current epoch.

21. **Up to `openmls_frb` 2.6.1 (package 4.2.0), a lower limit of past epochs keeps the oldest epochs and deletes the newest.** Lowering the number of past epochs a group keeps, with `setPastEpochDeletionPolicyMaxEpochs` or with `setConfiguration` and a smaller `maxPastEpochs`, is meant to delete the secrets of the oldest ones. Those releases do so only in a group that has reached its old limit. In a group that kept every epoch, or has not reached its limit yet, secrets the call was meant to delete stay in the database, and the messages of those epochs readable, until as many commits as the new limit have followed; and newer epochs are deleted in their place, so a message delayed from one of them can no longer be read. Later releases delete the oldest. If you cannot upgrade, make two calls before the one that lowers the limit: first `deletePastEpochSecretsOlderThan`, with `seconds` longer than the group has existed and `maxPastEpochs` set to the new limit, which keeps the newest epochs in those releases too, and then `setPastEpochDeletionPolicyKeepAll`. Without the second, a group that had a limit can be left with its epochs out of order, and the next commits then delete newer ones first. Where the limit has been lowered already, `deleteAllPastEpochSecrets` deletes what was kept by mistake.

22. **Up to `openmls_frb` 2.6.1 (package 4.2.0), the private key of an update proposal nobody committed stays in the database.** `proposeSelfUpdate` and `proposeSelfUpdateWithNewSigner` store the private key of the leaf they propose. Those releases delete it once this member applies a commit that takes the proposal up, and in no other case: not with `clearPendingProposals` or `removePendingProposal`, not when a commit leaves the proposal out, and not when the group is deleted or replaced or the member is removed from it. Later releases delete it in all of these cases, unless the stored leaf the key belongs to no longer reads, since only that leaf tells whose key it is. Such a key, and one an earlier release has lost track of, stays, and no call of this package removes it; it is encrypted like everything else in the database (Section C). Such a key opens nothing as long as its leaf never entered the ratchet tree, since members encrypt only to the leaves that are in it. The exception is a proposal another member committed after this one had cleared or withdrawn it, or had deleted or replaced the group: its key opens the path secrets that this commit and later ones encrypt to that leaf.

23. **Up to `openmls_frb` 2.6.1 (package 4.2.0), a call on the web can report success although the browser saved nothing.** When the disk or the site's storage quota is full, a browser can accept every write of an operation and still roll all of them back at the end. Those releases do not notice. The call returns its message, commit or key package, and the next call goes on from the state before it: the client does not know a commit it has sent and falls behind the group, a Welcome made for the key package cannot be joined, and the next message is encrypted with the key of the one before, where only MLS's random `reuse_guard` keeps the two keystreams apart (Section C). Later releases fail the call. If you cannot upgrade, keep the site well below its quota (`navigator.storage.estimate()`), and check with `groupEpoch` that your own commit has moved the group before you send it. Native platforms are not affected.

24. **Up to `openmls_frb` 2.6.1 (package 4.2.0), secrets an operation has deleted stay in the journal file.** Before SQLite changes a page of the database it copies the page to `<db_path>-journal`, and the exclusive lock of Section C makes it keep that file. So the pages the last operations changed are there as they were before: with the message keys a processed message used up, the private keys an update replaced, or a group that `deleteGroup` has deleted. They are encrypted like the database, so this matters where forward secrecy at rest does, to someone who gets the files and the key. They stay until `close()`; after a crash, until an engine is opened again, has written something and is closed. Later releases empty the file with every operation. If you cannot upgrade, call `close()` after a deletion that matters. The Web is not affected.

25. **Up to `openmls_frb` 2.6.1 (package 4.2.0), the signature keys you pass are copied into the database.** Creating or joining a group, `selfUpdateWithNewSigner` and `proposeSelfUpdateWithNewSigner` store the signer they are given. Nothing reads that copy, no call returns or deletes it, and it stays after `deleteGroup`. It is encrypted like the rest, so whoever opens the database with its key has those private keys too. Later releases store none, and delete the copies when they open the database; should that fail, on a damaged page for one, they open it all the same and try again the next time. If you cannot upgrade, only deleting the database removes them.

26. **Up to `openmls_frb` 3.0.0 (package 5.0.0), on the web, one entry's value can be put in another's place.** Each value in IndexedDB is encrypted, but not for the entry it is stored under. So whoever can write to the site's IndexedDB can, without the encryption key, put a value of one group in the same place of another, and the engine takes it for that group's own. Then the group's messages can go out encrypted with keys that the members of the other group have, `exportSecret` can return the other group's secret, and a group set to encrypt its commits and proposals can send them unencrypted. That takes a script on the same origin, an extension with access to the site, or access to the browser's profile on the disk. A whole group put under another's ID is refused since `openmls_frb` 3.0.0. Later releases encrypt each value for its place and upgrade an existing database (Section C); values that were swapped before the upgrade stay swapped. Native platforms are not affected: SQLCipher authenticates every page together with its number.

## Code Review Security Checklist

When reviewing code changes, verify:

- [ ] No `':memory:'` databases in production code
- [ ] No key material in logs or error messages
- [ ] `Openmls.init()` called before any operations
- [ ] `engine.close()` called on screen lock / app background
- [ ] One `MlsEngine` per database file — no second engine, isolate, or process on the same path
- [ ] Database stored on rollback-protected storage (see Section C)
- [ ] Encryption key stored in platform secure storage (not hardcoded)
- [ ] Error handling doesn't leak sensitive information
- [ ] MLS protocol messages processed in order
- [ ] Sensitive data in Dart uses `SecureBytes` or `.zeroize()` extension
- [ ] No hardcoded keys or secrets
- [ ] Web deployments use strict CSP headers

## Fuzzing

A `cargo-fuzz` harness lives under `rust/fuzz/`. Add one target per byte-parsing
entry point that handles untrusted input (deserializers, message parsers,
decryptors). A `Fuzz` workflow builds and runs every target on `rust/**` pull
requests and on a weekly schedule.

Seed the corpus with valid inputs so fuzzing starts from structurally-correct
data instead of discovering your formats blind: extend
`rust/fuzz/examples/gen_corpus.rs` whenever you add a target. CI regenerates
the corpus (`make fuzz-seed`) before every run.

```bash
make setup-fuzz                          # one-time: nightly toolchain + cargo-fuzz
make fuzz-list                           # list targets
make fuzz-seed                           # generate seed corpus under rust/fuzz/corpus/
make fuzz ARGS="mls_message -- -max_total_time=60"
```

## Upstream Security

This package wraps OpenMLS. For security issues in the underlying library:

- Check the upstream repository: [openmls/openmls](https://github.com/openmls/openmls)
- Security advisories may be published there first

## Reporting a Vulnerability

If you discover a security vulnerability, please report it responsibly:

1. **Do NOT** open a public GitHub issue for security vulnerabilities
2. Use [GitHub's private vulnerability reporting](https://github.com/djx-y-z/openmls_dart/security/advisories/new)
   — it opens a draft advisory only the maintainers can see, and it is the one
   channel that needs no contact details published anywhere. It has to be
   enabled once per repository (Settings → Security → Private vulnerability
   reporting) before that link works for outside reporters.
3. Include as much detail as possible:
   - Description of the vulnerability
   - Steps to reproduce
   - Potential impact
   - Suggested fix (if any)

## Response Timeline

- **Acknowledgment**: Within 48 hours
- **Initial Assessment**: Within 1 week
- **Fix Development**: Depends on severity and complexity
- **Public Disclosure**: Coordinated with reporter after fix is available

## Security Updates

Subscribe to releases on this repository to receive notifications about security updates.
