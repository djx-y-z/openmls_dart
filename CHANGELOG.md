## [Unreleased]

### For Users

#### Fixed

- **On the web, `Openmls.init` no longer waits for an earlier call that hangs** —
  in 5.1.0 a second call waited for the first one. If that one's download had got
  stuck, neither came back until the browser gave up or the page was reloaded. Each
  call now loads the module for itself, and all of them are done as soon as one has
  succeeded. The browser can still hold the second download up: Chrome let it wait 20
  to 40 seconds for a first answer that never came, and for as long as we measured, 70
  seconds, when a file that may be cached had stopped half way.

### For Contributors

#### Changed

- **Copier template v4.31.0 → v4.34.0** — the web fixes of 5.1.0 come from the
  template now, tests included. `make codegen` writes the list that one of them needs,
  `lib/src/platform/rust_api_web_generated.dart`. The template also gives a page a
  channel of its own for the calls that Rust makes to Dart; this package has none.
  The native build refuses a web module that Safari 15.0 to 16.3 cannot run. The AI
  entry and the AI review of an upstream update read the changelogs of the registry
  crates that moved and ship, and longer patches. The pull request of a template
  update names the changed files the package ships, and says there, not in the entry
  here, what a conflict left open. `repair-build.yml` leaves a repair that widens the
  API to a person.

#### Fixed

- **`make fuzz-seed` ends with an error when a seed is missing**
  (`rust/fuzz/examples/gen_corpus.rs`) — it said "skip" and ended well, so the warning
  that the `Fuzz` workflow has for this never came. A target without its seeds runs all
  the same, and may never get past the first public key of an input. The other seeds
  are still written.

## [5.1.0] - 2026-12-29

### For Users

#### ✨ Highlights

- **⚠ On the web there is no way back to 5.0.0 or earlier** — `MlsEngine.create`
  upgrades the database of a web application, and no earlier release can open it
  after that. Read *Changed* before you deploy. Databases on the other platforms
  stay as they are.
- **On the web, one entry's value can no longer be put in another's place** — see
  *Security*.
- **On the web, a page that was reloaded no longer damages the memory of the new
  one** — in Chrome it could; see *Fixed*.
- **On the web, a call now waits until the browser has handed its result to the
  disk** — see *Fixed*.
- **A desktop program no longer runs a library planted in the directory it is
  started in** — see *Security*.
- **A way to receive messages without losing one** — for an application that is
  killed between the decryption and its own database; see *Documentation*.
- **openmls v0.10.0** — unchanged this release
- **openmls_frb v3.1.0** — Rust FFI bindings

#### Changed

- **A web database is upgraded once, when `MlsEngine.create` opens it** — every
  value is encrypted again, for the entry it is stored under. That happens as a
  whole or not at all. If the tab is closed, there is no room or an entry does
  not decrypt, the database stays as it was, the engine works with it as 5.0.0
  did, and the next `create` tries again. **Action required** for web
  applications:
  - Look at what the build that is out now does when `create` fails. If it deletes
    the database and starts over, a tab that still runs it does that to an
    upgraded one, and the groups are gone. Then ship a build that does not, and
    upgrade only once no page runs the old one any more.
  - Deploy this release to every page of the site that uses the database. Code
    that is still running with an earlier one, in an open tab for example, gets a
    `VersionError` from every call until the page is reloaded. It changes nothing.
  - To take the site back to an earlier state, build that state with this release.
  - Do not delete a database because `create` failed. The groups in it are as they
    were.
  - Do not copy a database under another name: the copy no longer opens.

  README.md, *Web: databases of 5.0.0 and earlier are upgraded, and there is no
  way back*, has the details.
- **`schemaVersion()` returns 2 on the web** — and 1 for a database whose upgrade
  has not succeeded yet. On the other platforms it stays 1.
- **`create` has two new errors on the web** — *"The browser did not open the
  database in time"*, when another tab or other code in the page keeps the database
  open for longer than 30 seconds, and *"This database has the number of an upgraded
  one, but its entries are in the format of an earlier release"*, when an upgrade did
  not succeed and the browser goes on giving the database the new number, as old
  versions of Chrome do while other code keeps it open.
- **On the web, an engine whose database is deleted has to be created again** —
  whether the application deleted it, the user or the browser. Until an engine is
  created for it, in this tab or another, every call fails and saves nothing, and
  `isClosed()` still returns `false`. Up to 5.0.0 the next call made an empty
  database, as if there had never been a group.

#### Security

- **On the web, one entry's value could be put in another's place** — each value
  in IndexedDB was encrypted, but not for the entry it is stored under. Whoever
  can write to the site's IndexedDB, a script on the same origin for example,
  could swap values between groups without the encryption key: a group's messages
  then went out encrypted with keys that the members of another group have,
  `exportSecret` returned another group's secret, or a group's commits and
  proposals went out unencrypted. Each value now opens only in the entry and the
  database it was encrypted for. An older value can still be put back in its own
  entry, and what was swapped before the upgrade stays swapped; `SECURITY.md`,
  Section C and known limitation 26, says what remains. The other platforms were
  not affected.
- **A desktop program loads no library from the directory it is started in** — a
  program built with `dart build cli`, or a Flutter desktop app in release mode,
  looked for the native library under its working directory as well, and in
  `.dart_tool/lib/` there before its own copy. Started in a directory where
  somebody else had put a library under that name, an unpacked archive for
  example, it ran that library's code. This is so in 5.0.0 and earlier, except for
  macOS apps in the App Sandbox, which Flutter turns on by default. Such a program
  now loads only the library it was shipped with; on Linux it asks the system
  after that. **Action required** if yours relied on a library in the working
  directory: pass its path as `libraryPath` to `Openmls.init`. `dart run`, tests,
  and debug and profile builds look where they did. `SECURITY.md`, *Load-time
  resolution is not re-verified*, lists the places.

#### Fixed

- **On the web, a page frees only its own objects** — when a page was reloaded, or
  another page of the site followed it in the same tab, Chrome went on freeing what
  the old page had left: engines, key pairs, credentials. It did that in the memory
  of the new page, where other things lie at those addresses, and changed them. Calls
  could then fail, with *"decrypt failed"* or as if the engine had been closed, and
  what was being saved at that moment could be stored damaged. This is so in 5.0.0 and
  earlier, in Chrome 113 as in Chrome 159, and so presumably in the browsers that are
  built on it; in the same tests Firefox and WebKit, the engine of Safari, did not do
  it. A page that still runs an earlier release cannot do it to one that runs this. An
  application has nothing to change. An entry that is already damaged stays so: none
  was seen in the tests, and README.md, *Web: databases of 5.0.0 and earlier are
  upgraded, and there is no way back*, says how one shows and what to do.
- **`Openmls.init()` may be called again while it is still running** — the second
  call now waits for the first, and tries itself if that one fails. Up to 5.0.0 one of
  the two failed, on every platform. Two widgets that are built together make two such
  calls when each calls `init()`.
- **On the web, a call waits until the browser has handed its result to the disk**
  — the browser could report a write as saved earlier than that, and a power cut
  then took it back after the application had sent the message or the commit. Every
  write now asks for `durability: "strict"`, which took under 2 ms more per call in
  Chrome on a laptop. Browsers know it since Chrome 83, Firefox 126 and Safari 15; an
  older one goes on as before.
- **A write the browser refuses halfway leaves nothing behind** — if it threw on
  one entry, the entries before it were saved.
- **On the web, an engine keeps out of a database that is no longer its own** — an
  application may delete the database of one account and make another's under the
  same name while an engine of the first still runs in another tab. A value that
  engine then stored made every call for a group of the second account fail. Now
  the engine's own calls fail and change nothing.
- **A call that fails on the web closes its connection to the database** — it
  stayed open until the garbage collector found it, and kept the database from
  being deleted.
- **On a page without a secure context, `create` says so** — *"crypto.subtle
  requires a secure context (HTTPS or localhost)"* instead of a `TypeError` of
  the browser's.
- **The error for a busy web database names the time it waited** — it said 5000 ms
  after `create` had waited for 30 seconds.

#### Documentation

- **How to receive a message without losing it** — `processMessage` deletes the
  key of a message, so an application that is killed before it has saved the text
  has lost it. README.md shows the order that avoids this: `inspectMessage`, save,
  `processMessage`.
- **Ask the browser to keep the database** — a browser may delete everything a site
  has stored, the groups included, when the disk runs full. That is so with every
  release of this package. README.md shows how to ask it not to, and it is best
  done before the upgrade.
- **On the web every engine needs a secure context** — README.md, `SECURITY.md`
  and the API reference said that over plain `http` only the protection against a
  second tab is missing. No engine can be created there.

### For Contributors

#### Added

