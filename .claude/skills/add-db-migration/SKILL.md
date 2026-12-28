---
name: add-db-migration
description: Add a new database migration to EncryptedDb. Use when changing storage schema, data format, or serialization in the native library.
---

# Add Database Migration

Guide for adding a new migration to `rust/src/encrypted_db.rs`. Migrations run automatically when `EncryptedDb::open()` is called.

## Architecture

The two platforms count on their own. A change that only one of them needs must
not touch the other's number:

| Platform | Number | Kept in | Atomicity |
|----------|--------|---------|-----------|
| Native (SQLCipher) | `LATEST_SCHEMA_VERSION` in `encrypted_db.rs` | `db_meta.schema_version` row | one SQL transaction per migration |
| Web (IndexedDB) | `BOUND` in `web_upgrade.rs`, the latest format | the database's own number, and the encrypted entry `WASM_META_KEY` | one `versionchange` transaction |

⚠ **On the web a new number shuts out every earlier release at once**, a tab that
is still open included: IndexedDB never opens a database with a lower number
than it has. That is what keeps an old tab from writing the old format into the
new database, and it is also why the application cannot be taken back to an
earlier release. On native an earlier release refuses a newer version by itself.

## Native

### 1. Bump `LATEST_SCHEMA_VERSION`

```rust
// rust/src/encrypted_db.rs
pub(crate) const LATEST_SCHEMA_VERSION: u32 = 2; // was 1
```

### 2. Add the migration

```rust
/// vN-1 -> vN: <description of what changes>.
fn migrate_native_v{N-1}_to_v{N}(conn: &rusqlite::Connection) -> Result<(), String> {
    let tx = conn
        .unchecked_transaction()
        .map_err(|e| format!("Migration v{N-1}->v{N}: failed to begin transaction: {e}"))?;

    // DDL changes:
    // tx.execute_batch("ALTER TABLE mls_storage ADD COLUMN new_col BLOB;")?;

    // Data transforms:
    // let mut stmt = tx.prepare("SELECT key, value FROM mls_storage WHERE ...")?;
    // ... transform and update rows ...

    // Write new version (INSIDE the transaction = atomic).
    tx.execute(
        &format!("INSERT OR REPLACE INTO db_meta (key, value) VALUES ('{META_SCHEMA_VERSION}', '{N}')"),
        [],
    )
    .map_err(|e| format!("Migration v{N-1}->v{N}: failed to write version: {e}"))?;
    tx.commit()
        .map_err(|e| format!("Migration v{N-1}->v{N}: commit failed: {e}"))?;
    Ok(())
}
```

### 3. Wire it into the native `run_migrations()`

```rust
if version < N {
    Self::migrate_native_v{N-1}_to_v{N}(&conn)?;
}
```

## Web

`web_upgrade.rs` does the upgrade from format 1 to 2 and is the pattern to follow.
Read its header first. What it gets right, and a new one has to:

1. **Everything happens in the `versionchange` transaction that also changes the
   number.** Never read the entries first and write them back in a transaction of
   their own: a tab closed in between, or another tab's write, leaves a database
   that is neither old nor new.
2. **No `await` in it, `crypto.subtle` included.** The transaction commits as soon
   as its script waits for anything but the database, with whatever has been
   written by then. So the upgrade has a cipher that answers at once (`Cipher`),
   and runs in the callbacks of its requests (`Upgrade::ask`).
3. **Look first, and ask for room** (`rehearse`, `make_sure_of_room`). A failed
   upgrade is not free. Chrome writes everything before it compares it with the
   site's limit, and what it has written goes on counting. A draft of this upgrade
   failed for want of room, left a database of 20 MB as it was, and left the site
   with no room for any other call, where 5.0.0 had enough. So nothing is written
   before every entry has been read and opened and the browser has said that there
   is room. What Firefox and Safari answer says little, but they let go of what a
   failed transaction has written. The room it speaks of is the site's limit. How
   much the disk has left, no browser says, and a write that finds the disk full
   makes Chrome delete what sites have stored, unless the application has asked it to
   keep that (README.md, *Web: ask the browser to keep the database*). So write as
   little as you can.
