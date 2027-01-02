# openmls - MLS Protocol for Dart

[![pub package](https://img.shields.io/pub/v/openmls.svg)](https://pub.dev/packages/openmls)
[![CI](https://github.com/djx-y-z/openmls_dart/actions/workflows/test.yml/badge.svg)](https://github.com/djx-y-z/openmls_dart/actions/workflows/test.yml)
[![Coverage](https://img.shields.io/endpoint?url=https://gist.githubusercontent.com/djx-y-z/a5b2cf3b4ecf95155f76512df95d74c2/raw/coverage.json)](https://gist.github.com/djx-y-z/a5b2cf3b4ecf95155f76512df95d74c2)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Dart](https://img.shields.io/badge/dart-%3E%3D3.10.0-brightgreen.svg)](https://dart.dev)
[![Flutter](https://img.shields.io/badge/flutter-%3E%3D3.38.0-blue.svg)](https://flutter.dev)
[![openmls](https://img.shields.io/badge/openmls-v0.10.0-orange.svg)](https://github.com/openmls/openmls)

Dart bindings for [OpenMLS](https://github.com/openmls/openmls), providing a Rust implementation of the Messaging Layer Security (MLS) protocol ([RFC 9420](https://www.rfc-editor.org/rfc/rfc9420.html)) for secure group messaging.

## Platform Support

|             | Android | iOS   | macOS  | Linux      | Windows | Web |
|-------------|---------|-------|--------|------------|---------|-----|
| **Support** | SDK 24+ | 13.0+ | 10.15+ | arm64, x64 | x64     | WASM |
| **Arch**    | arm64, armv7, x64 | arm64, x64 (sim) | arm64, x64 | arm64, x64 | x64 | wasm32 |

Linux needs glibc 2.38 or later: Ubuntu 24.04, Debian 13 and Fedora 39 have it, Ubuntu 22.04 and
Debian 12 do not.

## Features

- **MLS Protocol (RFC 9420)**: Secure group messaging with forward secrecy and post-compromise security
- **Group Key Agreement**: Efficient tree-based group key agreement (TreeKEM)
- **Post-Quantum (Experimental)**: Ten hybrid and pure post-quantum ciphersuites (X-Wing, ML-KEM-768/1024, ML-DSA-44/65/87) — see [Post-Quantum Support](#post-quantum-support-experimental)
- **Encrypted Storage**: All MLS state encrypted at rest — SQLCipher on native, Web Crypto AES-256-GCM on WASM
- **Basic & X.509 Credentials**: Support for both credential types
- **Flutter & CLI Support**: Works with Flutter apps and standalone Dart CLI applications
- **Automatic Builds**: Native libraries downloaded automatically via build hooks
- **High Performance**: Direct Rust integration via Flutter Rust Bridge

## Post-Quantum Support (Experimental)

`supportedCiphersuites()` returns fourteen ciphersuites. Four are
IANA-registered MLS 1.0 suites from RFC 9420; **the other ten are experimental
post-quantum suites on provisional code points.** All fourteen are exercised
end-to-end by the test suite — a full group lifecycle each, not merely a key
generation.

### The classical suites (interoperable)

| Suite | Value |
|---|---|
| `mls128DhkemX25519Aes128GcmSha256Ed25519` | 0x0001 |
| `mls128DhkemP256Aes128GcmSha256P256` | 0x0002 |
| `mls128DhkemX25519Chacha20Poly1305Sha256Ed25519` | 0x0003 |
| `mls256DhkemP384Aes256GcmSha384P384` | 0x0007 |

### The post-quantum suites (experimental)

`Hybrid` means the KEM keeps a classical component, so group secrets stay
confidential if *either* half holds. `PQ-only` means there is **no classical
fallback**: a break of ML-KEM (or ML-DSA) breaks the suite outright.

| Suite | Value | Up to 4.2.0 | KEM | Signature |
|---|---|---|---|---|
| `mls256XwingChacha20Poly1305Sha256Ed25519` | 0x004D | 0x004D | Hybrid (X-Wing) | Ed25519 |
| `mls128Mlkem768X25519Aes128GcmSha256Ed25519` | 0x0010 | 0x004F | Hybrid (ML-KEM-768 + X25519) | Ed25519 |
| `mls128Mlkem768X25519Aes256GcmSha384Ed25519` | 0x0011 | 0x004E | Hybrid (ML-KEM-768 + X25519) | Ed25519 |
| `mls128Mlkem768X25519Chacha20Poly1305Sha384Mldsa44` | 0x0020 | 0x0052 | Hybrid (ML-KEM-768 + X25519) | ML-DSA-44 |
| `mls128Mlkem768Aes256GcmSha384Ed25519` | 0x0015 | 0xF042 | PQ-only ML-KEM-768 | Ed25519 |
| `mls128Mlkem768Aes256GcmSha384P256` | 0x0016 | 0x0050 | PQ-only ML-KEM-768 | ECDSA P-256 |
| `mls192Mlkem768Aes256GcmSha384Mldsa65` | 0x0021 | 0x0051 | PQ-only ML-KEM-768 | ML-DSA-65 |
| `mls192Mlkem1024Aes256GcmSha384P384` | 0x0017 | 0x0042 | PQ-only ML-KEM-1024 | ECDSA P-384 |
| `mls256Mlkem1024Aes256GcmSha384Mldsa87` | 0x0022 | 0x0907 | PQ-only ML-KEM-1024 | ML-DSA-87 |
| `mls256Mlkem1024Aes256GcmSha512Mldsa87` | 0x0906 | 0x0906 | PQ-only ML-KEM-1024 | ML-DSA-87 |

**Read before using — honest limitations:**

- **Experimental, not standardized.** None of these code points is registered
  with IANA. Eight are the values
  [draft-ietf-mls-pq-ciphersuites](https://datatracker.ietf.org/doc/draft-ietf-mls-pq-ciphersuites)
  proposes; the draft dropped the suite on 0x0906, which keeps a value of
  OpenMLS's own; X-Wing (0x004D) comes from an *expired individual* draft. All
  of them may be renumbered, changed or withdrawn before publication, and the
  first two have happened: see
  [Post-quantum groups from package 4.2.0 and earlier](#post-quantum-groups-from-package-420-and-earlier).
  Plan for replacing a group created on one of them by a new group.
- **Limited interoperability.** In practice only OpenMLS-based stacks (and, for
  X-Wing, ts-mls) implement these. Use them in closed deployments where every
  client uses this library or OpenMLS — not for cross-vendor federation.
- **`PQ-only` suites have no classical fallback.** If you want the
  harvest-now-decrypt-later protection *without* betting solely on lattice
  assumptions, choose a `Hybrid` row.
- **The underlying implementations are pre-1.0.** ML-KEM, ML-DSA and X-Wing are
  provided by the RustCrypto and libcrux stacks at pre-1.0 versions.

### X-Wing specifically

`mls256XwingChacha20Poly1305Sha256Ed25519` uses the **X-Wing** hybrid KEM
([draft-connolly-cfrg-xwing-kem](https://datatracker.ietf.org/doc/draft-connolly-cfrg-xwing-kem/)):
ML-KEM-768 combined with X25519, so group secrets stay confidential if *either*
component remains unbroken. It is the only suite whose HPKE operations run on
[libcrux](https://github.com/cryspen/libcrux) (formally verified ML-KEM); every
other suite, classical and post-quantum alike, runs on RustCrypto. One step is
libcrux's on all ten post-quantum suites: the SHAKE256 that derives the key pairs
of a commit.

- **libcrux is pre-1.0 and not fully audited.** Its ML-KEM source is formally
  verified (hax/F*: correctness, secret independence, panic freedom), but
  compiled binaries carry no side-channel-resistance verification, and the
  maintainers themselves advise consultation before production use.
- The X-Wing construction itself is peer-reviewed
  ([IND-CCA secure if either ML-KEM-768 or X25519 holds](https://eprint.iacr.org/2024/039))
  and its wire format has been stable across draft revisions.
- **A member built on OpenMLS itself needs one setting.** MLS members derive
  the key pairs of a commit from shared secrets, so they all have to derive them
  the same way. This package does it as the X-Wing draft says
  (`DeriveKeyPair` is `SHAKE256` of the input, unlabeled), which is what
  OpenMLS did up to 0.9. OpenMLS 0.10 derives them as `draft-ietf-hpke-pq` does
  unless its `openmls_libcrux_crypto` is built with the
  `legacy-pq-key-derivation` feature; without it, that member and the members
  on this package cannot apply each other's commits.

### What your peers see

A leaf node lists the ciphersuites its client can use. Unless you pass explicit
`capabilities`, the leaf of a group or a key package lists **one**: the suite it
is made for. That is all MLS asks of it, and it promises your peers nothing you
did not choose. An empty `ciphersuites` list means the same.

To tell your peers that you can also take part in groups on other suites, pass
`MlsCapabilities` with an explicit `ciphersuites` list (raw `u16` values, the
leaf's own suite among them) to `createGroupWithBuilder`,
`createKeyPackageWithOptions` or `proposeSelfUpdate`. Your peers may pick any
suite in it, so a list that names one `supportedCiphersuites()` does not return
is refused.

Credential types work the same way, with one difference: MLS wants every member
to list every type in use in the group. So in a group with both Basic and X.509
members, each of them needs both:

```dart
final capabilities = MlsCapabilities(
  versions: Uint16List(0), // Empty: what the leaf uses itself.
  ciphersuites: Uint16List(0),
  extensions: Uint16List(0),
  proposals: Uint16List(0),
  credentials: Uint16List.fromList([1, 2]), // Basic and X.509.
);
```

An update keeps the lists its leaf has. If it brings an extension of a type that
is not among them, `proposeSelfUpdate` fails unless you pass
`leafNodeCapabilities` as well. Those replace all of the leaf's lists. Empty
ones will do, since they are filled with what the new leaf uses, unless your
group needs more of it, such as both credential types.

Up to package 4.2.0 an empty list meant **every** suite the package supports,
the post-quantum ones included, and a leaf made then keeps that list, whatever
its member commits, until a `proposeSelfUpdate` with explicit
`leafNodeCapabilities` replaces it.

### Post-quantum groups from package 4.2.0 and earlier

**X-Wing groups (0x004D) carry over.** They keep their state, and members on
4.2.0 and members on later releases work in one group, as on the classical
suites. In all of these groups a member on 4.2.0 is left behind by some commits:
one that adds a client with GREASE extension types, one that takes up an external
pre-shared key, and one that takes up a pre-shared key or a ReInit that an
external sender proposed.

**On the nine ML-KEM suites, members on the two sides of the upgrade cannot work
together.** The current drafts derive the key pairs of a commit differently, so
neither side can apply the other's commits.

- **0x0906 keeps its code point, and a group on it carries over as a whole.** It
  goes on once all its members have upgraded and nothing an earlier release made
  for it is still under way: a commit, a Welcome or a group info. Nothing stops a
  client that is too early: it makes its commit, and the members on the other
  release are left behind. If you cannot make sure of that, replace the group as
  below.
- **The other eight have new code points** (the table above has both), **and
  their groups do not carry over.** A group keeps its suite: to change it, MLS
  replaces the group (ReInit, RFC 9420 §11.2), and this package cannot start that.
  An upgraded client can still read such a group, and the messages sent in the
  epoch the group is in. It refuses the next commit of another member, so what was
  sent after that commit is lost to it. The calls that make something for the
  other members, such as a message, a commit or a proposal, fail with an error
  that points here, and key packages of earlier releases are refused.

**If your users update on their own**, as with an app store, there is no moment at
which all clients have upgraded. So replace these groups before the upgrade, in an
update of your app that still uses 4.2.0: every client publishes a key package for
X-Wing or a classical suite, and once all members of a group have done so, one of
them replaces the group with steps 1 and 3 to 5. Until then the old group goes on.
Keep this code in the version that brings 5.0, for clients that skipped the
update. There, a group is an old one if its suite is one of the eight and
`groupOwnLeafNode` does not list that suite's new code point in
`capabilities.ciphersuites`.

To replace a group:

1. Stop making commits in it, and let every client process what has been sent.
2. Upgrade every client. On the web, that includes reloading every open tab, which
   runs the old version until then.
3. Read what you still need from the old group, the list of its members
   (`groupMembers`) for one.
4. Delete it on every client with `deleteGroup`.
5. Let every client publish a new key package in place of the old ones, and create
   the group again. One old key package among those you pass to `addMembers` fails
   the whole call. If you have kept the bytes of the old ones, delete their private
   keys once the app is on 5.0: `deleteKeyPackage` with the reference that
   `keyPackageRef`, new in 5.0, returns.

Messages your application has received and saved stay where it saved them, since
this package stores none. Show the new group as the same conversation.

**A signature key pair fits only the suites with its signature algorithm**, which
the table above names. On such a suite your application can do steps 3 to 5 by
itself. On another one each client also needs a new key pair
(`MlsSignatureKeyPair.generate`), and you have to vouch for it as you did for the
first. X-Wing takes Ed25519 keys, as 0x0001 and 0x0003 do; 0x0002 takes ECDSA
P-256; 0x0007, new in 5.0, takes ECDSA P-384. No suite outside the nine takes
ML-DSA keys.

If your application keeps raw code points, for `MlsCapabilities.ciphersuites` or
of its own, replace them as well.

## Implementation Status

| Category | Status | Description |
|----------|:------:|-------------|
| Group Lifecycle | Done | Create, join (Welcome, external commit), leave, inspect |
| Member Management | Done | Add, remove, swap members |
| Messaging | Done | Encrypt/decrypt application messages with AAD |
| Proposals | Done | Add, remove, self-update, custom, group context extensions, external pre-shared keys |
| Commits | Done | Pending proposals, flexible commit, merge/clear |
| Key Packages | Done | Create with options (lifetime, last-resort), read and check the validity window, delete by reference |
| Credentials | Done | Basic and X.509 credential types |
| State Queries | Done | Members, epoch, extensions, ratchet tree, group info, resumption PSK export |
| Past Epoch Secrets | Done | Retention policy for past epochs' message secrets, and deletion on demand |
| Storage | Done | Encrypted at rest via `MlsEngine` (SQLCipher / Web Crypto) |

<details>
<summary>Full API reference</summary>

**Key Packages**: `createKeyPackage`, `createKeyPackageWithOptions`, `keyPackageLifetime`, `checkLifetimeAt`, `keyPackageRef`, `deleteKeyPackage`

**Group Lifecycle**: `createGroup`, `createGroupWithBuilder`, `joinGroupFromWelcome`, `joinGroupFromWelcomeWithOptions`, `inspectWelcome`, `exportWelcomeSecret`, `welcomeGroupInfoExtensions`, `joinGroupExternalCommit`, `joinGroupExternalCommitV2`

**State Queries**: `groupId`, `groupEpoch`, `groupIsActive`, `groupMembers`, `groupCiphersuite`, `groupOwnIndex`, `groupCredential`, `groupExtensions`, `decodeGroupContextExtensions`, `decodeExternalSenders`, `requiredCapabilitiesExtension`, `externalSendersExtension`, `groupPendingProposals`, `groupHasPendingProposals`, `groupMemberAt`, `groupMemberLeafIndex`, `groupOwnLeafNode`, `groupConfirmationTag`, `groupConfiguration`, `groupEpochAuthenticator`, `exportRatchetTree`, `exportGroupInfo`, `exportSecret`, `exportGroupContext`, `getPastResumptionPsk`

**Mutations**: `addMembers`, `addMembersWithoutUpdate`, `removeMembers`, `selfUpdate`, `selfUpdateWithNewSigner`, `swapMembers`, `leaveGroup`, `leaveGroupViaSelfRemove`

**Proposals**: `proposeAdd`, `proposeRemove`, `proposeSelfUpdate`, `proposeSelfUpdateWithNewSigner`, `proposeExternalPsk`, `proposeGroupContextExtensions`, `proposeCustomProposal`, `proposeRemoveMemberByCredential`, `removePendingProposal`

**Commit/Merge**: `commitToPendingProposals`, `mergePendingCommit`, `clearPendingCommit`, `clearPendingProposals`, `setConfiguration`, `updateGroupContextExtensions`, `flexibleCommit`

**Messages**: `createMessage`, `inspectMessage`, `processMessage`, `processMessageWithInspect`, `mlsMessageExtractGroupId`, `mlsMessageExtractEpoch`, `mlsMessageContentType`

**Past Epoch Secrets**: `pastEpochDeletionPolicy`, `setPastEpochDeletionPolicyMaxEpochs`, `setPastEpochDeletionPolicyKeepAll`, `deleteAllPastEpochSecrets`, `deletePastEpochSecretsOlderThan`, `deletePastEpochSecretsBefore`, `deletePastEpochSecretsWithoutTimestamps`

**External Pre-Shared Keys**: `storeExternalPsk`, `deleteExternalPsk`

**Engine & Storage**: `close`, `isClosed`, `schemaVersion`, `groupIds`, `deleteGroup`

</details>

## Installation

Add to your `pubspec.yaml`:

```yaml
dependencies:
  openmls: ^x.x.x
```

Native libraries are downloaded automatically during build via Dart build hooks.

**No Rust required** for end users - precompiled binaries are downloaded from GitHub Releases.

## Usage

```dart
import 'dart:convert';
import 'dart:typed_data';
import 'package:openmls/openmls.dart';

void main() async {
  // Initialize the library
  await Openmls.init();

  // Create an MlsEngine with encrypted storage.
  // - Native: SQLCipher database at the given file path
  // - Web: IndexedDB with AES-256-GCM encryption via Web Crypto API
  // ":memory:" is for tests. On native the database lives in memory; on the web
  // it is an ordinary one under a random name, and stays in the browser.
  final encryptionKey = Uint8List(32); // 32-byte key — store in platform secure storage!
  final engine = await MlsEngine.create(
    dbPath: ':memory:',
    encryptionKey: encryptionKey,
  );

  // Generate signing key pair
  final ciphersuite = MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519;
  final keyPair = MlsSignatureKeyPair.generate(ciphersuite: ciphersuite);
  final signerBytes = serializeSigner(
    ciphersuite: ciphersuite,
    privateKey: keyPair.privateKey(),
    publicKey: keyPair.publicKey(),
  );

  // Create a group
  final config = MlsGroupConfig.defaultConfig(ciphersuite: ciphersuite);
  final group = await engine.createGroup(
    config: config,
    signerBytes: signerBytes,
    credentialIdentity: utf8.encode('alice'),
    signerPublicKey: keyPair.publicKey(),
  );
  print('Created group: ${group.groupId}');

  // Close engine (releases DB connection and encryption key resources)
  await engine.close();

  // Shut down the FRB runtime (optional, for CLI apps that are exiting)
  Openmls.cleanup(dispose: true);
}
```

## Storage

All MLS state is stored in a Rust-owned encrypted database via `MlsEngine`:

| Platform | Backend | Encryption |
|----------|---------|------------|
| Native (iOS, Android, macOS, Linux, Windows) | SQLCipher | AES-256 full-database encryption |
| Web (WASM) | IndexedDB | AES-256-GCM via `crypto.subtle`, each value for the entry it is stored under |

```dart
// Create engine with a 32-byte encryption key.
// Store the key in platform secure storage (Keychain, Android Keystore, etc.)
final engine = await MlsEngine.create(
  dbPath: 'mls_data.db',    // file path on native, IDB name on web
  encryptionKey: myKey,       // 32-byte AES-256 key
);

// All operations go through the engine
final group = await engine.createGroup(...);
await engine.addMembers(...);

// Close the engine to release the DB connection and encryption key resources.
// After close, all operations fail with "MlsEngine is closed".
// Useful for screen lock / app background scenarios.
await engine.close();

// Re-create from secure storage on unlock
final engine2 = await MlsEngine.create(dbPath: 'mls_data.db', encryptionKey: myKey);
```

On WASM, the encryption key is imported as a **non-extractable `CryptoKey`** via the Web Crypto API. The engine zeroizes its copies of the raw key right after the import, and before `create` returns also the cipher it has made from it for the upgrade of an old database. One more copy of the key, in the buffer that brought it over from Dart, can stay in WASM memory until something overwrites it ([SECURITY.md](SECURITY.md), known limitation 10).

### Web: ask the browser to keep the database

A browser may delete everything a site has stored without asking anyone: when the
disk runs full, and in Safari also after seven days of browsing in which nobody
has used the site
([MDN](https://developer.mozilla.org/en-US/docs/Web/API/Storage_API/Storage_quotas_and_eviction_criteria)).
The groups are gone then, and the client has to join each of them anew. So ask the
browser to keep the data of your site, before you create the engine:

```dart
import 'dart:js_interop';

import 'package:web/web.dart';

/// Whether the browser keeps the site's data.
Future<bool> keepStorage() async {
  final storage = window.navigator.storage;
  return (await storage.persisted().toDart).toDart ||
      (await storage.persist().toDart).toDart;
}
```

The browser decides. Firefox asks the user, and Chrome goes by how the site is
used. Safari does it for a web app that the user has added to the home screen or
the Dock; for a page in a tab, do not count on it.

The database can also go while your application runs: the browser deletes it, the
user clears the site's data, or another tab does it. Every call of the engine then
fails with *"The database of this engine has been deleted"*, and `isClosed()` still
returns `false`. If the user is still signed in, create the engine again. It starts
with an empty database, and engines of the same account in other tabs go on with
that one.

### Receiving a message without losing it

`processMessage` deletes the key of the message it decrypts, so that nobody can
decrypt the message again. That includes your application: if it is killed after
the call and before it has saved the text, the text is gone. `inspectMessage`
returns the same text and changes nothing. So read the message with that, save
it, and only then process it:

```dart
// `messages` stands for your application's own encrypted storage, and `id` for
// what the server calls the message.
Future<void> receive(String id, Uint8List groupId, Uint8List bytes) async {
  final savedBefore = await messages.contains(id);
  if (!savedBefore) {
    final message = await engine.inspectMessage(
      groupIdBytes: groupId,
      messageBytes: bytes,
    );
    await messages.save(id, message.applicationMessage!);
  }
  try {
    await engine.processMessage(groupIdBytes: groupId, messageBytes: bytes);
  } catch (_) {
    // The run that saved the message may have used up its key as well.
    if (!savedBefore) rethrow;
  }
}
```

Tell the server that the message has arrived when `receive` has returned, not
before, so that it sends the message again if the application was killed on the
way or a call failed. The price is a second decryption of every message.

This is for application messages (`mlsMessageContentType` tells them apart). A
proposal or a commit cannot get lost in this way, because `processMessage` saves
what it does to the group before it returns, and an error it gives for one must
not be ignored.

## Known Limitations

### Web: `flutter build web --wasm` (dart2wasm) is not supported

This package works with the standard `flutter build web` (dart2js) target. It does **not** currently work when the host app is compiled with `flutter build web --wasm` / `flutter run -d chrome --wasm` (dart2wasm). Calls to the Rust side fail with:

```
type 'JSValue' is not a subtype of type 'List<dynamic>' of 'raw'
```

This is an upstream limitation in [`flutter_rust_bridge`](https://github.com/fzyzcjy/flutter_rust_bridge). Its DCO decoder unwraps every value coming back from Rust with `raw as List<dynamic>` — free under dart2js, where a JS array *is* a Dart `List`, and a failing cast under dart2wasm, where the same value arrives as an opaque `JSAny`. The cast is emitted by FRB's codegen templates as well as its runtime codec, so it affects every FRB-based Dart package, not just this one.

**Fixed upstream, but not yet in a stable release.** [flutter_rust_bridge#3182](https://github.com/fzyzcjy/flutter_rust_bridge/pull/3182) replaces that cast with a `dcoDecodeList` helper on both sides and was merged on 2026-09-05, superseding [#3125](https://github.com/fzyzcjy/flutter_rust_bridge/pull/3125). The first release carrying it is `flutter_rust_bridge` 2.14.0-beta.2 — a prerelease. This package pins the latest stable, 2.13.0, which predates the fix, so `--wasm` stays unsupported here until the fix reaches a stable release and this package's pin moves onto it.

A `dependency_override` in the host app does not work around it. This package's *own* generated bindings emit the same cast, so the fix has to ship from here as a regenerated release — and a stable release of this package cannot depend on a prerelease of `flutter_rust_bridge`, because pub warns against exactly that and this package's release gate treats any warning as an error.

| Command | Status |
|---------|--------|
| `flutter run -d chrome` | Works (DDC in debug, dart2js with `--release`) |
| `flutter build web` | Works (dart2js) |
| `flutter run -d chrome --wasm` | Not supported (dart2wasm) |
| `flutter build web --wasm` | Not supported (dart2wasm) |

The Rust core of openmls ships as a `.wasm` module in both modes — `--wasm` only changes what the *Dart* code compiles to. Crypto performance and functionality are equivalent.

### Web: how the WASM module reaches your app

Nothing to set up. The package carries its WASM module (`openmls_frb_bg.wasm`, and the
`openmls_frb.js` that loads it) in its own `wasm/` directory, declared as a Flutter web
asset, so Flutter bundles it into every web build of an app that depends on
`openmls` — directly, through another package of yours, or as a member of a pub
workspace — under `assets/packages/openmls/wasm/`, and `init()` loads it from there.
`flutter build web --web-content-hash` (Flutter 3.50 and later) and an `assetBase` work:
`init()` asks Flutter's asset manager for the module's URLs.

- **Served from `assets/`.** A server or a Content Security Policy that lets a page fetch
  only from some paths has to let it fetch `openmls_frb.js` and `openmls_frb_bg.wasm` from there.
- **Content Security Policy.** `init()` adds `openmls_frb.js` as a `<script>` element and
  compiles the module, so `script-src` has to allow that URL and `'wasm-unsafe-eval'` (or
  `'unsafe-eval'`). Nothing goes through the `Function` constructor, so `'unsafe-eval'` itself
  is not needed. A page that requires Trusted Types for scripts cannot load it.
- **Flutter only.** A web app built without Flutter (`dart compile js`) gets no Flutter
  assets, so `init()` stops with an error naming the URL it could not load.
- **Next to other packages.** The module declares a global of its own,
  `openmls_frb_wasm_bindgen`, so the app can use other flutter_rust_bridge packages on the
  web as well. Two packages that both keep wasm-bindgen's default name, `wasm_bindgen`, cannot
  load in one page.
- **Flutter before 3.41** does not read `platforms: [web]` on an asset, so it bundles the
  module into Android, iOS and desktop builds too, which never load it. Flutter 3.41 and
  later leave it out.
- **From git.** The module is committed with each release, so a `git:` dependency has it
  as well: depend on a version tag (`vX.Y.Z`), which carries the module its bindings were
  built for. Between a native crate's release and the next package release, `main` can hold
  bindings and a module that do not match.
- **Earlier versions** copied the module into your app's `web/pkg/` with a build hook. That
  directory, and any `.gitignore` line for it, can go.

The module is the one the package's release workflow built and attested: `make release`
commits it only after checking it against the release's checksums and its build
attestation, and the publish workflow checks it again before the upload (see
[SECURITY.md](SECURITY.md)).

### Web: databases of 5.0.0 and earlier are upgraded, and there is no way back

Since 5.1.0 every value in the web database is encrypted for the entry it is
stored under, so that nobody can put one in another's place
([SECURITY.md](SECURITY.md), known limitation 26). `MlsEngine.create` upgrades a
database that an earlier release made. Your application has nothing to call, but
it should know this:

- **openmls 5.0.0 and earlier cannot open an upgraded database.** Every call
  fails with a `VersionError` and changes nothing. If you have to take your site
  back to an earlier state, build that state with openmls 5.1.0.
- **Look at what the build that is out now does when `create` fails.** If it
  deletes the database and starts over, it will do that to an upgraded one, from a
  tab that is still open for example, and the groups are gone. Then ship a build
  that does not, and upgrade only once no page runs the old one any more.
- **All pages of the site that use the database need the new release.** A tab
  that was open while you deployed keeps running the old code, and gets that
  error until it is reloaded. The same goes for a service worker or a cache that
  still serves the old build, or only its `assets/packages/openmls/wasm/`, for a
  gradual rollout that sends the same browser back to it, and for an application
  under another path of the same origin.
- **The upgrade happens as a whole or not at all.** If the tab is closed, the
  browser is killed, there is no room, or an entry does not decrypt, the database
  stays as it was. The engine then works with it the way 5.0.0 did, writes the
  reason to the browser's console, and the next `create` tries again.
  `schemaVersion()` returns 2 for an upgraded database and 1 for one that still
  waits.
- **It takes a moment, once.** In Chrome on a laptop, 1 MB took 0.2 seconds, and
  1.2 with the CPU slowed down six times; 10 MB took 2.4 seconds, and 9. Other
  tabs wait meanwhile: a call of theirs fails with *"Database is busy"* after five
  seconds, and `create` after 30.
- **It needs room**: for a while up to four times as much as the database holds, on
  top of what is there. In Chrome it begins only if the site may store that much.
  Firefox and Safari do not tell in advance, and there an upgrade that finds no room
  is taken back. How much the disk itself has left, no browser says. If it runs
  full, `create` can fail until there is room, and Chrome may delete what sites have
  stored. So
  [ask the browser to keep the database](#web-ask-the-browser-to-keep-the-database)
  before that `create`.
- **If `create` fails, keep the database** and try again later: the groups in it are
  as they were. Two errors are new. *"The browser did not open the database in
  time"* comes when another tab or other code in the page keeps the database open,
  and `create` has waited 30 seconds for that to end. *"This database has the number
  of an upgraded one, but its entries are in the format of an earlier release"* comes
  when an upgrade did not succeed and the browser goes on giving the database the new
  number, as old versions of Chrome do while other code keeps it open. It also comes
  when somebody has put all the entries from before the upgrade back into the
  database. Calls of an engine in the old format can fail with it as well.
- **An entry that is already damaged stays damaged.** Up to 5.0.0, Chrome could change
  what a page was saving, if the page before it in the same tab had used the library
  too ([CHANGELOG.md](CHANGELOG.md), 5.1.0, *Fixed*). No damaged entry was seen, but
  it cannot be ruled out, and this release does not repair one. There are two kinds:
  - One that still decrypts. The database is upgraded and the other groups go on. The
    group it belongs to may no longer load (*"Failed to load group"*), only some of its
    calls may fail, or nothing may show at first. If calls about a group keep failing,
    delete it with `deleteGroup` and join it again.
  - One that no longer decrypts. `create` succeeds, but the database is not upgraded:
    the browser's console says what kind of entry it is, and `schemaVersion()` stays 1.
    Every call about a group fails with *"decrypt failed"*, in a new tab as well. Then
    the groups can only be joined again, with a new database.
- **A copy of the database under another name does not open.** The name is part
  of what the values are encrypted for.

### Web: a secure context, and more than one tab

Serve the application over `https`, or from `localhost`. On any other page the
browser offers no `crypto.subtle`, and `MlsEngine.create` fails.

Every tab of an origin runs its own WASM instance against one IndexedDB
database, so two of them could interleave their load → operate → save cycles and
lose each other's group state. Every operation therefore takes an exclusive
[Web Lock](https://developer.mozilla.org/en-US/docs/Web/API/Web_Locks_API) named
after the database, and the tabs queue instead — one that cannot get in within
five seconds fails with *"Database is busy"*. Browsers have Web Locks since
Chrome 69, Firefox 96 and Safari 15.4; in an older one, operations run without
that guarantee. See [SECURITY.md](SECURITY.md) for the full statement.

## Building from Source

### For End Users

**No setup required!** Precompiled native libraries are downloaded automatically from GitHub Releases during `flutter build`.

### For Contributors / Source Builds

- [Flutter](https://flutter.dev/docs/get-started/install) (>=3.38.0)
- [Rust](https://rustup.rs/) (1.94.0+) — must match `rust-version` in `rust/Cargo.toml`
- [FVM](https://fvm.app/) (recommended for version management)
- Make (for build commands; see the Windows note in CONTRIBUTING.md)

### Setup

```bash
# Clone the repository
git clone https://github.com/djx-y-z/openmls_dart.git
cd openmls_dart

# Install FVM and dependencies
make setup

# Generate Dart bindings
make codegen

# Build native library
make build

# Run tests
make test

# See all available commands
make help
```

### Developing Rust API

1. Add your Rust functions in `rust/src/api/`:

```rust
// rust/src/api/greeting.rs
pub fn greet(name: String) -> String {
    format!("Hello, {}!", name)
}
```

2. Register the module in `rust/src/api/mod.rs`:

```rust
pub mod greeting;
```

3. Generate Dart bindings:

```bash
make codegen
```

4. Build and test:

```bash
make build
make test
```

### Building Native Libraries

Native libraries are pre-built and downloaded automatically via build hooks,
and the web's WASM module ships in the package, in `wasm/`. If you need to build them
locally:

```bash
# Build for current platform
make build

# Build with specific target
make build ARGS="--target aarch64-apple-darwin"

# Build for Android
make build-android

# Build for iOS (device and both simulators)
make build-ios

# Build for Web (WASM): installed over the committed wasm/
make build-web
make restore-web    # back to the committed module
```

## CI / Version Management

```bash
# Check for new openmls versions
make check-new-openmls-version

# Check for new copier template versions
make check-template-updates

# Check deployment target consistency (iOS/macOS/Android)
make check-targets

# Update Cargo.lock dependencies
make rust-update

# Generate AI-powered changelog entry (needs AI_MODELS + a provider key)
make update-changelog ARGS="--version 1.0.0"
```

The CI automatically checks for new openmls releases daily and creates PRs with:
- The new version in `rust/Cargo.toml`, the README badge, `CLAUDE.md` and
  `.copier-answers.yml`
- Updated `Cargo.lock` and `THIRD_PARTY_NOTICES.txt` (if successful)
- Regenerated FRB bindings (if successful)
- The minimum Rust version, raised when a crate of the new graph declares a
  higher one (`make check-msrv`)
- An `update-evidence` artifact with what upstream changed: the release notes,
  the range and its patches, the lockfile diff, the range of every other git
  dependency that moved, and the changelogs of the registry crates that moved
  and ship (`make update-evidence`)
- AI-generated CHANGELOG entry, when `AI_MODELS` names a model with a key
  (see CONTRIBUTING); otherwise the pull request is labelled `changelog-needed`
- A verdict on whether the update could be merged unread, and if not, why
  not — a report only; nothing merges on it

It also checks for copier template updates daily. When one is found it applies
it with `copier update` and opens a pull request carrying the result — a draft
when copier could not merge something or merged the same text in twice, or when
the update failed to record the new version in `.copier-answers.yml`.


## Architecture

```
┌─────────────────────────────────────────────────┐
│          OpenMLS (Rust crate)                    │  Core MLS implementation
├─────────────────────────────────────────────────┤
│     MlsEngine + EncryptedDb (Rust)              │  Encrypted storage layer
├─────────────────────────────────────────────────┤
│       rust/src/api/*.rs (Rust wrappers)         │  FRB-annotated functions
├─────────────────────────────────────────────────┤
│      lib/src/rust/*.dart (FRB generated)        │  Auto-generated Dart API
├─────────────────────────────────────────────────┤
│           Your Dart application code            │  Uses MlsEngine
└─────────────────────────────────────────────────┘
```

## Security Notes

**Key Properties:**
- **MLS Protocol (RFC 9420)** - Standardized group key agreement with forward secrecy and post-compromise security
- **Rust Implementation** - All cryptographic operations run in Rust (OpenMLS with RustCrypto backend; the experimental X-Wing post-quantum KEM is delegated to libcrux, and so is one derivation step of every post-quantum suite)
- **Encrypted at Rest** - All MLS state encrypted via SQLCipher (native) or Web Crypto AES-256-GCM (WASM)
- **Web Crypto on WASM** - Encryption key held as a non-extractable `CryptoKey` via `crypto.subtle`
- **Memory Safety** - Rust's ownership model prevents memory-related vulnerabilities
- **No `unsafe` code** in the wrapper layer (except `Send + Sync` for `CryptoKey` on single-threaded WASM)

**Best Practices:**
- Keep the library updated to the latest version
- Store the 32-byte encryption key in platform secure storage (Keychain, Android Keystore, `flutter_secure_storage`)
- Never log or expose serialized key material (`serializeSigner()`, `privateKey()`)
- Use `SecureBytes.wrap()` or `.zeroize()` for sensitive data (serialized keys, shared secrets) — see [SECURITY.md](SECURITY.md)
- Process MLS messages in order to maintain group state consistency
- Tell who sent a message by `senderCredential`, not by `senderIndex`: the index is a leaf in the epoch the message was sent in (`messageEpoch`), and in a group that keeps past epochs (`maxPastEpochs` above zero) another member may hold that leaf now — see [SECURITY.md](SECURITY.md)
- **Web deployment:** Enable strict CSP headers (`script-src 'self' 'wasm-unsafe-eval'`) and serve over HTTPS

See [SECURITY.md](SECURITY.md) for full security guidelines.

## Acknowledgements

This library would not be possible without [OpenMLS](https://github.com/openmls/openmls), which provides the underlying Rust implementation of the MLS protocol.

## Contributing

Contributions are welcome! Please read our [Contributing Guidelines](CONTRIBUTING.md) before submitting issues or pull requests.

For major changes, please open an issue first to discuss what you would like to change.

## Security

See [SECURITY.md](SECURITY.md) for security policy and reporting vulnerabilities.

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

### Third-party notices

The prebuilt native library is statically linked against its Rust dependency
tree (MIT, Apache-2.0, BSD, ISC and similar). Those licenses require their
notices to travel with any binary distribution — including an application that
embeds the library — and Flutter's `LicenseRegistry` does not cover them,
because it aggregates `LICENSE` files of pub packages and Rust crates are not
pub packages.

[`THIRD_PARTY_NOTICES.txt`](THIRD_PARTY_NOTICES.txt) ships at the root of this
package and inside every native release archive. It is generated from the
resolved dependency graph across all released targets — build edges included,
because that is how vendored native code reaches the binary: a `*-src` crate
carrying C sources is a build-dependency of its `*-sys` wrapper — and CI
verifies it stays in sync with `Cargo.lock`. Where a crate ships no licence
file of its own, the canonical text of the licence it declares is supplied in
its place, so the file delivers the licences and not just their names.

Regenerate it with `make third-party-notices` after a dependency change;
`make rust-update` already does that for you.

The file is deliberately **not** declared under `flutter: assets:` — a
package-declared asset is bundled into every consuming application whether or
not it is used, and most applications never display these notices. To surface
them at runtime, copy the file into your own assets and register it:

```yaml
# your app's pubspec.yaml
flutter:
  assets:
    - assets/THIRD_PARTY_NOTICES.txt
```

```dart
LicenseRegistry.addLicense(() async* {
  final text = await rootBundle.loadString('assets/THIRD_PARTY_NOTICES.txt');
  yield LicenseEntryWithLineBreaks(const ['openmls'], text);
});
```

## Related Projects

- [OpenMLS](https://github.com/openmls/openmls) - The underlying Rust MLS library
- [RFC 9420](https://www.rfc-editor.org/rfc/rfc9420.html) - The Messaging Layer Security (MLS) Protocol
- [Flutter Rust Bridge](https://cjycode.com/flutter_rust_bridge/) - Dart/Flutter <-> Rust binding generator