- **Browser tests for the upgrade of a web database** — with a database that the
  published 5.0.0 made, with every single request of the upgrade failing in five
  ways, and with a browser that gives the database the new number while it is still
  taking an upgrade back, as Chrome 109 and 113 do.
- **Tests that a page of the web frees only its own objects** — in the browser, and
  one on the VM that fails when the bindings hand out a type whose function
  `lib/src/platform/rust_api_web.dart` does not take over.
- **The browser tests also run in Firefox and Safari** — `web-engines.yml`, and
  here `make test-web WEB_BROWSER=firefox`; in Safari in a private window, the
  only kind its driver opens. The three browsers
  keep IndexedDB in different ways: a draft of the upgrade, never released, could
  leave a half upgraded database in Firefox and Safari and not in Chrome. A run in
  which no test had begun, seen once in Safari, is started again.

#### Changed

- **The migration skill describes the web as it is now** — the recipe it had could
  leave a database half migrated.
- **Copier template v4.29.0 → v4.31.0** — `make release-frb` lists the
  direct dependencies and the C code that moved since the last crate release,
  and warns when the newest Rust has not been through `Tests`. The native build
  refuses a Linux library that needs a newer glibc than the README names
  (`linux_min_glibc`, 2.38). That build and the upload to pub.dev no longer
  touch the Actions cache. Jobs of a release that never got a runner run again,
  five times at most. `make setup-repo-protections` turns on Dependabot alerts.
  The integration job on API 24 installs the app with `--no-streaming`: adb's
  streamed install hung in one such job of six. `make build-android` builds the
  three ABIs the release ships. `make test-web` runs the browser it names,
  whatever driver the environment holds.
- **The example app builds with Xcode 27** — its targets are iOS 15.0 and macOS
  12.0, the oldest Xcode 27 accepts. The library's own, 13.0 and 10.15, do not
  change.

## [5.0.0] - 2026-12-26

### For Users

#### ✨ Highlights

- **openmls v0.10.0** — the fix for a possible timing leak in P-256 and P-384
  arithmetic; see *Security*.
- **A security fix for commits made while a pre-shared key proposal is
  pending** — see *Security*.
- **Secrets that outlived their use are deleted** — copies of signature keys,
  keys of update proposals, past epochs, and what the journal file next to the
  database kept; see *Security*.
- **External pre-shared keys work** — a member can store the key a proposal
  names, and then commit it; see *Added*. `proposeExternalPsk` now asks for that
  first **(breaking)**.
- **A call on the web fails when the browser could not save its result** — it
  used to report success; see *Fixed*.
- **The post-quantum suites follow the current drafts** **(breaking)** — groups
  of earlier releases on eight of the nine ML-KEM suites do not carry over, and
  on the ninth, 0x0906, all members have to upgrade together. X-Wing and the
  classical suites are not affected; see *Changed (Breaking)*.
- **A leaf advertises the ciphersuite it is for, not every one** **(breaking)**
  — and a list you give may name only suites this build runs; see *Changed
  (Breaking)*.
- **Key packages and groups with X.509 credentials or leaf extensions work
  without naming capabilities** — see *Fixed*.
- **A P-384 suite registered with IANA** —
  `MlsCiphersuite.mls256DhkemP384Aes256GcmSha384P384`.
- **SQLCipher 4.21.0 and OpenSSL 4.1.0** — in the native libraries, up from
  4.6.1 and 3.6.3. Databases of earlier releases open as they are.
- **openmls_frb v3.0.0** — Rust FFI bindings

#### Added

- **`MlsCiphersuite.mls256DhkemP384Aes256GcmSha384P384`** — DHKEM(P-384),
  AES-256-GCM, SHA-384 and ECDSA P-384, which RFC 9420 registers as 0x0007.
  `supportedCiphersuites()` returns it: fourteen suites, four of them
  registered with IANA.
- **`storeExternalPsk` and `deleteExternalPsk`** — an external pre-shared key
  (RFC 9420 §8.4) is one the members agreed on outside MLS; a commit mixes it
  into the group's secrets, and only members that have it can follow.
  `proposeExternalPsk` has been there since 1.0.0, but no call stored the key, so
  no member could commit its proposal, process such a commit or join from its
  Welcome. Which key a proposal wants is in `externalPskId`: of
  `StagedProposalInfo` when it comes in, of `MlsPendingProposalInfo` while it is
  pending.
- **`leafNodeCapabilities` on `joinGroupExternalCommit` and
  `joinGroupExternalCommitV2`** — what the leaf of the new member lists. Only
  with it can a client join from outside a group that has both Basic and X.509
  credentials, an extension of the application's own in its context, or a
  RequiredCapabilities extension that asks for more than the leaf uses.
- **`aad` of a received message** — `processMessage`,
  `processMessageWithInspect` and `inspectMessage` return the additional
  authenticated data the sender attached, empty when there is none. Three calls
  could send it, and none read it.
- **`decodeGroupContextExtensions`** — takes apart the list of extensions that
  `groupExtensions` and `exportGroupContext` return.
  `updateGroupContextExtensions` and `proposeGroupContextExtensions` replace that
  list as a whole, so to change one extension an application has to know the
  others.
- **`requiredCapabilitiesExtension` and `externalSendersExtension`** — make the
  two extensions of RFC 9420 that an application sets in a group: what every
  member has to support, and who may send proposals without being a member.
  Applications had to encode the bytes themselves.
- **`committerSignatureKey` in `StagedCommitInfo`** — the signature key in the
  committer's new leaf; see *Security*.
- **`keyPackageRef`** — the reference `deleteKeyPackage` takes, made from the
  bytes of a key package, one of an earlier release included. Applications had to
  compute it themselves.

#### Changed (Breaking)

- **Groups on eight ML-KEM suites do not carry over from earlier releases** —
  OpenMLS 0.10 follows newer revisions of `draft-ietf-mls-pq-ciphersuites` and
  `draft-ietf-hpke-pq`. All nine ML-KEM suites derive the key pairs of a commit
  differently, so a client on this release and one on 4.2.0 or earlier cannot
  work in one group. Eight of them have new code points as well (the README
  lists the old and the new ones), and a group keeps its suite: to change it,
  MLS replaces the group. A group an earlier release made on one of the eight
  can still be read, but it takes no further commit of another member, not even
  one an earlier release made; every call that makes something for the other
  members fails and says why, and key packages of earlier releases are refused. A
  group on the
  ninth suite, 0x0906, goes on once all its members have upgraded and nothing an
  earlier release made for it, a commit or a Welcome for example, is still under
  way; no call fails when a client is too early. **Action required:** if your
  users update on their own, first replace such groups by groups on X-Wing or a
  classical suite, in an update of your app that still uses 4.2.0; a suite with
  another signature algorithm takes new signature keys. Otherwise
  stop making commits in them, let every client process what has been sent, and
  update all of them before one commits again. On the eight suites, then read
  the list of members, delete the group with `deleteGroup`, publish new key
  packages in place of the old ones and create the group anew (the README has
  the steps), and replace the raw code points of these suites in
  `MlsCapabilities.ciphersuites`. The message history your application keeps is
  not affected, since this package stores no messages. X-Wing (0x004D) and the
  classical suites carry over, and members on both releases work in one group,
  except that some commits leave a member on 4.2.0 behind: the README lists
  them. For X-Wing this package turns on OpenMLS's
  `legacy-pq-key-derivation`, which derives keys as the X-Wing draft says;
  OpenMLS 0.10 by default does not, so a member built on OpenMLS itself has to
  turn it on too.
- **A leaf advertises only the ciphersuite it is for, unless told otherwise** —
  without `capabilities`, or with an empty list in `MlsCapabilities`, a leaf got
  fixed lists: every suite, the experimental ones included, Basic credentials,
  no extension. An empty list now stands for what the leaf itself uses: its
  suite, its credential's type, its extensions' types. Groups are unaffected,
  since members only check that a leaf lists their group's own suite, and a leaf
  made by an earlier release keeps its lists through every commit of its member.
  **Action required:** if your clients choose a suite by reading each other's
  `capabilities.ciphersuites`, pass that list explicitly. To narrow a leaf an
  earlier release made, give `proposeSelfUpdate` its `leafNodeCapabilities`.
- **Capabilities that leave out what the leaf uses are refused** —
  `createGroupWithBuilder`, `createKeyPackageWithOptions`, the self-update
  proposals and `selfUpdateWithNewSigner` fail when the lists of the new leaf,
  given in `MlsCapabilities` or kept by an update, lack its own suite,
  credential type or extension types, those of the key package around it
  included. An update proposal also fails when they lack a credential type
  another member uses, or what the group's RequiredCapabilities ask for. Most of
  these calls used to succeed, and every other client then refused the leaf.
  **Action required:** put what the leaf uses into a list you give, or leave the
  list empty, and give an update that brings a new extension type its
  `leafNodeCapabilities`. Before `selfUpdateWithNewSigner` brings a credential
  of another type, that type has to be in the lists of every member's leaf, this
  member's included: each of them adds it with `proposeSelfUpdate` and
  `leafNodeCapabilities`.