4. **No write waits behind another request.** Ask for the next write only when
   everything before it has been answered. Firefox and Safari keep the data in
   SQLite, which takes a transaction back by itself when it cannot write, for one
   because there is no room. The browser then still runs what it has queued, and
   saves each write among it on its own. A draft of this upgrade had 16 entries
   under way at a time. In Firefox 140 it left 15 of them in the new format in a
   database with the old number, and no release could read a group in it.
5. **An error aborts the transaction, a panic included.** The browser rolls back
   when an exception leaves a callback of the transaction. A panic in an `async`
   function is no such exception, and what was written up to then stays.
6. **Check before it is too late.** Open every new value again before it is
   written, read it back after, count the entries, and write the version entry last.
7. **A failed upgrade changes nothing and is not an error of `create`.** The engine
   works on in the old format (`EncryptedDb::format`), and the next one tries again.
   So the old format has to stay readable and writable. Reading it accepts a value
   of the new format as well (`EncryptedDb::open_value`, `Upgrade::open`), so that
   a database that is half upgraded all the same is not lost. The new format never
   accepts one of the old: that would undo what the upgrade is for.
8. **Upgrade from every earlier format**, not only from the last one: the number that
   is found tells which it is (`make_or_upgrade`).
9. **Say what the build that is out now will do.** Every call of an earlier release
   fails with a `VersionError`, in a tab that is still open for one. An application
   that answers a failed `create` by deleting the database loses all its groups that
   way, and no code of ours can prevent it: CHANGELOG.md and README.md have to say
   that such a build must be replaced first.

A new object store is made in the same place, `make_or_upgrade`, in the branch of
a new database and in the upgrade.

## Tests

- **Native:** `test/storage_test.dart` holds what `schemaVersion()` returns. Add a
  test that opens a database made in the old format.
- **Web:** `rust/src/web_upgrade/web_tests.rs`. Its helper `web_tests.js` writes and
  reads databases without this crate's code, so the crate's mistakes do not cancel
  out, and it makes any one request of an upgrade throw, fail, abort, lie or
  panic: the database has to be the same afterwards, byte for byte. It also counts
  the writes that waited behind another request (`behind`), and there must be none,
  and the requests an upgrade has made (`upgrades`), where it was not to begin.
  Teach it the new format, and record a database from the last release as
  `made_by_5_0_0.json` was. `make test-web` runs these tests in Chrome, and
  `web-engines.yml` in Firefox and Safari: the browsers differ exactly here.
  Safari's driver opens a private window, where the databases are in memory and
  blobs are refused, so what Safari does with its files has to be tried by hand.
- **The example app:** `schemaVersion()` in
  `example/integration_test/capabilities/groups.dart`.

```bash
make build          # Rust compiles
make test-web       # the web upgrade, in a real browser (pin CHROMEDRIVER)
make codegen        # FRB bindings and their documentation
make analyze        # Clean analysis
make test           # All tests pass
```

## When to bump which number

| Change | Native | Web |
|--------|:------:|:---:|
| New SQL column/table | Yes | No |
| Changed data serialization | Yes | Yes |
| Data restructuring (merge/split) | Yes | Yes |
| New or removed IDB object store | No | Yes |
| Bug fix (no data change) | No | No |
| New Rust API function | No | No |

## Safety rules

1. **Nobody loses data.** Whatever goes wrong, the database stays as it was and in use.
2. **The version is written in the transaction that changes the data**, on both platforms.
3. **Never skip versions** on native: migrations run one after another, `if version < N`.
   A database at v1 upgrading to v3 runs v1->v2, then v2->v3.
4. **Test with new AND existing databases**, the existing ones made by a published release.
5. **Say in the CHANGELOG and in README.md** that there is no way back, if there is none.

## Reference: Wire core-crypto patterns

Wire uses the same approach (refinery for native SQL + custom WASM framework):
- 22 SQL migrations (V1__schema.sql through V22__unhex_id_columns.sql)
- "Meta-migrations" for complex Rust data transforms between SQL steps
- IDB migrations applied one-at-a-time with version stepping
- Builder chaining for IDB structural changes

Our system is simpler (single KV table vs 18+ entity tables) but architecturally equivalent.