- **Capabilities may list only the ciphersuites this build runs** — the calls
  that take `MlsCapabilities` accepted every code point OpenMLS knows, those the
  package cannot run included: 0x0004 to 0x0007 up to 4.2.0 (X448, P-521 and
  P-384). The leaf then offered its peers a suite its client could not use. Such
  a list is now refused, with an error that names the code point; 0x0007 stays
  valid, since this release runs it. A leaf made earlier with such a list goes
  on working and keeps the list until `proposeSelfUpdate` replaces it with
  `leafNodeCapabilities`. **Action required:** keep only the values of the
  README's two suite tables in the lists you pass, one read back from an earlier
  leaf with `groupOwnLeafNode` included.
- **`createGroupWithBuilder` refuses `groupContextExtensions` that the creator's
  leaf does not support** — the group used to be created, and every commit of
  its creator then failed ("Extensions are not acceptable."). **Action
  required:** list the types of the application's own extensions in
  `capabilities.extensions`, and what a RequiredCapabilities extension asks for
  in the list it concerns.
- **`proposeExternalPsk` asks for the key first, and makes the nonce itself** —
  a proposal for a key this member has not stored is refused. It used to be made,
  and every commit of the group then failed until the proposal was dropped. A
  nonce has to be random and as long as the hash of the group's ciphersuite, so
  `pskNonce` is gone. **Action required:** call `storeExternalPsk` before it, and
  drop the argument.
- **`joinGroupFromWelcome` and `joinGroupFromWelcomeWithOptions` no longer take
  `signerBytes`** — joining signs nothing, and the two calls had no use for it.
  **Action required:** drop the argument. Every call that signs still takes the
  signer.
- **Others can join from every `groupInfo` and `welcome` a call returns** — each
  is now the MLS message the joining calls read. Eight calls left the header of
  that message out of the GroupInfo: `addMembers`, `addMembersWithoutUpdate`,
  `removeMembers`, `selfUpdate`, `selfUpdateWithNewSigner`,
  `commitToPendingProposals`, `updateGroupContextExtensions` and
  `joinGroupExternalCommit`. The two self-updates left it out of the Welcome too,
  so a member they added from a pending proposal could not join. **Action
  required:** if your application adds the header itself, do so only to a
  GroupInfo that does not start with the bytes 0, 1, 0, 4 and to a Welcome that
  does not start with 0, 1, 0, 3: what a member on 4.2.0 sends, or an earlier
  release returned, can still be without it. If the header is added where the
  bytes are read, every client needs that check before the first one upgrades.
  Code that reads a GroupInfo or a Welcome alone has to skip the header where
  there is one.
- **`MlsCiphersuite` has a new value** — see *Added*. **Action required:** an
  exhaustive `switch` over it needs one more case.

#### Changed

- **`deleteKeyPackage` returns whether there was a key package to delete** — a
  reference that matched none went unnoticed.
- **Another member's commit that carries a ReInit closes the group** —
  `groupIsActive` returns false once it is applied, as RFC 9420 §11.2 requires.
  Earlier releases applied it and went on in a group the others had closed.
  This package has no call that proposes a ReInit or creates the successor
  group, and still leaves a pending one out of every commit it makes.
- **External senders can propose a pre-shared key or a ReInit** —
  `processMessage` used to refuse both from a sender in the group's
  `ExternalSenders`. A member whose client is not built on this package may
  commit such a ReInit, which closes the group. While a proposal of a pre-shared
  key is pending, from an external sender or from a member as before, a member
  that does not have the key can neither send nor commit, except with
  `flexibleCommit` and `consumePendingProposals: false`. `SECURITY.md` (known
  limitation 8) says what to do about one.
- **SQLCipher 4.21.0 with SQLite 3.54.1 and OpenSSL 4.1.0 in the native
  libraries** — up from 4.6.1, 3.46.1 and 3.6.3. OpenSSL no longer supports its
  3.6 series. Databases of earlier releases open as they are. If a page of the
  database is damaged, the first call that reads it stops the engine: calls for
  every group fail until it is closed and created again, except reads that
  SQLite still answers from memory. Earlier releases refused only the calls that
  read the page.
- **Other dependencies of the native libraries and the web module move to their
  latest compatible releases** (`rust/Cargo.lock`, #113, #115) — besides those
  OpenMLS 0.10.0 brings: among them `getrandom` 0.4.3 → 0.4.4 and `rand_chacha`
  0.10.0 → 0.10.1, through which OpenMLS gets its random numbers; `tokio`
  1.54.1 → 1.55.0; and `cc` 1.13.0 → 1.15.0, which compiles the bundled
  SQLCipher and OpenSSL.

#### Security

- **Commits made while a pre-shared key proposal is pending** — this release
  fixes a security problem with them. The details will follow in a security
  advisory of this repository. With an earlier release, look for a
  `preSharedKey` in `groupPendingProposals` before every commit, and call
  `clearPendingProposals` first if there is one.
- **A commit from outside the group that removes a member: compare signature
  keys too** — `SECURITY.md` and the API reference of `inspectMessage` advised to
  compare only the credentials of the joiner and of the member it removes. Anyone
  can put another's name in a credential, so somebody else could pass that check.
  An application that relies on it should also compare the new
  `committerSignatureKey` with the key of that member.
- **P-256 and P-384 no longer run on the arithmetic
  [RUSTSEC-2026-0387](https://rustsec.org/advisories/RUSTSEC-2026-0387) names**
  — the native libraries and the web module carry `crypto-bigint` 0.7.12, past
  the fix. It is designed to run in constant time; whether the compiled code
  does was not measured. `SECURITY.md` (known limitation 15) says which suites
  of earlier releases the advisory concerns.
- **A lower limit of past epochs deletes the oldest ones, not the newest** —
  `setPastEpochDeletionPolicyMaxEpochs`, and `setConfiguration` with a lower
  `maxPastEpochs`, kept the wrong epochs in a group that had kept all of them or
  had not reached its old limit: of five past epochs and a new limit of two,
  4.2.0 keeps the first two. So secrets the call was meant to delete stayed
  readable until as many commits as the new limit had followed, and messages
  delayed from the last epochs could no longer be read. `SECURITY.md` (known
  limitation 21) has a way round it for earlier releases.
- **The private key of an own update proposal goes when the proposal does** —
  `proposeSelfUpdate` and `proposeSelfUpdateWithNewSigner` store the private key
  of the leaf they propose. Earlier releases deleted it only once a commit had
  taken the proposal up. It stayed in the database when the proposal was
  cleared, withdrawn or left out of a commit, when the group was deleted or
  replaced, and when the member was removed. A removed member's private keys of
  the last epoch now go as well, not only with `deleteGroup`. Keys an earlier
  release left behind stay; `SECURITY.md` (known limitation 22) says what they
  can open.
- **Signature keys are no longer copied into the database** — the calls that
  create or join a group, or change its signer, stored the signer they were
  given. Nothing read that copy, and no call deleted it. This release stores
  none, and deletes the copies of earlier releases when it opens the database;
  see known limitation 25 in `SECURITY.md`.
- **A group put in the place of another is refused** — whoever can write to a web
  application's IndexedDB can move its entries about, though not read them. With
  the entries of one group in the place of another's, the application read and
  answered the wrong one. Every call now checks the ID of the group it has
  loaded. Section C of `SECURITY.md` says what stays possible.
- **The engine wipes more of its copies of the database key and of what it
  stores** — the key also when opening the database fails, and on the web the
  buffers in which the key and every entry pass through the browser.
- **Deleted secrets no longer stay in the journal file** — on native platforms
  SQLite keeps `<db_path>-journal` next to an open database, and it held the
  pages the last operations had changed as they were before, encrypted like the
  database, until `close()`, or longer after a crash. It is now emptied with
  every operation that writes, one an earlier release left behind included.
  `SECURITY.md` (known limitation 24) has a way round it for earlier releases.
- **The error for signer bytes that cannot be read no longer quotes them** —
  given JSON that holds the private key as text, which is not what
  `serializeSigner` returns, every call that takes a signer put that text into
  its error message, from where it could reach a log.

#### Fixed

- **A call on the web fails when the browser could not save its result** — when
  the disk or the site's storage quota is full, a browser can accept every write
  of an operation and still roll them all back at the end. The call then
  returned its message, commit or key package as if the state behind it had been
  saved. It now fails, and nothing has changed. `SECURITY.md` (known limitation
  23) says what that could do in earlier releases.
- **Key packages and groups with X.509 credentials or leaf extensions work
  without naming capabilities** — the default lists named Basic credentials and
  no extension. So a key package with an X.509 credential or an extension of the
  application's own was made, and whoever added it refused it, and
  `createGroupWithBuilder` refused `leafNodeExtensions`. A group whose members
  use several credential types still needs them all in every member's
  `capabilities.credentials`. A client with an X.509 credential can now also
  join by external commit; if some members use Basic ones, it has to list both
  types in `leafNodeCapabilities`. In earlier releases the call succeeded, and
  the members refused the commit.
- **`flexibleCommit` with `consumePendingProposals: false` needs no key of a
  proposal it leaves out** — it asked for the key of a pending pre-shared key
  proposal all the same, so a member that did not have it could not commit.
- **A proposal that comes in twice is kept once** — `groupPendingProposals`
  listed it twice.
- **`deleteGroup` deletes a group that no longer loads** — it loaded the group
  first, so one whose entries OpenMLS could not read stayed. The private key of an
  update proposal stays if the stored leaf it belongs to does not read.
- **A member cannot take another member's signature key** —
  `selfUpdateWithNewSigner` and `proposeSelfUpdateWithNewSigner` refuse it, and
  `processMessage` refuses a commit that does it. All of them used to go through,
  and nobody could join the group from then on. OpenMLS does not check it in an
  update proposal that another member sends.
- **A signer for another signature algorithm is refused** — `createGroup`,
  `createGroupWithBuilder` and the two external joins took one. Nobody could join
  the group then, and no member accepted the external commit.
- **`joinGroupExternalCommit` says why the commit could not be made** — the error
  gave no reason.
- **The error for a database key of the wrong length says how long it was** — it
  always said 0.
- **Members that use GREASE extension types are accepted** — a peer on another
  MLS implementation may put them into its leaf or key package (RFC 9420 §13.5).
  A member that is still on 4.2.0 refuses the commit that adds such a peer, and
  is left behind: add one only when all members have upgraded.

#### Documentation

- **The API reference describes the calls that make or drop a commit** — which
  of them apply it at once and what that means when another member's commit
  wins, and that `clearPendingProposals` drops proposals here only.
- **`":memory:"` is not in memory on the web** — it is an ordinary IndexedDB
  database under a random name, which stays in the browser. The README, the API
  reference and `SECURITY.md` say so now.
- **`decodeExternalSenders` takes the data of one extension** — as
  `StagedCommitInfo.groupContextExtensions` and `decodeGroupContextExtensions`
  report it. The API reference also named `exportGroupContext`, which returns all
  extensions encoded as one list, as `groupExtensions` does: given that list, the
  call fails or returns an external sender the group does not have.
- **An extension of the application's own needs its type in
  RequiredCapabilities** — in the same list, and every member has to support what
  RequiredCapabilities names. `updateGroupContextExtensions` and `flexibleCommit`
  fail when the type is missing there, or in the leaf of a member of the group,
  and so does a commit that takes up a proposal with such a list. That is as
  before, but the API reference did not say so.
- **Linux needs glibc 2.38 or later** — as before, but nothing said so.
- **`SECURITY.md` and the README name `'wasm-unsafe-eval'` in the Content
  Security Policy they recommend** — `init()` cannot load the module without it.
- **`SECURITY.md` says more of what stays readable** — on the web the names of the
  database's entries, group IDs among them, are not encrypted. On native
  platforms SQLite keeps recently used pages decrypted in memory until `close()`.
  It also said that secrets are cleaned up at a known time without `dispose()`,
  that the builds are reproducible, which nothing checks, and that an engine runs
  in a web worker, which it does not.

### For Contributors

#### Changed

- **Rust 1.94.0 is the minimum** — OpenMLS 0.10.0 needs it.
- **`CONTRIBUTING.md` matches the code again** — its example of an engine method
  did not compile, and it said that `make test` builds the library.
- **`rusqlite` 0.44, with an empty crate in place of `openmls_sqlite_storage`**
  — nothing here builds OpenMLS's own storage crate, but cargo resolves it, and
  it would hold `rusqlite` at 0.41. The SQLCipher 4.19.0 of that version can
  damage a database when the process exits in the middle of a write.
  `[patch.crates-io]` puts `rust/stand-ins/openmls_sqlite_storage` in its place,
  which also keeps that crate's own dependencies out of `Cargo.lock`. Dependabot
  has no ceiling for `rusqlite` any more.
- **The advisory lists in `.cargo/audit.toml` and `rust/deny.toml` are empty** —
  RUSTSEC-2026-0329, -0330, -0331, -0387, -0459 and -0620 no longer apply.
  -0173 (`proc-macro-error2` is unmaintained) still does, but needs no entry:
  cargo-deny reports an unmaintained crate only as a direct dependency.
  `rust/deny.toml` accepts the `blessing` and `WTFPL` licences for
  `sqlcipher-src` alone.
- **A known-answer test pins how X-Wing key pairs are derived** — losing the
  `legacy-pq-key-derivation` feature breaks no build and no group whose members
  all run one release.
- **`getrandom` is declared once** — versions 0.2 and 0.3 left the graph.
- **GitHub Actions move to newer releases** (#112, #116) —
  `create-github-app-token` v3.5.0, `create-pull-request` v8.1.4, `setup-dart`
  v1.9.0 and `claude-code-action` v1.0.298. `setup-dart` 1.9.0 restores the SDK
  from the Actions cache unless told not to, in the job that uploads to pub.dev
  as well; it is told not to.
- **Copier template v4.28.2 → v4.29.0** — the Android jobs of the integration
  tests keep the modules Gradle downloads between runs and repeat a build that
  Maven Central answered with 429 Too Many Requests. `repair-build.yml` refuses
  a repair that changes `deny.toml`, `.deny.toml` or anything under `.cargo/`,
  since those decide what a dependency check accepts, and lists both sides of a
  rename in its path checks. The step that writes the CHANGELOG entry of an
  upstream update gets its token, without which its GitHub API calls ran
  anonymously, and a new test looks for other steps that lack one.
- **Copier template v4.28.0 → v4.28.2** — the checks that run after an upload to
  pub.dev are rerun by themselves when GitHub gave them no runner:
  `rerun-unstarted.yml` watches `Publish to pub.dev` too, and recognizes it by
  the workflow's path, since `workflow_run.name` is the title of the run. A
  failed publish job still waits for a person, because running it again could
  upload again. The fix in 4.28.1 came with the adoption of 4.28.0 (#107).

## [4.2.0] - 2026-12-14

### For Users

#### ✨ Highlights

- **The web's WASM module ships in the package** — every Flutter web app
  that depends on `openmls` gets it with nothing to set up, under
  `--web-content-hash` too, and `openmls` loads beside other
  flutter_rust_bridge packages in one app.
- **openmls v0.9.2** — unchanged this release.
- **openmls_frb v2.6.1** — Rust FFI bindings

#### Changed

- **The web's WASM module ships in the package, and loads with nothing to set
  up** — `openmls` now carries `openmls_frb.js` and `openmls_frb_bg.wasm` in
  its own `wasm/` directory, declared as a Flutter web asset, and `init()`
  loads them from `assets/packages/openmls/wasm/`. The build hook used to copy
  them into the `web/pkg/` of the app being built, which it could not find in
  a pub workspace or in an app that has `openmls` only through another
  package; every such app now gets the module, and `flutter build web
  --web-content-hash` and an `assetBase` work. The module declares a global of
  its own, `openmls_frb_wasm_bindgen`, so `openmls` loads beside other
  flutter_rust_bridge packages in one app, and a Content Security Policy needs
  `'wasm-unsafe-eval'` but not `'unsafe-eval'`. Flutter before 3.41 also
  bundles the module into Android, iOS and desktop builds, which never load
  it. An app's `web/pkg/`, and any `.gitignore` line for it, can go. See *Web:
  how the WASM module reaches your app* in the README.

#### Documentation

- **`SECURITY.md` says what the release gates hold, and against whom** — the
  tag ruleset and the `native-build` approval guard a publish by the native
  build workflow; against a collaborator with `write` the limit is who holds
  `write`, and such a collaborator needs no workflow to change what the build
  hook downloads: `write` can edit a GitHub Release, archives and checksums
  file together, unless the release is immutable. The attestation check now
  names the version's tag and the build workflow (`--source-ref`,
  `--signer-workflow`), offline as well: `--repo` alone accepts an
  attestation that any workflow of the repository made.

### For Contributors

#### Changed

- **Copier template v4.27.1 → v4.28.0** — the web module ships in the package:
  `pubspec.yaml` declares `wasm/` as a web-only Flutter asset, the build hook
  does nothing for a web build any more, and
  `lib/src/platform/platform_web.dart` loads the module itself, asking
  Flutter's asset manager for both URLs. `make release` installs the module
  the native build released for the crate version (`make fetch-web`: checksums
  file and build attestation verified) and commits it with `web_module.json`;
  CI and `publish.yml` check the committed module against that attested
  release (`make verify-web-release`), and the pre-commit hook against its
  manifest (`make verify-web-staged`). `flutter_rust_bridge.yaml` names the
  module's global `openmls_frb_wasm_bindgen`, `make codegen` wrote it into the
  two generated files that name it, and `make build-web` gives the loader
  script that global. The module of crate 2.6.0 declares the old one, so stage
  2 needs a new crate first, and `make release` refuses until then.
  `rust/Cargo.toml` asks for wasm-bindgen 0.2.93 or later. The pre-commit hook
  now clears the committing make's variables, which made a release's commit
  fail it. The two merge conflicts were positional: in `rust/Cargo.toml` the
  template's wasm-bindgen floor replaces this project's `wasm-bindgen =
  "0.2"`, after its `idb` and `web-time` lines; in `CONTRIBUTING.md` the
  template inserted its *Releasing* section where this project has its own
  further down, so only the new stage-2 step, installing the module, was
  carried there. The staged module check reads the index's blobs rather than
  a checkout, as the template's next release does: on Windows
  `git checkout-index` converted the loader script's line endings, and two of
  its tests failed. `example/.gitignore` drops `web/pkg/`, which nothing
  writes any more.
- **Copier template v4.26.0 → v4.27.1** — `build-openmls.yml` publishes only
  from the crate's own tag: `create-release` also requires a tag ref, and
  `check-release` compares the whole tag name with
  `openmls_frb-<crate version>`, where a bare version tag used to pass. The
  workflow comments, `integration.yml`'s included, and the release skill say
  that a branch dispatch publishes nothing, and the skill says to check after
  a retry that the release exists rather than the run's colour.
  `test/scripts/repo_protections_test.dart` parses every workflow with
  `package:yaml`, a new dev dependency, and fails unless each job in a
  release environment requires a tag. *Residual risks* in
  `.github/rulesets/README.md` says what a collaborator with `write` can do
  around the gates: edit a release, read any secret that no environment keeps
  from their branch, and, since pub.dev does not check which workflow
  publishes on a release tag, publish from any workflow on it unless pub.dev
  requires the `pub.dev` environment, and then from any job naming it once
  approved. `CONTRIBUTING.md`'s pub.dev setup asks for that requirement and
  the tag pattern `v{{version}}` on the package's admin page, and says how
  the first version is published; `publish.yml`'s header asks for the same,
  and `CLAUDE.md` points to *Residual risks*. The native release notes give
  the attestation check with `--source-ref` and `--signer-workflow`. The two
  merge conflicts were positional: in `README.md` the template's new section
  comes before this project's secure-context section and *Building from
  Source*, which stay; in `CONTRIBUTING.md` the template's *Releasing* and
  *Repository rulesets* sections sit where this project already has its own,
  further down, so only the new opening of the rulesets section was carried
  there.
- **Releases 3.0.0 to 3.3.0 moved to `CHANGELOG-ARCHIVE.md`**
  (`CHANGELOG.md`, `CHANGELOG-ARCHIVE.md`, `.pubignore`) — this file was
  187,656 bytes after 4.1.0, 17,144 short of the 200 KiB at which
  `make verify-pub-limits` warns of pub.dev's 256 KiB limit, and the releases
  after 3.0.0 added 10 to 29 KB each, so the next one could well have crossed
  it. It keeps 4.0.0 onward now, at 35 KB, and the archive, which pub.dev does
  not receive, holds everything up to 3.3.0: the moved sections, their compare
  links and the four link definitions only they use, all unchanged. The
  comment in `.pubignore` names the new boundary.

## [4.1.0] - 2026-12-10

### For Users

#### ✨ Highlights

- **A processed message says which epoch it was sent in and whose it is** —
  `messageEpoch` and `senderCredential`. In a group that keeps past epochs,
  a removed member's message could be taken for the message of the member
  that holds its leaf now; see *Security*.
- **Dependencies of the native libraries updated** — three advisories closed
  in `serde_json`, and security-labelled changes in `ml-kem` and `ml-dsa`;
  see *Security*.
- **openmls v0.9.2** — unchanged this release.
- **openmls_frb v2.6.0** — Rust FFI bindings

#### Added

- **`messageEpoch` and `senderCredential` on a processed message** —
  `ProcessedMessageResult` and `ProcessedMessageInspectResult`, so the
  results of `processMessage`, `processMessageWithInspect` and
  `inspectMessage`. `messageEpoch` is the epoch the message was sent in;
  `senderCredential` is the credential its signature was verified under,
  taken from the group of that epoch. Both are optional in the classes and
  always set by the engine. See *Security* for why they exist.
- **`StagedProposalInfo.senderMember`** — the member that made a proposal a
  commit carries, with its credential and signature key, as the tree has it
  before the commit. `senderIndex` alone stops naming the proposer once the
  commit is applied and that leaf is given to another member.

#### Changed

- **Third-party crates in the native libraries move to their current patch
  releases** — eighteen crates the released libraries link (`rust/Cargo.lock`).
  Those with security content are under *Security*. The others, in every library
  and the WebAssembly module: `anyhow` 1.0.105, `byteorder` 1.5.1, `const-oid`
  0.10.3 (its BER decoder now refuses an arc over 32 bits instead of truncating
  it), `hashbrown` 0.17.2, `itoa` 1.0.19, `pin-project-lite` 0.2.19 (0.2.17 was
  yanked: its macro accepted input that broke the drop guarantee), `rand`
  0.10.4, `sha2` 0.11.3, `smallvec` 1.16.6 and `zerocopy` 0.8.66; in the Android
  libraries alone, `regex` 1.13.2 with `regex-automata` 0.4.19 and
  `regex-syntax` 0.8.12. Twelve more crates that move are used only to build the
  libraries and are in none of them: `bumpalo`, `cc`, `find-msvc-tools`,
  `form_urlencoded`, `rustc-hash`, `syn`, `toml`, `toml_parser`, `url`, `uuid`,
  `walkdir` and `zerocopy-derive`.
- **`zeroize` 1.9.2 clears memory another way** — the crate that wipes keys
  and plaintext on drop no longer writes one volatile element at a time. On
  the native targets it fills the buffer and then passes it through an
  inline-assembly optimization barrier; on WebAssembly, where there is no
  inline assembly, it writes volatile chunks.
- **`serde` 1.0.230 replaces 1.0.229, which its authors withdrew** — `serde`
  and `serde_core` are in every library and the WebAssembly module;
  `serde_derive`, which moves with them, is used only to build. 1.0.229 was
  yanked from crates.io on the day 1.0.230 came out, and a yanked version in
  the lock file fails this project's dependency policy. No advisory covers
  it. The release notes of 1.0.230 name two changes: a derive attribute no
  longer placed on inherent impls, and `serde`'s `rust-version` brought in
  line with `serde_derive`'s.

#### Security

- **A removed member's message can no longer be mistaken for another
  member's** — in a group that keeps past epochs (`maxPastEpochs` above
  zero, or `setPastEpochDeletionPolicyKeepAll`; the default keeps none). A
  member removed from the group still holds the secrets of the epochs it was
  in, and while one of them is kept it can write a new application message
  that the engine accepts. The result named the sender only by `senderIndex`,
  its leaf in the epoch the message was sent in, next to `epoch`, the epoch
  the group is in now. Once that leaf was given to a new member,
  `groupMemberAt` with the index returned the new member, so an application
  that named the sender that way showed the removed member's message as the
  new member's, with nothing in the result to tell it apart from a message of
  the current epoch. Every release since 1.0.0 behaves so. The message is
  still accepted — keeping an epoch means accepting its messages — and
  `senderIndex` and `epoch` keep their meaning; the result now also carries
  `messageEpoch` and `senderCredential` (see *Added*). **Action required**
  for an application that keeps past epochs: take a message's sender from
  `senderCredential`, never from `senderIndex` looked up in the current
  group, and decide from `messageEpoch` what a message from an earlier epoch
  is worth to you. See `SECURITY.md`, Known Limitations #20.
- **`ml-kem` 0.3.5 and `ml-dsa` 0.1.2** — the RustCrypto implementations
  every post-quantum suite but X-Wing (0x004D) runs. Both releases carry
  changes their authors file under security; neither has an advisory. In
  `ml-kem`: `Debug` on a decapsulation key no longer prints secret material,
  comparing two decapsulation keys takes constant time, the buffer a key is
  decoded from is zeroized, and the core arithmetic is rewritten. In
  `ml-dsa`: two branches on secret values in signing are replaced with
  constant-time selection, and signing returns an error where it could
  reach an `unreachable!` once rejection sampling was exhausted.
- **`serde_json` 1.0.157** — closes three advisories against 1.0.154.
  RUSTSEC-2026-0659: reading JSON text into a map keyed by `bool` could
  build an error message that is not UTF-8. RUSTSEC-2026-0649 and
  RUSTSEC-2026-0650: `RawValue` could hold text that is not one JSON value,
  and nesting it overflowed the stack. The code of the last two is behind
  the crate's `raw_value` feature, which nothing in this package's graph
  enables. This package uses `serde_json` for the state it stores, which it
  reads back from its own encrypted database.
- **`curve25519-dalek`: 5.1.0 replaces 5.0.0, and 4.1.3 stays with its
  advisory accepted** (RUSTSEC-2026-0620) — on the crate's AVX-512 backend,
  a scalar multiplication on an attacker-chosen point could give a wrong
  result. No released library of this package contains that backend: 5.0.0
  compiles it only when the build enables AVX-512 target features, which
  this package's builds do not, and 4.1.3 only under a nightly compiler,
  while the libraries are built with stable Rust. Measured on the x86_64
  libraries of `openmls_frb` 2.5.0 as well. The fix exists only in 5.1.0;
  OpenMLS 0.9.2 still requires 4.1.3 through `ed25519-dalek` 2 and
  `x25519-dalek` 2, so the advisory is accepted in `.cargo/audit.toml` and
  `rust/deny.toml` until an OpenMLS release leaves it. See `SECURITY.md`,
  Known Limitations #19.

#### Fixed

- **A web build no longer prints "File modified during build. Build must be
  rerun."** — the build hook declares `web/pkg/.wasm-version` as a dependency
  and also wrote it on every run, which the hooks runner reads as a file
  changed under it: a red line in a build that succeeds, and under
  `flutter run` on newer Flutter versions the module laid out again at every
  launch. The hook now writes nothing when `web/pkg/` already holds the same
  files under the same marker, and a marker it does write takes the
  modification time of the file its content came from (`hook/build.dart`).
- **An isolate is counted in each native library it is given** — an
  `Openmls.init()` that failed and was tried again with another `libraryPath`
  loaded a second native image, which keeps a count of its own, while the
  isolate stayed counted in the first alone. Where another flutter_rust_bridge
  package had been initialized first in that isolate, a worker isolate that
  exited could then take the count of the library in use to zero, and calls
  from the main isolate were never answered. The count is now kept per
  library (`lib/src/platform/platform_io.dart`).

#### Documentation

- **An external commit can remove a member, and nothing checks which** —
  RFC 9420 §12.4.3.2 leaves that check to the application and OpenMLS does
  not make it. `inspectMessage` and `SECURITY.md` (Known Limitations #7) now
  say so, and name what to compare: `stagedCommitInfo.removeCredentials`
  with `stagedCommitInfo.committerCredential`.
- **What to do when the delivery service rejects an external join** —
  `joinGroupExternalCommit` and `joinGroupExternalCommitV2` store the group
  as joined before anyone has accepted the commit. Their documentation now
  says how to recover: join again from a current GroupInfo with
  `replaceStoredGroup: true`.
- **The README's best practices name `senderCredential`** — as the way to
  tell who sent a message, with the reason `senderIndex` is not.
- **Leaf indices in a commit's report belong to the epoch the commit ends**
  — `StagedCommitInfo.removeIndices`, `StagedProposalInfo.senderIndex` and
  `MlsSenderInfo.index` say so, and point to the credentials that still name
  the member once the commit is applied.

### For Contributors

#### Changed

- **Copier template v4.22.0 → v4.26.0** —
  `make setup-repo-protections` now sets the approval of fork pull-request
  workflows to every outside contributor and the default workflow token to
  read-only, reads both back and warns on a mismatch;
  `.github/rulesets/README.md` says why an outside contributor's workflow
  code is read before it is approved. `.github/actions/setup-fvm/action.yml`
  completes a newly installed Flutter SDK (`flutter precache --universal`),
  so a job that resolves `flutter: sdk: flutter` no longer depends on which
  job saved the cache entry. `test-reusable.yml` and `build-openmls.yml`
  retry the NDK installation up to three times.

  `check-openmls-updates.yml` runs `make rust-check` before it opens an
  update pull request and labels a compile failure `compile-failed`; a new
  `repair-on-red` job waits for Tests on the pushed commit, and
  `repair-build.yml` orders the failed jobs' logs with the runner's own
  platform first. The update workflow also starts `refresh-notices.yml`
  after a failed Tests run on a Dependabot cargo branch.

  `Makefile` pins cargo-deny (0.22.3) and refuses to run `make rust-deny`
  with another version. `make rust-update` goes through
  `scripts/update_lockfile.dart`, which unlocks up to three crates when
  cargo reports a version conflict; it still moves no transitive crate on
  its own. `make build` asks `cargo metadata` where cargo builds before it
  stamps the build, and `make build-web` removes the stamp before wasm-pack
  starts, so a build that stopped halfway leaves none. The scripts wrap the
  CHANGELOG entries they insert at 80 columns, and the rendered scripts and
  their tests are laid out as `dart format` lays them out, which is what
  the one merge conflict of this adoption was (`release_frb_test.dart`).
  `.github/agent-prompts/changelog-scope.md`, which the template does not
  overwrite, now states that this package installs no logger.
- **Copier template v4.21.0 → v4.22.0** — integration CI now filters
  pull-request and main-push runs to changes the tests read, with the
  matching guidance in `.github/rulesets/README.md`, `CLAUDE.md` and
  `CONTRIBUTING.md`. `.github/actions/setup-example/action.yml` waits for
  the uploaded version to appear in pub's package listing, and the Android
  integration workflow installs its NDK and CMake before building. The
  example runner now ends runs that never start a test and retries them;
  `Makefile` also clears Gradle's Flutter intermediates so a retry reruns
  the build hook. `scripts/src/update_template.dart` now supplies file
  patches to the adoption-entry generator, and the update tests cover that
  input; `.github/workflows/check-template-updates.yml` reports gates as not
  run when a conflicted `Makefile` cannot be read. `test-reusable.yml` and
  `integration-reusable.yml` also change their apt handling, and the test
  job now has a time limit, so mirror failures cannot occupy a runner
  indefinitely.

## [4.0.0] - 2026-11-12

### For Users

#### ✨ Highlights

- **A group ID this client stores is refused** **(breaking)** — to a
  Welcome, to a new group, and to an external join unless it is told to
  replace the stored group; see *Changed (Breaking)* and *Security*.
- **On the Web, deleting a group deletes that group alone** — it used to take
  every other group's state with it; see *Fixed*.
- **List the groups an engine stores** — `MlsEngine.groupIds`, so an
  application finds its groups again after a restart.
- **Withdraw one pending proposal** — every `propose*` method returns the
  proposal's reference, `ProposalResult.proposalRef`, which
  `removePendingProposal` takes.
- **Reserved types refused as custom proposals** **(breaking)** —
  `proposeCustomProposal` takes only an application's own types; see
  *Changed (Breaking)*.
- **Last-resort key packages can be added** — whoever added one refused
  it; see *Fixed*.
- **Extensions for the members a commit adds** —
  `FlexibleCommitOptions.groupInfoExtensions`, read before joining with
  `MlsEngine.welcomeGroupInfoExtensions`.
- **openmls v0.9.2** — unchanged this release.
- **openmls_frb v2.5.0** — Rust FFI bindings

#### Added

- **`FlexibleCommitOptions.groupInfoExtensions`** — puts an application's
  own extensions into the GroupInfo the commit creates. The members it adds
  read them before joining, from the Welcome's GroupInfo, which the
  committer signs and the welcome secret encrypts. That secret is not the
  newcomers' alone: every member that processes the commit derives it, and
  all the members one commit adds get the same copy. So these are for what
  the whole new epoch may know, not for one invitee. A party outside the
  group cannot read the Welcome's copy. The exported GroupInfo, which is not
  encrypted, carries them in the clear to whoever it is published to. It is
  created with them only when `createGroupInfo` asks for it. An empty list is
  the same as none. A commit with nothing to carry them, with no Welcome and
  no GroupInfo asked for, is refused rather than losing them.
- **`MlsEngine.welcomeGroupInfoExtensions`** — reads those extensions, and
  the member that signed them, from a Welcome without joining. The Welcome is
  staged as `joinGroupFromWelcome` stages it (signature, tree, confirmation
  tag), so one that does not stage fails. That proves what the signer wrote,
  not who it is. Usually it is the committer, but any member of the new
  epoch, or anyone holding one of the client's key packages, can send a
  Welcome that passes. Authenticate the signer by its signature key, as
  before any join. Nothing is written, so the key package stays for the
  join. The ratchet tree and external public key extensions are left out.
- **`ProposalResult.proposalRef`** — every `propose*` method now returns its
  proposal's reference (RFC 9420 §5.2), serialized as
  `removePendingProposal` takes it. That method had no legitimate input
  before: the engine discarded the reference OpenMLS returns, and nothing
  else gave one back, so a pending proposal could only be dropped with all
  the others (`clearPendingProposals`). Withdrawing is local, so it suits a
  proposal whose message has not been sent: the other members keep theirs,
  and a commit of theirs can still carry it.
- **`MlsEngine.groupIds`** — the ID of every group the engine stores, in no
  particular order: the groups its other methods can load, and the IDs
  `createGroup` and `joinGroupFromWelcome` refuse as already in use, as do
  the external joins unless told to replace the group. A group this client
  has left or been removed from stays listed until `deleteGroup` removes it;
  `groupIsActive` tells the two apart. Only storage keys are read, never the
  group state behind them, so the cost grows with the number of groups and
  not with their size. Until now an application had to record every group
  ID itself to find its groups again after a restart
  ([#79](https://github.com/djx-y-z/openmls_dart/issues/79)).
- **`replaceStoredGroup` for `joinGroupExternalCommit` and
  `joinGroupExternalCommitV2`** — lets an external join replace the group
  this engine stores under the GroupInfo's group ID, which it otherwise
  refuses (see *Changed (Breaking)*): every entry stored under that ID is
  deleted in the write that stores the joined group, so a join that fails
  keeps them all, and a stored group that no longer loads can be replaced
  too. That is how a client resyncs a group whose state it lost track of.
  The engine cannot tell a later epoch of the stored group from another
  group under the same ID, which anyone can create: replace only from a
  GroupInfo whose source the application trusts to speak for that group.

#### Changed (Breaking)

- **A Welcome under a group ID this engine stores is refused** —
  `joinGroupFromWelcome` and `joinGroupFromWelcomeWithOptions` fail and
  write nothing, the key package the Welcome is addressed to included. They
  used to write the group the Welcome describes over the stored one; see
  *Security*. **Action required:** a client that has left or been removed
  from a group and is invited back is refused while it still stores the old
  state. Make sure it is no longer in that group — `groupIsActive` is false
  once it has processed its removal, or the application's own record says
  it left — and then delete that state with `deleteGroup` before joining;
  `inspectWelcome` reads a Welcome's group ID without joining. Never delete
  a group just to make room for a Welcome: that is the attack the
  *Security* entry describes.
- **`createGroup` and `createGroupWithBuilder` refuse a `groupId` this engine
  stores** — they used to replace the stored group, for the reason the
  Welcome entry under *Security* gives: OpenMLS's check looked at a
  snapshot without it. **Action required:** to reuse an ID, delete its
  group with `deleteGroup` first.
- **An external join into a group this engine stores is refused, unless
  told to replace it** — `joinGroupExternalCommit` and
  `joinGroupExternalCommitV2` fail and write nothing unless
  `replaceStoredGroup` is true (see *Added*). They used to write over the
  stored group and keep the proposals it had pending; see *Security*.
  **Action required:** a client that resyncs a group it stores, by external
  commit, passes `replaceStoredGroup: true`, and only for a GroupInfo whose
  source it trusts to speak for that group.
- **`proposeCustomProposal` refuses a type that is not the application's
  own** — `0x0000` to `0x0007`, which RFC 9420 reserves and registers,
  `0x0008` to `0x000a`, which the MLS extensions draft takes, and the GREASE
  values. OpenMLS reads most of those as proposals of its own, so such a
  proposal went out as that type with the custom payload: other members
  could not decode it ("The content is malformed"), while the proposer kept
  it pending, so a commit of the proposer's pending proposals referred to a
  proposal no other member had. `0x0008` and `0x0009` OpenMLS reads as
  custom unless built with its draft extensions, but an implementation that
  has them would not. **Action required:** take an application's own types
  from the private-use range, `0xf000` to `0xffff`, which is free for them.

#### Changed

- **The native library's dependencies move to their latest compatible
  releases** (`rust/Cargo.lock`, #81) — Dependabot's 14 updates, none of them
  an openmls crate: among them `ctutils` 0.4.5 → 0.4.8, under `digest` and
  the ML-KEM and ML-DSA crates, and `module-lattice` 0.2.3 → 0.2.4, which
  those two rest on; `openssl-sys` 0.9.117 → 0.9.118, through which SQLCipher
  reaches OpenSSL; and `cc` 1.10.0 → 1.11.1, which compiles the bundled
  SQLCipher and OpenSSL. CI built and tested the library with them on every
  platform, in the example app too, and passed `cargo audit` and
  `cargo deny`. Takes effect with the next `openmls_frb` release.
- **The build hook waits longer for GitHub** (`hook/build.dart`) — the
  native library and its checksums file are each tried six times, after
  pauses of 2, 4, 8, 16 and 30 seconds, where three tries used to span six
  seconds of pauses, and an attempt waits at most 20 seconds to connect. Only
  a network failure and a 5xx or 429 answer are tried again: a 404 and any
  other answer still fail at once, a file the hook cannot write now does
  too, where it used to be tried again, and a 200 that is not a checksums
  file — a proxy's or a captive portal's page — is reported as that. From
  copier template v4.20.0.

#### Security

- **A Welcome can no longer replace a group this client is in** —
  `joinGroupFromWelcome` and `joinGroupFromWelcomeWithOptions` accepted a
  Welcome whose group ID this engine already stored, and wrote the group it
  describes over the stored one. Anyone who could hand the client a Welcome
  and knew the ID of a group it is in — the delivery service sees every
  group's ID, and every member knows its own group's — could create a group
  of their own under that ID and invite the client, and from then on the
  client's state for that ID was theirs: the members it shows, and the epoch
  its next messages to the group are encrypted in. RFC 9420 (§12.4.3.1) has
  a joiner check that the group ID is unique among the groups it is in, and
  OpenMLS does, against storage — but the join showed it only the global part
  of storage, where no group lives, so the check always passed. The join now
  also loads the stored group of the Welcome's ID, and the check refuses it.
  `createGroup` and `createGroupWithBuilder` replaced a stored group for the
  same reason, and `joinGroupExternalCommit` and `joinGroupExternalCommitV2`,
  for which OpenMLS has no such check, wrote over it as well. A join that
  wrote over a stored group kept the proposals it had pending: OpenMLS
  refused the client's application messages while they were, and its next
  commit took them up, failing with "Duplicate signature key in proposals
  and group" when the group had applied one already. All six
  now refuse a stored group ID, the external joins unless told to replace
  the group; see *Changed (Breaking)*. Every release before this one is
  affected, back to `openmls_frb` 1.0.0 (package 1.0.0); `SECURITY.md` (Known
  Limitations #17) covers them, and how to recover a group one of them
  joined over.
- **The build hook no longer mentions `OPENMLS_ALLOW_UNVERIFIED_DOWNLOAD`**
  (`hook/build.dart`, `SECURITY.md`) — the variable never took effect: Dart's
  and Flutter's hook runners give a hook only a fixed list of environment
  variables, so the hook never saw it, and the messages that told users to
  set it sent them nowhere. The checksum check has no override. From copier
  template v4.20.0.
- **RUSTSEC-2026-0459 (CVE-2026-119375) does not reach this package** — before
  3.54.0, SQLite leaves part of a page buffer uninitialized when it reads a
  WAL frame smaller than the database's page. The SQLCipher the native
  library bundles is on SQLite 3.46.1, and no release of the crates this
  package builds moves it past the fix yet. A `-wal` file planted next to the
  database is read as the database opens, but SQLCipher keeps each page's IV
  and HMAC at its end, in the part such a frame leaves stale, so the page
  fails authentication and the database does not open; a test measures it.
  What is left is that a planted file keeps the database from opening until
  it is removed, for someone who can already write next to it. The web build
  has no SQLite.

#### Fixed

- **On the Web, `deleteGroup` deleted every group** — once OpenMLS has
  deleted a group's state, the engine purges whatever entries of the group
  are left, and on the Web it took every entry that was not global for one of
  them: IndexedDB keys carry no group column to filter on. Deleting one group
  lost the state of every other group in the database; key packages and
  signature keys stayed. It now finds the group's entries by the group ID
  inside their keys, so even a group whose ID starts with the deleted one's
  keeps all of its own. Native platforms, which store a group column, were
  not affected. Every release before this one is affected on the Web, back to
  package 1.0.0; `SECURITY.md` (Known Limitations #18) covers them.
- **A last-resort key package is no longer refused by whoever adds it** —
  `createKeyPackageWithOptions` with `lastResort: true` put a last_resort
  extension in the key package without listing that type among its leaf's
  capabilities, which RFC 9420 (§10) requires of every key package
  extension, so adding it failed with "A key package extension is not
  supported in the leaf's capabilities". The type (`0x000a`) is now added to
  the capabilities given, or to the defaults when none are.
- **The web build downloads again a module an interrupted download cut
  short** (`hook/build.dart`) — the hook kept the files it found in an
  incomplete download cache and fetched only the missing ones, so a module
  an interrupted extraction had left truncated was copied into the app's
  `web/pkg/` and never replaced. An incomplete entry is now downloaded again
  whole, as the native libraries' cache already was. From copier template
  v4.21.0.
- **A web app's build no longer runs the build hook every time**
  (`hook/build.dart`) — the hook declared the files of a local WebAssembly
  build as its inputs whether they existed or not, and a missing input
  counts as changed: in an app that gets the package from pub.dev, which has
  no `rust/target/`, every web build ran the hook again. It now declares
  them only while they exist. From copier template v4.21.0.
- **Windows on Arm gets a build error instead of a library it cannot load**
  (`hook/build.dart`) — only x86_64 is released for Windows, and the hook
  handed that library to every Windows architecture, so an arm64 app built
  and then could not load it at its first call. The hook now refuses a
  Windows architecture other than x86_64 ("Unsupported Windows
  architecture"). From copier template v4.21.0.

#### Documentation

- **`leaveGroupViaSelfRemove` says what it needs** — a group that sends its
  handshake messages as plaintext, and the proposal type `0x000a` in every
  member's leaf capabilities, which OpenMLS's defaults do not list.
  Otherwise the commit that would carry the proposal is refused.
- **`removePendingProposal` says what withdrawing does** — it takes only this
  member's copy, so it suits a proposal whose message has not been sent:
  the other members keep theirs, a commit of theirs can still carry it, and
  this member then cannot process that commit. SECURITY.md (Known
  Limitations #8) no longer offers it for rejecting a received proposal,
  which has no reference here: inspect the message before processing it, or
  drop every pending proposal with `clearPendingProposals`.
- **Smaller corrections** — `KeyPackageOptions.lastResort` says that the
  last_resort type is added to the capabilities; `WelcomeGroupInfoExtensions`
  that the external public key extension is left out as well as the ratchet
  tree; the `Openmls` class no longer tells a Dart command-line app to build
  the library with cargo, which the hook refuses, or that `dart pub get` runs
  the hook; SECURITY.md #15 holds for the `ctutils` this release carries.

### For Contributors

#### Added

- **The package tested inside a real Flutter app, on every platform** —
  `example/integration_test/` runs every capability of the package in the
  example app, so it goes through what a consumer's app goes through: the
  build hook, the platform's way of bundling a native library, the loader,
  and on the web the wasm module. The families under `capabilities/` cover
  keys, credentials, key packages, groups, group state, membership,
  proposals, messages, past-epoch secrets, storage, each of the 13
  ciphersuites, `SecureBytes`, and the example's seven demos through its UI.
  Storage is checked for what each platform guarantees: natively a file,
  refused to a second engine while one has it, and readable by its owner
  alone wherever files have permissions; on the web an IndexedDB database,
  shared with a second engine as with a second tab. `make coverage-example`
  fails on a bridged function no test calls;
  `scripts/src/example_coverage_policy.dart` excuses only the two `init`
  functions the package does not export, and
  `test/scripts/example_coverage_bindings_test.dart` holds the coverage
  parser to this project's bindings. The example's demo cards are keyed for
  the tests to find them.
- **Tests for stored group IDs that run on the host and in the browser**
  (`rust/src/api/engine.rs`, `group_scope_tests`) — a Welcome, a create and
  an external join under a stored ID, a replacing join that fails, a stored
  group that no longer loads, and deleting one group out of several, rows
  OpenMLS's own delete does not know of included, as host tests and as
  browser tests (`make test-web`): the two targets scope a group's rows
  differently, SQLite by a column and IndexedDB by key, so each needs its own
  run. A host-only test holds the key-based grouping the Web build uses
  against the host's group column, row by row, and another reads every
  storage label from the source and requires it to be global or a group's.
  `test/stored_group_id_test.dart` checks on the Dart VM that each refusal
  names what to do, and the example's integration tests check them all in
  the app, on every platform (`capabilities/groups.dart`).
- **The message fuzz targets start from what a real group sends** —
  `make fuzz-seed` gave `mls_message` and `wire_decode` one empty input.
  `rust/fuzz/examples/gen_corpus.rs` now runs the engine: two members on
  an in-memory database, on X25519, P-256 and X-Wing, with the handshakes
  encrypted and in the clear. Each group gives a key package, bare and in
  an MLSMessage, a Welcome, a GroupInfo, the ratchet tree, an Add and an
  Update commit, an application message and a Remove proposal: 42 seeds
  for `mls_message` and 54 for `wire_decode`. The gain is small, because
  libFuzzer finds the wire format quickly by itself: after ten minutes, a
  run from the seeds reaches 2539 and 2792 coverage edges, one from the
  empty input 2459 and 2786. The seeds also bring inputs above 4096 bytes,
  libFuzzer's default limit without them; an X-Wing Welcome is 5471. A
  group whose calls fail, panic or wait a minute is skipped with a message,
  and the others still write their seeds.

#### Changed

- **Copier template v4.20.0 → v4.21.0** — GitHub's own actions are pinned
  by commit, like every other action: checkout v7.0.1, upload-artifact
  v7.0.2, download-artifact v8.0.2, cache v6.1.0, create-github-app-token
  v3.3.0 and attest-build-provenance v4.2.2. The release builds the web
  module with wasm-pack 0.15.0, which `WASM_PACK_VERSION` in the `Makefile`
  names and `make setup-web` installs, where it took whatever version
  resolved that day. `check-openmls-updates.yml` closes the update pull
  requests a newer one replaces, and `scripts/src/update_changelog.dart`
  no longer lets a model call a changed body in a bound crate out of reach
  by its name. The weekly integration run of the version on pub.dev skips
  one whose tag has no integration tests, the Flutter `stable` resolves to
  is checked to be a version, and `make test-example-ci` runs a consumer
  app on that app's Flutter. `fuzz.yml` has time limits and fuzzes the
  dependency versions of `rust/Cargo.lock`, and `rerun-unstarted.yml`
  re-runs a run of released binaries although a later native build came
  after it. The hook's fixes are under For Users.
- **The template's integration tests are on (`enable_integration_tests`)** —
  `integration.yml` runs the example's integration tests on every pull
  request and push to `main`: Linux x86_64 and ARM64, macOS, Windows, an iOS
  simulator, Android API 24 and API 36 with 16 KB pages, and the web
  compiled both ways. CI judges each run by what the app reported, runs again
  only a run that never got to its tests, and a watchdog fails a run whose
  app has sent nothing for 8 minutes. **`make release` now waits for them:**
  when the native build of an `openmls_frb-*` tag succeeds, they run on the
  released binaries, and `make release` refuses to tag until that run has
  passed. `publish.yml` runs them again before the upload. New `make`
  targets: `test-example`, `test-example-web`, `drive-example`,
  `coverage-example`, `create-consumer`, `package-example-*`. The example
  depends on `integration_test` and `flutter_driver` for them.
- **Copier template v4.19.0 → v4.20.0** — a local build for a device, a
  simulator or an emulator is used: `make build ARGS="--target <triple>"`,
  `make build-android` and the new `make build-ios` stamp what they built, and
  `hook/build.dart` reads `rust/target/<triple>/release/` for a target other
  than the host, refusing a build whose crate stamp or lock-file copy is
  missing or out of date. `.github/workflows/rerun-unstarted.yml` re-runs the
  failed jobs of a run, twice at most, when none of them got a runner, and
  `.github/rulesets/README.md` says such a leg is not a flake. The hook's
  download changes are under For Users.
- **RUSTSEC-2026-0459 accepted in `cargo audit` and `cargo deny`**
  (`.cargo/audit.toml`, `rust/deny.toml`) — with the measurement above as the
  reason, and a test that holds it
  (`a_planted_wal_with_smaller_pages_fails_authentication`). The release the
  advisory calls patched, `libsqlite3-sys` 0.39, still builds SQLCipher on an
  affected SQLite, so both files say to delete the entry only with one on
  SQLCipher 4.20.0 (SQLite 3.54.1) or later.

## Older releases

3.3.0 and everything before it are in
[CHANGELOG-ARCHIVE.md](https://github.com/djx-y-z/openmls_dart/blob/main/CHANGELOG-ARCHIVE.md).

[Unreleased]: https://github.com/djx-y-z/openmls_dart/compare/v5.1.0...HEAD
[5.1.0]: https://github.com/djx-y-z/openmls_dart/compare/v5.0.0...v5.1.0
[5.0.0]: https://github.com/djx-y-z/openmls_dart/compare/v4.2.0...v5.0.0
[4.2.0]: https://github.com/djx-y-z/openmls_dart/compare/v4.1.0...v4.2.0
[4.1.0]: https://github.com/djx-y-z/openmls_dart/compare/v4.0.0...v4.1.0
[4.0.0]: https://github.com/djx-y-z/openmls_dart/compare/v3.3.0...v4.0.0
