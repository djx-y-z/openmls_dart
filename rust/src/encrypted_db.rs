//! EncryptedDb — platform-specific encrypted key-value storage.
//!
//! Native: SQLCipher via rusqlite (AES-256 transparent encryption).
//! WASM: IndexedDB via `idb` crate + AES-256-GCM per-value encryption
//!       (via `crypto.subtle` — non-extractable CryptoKey), each value for the
//!       entry it is stored under. `web_upgrade.rs` opens the database and
//!       upgrades one of an earlier release.
//!
//! Schema (native):
//! ```sql
//! CREATE TABLE mls_storage (key BLOB PRIMARY KEY, value BLOB NOT NULL, group_id BLOB);
//! CREATE INDEX idx_group_id ON mls_storage(group_id);
//! CREATE TABLE db_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
//! ```

use zeroize::{Zeroize, Zeroizing};

#[cfg(target_arch = "wasm32")]
use {
    crate::web_upgrade::{self, BOUND, Cipher, Connection, NotOpened, UNBOUND, place_of},
    js_sys::Uint8Array,
    std::sync::atomic::Ordering,
    wasm_bindgen::JsValue,
};

/// Current schema version of the native database.
///
/// **When to bump:** Increment this when the storage schema or data format changes:
/// - New SQL table/column/index
/// - Changed serialization format (e.g. OpenMLS upgrades TLS encoding)
/// - Data restructuring (merge/split/rename stored entries)
///
/// The web counts on its own, `web_upgrade::BOUND` being its latest, because a
/// bump shuts earlier releases out of the database: a change that only one of
/// the two needs must not do that to the other.
///
/// **When NOT to bump:** Bug fixes, new Rust API functions, or Dart-side changes
/// that don't affect the on-disk data format.
///
/// **Adding a migration:** Use the `/add-db-migration` Claude skill for a guided walkthrough,
/// or follow the template in `run_migrations()` comments.
#[cfg(not(target_arch = "wasm32"))]
pub(crate) const LATEST_SCHEMA_VERSION: u32 = 1;

/// Key in the native `db_meta` table that stores the schema version.
#[cfg(not(target_arch = "wasm32"))]
const META_SCHEMA_VERSION: &str = "schema_version";

/// Reserved key in the WASM `mls_storage` object store for the format of the
/// database (`web_upgrade`), encrypted like every value: it doubles as the check
/// of the key. Cannot collide with OpenMLS keys (those start with labels like
/// `KeyPackage`, `Tree`, etc.).
#[cfg(target_arch = "wasm32")]
pub(crate) const WASM_META_KEY: &[u8] = b"__openmls_schema_version__";

/// Label of the signature keys that releases up to `openmls_frb` 2.6.1 stored.
/// See `EncryptedDb::delete_stored_signers`.
const SIGNATURE_KEY_LABEL: &[u8] = b"SignatureKeyPair";

/// Labels for globally-scoped keys (not tied to a specific group).
const GLOBAL_LABELS: &[&[u8]] = &[
    b"KeyPackage",
    b"Psk",
    b"EncryptionKeyPair",
    SIGNATURE_KEY_LABEL,
];

/// Check if a storage key belongs to the global scope (not group-specific).
pub fn is_global_key(key: &[u8]) -> bool {
    GLOBAL_LABELS.iter().any(|label| key.starts_with(label))
}

/// Updates to persist after a snapshot operation.
pub struct StorageUpdates {
    pub upserts: Vec<(Vec<u8>, Vec<u8>)>,
    pub deletes: Vec<Vec<u8>>,
}

impl StorageUpdates {
    /// Wipe the plaintext values.
    ///
    /// The values are clones of snapshot entries — MLS secrets. The snapshot
    /// wipes its own two copies when it is dropped; these clones need the same
    /// treatment. Keys stay: they are labels plus serialized group ids, epochs
    /// and leaf indices, not secrets.
    fn zeroize_values(&mut self) {
        for (_key, value) in &mut self.upserts {
            value.zeroize();
        }
    }
}

impl Drop for StorageUpdates {
    /// Wipes our copy of the values once they have been written.
    ///
    /// The copies the database layer makes are not ours to wipe. On native they
    /// live in SQLite's memory, which `cipher_memory_security` (set in `open`)
    /// zeroes on free, except pieces of up to 1200 bytes that SQLite takes from
    /// its lookaside memory: those stay until it uses the place again. On WASM
    /// they pass through `crypto.subtle` buffers owned by the browser.
    fn drop(&mut self) {
        self.zeroize_values();
    }
}

/// Wrapper around `web_sys::CryptoKey` that is `Send + Sync`.
///
/// WASM is single-threaded, so this is safe. FRB requires opaque types to be
/// `Send + Sync` for its generated code.
#[cfg(target_arch = "wasm32")]
struct WasmCryptoKey(web_sys::CryptoKey);

// The two opt-outs from `unsafe_code = "deny"` are attached to the impls
// themselves rather than to the module. A module-level `#![allow]` would have
// covered the whole file — including the native half, which contains no
// `unsafe` and must keep being unable to grow any.
#[cfg(target_arch = "wasm32")]
#[allow(unsafe_code)]
unsafe impl Send for WasmCryptoKey {}
#[cfg(target_arch = "wasm32")]
#[allow(unsafe_code)]
unsafe impl Sync for WasmCryptoKey {}

pub struct EncryptedDb {
    #[cfg(not(target_arch = "wasm32"))]
    conn: std::sync::Mutex<rusqlite::Connection>,
    /// Sidecar single-writer lock — see `acquire_single_writer_lock`. `None` for
    /// databases that have no file to sit beside (`":memory:"`).
    ///
    /// Declared *after* `conn` on purpose: fields drop in declaration order, so
    /// the connection is closed before the lock is released. The reverse order
    /// would leave a window in which another process holds the lock while this
    /// one is still writing.
    #[cfg(all(unix, not(target_arch = "wasm32")))]
    _single_writer_lock: Option<std::fs::File>,
    #[cfg(target_arch = "wasm32")]
    db_name: String,
    #[cfg(target_arch = "wasm32")]
    key: WasmCryptoKey,
    /// The format of the database: `BOUND`, or `UNBOUND` as long as the upgrade
    /// from it has not succeeded.
    #[cfg(target_arch = "wasm32")]
    format: std::sync::atomic::AtomicU32,
}

// ═══════════════════════════════════════════════════════════════
// BOTH PLATFORMS
// ═══════════════════════════════════════════════════════════════

impl EncryptedDb {
    /// Deletes the signature keys that earlier releases stored.
    ///
    /// Up to `openmls_frb` 2.6.1 every call that created or joined a group, or
    /// changed its signer, stored a copy of the signer it was given. No call
    /// read one, and none deleted it.
    ///
    /// Run at every open, and not as a migration. That would raise the schema
    /// version, after which no earlier release could open the database, and it
    /// would run once: an earlier release that opens the database stores keys
    /// again.
    async fn delete_stored_signers(&self) -> Result<(), String> {
        let deletes = self.keys_with_prefix(SIGNATURE_KEY_LABEL).await?;
        if deletes.is_empty() {
            return Ok(());
        }
        self.save_updates(StorageUpdates { upserts: Vec::new(), deletes }, None).await
    }
}

// ═══════════════════════════════════════════════════════════════
// NATIVE IMPLEMENTATION (SQLCipher)
// ═══════════════════════════════════════════════════════════════

#[cfg(not(target_arch = "wasm32"))]
impl EncryptedDb {
    /// Open or create an encrypted database.
    ///
    /// - `db_path`: File path, or `":memory:"` for in-memory DB.
    /// - `encryption_key`: 32-byte AES-256 key for SQLCipher.
    pub async fn open(db_path: String, encryption_key: Vec<u8>) -> Result<Self, String> {
        // Wiped on every way out of here.
        let encryption_key = Zeroizing::new(encryption_key);
        if encryption_key.len() != 32 {
            return Err(format!(
                "encryption_key must be 32 bytes, got {}",
                encryption_key.len()
            ));
        }

        // A `"file:…"` URI names its database through query parameters, so the
        // path it resolves to cannot be recovered without parsing them. Such a
        // database would silently get neither owner-only permissions nor the
        // single-writer lock file — two security properties quietly missing on
        // a database that otherwise looks like it has them. Refuse it instead.
        if db_path.starts_with("file:") {
            return Err("db_path must be a plain file path or \":memory:\", not a \
                        \"file:…\" URI: a URI-named database would get neither \
                        owner-only permissions nor the single-writer lock file."
                .to_string());
        }

        // Create the file owner-only *before* SQLite touches it, so it never
        // exists with the default world-readable mode.
        restrict_permissions(&db_path);

        let db = Self::open_connection(&db_path, &encryption_key)?;
        if db.delete_stored_signers().await.is_ok() {
            return Ok(db);
        }
        // Not a reason to refuse the database: the disk may be full, or a page
        // damaged that no group needs. But SQLCipher refuses everything on a
        // connection that has read a damaged page, so a new one takes over. The
        // next open tries again to delete them.
        drop(db);
        Self::open_connection(&db_path, &encryption_key)
    }

    /// Connects to the database at `db_path`, sets the connection up, takes the
    /// database for this engine alone, and migrates it.
    fn open_connection(db_path: &str, encryption_key: &[u8]) -> Result<Self, String> {
        let conn = connect(db_path).map_err(|e| format!("Failed to open database: {e}"))?;

        // Before the key, because this governs how SQLCipher allocates every
        // buffer that follows: with it on, SQLCipher wipes its own working
        // memory when freeing it and asks the OS to keep it out of swap. That
        // memory holds MLS plaintext while it is being encrypted, which is
        // exactly the residue `StorageUpdates`' own wipe cannot reach.
        conn.execute_batch("PRAGMA cipher_memory_security = ON;")
            .map_err(|e| format!("Failed to enable cipher_memory_security: {e}"))?;

        // The key has to be set before anything reads or writes the file.
        conn.execute_batch(&key_statement(encryption_key)).map_err(|e| {
            // The code alone: rusqlite's error can quote the statement.
            format!("Failed to set the encryption key: {:?}", e.sqlite_error_code())
        })?;

        // First access to the file: proves the key decrypts it — and is where
        // an exclusive lock held by another connection first shows up.
        conn.execute_batch("SELECT count(*) FROM sqlite_master;")
            .map_err(|e| match busy_error(&e) {
                Some(message) => message,
                None => format!("Encryption key verification failed (wrong key?): {e}"),
            })?;

        Self::apply_pragmas(&conn)?;

        // After the pragmas, so an opener that SQLite itself refuses reports
        // that without first waiting on the sidecar.
        #[cfg(unix)]
        let single_writer_lock = acquire_single_writer_lock(db_path)?;

        let db = Self {
            conn: std::sync::Mutex::new(conn),
            #[cfg(unix)]
            _single_writer_lock: single_writer_lock,
        };
        db.run_migrations()?;
        Ok(db)
    }

    /// Durability and single-writer settings, applied to every connection.
    fn apply_pragmas(conn: &rusqlite::Connection) -> Result<(), String> {
        // Confirm the memory-security pragma set in `open()` took effect. It
        // can only be read back once SQLCipher's allocator has run, hence the
        // check here rather than next to the statement that sets it. Failing
        // to lock memory is not covered by this: SQLCipher only logs that and
        // carries on, so a small RLIMIT_MEMLOCK degrades to wiping without
        // swap protection instead of failing to open.
        let memory_security: String = conn
            .query_row("PRAGMA cipher_memory_security;", [], |row| row.get(0))
            .map_err(|e| format!("Failed to read cipher_memory_security: {e}"))?;
        if memory_security != "1" {
            return Err(format!(
                "cipher_memory_security is {memory_security:?}, expected \"1\""
            ));
        }

        // Rollback journal, never WAL. `journal_mode` is persisted *in the
        // database file*, so a file that was ever opened in WAL mode keeps it,
        // and WAL leaves committed data in a side file that a crash or a
        // careless file-level backup can drop. In-memory databases report
        // `memory` and cannot be changed — they have no journal file at all,
        // which is equally safe.
        let journal_mode = read_back(conn, "journal_mode", "DELETE")?;
        if !journal_mode.eq_ignore_ascii_case("delete")
            && !journal_mode.eq_ignore_ascii_case("memory")
        {
            return Err(format!(
                "Failed to leave WAL mode: journal_mode is {journal_mode:?}, expected \"delete\""
            ));
        }

        // Empty the journal with every commit. `DELETE` does not, together with
        // the exclusive locking mode below: SQLite then keeps the file, and ends
        // a transaction by overwriting its first 28 bytes. What follows them are
        // pages as they were before the last writes, with the secrets that an
        // operation has just deleted. They are encrypted like the database, but
        // they would stay until the engine is closed, or after a crash until
        // another one writes.
        conn.execute_batch("PRAGMA journal_size_limit = 0;")
            .map_err(|e| format!("Failed to set journal_size_limit: {e}"))?;
        let journal_size_limit: i64 = conn
            .query_row("PRAGMA journal_size_limit;", [], |row| row.get(0))
            .map_err(|e| format!("Failed to read journal_size_limit: {e}"))?;
        if journal_size_limit != 0 {
            return Err(format!(
                "journal_size_limit is {journal_size_limit}, expected 0"
            ));
        }

        // fsync on every commit, so a crash cannot lose an operation that was
        // reported as done. Deliberately *not* `fullfsync`: on Apple platforms
        // that additionally flushes the drive's own write cache, which measured
        // at 16 ms per operation here versus 318 µs without it — 51× on the
        // path every message send and receive takes. What it would buy is
        // narrow: `synchronous = FULL` already fsyncs, so the residual exposure
        // is data still in a volatile drive cache when power is cut, and losing
        // the last operation is recoverable (the MLS reuse guard makes a lost
        // ratchet step a rejected message, not a repeated keystream).
        let _ = conn.execute_batch("PRAGMA synchronous = FULL;");

        // Single writer, part one. A second connection to the same file —
        // another engine instance, isolate or process — runs its own
        // load → operate → save cycle and would silently overwrite this one's
        // group state. Exclusive locking mode keeps SQLite's locks held between
        // transactions, and the write transaction below takes them immediately
        // so a second opener fails here instead of corrupting state later.
        //
        // This alone does not hold across processes for as long as the engine
        // lives: SQLite's locks are POSIX advisory locks, which any unrelated
        // file access in this process silently drops. Part two —
        // `acquire_single_writer_lock`, called from `open` — is what closes
        // that; see its comment for the mechanism.
        let locking_mode = read_back(conn, "locking_mode", "EXCLUSIVE")?;
        if !locking_mode.eq_ignore_ascii_case("exclusive") {
            return Err(format!(
                "Failed to enter exclusive locking mode: locking_mode is {locking_mode:?}"
            ));
        }
        conn.execute_batch("BEGIN EXCLUSIVE; COMMIT;")
            .map_err(|e| match busy_error(&e) {
                Some(message) => message,
                None => format!("Failed to lock the database for exclusive use: {e}"),
            })?;

        Ok(())
    }

    fn run_migrations(&self) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();

        // Ensure the metadata table exists (needed to read version).
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS db_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);",
        )
        .map_err(|e| format!("Failed to create db_meta table: {e}"))?;

        let version: u32 = conn
            .query_row(
                &format!(
                    "SELECT COALESCE((SELECT CAST(value AS INTEGER) FROM db_meta WHERE key = '{META_SCHEMA_VERSION}'), 0)"
                ),
                [],
                |row| row.get(0),
            )
            .map_err(|e| format!("Failed to read schema version: {e}"))?;

        // Downgrade detection.
        if version > LATEST_SCHEMA_VERSION {
            return Err(format!(
                "Database schema version {version} is newer than supported {LATEST_SCHEMA_VERSION}. Update the app."
            ));
        }

        // Already at latest — nothing to do.
        if version >= LATEST_SCHEMA_VERSION {
            return Ok(());
        }

        if version < 1 {
            Self::migrate_native_v0_to_v1(&conn)?;
        }

        // Future migrations:
        // if version < 2 { Self::migrate_native_v1_to_v2(&conn)?; }

        Ok(())
    }

    /// v0 → v1: Create the `mls_storage` table and `group_id` index.
    fn migrate_native_v0_to_v1(conn: &rusqlite::Connection) -> Result<(), String> {
        let tx = conn
            .unchecked_transaction()
            .map_err(|e| format!("Migration v0→v1: failed to begin transaction: {e}"))?;
        tx.execute_batch(
            "CREATE TABLE IF NOT EXISTS mls_storage (
                key BLOB PRIMARY KEY,
                value BLOB NOT NULL,
                group_id BLOB
            );
            CREATE INDEX IF NOT EXISTS idx_group_id ON mls_storage(group_id);",
        )
        .map_err(|e| format!("Migration v0→v1 failed: {e}"))?;
        tx.execute(
            &format!("INSERT OR REPLACE INTO db_meta (key, value) VALUES ('{META_SCHEMA_VERSION}', '1')"),
            [],
        )
        .map_err(|e| format!("Migration v0→v1: failed to write version: {e}"))?;
        tx.commit()
            .map_err(|e| format!("Migration v0→v1: commit failed: {e}"))?;
        Ok(())
    }

    /// Load all entries with `group_id IS NULL` (global entries).
    pub async fn load_global(&self) -> Result<Vec<(Vec<u8>, Vec<u8>)>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT key, value FROM mls_storage WHERE group_id IS NULL")
            .map_err(|e| format!("Failed to prepare load_global: {e}"))?;
        let rows = stmt
            .query_map([], |row| {
                Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
            })
            .map_err(|e| format!("Failed to query load_global: {e}"))?;
        let mut result = Vec::new();
        for row in rows {
            result.push(row.map_err(|e| format!("Row error: {e}"))?);
        }
        Ok(result)
    }

    /// Load all entries for a group (group-specific + global).
    pub async fn load_for_group(&self, group_id: &[u8]) -> Result<Vec<(Vec<u8>, Vec<u8>)>, String> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT key, value FROM mls_storage WHERE group_id = ?1 OR group_id IS NULL",
            )
            .map_err(|e| format!("Failed to prepare load_for_group: {e}"))?;
        let rows = stmt
            .query_map(rusqlite::params![group_id], |row| {
                Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
            })
            .map_err(|e| format!("Failed to query load_for_group: {e}"))?;
        let mut result = Vec::new();
        for row in rows {
            result.push(row.map_err(|e| format!("Row error: {e}"))?);
        }
        Ok(result)
    }

    /// The key of every entry whose key starts with `prefix`, in key order.
    /// Values are not read.
    pub async fn keys_with_prefix(&self, prefix: &[u8]) -> Result<Vec<Vec<u8>>, String> {
        let conn = self.conn.lock().unwrap();
        // Keys are BLOBs, which SQLite orders bytewise: every key that starts
        // with `prefix` sorts at or after it, and the run ends at the first
        // key that does not. The primary-key index answers this without
        // touching a value.
        let mut stmt = conn
            .prepare("SELECT key FROM mls_storage WHERE key >= ?1 ORDER BY key")
            .map_err(|e| format!("Failed to prepare keys_with_prefix: {e}"))?;
        let mut rows = stmt
            .query(rusqlite::params![prefix])
            .map_err(|e| format!("Failed to query keys_with_prefix: {e}"))?;
        let mut keys = Vec::new();
        while let Some(row) = rows.next().map_err(|e| format!("Row error: {e}"))? {
            let key: Vec<u8> = row.get(0).map_err(|e| format!("Row error: {e}"))?;
            if !key.starts_with(prefix) {
                break;
            }
            keys.push(key);
        }
        Ok(keys)
    }

    /// Every row's key with the group it is stored under — for tests that
    /// hold the Web build's key-based grouping against this column.
    #[cfg(test)]
    pub(crate) fn rows_with_group_column(&self) -> Vec<(Vec<u8>, Option<Vec<u8>>)> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT key, group_id FROM mls_storage")
            .expect("rows query prepares");
        let rows = stmt
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .expect("rows query runs");
        rows.map(|row| row.expect("row reads")).collect()
    }

    /// Save updates (upserts + deletes) in a transaction.
    pub async fn save_updates(
        &self,
        updates: StorageUpdates,
        group_id: Option<&[u8]>,
    ) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        let tx = conn
            .unchecked_transaction()
            .map_err(|e| format!("Failed to begin transaction: {e}"))?;
        Self::apply_updates(&tx, &updates, group_id)?;
        tx.commit()
            .map_err(|e| format!("Failed to commit transaction: {e}"))?;
        Ok(())
    }

    /// Save updates *and* drop every remaining row of `group_id`, in one
    /// transaction — a crash cannot leave a deleted group half-purged.
    pub async fn save_updates_and_purge_group(
        &self,
        updates: StorageUpdates,
        group_id: &[u8],
    ) -> Result<(), String> {
        let conn = self.conn.lock().unwrap();
        let tx = conn
            .unchecked_transaction()
            .map_err(|e| format!("Failed to begin transaction: {e}"))?;
        Self::apply_updates(&tx, &updates, Some(group_id))?;
        tx.execute(
            "DELETE FROM mls_storage WHERE group_id = ?1",
            rusqlite::params![group_id],
        )
        .map_err(|e| format!("Failed to purge group: {e}"))?;
        tx.commit()
            .map_err(|e| format!("Failed to commit transaction: {e}"))?;
        Ok(())
    }

    fn apply_updates(
        tx: &rusqlite::Transaction<'_>,
        updates: &StorageUpdates,
        group_id: Option<&[u8]>,
    ) -> Result<(), String> {
        for (key, value) in &updates.upserts {
            let gid: Option<&[u8]> = if is_global_key(key) {
                None
            } else {
                group_id
            };
            tx.execute(
                "INSERT OR REPLACE INTO mls_storage (key, value, group_id) VALUES (?1, ?2, ?3)",
                rusqlite::params![key, value, gid],
            )
            .map_err(|e| format!("Failed to upsert: {e}"))?;
        }

        for key in &updates.deletes {
            tx.execute(
                "DELETE FROM mls_storage WHERE key = ?1",
                rusqlite::params![key],
            )
            .map_err(|e| format!("Failed to delete: {e}"))?;
        }

        Ok(())
    }

    /// Close the database connection explicitly.
    pub async fn close(self) -> Result<(), String> {
        // Dropping self closes the connection.
        Ok(())
    }
}

/// Open a connection, once SQLite and SQLCipher are both ready for one.
///
/// SQLCipher sets itself up after SQLite has already declared itself
/// initialized. Of two databases opened at once, first thing in the process,
/// one can therefore reach its key too early and fail to open. In a C program
/// that opened eight at once on SQLCipher 4.21.0, 26 of 4,000 starts failed,
/// and none of 4,000 with the same wait as here. SQLCipher closes the gap
/// itself where it is built with `SQLITE_EXTRA_INIT_MUTEXED`, which
/// `libsqlite3-sys` 0.41 does not set.
#[cfg(not(target_arch = "wasm32"))]
fn connect(path: &str) -> rusqlite::Result<rusqlite::Connection> {
    static READY: std::sync::Once = std::sync::Once::new();
    // Whatever fails here fails again for `path`, and is reported there.
    READY.call_once(|| drop(rusqlite::Connection::open_in_memory()));
    rusqlite::Connection::open(path)
}

/// Build the statement that gives SQLCipher a raw 32-byte key.
///
/// SQLCipher treats a passphrase of exactly `x'<64 hex digits>'` as the raw
/// key and uses those bytes directly; anything else is a passphrase run
/// through 256k PBKDF2-HMAC-SHA512 iterations.
///
/// The result is a plaintext copy of the key, hence `Zeroizing`, and it is the
/// whole statement because rusqlite's `pragma_update` would write one into a
/// `String` of its own, which nothing wipes. SQLite makes its own copies too,
/// and `cipher_memory_security` (set before the key in `open`) wipes them when
/// they are freed, those in lookaside memory aside.
#[cfg(not(target_arch = "wasm32"))]
fn key_statement(key: &[u8]) -> Zeroizing<String> {
    const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";
    const START: &str = "PRAGMA key = \"x'";
    const END: &str = "'\";";
    // Room for all of it, because a `String` that grows moves, and leaves what
    // it held behind.
    let mut sql =
        Zeroizing::new(String::with_capacity(START.len() + key.len() * 2 + END.len()));
    sql.push_str(START);
    for byte in key {
        sql.push(HEX_DIGITS[(byte >> 4) as usize] as char);
        sql.push(HEX_DIGITS[(byte & 0x0f) as usize] as char);
    }
    sql.push_str(END);
    sql
}

/// Apply a pragma and read the value the connection actually ended up with.
#[cfg(not(target_arch = "wasm32"))]
fn read_back(conn: &rusqlite::Connection, name: &str, value: &str) -> Result<String, String> {
    // `name` and `value` are crate-internal literals — never caller input.
    conn.execute_batch(&format!("PRAGMA {name} = {value};"))
        .map_err(|e| match busy_error(&e) {
            Some(message) => message,
            None => format!("Failed to set {name}: {e}"),
        })?;
    conn.query_row(&format!("PRAGMA {name};"), [], |row| row.get(0))
        .map_err(|e| format!("Failed to read {name}: {e}"))
}

/// Recognize "another connection holds the database" and explain it.
#[cfg(not(target_arch = "wasm32"))]
fn busy_error(error: &rusqlite::Error) -> Option<String> {
    let code = match error {
        rusqlite::Error::SqliteFailure(err, _) => err.code,
        _ => return None,
    };
    matches!(
        code,
        rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
    )
    .then(in_use_error)
}

/// The one message for "another engine already has this database".
///
/// Both single-writer mechanisms report it, so which of them refused an open is
/// not something a caller has to distinguish. Tests match on `already open`.
#[cfg(not(target_arch = "wasm32"))]
fn in_use_error() -> String {
    "Database is already open by another connection or process. openmls \
     keeps an exclusive lock so that only one MlsEngine can use a database \
     file at a time — close the other engine first."
        .to_string()
}

/// Restrict a database file to its owner (`0600`).
///
/// Creating it here rather than letting SQLite do it avoids the window in
/// which the file exists with the process umask's default mode (typically
/// world-readable `0644` on desktops). SQLite gives the journal file the same
/// mode as the database, so it is covered too. Best effort: a failure here is
/// not fatal — SQLite reports a real problem with the path in a better way,
/// and the mode is moot inside a mobile app sandbox.
#[cfg(all(unix, not(target_arch = "wasm32")))]
fn restrict_permissions(db_path: &str) {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

    if !is_plain_file_path(db_path) {
        return;
    }

    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(db_path)
    {
        Ok(_) => {}
        // Already there — tighten a database written before this change.
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            let _ = std::fs::set_permissions(db_path, std::fs::Permissions::from_mode(0o600));
        }
        Err(_) => {}
    }
}

/// No-op: file modes are a Unix concept.
#[cfg(all(not(unix), not(target_arch = "wasm32")))]
fn restrict_permissions(_db_path: &str) {}

/// Whether `db_path` names an ordinary file this code may touch directly.
///
/// `":memory:"` has no file at all, and an empty path asks SQLite for a private
/// temporary database it deletes on close — neither has a file to set a mode on
/// or to place a lock beside, and both are private to their connection, so
/// neither needs one. `"file:…"` is rejected by `open` before it gets here; the
/// arm is kept so these helpers stay correct on their own.
#[cfg(all(unix, not(target_arch = "wasm32")))]
fn is_plain_file_path(db_path: &str) -> bool {
    !(db_path == ":memory:" || db_path.is_empty() || db_path.starts_with("file:"))
}

/// Hold `<db_path>.lock` for as long as this engine owns the database.
///
/// `locking_mode = EXCLUSIVE` plus the opening write transaction is not enough
/// on its own. SQLite's locks are POSIX advisory (`fcntl`) locks, and POSIX
/// releases *every* lock a process holds on an inode as soon as that process
/// closes *any* descriptor for it. SQLite works around this for the descriptors
/// it opened itself (`setPendingFd`), but it cannot know about anyone else's: a
/// single ordinary read of the database file from elsewhere in the same process
/// — a backup copy, an integrity check, a crash reporter collecting the file —
/// drops the exclusive lock while this engine is still live and still writing.
/// Nothing reports it, and another *process* can then open the same database
/// and overwrite this one's group state.
///
/// Measured on macOS against this code: with an engine open, a separate process
/// is refused; after one in-process `std::fs::read` of the database file, that
/// same process takes `BEGIN EXCLUSIVE` on it. A second engine in *this* process
/// stays refused either way, because SQLite tracks its own open inodes before it
/// reaches `fcntl` — which is why no black-box "a second engine is refused" test
/// can see the difference.
///
/// A lock on a separate file cannot be dropped that way: `File::try_lock` is
/// `flock`-based, which ties the lock to this one open file description rather
/// than to the process, and nothing else ever opens this file. The file is
/// deliberately never unlinked — removing it would let the next opener create a
/// fresh inode and lock that instead, which locks nothing at all.
#[cfg(all(unix, not(target_arch = "wasm32")))]
fn acquire_single_writer_lock(db_path: &str) -> Result<Option<std::fs::File>, String> {
    use std::os::unix::fs::OpenOptionsExt;

    // No file to sit beside, and none needed: `":memory:"` and the empty path
    // are private to their own connection, so two of them are two unrelated
    // databases that must not contend for one lock. (`open` has already
    // rejected the one case that would have silently skipped the lock while
    // being shareable — a `"file:…"` URI.)
    if !is_plain_file_path(db_path) {
        return Ok(None);
    }

    let lock_path = format!("{db_path}.lock");
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false) // The inode has to outlive every opener.
        .mode(0o600)
        .open(&lock_path)
        .map_err(|e| format!("Failed to open the lock file {lock_path}: {e}"))?;

    // Wait as long as SQLite would (rusqlite sets a 5-second busy timeout on
    // every connection). That matters on the path this lock exists for: with
    // SQLite's locks already released, this one is the only thing still holding
    // the database, so it owes the caller the same documented wait — and the
    // same refusal — that SQLite would have given.
    //
    // It also covers a much narrower race. Fields drop in declaration order, so
    // a closing engine releases its SQLite locks just before this lock, and an
    // opener that cleared `apply_pragmas` in that window would otherwise fail
    // where it used to succeed. `EncryptedDb::close` takes `self` by value, so
    // the gap is a few instructions wide; this is belt and braces.
    const DEADLINE: std::time::Duration = std::time::Duration::from_secs(5);
    const RETRY_DELAY: std::time::Duration = std::time::Duration::from_millis(25);

    // Measured against the clock, not by adding up the nominal delays: `sleep`
    // overshoots, so counting 200 × 25 ms as five seconds waits longer than the
    // five seconds this promises.
    let started = std::time::Instant::now();
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(Some(file)),
            Err(std::fs::TryLockError::WouldBlock) if started.elapsed() < DEADLINE => {
                std::thread::sleep(RETRY_DELAY);
            }
            Err(std::fs::TryLockError::WouldBlock) => return Err(in_use_error()),
            Err(std::fs::TryLockError::Error(e)) => {
                return Err(format!("Failed to lock {lock_path}: {e}"));
            }
        }
    }
}

// ═══════════════════════════════════════════════════════════════
// WASM IMPLEMENTATION (IndexedDB + Web Crypto AES-256-GCM)
// ═══════════════════════════════════════════════════════════════

#[cfg(target_arch = "wasm32")]
impl EncryptedDb {
    /// Name of the cross-tab Web Lock that guards this database.
    ///
    /// Derived from the IndexedDB database name, which is what two tabs of the
    /// same origin actually share — including the random name `":memory:"`
    /// generates, so two ephemeral engines do not queue behind each other. The
    /// prefix keeps the name out of the way of any lock the host application
    /// takes for its own reasons.
    pub(crate) fn lock_name(&self) -> String {
        format!("openmls_frb:{}", self.db_name)
    }

    /// Open or create an encrypted database.
    ///
    /// - `db_path`: Used as the IndexedDB database name. If `":memory:"`, a unique
    ///   random name is generated to match SQLite's per-connection ephemeral behavior.
    /// - `encryption_key`: 32-byte AES-256-GCM key. Imported as a non-extractable
    ///   `CryptoKey` via `crypto.subtle`, then zeroized from WASM memory.
    pub async fn open(db_path: String, encryption_key: Vec<u8>) -> Result<Self, String> {
        // Wiped on every way out of here.
        let encryption_key = Zeroizing::new(encryption_key);
        if encryption_key.len() != 32 {
            return Err(format!(
                "encryption_key must be 32 bytes, got {}",
                encryption_key.len()
            ));
        }

        // Import raw bytes as a non-extractable CryptoKey, then zeroize raw bytes.
        // The upgrade of an old database needs a cipher of its own, and that one
        // is wiped once the database is open.
        let imported = wasm_import_key(&encryption_key).await;
        let cipher = Cipher::new(&encryption_key);
        drop(encryption_key);
        let (crypto_key, cipher) = (imported?, cipher?);

        let (test, place) = (b"key_validation_test", b"place");
        let by_browser = wasm_encrypt(&crypto_key, test, place).await?;
        if wasm_decrypt(&crypto_key, &by_browser, place).await? != test {
            return Err("Key validation failed".into());
        }
        // An upgraded database is written by the one and read by the other, so
        // each must open what the other seals. If not, there is no upgrade, and
        // the database is as good as it was.
        let by_cipher = cipher.seal(test, place)?;
        let agree = cipher.open(&by_browser, place).is_some_and(|opened| *opened == test)
            && wasm_decrypt(&crypto_key, &by_cipher, place).await.is_ok_and(|opened| opened == test);
        let cipher =
            if agree { Ok(cipher) } else { Err("crypto.subtle and the upgrade's cipher disagree") };

        // On WASM, `:memory:` has no special meaning in IndexedDB (it's just a name).
        // Generate a unique random name so each engine gets its own isolated database,
        // matching SQLite's behavior where each `:memory:` connection is independent.
        let actual_name = if db_path == ":memory:" {
            let r1 = (js_sys::Math::random() * 4_294_967_296.0) as u64;
            let r2 = (js_sys::Math::random() * 4_294_967_296.0) as u64;
            format!("openmls_memory_{r1:08x}{r2:08x}")
        } else {
            db_path
        };

        let db = Self {
            db_name: actual_name,
            key: WasmCryptoKey(crypto_key),
            format: BOUND.into(),
        };
        db.run_migrations(cipher).await?;
        // Not a reason to refuse the database, as on the native side. No lock
        // is needed: a tab that runs this release never touches these rows, and
        // one that runs an earlier release writes them without reading them.
        let _ = db.delete_stored_signers().await;
        Ok(db)
    }

    /// Opens the database, upgrades one of an earlier release, and checks the key.
    ///
    /// An upgrade that does not succeed changes nothing, and is no reason to
    /// refuse the database: the application could work with it yesterday, and
    /// one that is told it cannot be opened may well delete it. So the engine
    /// then works in the old format, as the release that made the database did,
    /// and the next one tries again.
    async fn run_migrations(&self, cipher: Result<Cipher, &'static str>) -> Result<(), String> {
        // Under the same cross-tab lock the operations take, so that no tab is
        // in the middle of one: its write-back would be refused.
        let limit = crate::web_lock::WEB_MIGRATION_TIMEOUT_MS;
        let _lock = crate::web_lock::acquire(&self.lock_name(), limit).await?;

        let (name, key) = (&self.db_name, &self.key.0);
        let refused = match web_upgrade::open_or_upgrade(name, key, cipher, limit).await {
            Ok(_) => None,
            Err(NotOpened::Failed(error)) => {
                match web_upgrade::open_as_it_is(name, key, Some(limit)).await {
                    Ok((_, UNBOUND)) => {
                        self.format.store(UNBOUND, Ordering::Relaxed);
                        Some(error)
                    }
                    // It is upgraded all the same: the browser had saved it before
                    // it failed, or another tab has done it.
                    Ok(_) => None,
                    Err(NotOpened::Failed(_) | NotOpened::Missing) => return Err(error),
                    Err(error) => return Err(error.into()),
                }
            }
            // After `Held`, any other request would wait behind this one.
            Err(error) => return Err(error.into()),
        };

        // The version entry vouches for the key: it opens with no other. Where
        // there is none, the other entries have to, or a wrong key would now
        // write one and shut the right key out.
        let mut version = idb_get_version(&self.connect().await?).await?;
        let mut empty = false;
        if version.is_none() {
            // Without Web Locks another tab may have written it since.
            let others;
            (version, others) = self.idb_get_all().await?;
            empty = version.is_none() && others.is_empty();
            for (entry, stored) in others {
                self.open_value(&entry, &stored).await?;
            }
        }
        if let Some(version) = &version {
            self.check_version(version).await?;
        }
        match refused {
            None if version.is_none() => self.idb_write_schema_version().await,
            None => Ok(()),
            Some(error) if empty => Err(error),
            Some(error) => {
                web_sys::console::warn_1(
                    &format!(
                        "openmls: this database stays in the format of openmls 5.0.0 for now. \
                         Nothing in it has changed, and the next engine tries to upgrade it \
                         again. This time: {error}"
                    )
                    .into(),
                );
                Ok(())
            }
        }
    }

    /// The format of the database, see `web_upgrade`.
    pub(crate) fn format(&self) -> u32 {
        self.format.load(Ordering::Relaxed)
    }

    /// Encrypts the value of `entry` as the format of the database has it.
    async fn seal(&self, entry: &[u8], value: &[u8]) -> Result<Vec<u8>, String> {
        let bound = self.format() == BOUND;
        let place = if bound { place_of(&self.db_name, entry) } else { Vec::new() };
        wasm_encrypt(&self.key.0, value, &place).await
    }

    /// Decrypts what is stored under `entry`. In the old format that may be a
    /// value for its place as well, see `web_upgrade`.
    async fn open_value(&self, entry: &[u8], stored: &[u8]) -> Result<Vec<u8>, String> {
        let place = place_of(&self.db_name, entry);
        if self.format() == BOUND {
            return wasm_decrypt(&self.key.0, stored, &place).await;
        }
        match wasm_decrypt(&self.key.0, stored, &[]).await {
            Err(error) => wasm_decrypt(&self.key.0, stored, &place).await.map_err(|_| error),
            opened => opened,
        }
    }

    /// Opens the database for a call that has read nothing from it yet. If the
    /// upgrade had to wait, and another tab has done it since, this engine goes
    /// on in the new format.
    ///
    /// If somebody has deleted the database, the call fails. Only a new engine
    /// makes another: one that a running engine made would have entries in it by
    /// the time the next account's engine comes for the name, and shut it out.
    async fn connect(&self) -> Result<Connection, String> {
        let name = &self.db_name;
        match web_upgrade::open_existing(name, self.format()).await {
            Err(NotOpened::Newer(_)) if self.format() == UNBOUND => {
                // Unless that upgrade is just being taken back.
                let opened = web_upgrade::open_as_it_is(name, &self.key.0, None).await;
                let (opened, format) = opened?;
                self.format.store(format, Ordering::Relaxed);
                Ok(opened)
            }
            opened => Ok(opened?),
        }
    }

    /// Opens the database for a call that saves what it made of an earlier read.
    /// If the format is another one by now, somebody was there in between, and the
    /// call has to start over.
    async fn connect_to_save(&self) -> Result<Connection, String> {
        let opened = web_upgrade::open_existing(&self.db_name, self.format()).await;
        opened.map_err(|error| match error {
            NotOpened::Newer(_) if self.format() == UNBOUND => {
                "Another tab has upgraded the database during this call, so nothing was saved. \
                 Call again"
                    .to_string()
            }
            error => error.into(),
        })
    }

    /// Refuses a database of another key, by its version entry. If somebody has deleted
    /// the one this engine was created for and made another since, for the next account
    /// for one, this engine has to keep out of it: a value saved in there with this key
    /// would shut its owner out.
    ///
    /// Every upgraded database has a version entry by the time `create` returns. One
    /// without it is just being made, and nobody can tell for whom.
    async fn check_owner(&self, version: Option<Vec<u8>>) -> Result<(), String> {
        match version {
            Some(version) => self.check_version(&version).await,
            None if self.format() == BOUND => Err(web_upgrade::DELETED.to_string()),
            None => Ok(()),
        }
    }

    /// Opens the version entry, which no other key does.
    async fn check_version(&self, stored: &[u8]) -> Result<(), String> {
        let plain = self.open_value(WASM_META_KEY, stored).await?;
        let version = <[u8; 4]>::try_from(&plain[..]).map(u32::from_be_bytes).map_err(|_| {
            format!("Corrupt schema version: expected 4 bytes, got {}", plain.len())
        })?;
        if !(self.format()..=BOUND).contains(&version) {
            return Err(format!("Corrupt schema version: {version}"));
        }
        Ok(())
    }

    /// Write the schema version to the reserved WASM_META_KEY in mls_storage.
    async fn idb_write_schema_version(&self) -> Result<(), String> {
        let version = StorageUpdates {
            upserts: vec![(WASM_META_KEY.to_vec(), self.format().to_be_bytes().to_vec())],
            deletes: Vec::new(),
        };
        self.write_all(version, Vec::new())
            .await
            .map_err(|e| format!("Failed to save the schema version: {e}"))
    }

    /// Load all global entries (key starts with a global label prefix).
    pub async fn load_global(&self) -> Result<Vec<(Vec<u8>, Vec<u8>)>, String> {
        let (version, all) = self.idb_get_all().await?;
        self.check_owner(version).await?;
        let mut result = Vec::new();
        for (k, enc_v) in all {
            if is_global_key(&k) {
                let v = self.open_value(&k, &enc_v).await?;
                result.push((k, v));
            }
        }
        Ok(result)
    }

    /// Load all entries for a group (group-specific + global).
    ///
    /// On WASM we store `group_id` as a metadata prefix in the IDB key, but for simplicity
    /// we load all entries and filter. The mls_storage key format already embeds the group_id
    /// for group-scoped entries, and global entries have global label prefixes.
    ///
    /// Since OpenMLS storage keys are opaque, we must load everything and filter by prefix.
    /// For WASM with typical MLS group sizes this is efficient enough.
    pub async fn load_for_group(&self, _group_id: &[u8]) -> Result<Vec<(Vec<u8>, Vec<u8>)>, String> {
        let (version, all) = self.idb_get_all().await?;
        self.check_owner(version).await?;
        let mut result = Vec::new();
        for (k, enc_v) in all {
            // On WASM we load everything — the SnapshotStorageProvider only
            // accesses keys relevant to its operations.
            let v = self.open_value(&k, &enc_v).await?;
            result.push((k, v));
        }
        Ok(result)
    }

    /// The key of every entry whose key starts with `prefix`. Their values are not
    /// read: IDB keys are stored in the clear.
    pub async fn keys_with_prefix(&self, prefix: &[u8]) -> Result<Vec<Vec<u8>>, String> {
        let connection = self.connect().await?;
        let mut keys = idb_get_all_keys(&connection).await?;
        self.check_owner(idb_get_version(&connection).await?).await?;
        keys.retain(|key| key.starts_with(prefix));
        Ok(keys)
    }

    /// Save updates (upserts + deletes).
    pub async fn save_updates(
        &self,
        updates: StorageUpdates,
        _group_id: Option<&[u8]>,
    ) -> Result<(), String> {
        self.write_all(updates, Vec::new()).await
    }

    /// Save updates *and* drop every remaining row of the group, in one
    /// transaction — a crash cannot leave a deleted group half-purged.
    ///
    /// IDB keys carry no group column to filter on, so the group's rows are
    /// found by key: `key_belongs_to_group` recognises the group ID inside
    /// every key this crate writes for a group. Every other group's rows,
    /// and the global ones, stay.
    pub async fn save_updates_and_purge_group(
        &self,
        updates: StorageUpdates,
        group_id: &[u8],
    ) -> Result<(), String> {
        // Collected before the write transaction opens: an IDB transaction
        // auto-commits as soon as the event loop goes idle, so no await may
        // happen inside it.
        let purge: Vec<Vec<u8>> = idb_get_all_keys(&self.connect_to_save().await?)
            .await?
            .into_iter()
            .filter(|key| {
                !is_global_key(key)
                    && crate::snapshot_storage::key_belongs_to_group(key, group_id)
            })
            .collect();
        self.write_all(updates, purge).await
    }

    async fn write_all(
        &self,
        updates: StorageUpdates,
        purge: Vec<Vec<u8>>,
    ) -> Result<(), String> {
        // Everything is encrypted and in the browser's memory before the
        // transaction opens. IDB transactions auto-commit when the event loop is
        // idle, so there must be no await in them but for their own requests
        // (like `crypto.subtle`), and a failure half way would leave a half.
        let mut puts: Vec<(JsValue, Uint8Array)> = Vec::with_capacity(updates.upserts.len());
        for (key, value) in &updates.upserts {
            let sealed = self.seal(key, value).await?;
            puts.push((Uint8Array::from(&key[..]).into(), Uint8Array::from(&sealed[..])));
        }
        let deletes: Vec<JsValue> = updates
            .deletes
            .iter()
            .chain(&purge)
            .map(|key| Uint8Array::from(&key[..]).into())
            .collect();

        let connection = self.connect_to_save().await?;
        let txn = connection.write()?;
        let written: Result<(), String> = async {
            let store = txn
                .object_store("mls_storage")
                .map_err(|e| format!("object_store failed: {e}"))?;
            for (key, value) in &puts {
                store
                    .put(value, Some(key))
                    .map_err(|e| format!("put failed: {e}"))?
                    .await
                    .map_err(|e| format!("put.await failed: {e}"))?;
            }
            for key in deletes {
                store
                    .delete(key)
                    .map_err(|e| format!("delete failed: {e}"))?
                    .await
                    .map_err(|e| format!("delete.await failed: {e}"))?;
            }
            Ok(())
        }
        .await;
        if written.is_err() {
            // Or the browser would save what came before the failure.
            let _ = txn.abort();
            return written;
        }
        Self::idb_commit(txn).await
    }

    /// Close the database. On WASM, this is a no-op (IDB connections are per-operation).
    pub async fn close(self) -> Result<(), String> {
        Ok(())
    }

    // -- IDB helpers --

    /// Commit a write transaction, and fail unless the browser saved it.
    ///
    /// Awaiting the commit is not enough. That the disk or the origin's quota
    /// is full can show only now, after every `put` has succeeded: the browser
    /// then rolls the transaction back and fires `abort` and no `error`, which
    /// `idb` returns as `Ok(TransactionResult::Aborted)`. A caller that is not
    /// told goes on as if its state were stored, and hands out a message or a
    /// commit made from it.
    async fn idb_commit(txn: idb::Transaction) -> Result<(), String> {
        // `commit` takes the transaction, and only the transaction knows why it
        // was rolled back.
        let handle = wasm_bindgen::JsValue::from(txn);
        let result = idb::Transaction::try_from(handle.clone())
            .map_err(|e| format!("transaction handle failed: {e}"))?
            .commit()
            .map_err(|e| format!("commit failed: {e}"))?
            .await
            .map_err(|e| format!("commit.await failed: {e}"))?;
        if result.is_committed() {
            return Ok(());
        }
        let reason = idb::Transaction::try_from(handle)
            .ok()
            .and_then(|txn| txn.error())
            .map_or_else(|| "it gave no reason".to_string(), |e| format!("{e:?}"));
        Err(format!("the browser rolled the write back and saved none of it: {reason}"))
    }

    /// The version entry, if there is one, and all others, as they are stored.
    async fn idb_get_all(&self) -> Result<(Option<Vec<u8>>, Vec<(Vec<u8>, Vec<u8>)>), String> {
        let connection = self.connect().await?;
        let store = connection.read()?;
        let names = store
            .get_all_keys(None, None)
            .map_err(|e| format!("get_all_keys failed: {e}"))?
            .await
            .map_err(|e| format!("get_all_keys.await failed: {e}"))?;

        let mut result = Vec::with_capacity(names.len());
        let mut version = None;
        for name in names {
            let key = Uint8Array::new(&name).to_vec();
            let Some(stored) = idb_get(&store, name).await? else { continue };
            // The reserved metadata key is not MLS data.
            if key == WASM_META_KEY { version = Some(stored) } else { result.push((key, stored)) }
        }
        Ok((version, result))
    }
}

/// The version entry, as it is stored. A new database has none, nor has one of a
/// release before 1.2.0.
#[cfg(target_arch = "wasm32")]
async fn idb_get_version(connection: &Connection) -> Result<Option<Vec<u8>>, String> {
    idb_get(&connection.read()?, Uint8Array::from(WASM_META_KEY).into()).await
}

/// The names of all entries but the reserved one.
#[cfg(target_arch = "wasm32")]
async fn idb_get_all_keys(connection: &Connection) -> Result<Vec<Vec<u8>>, String> {
    let names = connection
        .read()?
        .get_all_keys(None, None)
        .map_err(|e| format!("get_all_keys failed: {e}"))?
        .await
        .map_err(|e| format!("get_all_keys.await failed: {e}"))?;
    Ok(names
        .iter()
        .map(|name| Uint8Array::new(name).to_vec())
        .filter(|key| key.as_slice() != WASM_META_KEY)
        .collect())
}

#[cfg(target_arch = "wasm32")]
pub(crate) async fn idb_get(
    store: &idb::ObjectStore,
    name: JsValue,
) -> Result<Option<Vec<u8>>, String> {
    let stored = store
        .get(name)
        .map_err(|e| format!("get failed: {e}"))?
        .await
        .map_err(|e| format!("get.await failed: {e}"))?;
    Ok(stored.map(|stored| Uint8Array::new(&stored).to_vec()))
}

// -- WASM encryption helpers (Web Crypto API) --

/// Overwrite a buffer of the browser's that holds a secret in the clear. Left to
/// the garbage collector, it stays readable for as long as that pleases.
///
/// What was handed to `crypto.subtle` can be wiped as soon as the call returns:
/// each of its methods copies its input first, before the promise is there
/// (<https://www.w3.org/TR/WebCryptoAPI/#SubtleCrypto-method-encrypt>, step 2).
#[cfg(target_arch = "wasm32")]
fn wipe(buffer: &js_sys::Uint8Array) {
    buffer.fill(0, 0, buffer.length());
}

/// Import raw key bytes as a non-extractable AES-GCM CryptoKey.
#[cfg(target_arch = "wasm32")]
pub(crate) async fn wasm_import_key(raw: &[u8]) -> Result<web_sys::CryptoKey, String> {
    use js_sys::{Array, Object, Reflect};
    use wasm_bindgen::JsCast;
    use wasm_bindgen_futures::JsFuture;

    // On any other page `subtle` is not there, whatever its type says.
    let subtle = web_sys::window()
        .and_then(|window| window.crypto().ok())
        .map(|crypto| crypto.subtle())
        .filter(|subtle| !subtle.is_undefined())
        .ok_or("crypto.subtle requires a secure context (HTTPS or localhost)")?;

    // Algorithm: { name: "AES-GCM" }
    let algorithm = Object::new();
    Reflect::set(&algorithm, &"name".into(), &"AES-GCM".into())
        .map_err(|e| format!("Reflect::set failed: {e:?}"))?;

    // Key usages: ["encrypt", "decrypt"]
    let usages = Array::new();
    usages.push(&"encrypt".into());
    usages.push(&"decrypt".into());

    let key_data = Uint8Array::from(raw);
    let promise = subtle.import_key_with_object("raw", &key_data, &algorithm, false, &usages);
    wipe(&key_data);
    let promise = promise.map_err(|e| format!("importKey failed: {e:?}"))?;
    let result = JsFuture::from(promise)
        .await
        .map_err(|e| format!("importKey promise rejected: {e:?}"))?;

    result
        .dyn_into::<web_sys::CryptoKey>()
        .map_err(|e| format!("importKey result is not CryptoKey: {e:?}"))
}

/// What `crypto.subtle` encrypts and decrypts with. `place` is what the value is
/// for, besides the key (`web_upgrade::place_of`), or nothing.
#[cfg(target_arch = "wasm32")]
fn wasm_params(iv: &[u8], place: &[u8]) -> web_sys::AesGcmParams {
    let params = web_sys::AesGcmParams::new("AES-GCM", &Uint8Array::from(iv));
    if !place.is_empty() {
        params.set_additional_data(&Uint8Array::from(place));
    }
    params
}

/// Encrypt plaintext with AES-256-GCM via `crypto.subtle`.
/// Output format: `[12-byte IV || ciphertext + 16-byte tag]`.
#[cfg(target_arch = "wasm32")]
async fn wasm_encrypt(
    key: &web_sys::CryptoKey,
    plaintext: &[u8],
    place: &[u8],
) -> Result<Vec<u8>, String> {
    use wasm_bindgen::JsCast;
    use wasm_bindgen_futures::JsFuture;

    // Generate 12-byte random IV.
    let mut iv = [0u8; 12];
    getrandom::fill(&mut iv).map_err(|e| format!("getrandom failed: {e}"))?;

    let params = wasm_params(&iv, place);
    let subtle = web_sys::window()
        .ok_or("window unavailable")?
        .crypto()
        .map_err(|_| "crypto unavailable".to_string())?
        .subtle();

    let data = Uint8Array::from(plaintext);
    let promise = subtle.encrypt_with_object_and_buffer_source(&params, key, &data);
    wipe(&data);
    let promise = promise.map_err(|e| format!("encrypt failed: {e:?}"))?;
    let result = JsFuture::from(promise)
        .await
        .map_err(|e| format!("encrypt promise rejected: {e:?}"))?;

    let ct_array = Uint8Array::new(&result.unchecked_into::<js_sys::ArrayBuffer>());
    let mut out = Vec::with_capacity(12 + ct_array.length() as usize);
    out.extend_from_slice(&iv);
    out.extend_from_slice(&ct_array.to_vec());
    Ok(out)
}

/// Decrypt ciphertext with AES-256-GCM via `crypto.subtle`.
/// Input format: `[12-byte IV || ciphertext + 16-byte tag]`.
#[cfg(target_arch = "wasm32")]
pub(crate) async fn wasm_decrypt(
    key: &web_sys::CryptoKey,
    data: &[u8],
    place: &[u8],
) -> Result<Vec<u8>, String> {
    use wasm_bindgen::JsCast;
    use wasm_bindgen_futures::JsFuture;

    if data.len() < 12 {
        return Err("ciphertext too short".into());
    }
    let (iv_bytes, ciphertext) = data.split_at(12);

    let params = wasm_params(iv_bytes, place);
    let subtle = web_sys::window()
        .ok_or("window unavailable")?
        .crypto()
        .map_err(|_| "crypto unavailable".to_string())?
        .subtle();

    let ct = Uint8Array::from(ciphertext);
    let promise = subtle
        .decrypt_with_object_and_buffer_source(&params, key, &ct)
        .map_err(|e| format!("decrypt failed: {e:?}"))?;
    let result = JsFuture::from(promise)
        .await
        .map_err(|e| format!("decrypt failed: {e:?}"))?;

    let pt_array = Uint8Array::new(&result.unchecked_into::<js_sys::ArrayBuffer>());
    let plaintext = pt_array.to_vec();
    wipe(&pt_array);
    Ok(plaintext)
}

// ═══════════════════════════════════════════════════════════════
// TESTS (native)
// ═══════════════════════════════════════════════════════════════

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use super::*;
    use futures::executor::block_on;

    /// A database path in the temp directory that cleans up after itself.
    struct TempDb {
        path: std::path::PathBuf,
    }

    impl TempDb {
        fn new(name: &str) -> Self {
            static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let unique = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "openmls_frb_{name}_{}_{unique}.db",
                std::process::id()
            ));
            let _ = std::fs::remove_file(&path);
            Self { path }
        }

        fn as_str(&self) -> &str {
            self.path.to_str().expect("temp path is valid UTF-8")
        }
    }

    impl Drop for TempDb {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.path);
            // Rollback journals are named "<database>-journal". SQLite removes
            // one when the connection closes; this catches a run that died.
            let _ = std::fs::remove_file(std::path::PathBuf::from(format!(
                "{}-journal",
                self.path.display()
            )));
            // Only the planted-WAL test leaves these: the database never runs
            // in WAL mode.
            for suffix in ["-wal", "-shm"] {
                let _ = std::fs::remove_file(std::path::PathBuf::from(format!(
                    "{}{suffix}",
                    self.path.display()
                )));
            }
            // The sidecar lock file is never unlinked in production — see
            // `acquire_single_writer_lock` — so a test has to clean it up.
            let _ = std::fs::remove_file(std::path::PathBuf::from(format!(
                "{}.lock",
                self.path.display()
            )));
        }
    }

    fn open_db(path: &str) -> Result<EncryptedDb, String> {
        block_on(EncryptedDb::open(path.to_string(), vec![0x5a; 32]))
    }

    fn store(db: &EncryptedDb, key: &[u8], value: &[u8]) {
        let updates = StorageUpdates {
            upserts: vec![(key.to_vec(), value.to_vec())],
            deletes: Vec::new(),
        };
        block_on(db.save_updates(updates, None)).expect("save_updates");
    }

    fn contains(haystack: &[u8], needle: &[u8]) -> bool {
        haystack.windows(needle.len()).any(|window| window == needle)
    }

    /// Take the error of a failed open (`EncryptedDb` has no `Debug`, so
    /// `expect_err` is unavailable).
    fn open_error(result: Result<EncryptedDb, String>, expectation: &str) -> String {
        match result {
            Ok(_) => panic!("{expectation}"),
            Err(error) => error,
        }
    }

    #[test]
    fn the_key_statement_uses_sqlcipher_raw_key_form() {
        let sql = key_statement(&[0xab; 32]);
        // Between the double quotes exactly "x'" + 64 hex digits + "'". Any
        // other shape and SQLCipher treats the value as a passphrase to run
        // through PBKDF2 instead of using the caller's key directly.
        assert_eq!(sql.as_str(), format!("PRAGMA key = \"x'{}'\";", "ab".repeat(32)));
        assert_eq!(sql.capacity(), sql.len(), "it never had to move");
    }

    #[test]
    fn a_key_of_another_length_is_refused_with_its_length() {
        let error = open_error(
            block_on(EncryptedDb::open(":memory:".to_string(), vec![0x5a; 16])),
            "a key of 16 bytes must not open a database",
        );
        assert_eq!(error, "encryption_key must be 32 bytes, got 16");
    }

    #[test]
    fn storage_updates_wipes_values_and_keeps_keys() {
        let mut updates = StorageUpdates {
            upserts: vec![(b"GroupContext".to_vec(), b"secret".to_vec())],
            deletes: vec![b"Tree".to_vec()],
        };

        updates.zeroize_values();

        assert_eq!(updates.upserts[0].0, b"GroupContext");
        assert!(updates.upserts[0].1.is_empty());
        assert_eq!(updates.deletes[0], b"Tree");
    }

    #[test]
    fn stored_values_are_encrypted_at_rest() {
        let temp = TempDb::new("at_rest");
        let db = open_db(temp.as_str()).expect("open");
        store(&db, b"KeyPackage/at-rest", b"plaintext-canary-value");
        drop(db);

        let bytes = std::fs::read(&temp.path).expect("read database file");
        assert!(
            !bytes.starts_with(b"SQLite format 3\0"),
            "database header is not encrypted"
        );
        assert!(!contains(&bytes, b"plaintext-canary-value"));
        assert!(!contains(&bytes, b"KeyPackage/at-rest"));
    }

    #[test]
    fn wrong_key_fails_closed() {
        let temp = TempDb::new("wrong_key");
        let db = open_db(temp.as_str()).expect("open");
        store(&db, b"KeyPackage/wrong-key", b"value");
        drop(db);

        let error = open_error(
            block_on(EncryptedDb::open(temp.as_str().to_string(), vec![0x11; 32])),
            "a wrong key must not open the database",
        );
        assert!(
            error.contains("Encryption key verification failed"),
            "unexpected error: {error}"
        );

        // The right key still works — the failure above is not a corrupted file.
        let db = open_db(temp.as_str()).expect("reopen with the correct key");
        let entries = block_on(db.load_global()).expect("load_global");
        assert_eq!(entries.len(), 1);
    }

    #[test]
    fn purging_a_group_keeps_global_entries() {
        let temp = TempDb::new("purge");
        let db = open_db(temp.as_str()).expect("open");

        // One group-scoped row and one global row.
        let updates = StorageUpdates {
            upserts: vec![
                (b"Tree/group-a".to_vec(), b"group state".to_vec()),
                (b"KeyPackage/global".to_vec(), b"key package".to_vec()),
            ],
            deletes: Vec::new(),
        };
        block_on(db.save_updates(updates, Some(b"group-a"))).expect("save");

        // The deletions and the purge of what else is filed under the group are
        // one transaction.
        let deletions = StorageUpdates {
            upserts: Vec::new(),
            deletes: vec![b"Tree/group-a".to_vec()],
        };
        block_on(db.save_updates_and_purge_group(deletions, b"group-a")).expect("purge");

        let remaining = block_on(db.load_for_group(b"group-a")).expect("load");
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].0, b"KeyPackage/global");
    }

    #[test]
    fn opening_deletes_the_signature_keys_earlier_releases_stored() {
        let temp = TempDb::new("signers");
        let others: [&[u8]; 4] =
            [b"KeyPackage/kept", b"Psk/kept", b"SignatureKeyPais", b"SignatureKeyPai"];
        let db = open_db(temp.as_str()).expect("open");
        for key in [&b"SignatureKeyPair[1]"[..], b"SignatureKeyPair", b"SignatureKeyPair\xff\xff"]
            .iter()
            .chain(&others)
        {
            store(&db, key, b"value");
        }
        drop(db);

        let db = open_db(temp.as_str()).expect("reopen");
        let mut left: Vec<Vec<u8>> =
            db.rows_with_group_column().into_iter().map(|(key, _)| key).collect();
        left.sort();
        assert_eq!(left, [others[0], others[1], others[3], others[2]]);
    }

    /// Reading a group needs no index of keys, and deleting the signature keys
    /// does. So a page of that index that is damaged must not cost the groups
    /// anything: SQLCipher refuses everything on a connection that has read a
    /// damaged page.
    #[test]
    fn a_damaged_page_met_while_deleting_leaves_the_groups_readable() {
        const PAGE: usize = 4096;
        let temp = TempDb::new("damaged");
        let db = open_db(temp.as_str()).expect("open");
        store(&db, b"SignatureKeyPair[1]", b"value");
        let group = StorageUpdates {
            upserts: vec![(b"Tree/group".to_vec(), b"value".to_vec())],
            deletes: Vec::new(),
        };
        block_on(db.save_updates(group, Some(b"group"))).expect("save");
        let index: usize = db
            .conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT rootpage FROM sqlite_master WHERE name = 'sqlite_autoindex_mls_storage_1'",
                [],
                |row| row.get::<_, i64>(0),
            )
            .expect("the index of the keys")
            .try_into()
            .expect("a page number");
        drop(db);
        let mut file = std::fs::read(&temp.path).expect("read the database");
        file[(index - 1) * PAGE + PAGE / 2] ^= 1;
        std::fs::write(&temp.path, file).expect("damage the page");

        let db = open_db(temp.as_str()).expect("the damage is no reason to refuse it");
        let rows = block_on(db.load_for_group(b"group")).expect("the group reads");
        assert_eq!(rows.len(), 2, "its own row, and the key that could not be deleted");
        // The page is damaged indeed.
        block_on(db.keys_with_prefix(b"SignatureKeyPair")).expect_err("the index does not read");
    }

    #[test]
    fn connection_pragmas_are_applied() {
        let temp = TempDb::new("pragmas");
        let db = open_db(temp.as_str()).expect("open");
        let conn = db.conn.lock().unwrap();

        let text = |pragma: &str| -> String {
            conn.query_row(&format!("PRAGMA {pragma};"), [], |row| row.get(0))
                .expect("read pragma")
        };
        let number = |pragma: &str| -> i64 {
            conn.query_row(&format!("PRAGMA {pragma};"), [], |row| row.get(0))
                .expect("read pragma")
        };

        assert_eq!(text("journal_mode"), "delete", "WAL must stay off");
        assert_eq!(text("locking_mode"), "exclusive", "single writer");
        assert_eq!(text("cipher_memory_security"), "1", "wipe SQLCipher buffers");
        assert_eq!(number("synchronous"), 2, "synchronous must be FULL");
        assert_eq!(number("journal_size_limit"), 0, "old pages must not stay");
        // fullfsync stays off on purpose — see `apply_pragmas`. Asserted so
        // that turning it on becomes a deliberate change with a test to update.
        assert_eq!(number("fullfsync"), 0, "fullfsync costs 16 ms per operation");
    }

    #[test]
    fn the_journal_is_empty_between_operations() {
        // Without `journal_size_limit` this file holds the pages the operation
        // has just changed, as they were before it.
        let temp = TempDb::new("journal");
        let db = open_db(temp.as_str()).expect("open");
        let journal = || {
            // Exclusive locking keeps the file. Were it gone, or somewhere else,
            // an empty one would prove nothing.
            std::fs::metadata(format!("{}-journal", temp.as_str()))
                .expect("the journal stays while the database is open")
                .len()
        };

        store(&db, b"EncryptionKeyPair/spent", &[0x5a; 6000]);
        assert_eq!(journal(), 0, "after a write");

        let delete = StorageUpdates {
            upserts: Vec::new(),
            deletes: vec![b"EncryptionKeyPair/spent".to_vec()],
        };
        block_on(db.save_updates(delete, None)).expect("delete");
        assert_eq!(journal(), 0, "after a deletion");
        assert!(block_on(db.load_global()).expect("load").is_empty());
    }

    #[test]
    fn a_second_connection_is_refused_until_the_first_closes() {
        let temp = TempDb::new("exclusive");
        let first = open_db(temp.as_str()).expect("first open");

        let error = open_error(
            open_db(temp.as_str()),
            "a second connection must be refused",
        );
        assert!(error.contains("already open"), "unexpected error: {error}");

        // Closing the first connection releases the lock.
        drop(first);
        open_db(temp.as_str()).expect("reopen after the first connection closed");
    }

    /// A keyed connection with no sidecar lock, for testing `apply_pragmas` on
    /// its own. `open` layers the sidecar over this; these tests need the
    /// connection-level mechanism in isolation to attribute a refusal to it.
    fn keyed_connection(path: &str) -> rusqlite::Connection {
        let conn = connect(path).expect("open connection");
        conn.execute_batch("PRAGMA cipher_memory_security = ON;")
            .expect("cipher_memory_security");
        conn.execute_batch(&key_statement(&[0x5a; 32])).expect("set key");
        conn
    }

    #[test]
    fn apply_pragmas_takes_the_write_lock_immediately() {
        // Attribution for `BEGIN EXCLUSIVE; COMMIT;`. The sidecar lock refuses a
        // second *engine* even without it, which would leave that statement
        // untested through `open`; `locking_mode = EXCLUSIVE` on its own only
        // keeps a read lock, letting two connections both open and collide on
        // the first write instead. So drive the connection layer directly.
        let temp = TempDb::new("write_lock");
        drop(open_db(temp.as_str()).expect("create the database"));

        let first = keyed_connection(temp.as_str());
        EncryptedDb::apply_pragmas(&first).expect("first connection");

        let second = keyed_connection(temp.as_str());
        let error = EncryptedDb::apply_pragmas(&second)
            .expect_err("a second connection must not get the write lock");
        assert!(error.contains("already open"), "unexpected error: {error}");
    }

    #[cfg(unix)]
    #[test]
    fn the_sidecar_lock_survives_an_in_process_descriptor_close() {
        // The defect this lock exists for: POSIX releases every advisory lock a
        // process holds on an inode when the process closes *any* descriptor for
        // it, so one ordinary read of the database file drops the SQLite locks
        // taken at open. Verified below on the real file, then verified that the
        // sidecar is unaffected — it lives on a different inode that nothing
        // else in the process opens.
        let temp = TempDb::new("sidecar");
        let db = open_db(temp.as_str()).expect("open");
        let lock_path = format!("{}.lock", temp.path.display());

        let sidecar_is_held = || {
            // `File::try_lock` is `flock`-based: the lock belongs to one open
            // file description, not to the process, so an independently opened
            // handle here contends exactly as another process would.
            let probe = std::fs::File::open(&lock_path).expect("open the lock file");
            matches!(probe.try_lock(), Err(std::fs::TryLockError::WouldBlock))
        };

        assert!(sidecar_is_held(), "the engine must hold the sidecar lock");

        // One read of the database file, exactly as a backup or an integrity
        // check would do it. This is what silently drops SQLite's own locks.
        let bytes = std::fs::read(&temp.path).expect("read the database file");
        assert!(!bytes.is_empty());

        assert!(
            sidecar_is_held(),
            "the sidecar lock must outlive an unrelated read of the database"
        );

        // And it is released when the engine goes away, not before.
        drop(db);
        assert!(!sidecar_is_held(), "closing the engine releases the lock");
    }

    #[cfg(unix)]
    #[test]
    fn a_held_sidecar_alone_reports_in_use() {
        // The sidecar carries the refusal on its own, with SQLite's locks free —
        // which is the state the previous test creates. Same message as a
        // SQLite-level refusal, so callers need not tell them apart.
        let temp = TempDb::new("sidecar_only");
        drop(open_db(temp.as_str()).expect("create the database"));

        let lock_path = format!("{}.lock", temp.path.display());
        let holder = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&lock_path)
            .expect("open the lock file");
        holder.try_lock().expect("take the lock");

        let error = open_error(
            open_db(temp.as_str()),
            "an engine must not open a database whose sidecar lock is held",
        );
        assert!(error.contains("already open"), "unexpected error: {error}");

        // Releasing it hands the database over.
        drop(holder);
        open_db(temp.as_str()).expect("reopen once the lock is released");
    }

    #[cfg(unix)]
    #[test]
    fn in_memory_databases_take_no_lock_file() {
        // `":memory:"` is a documented path and every example app uses it. Each
        // one is a private database, so several must be able to run at once —
        // which they could not if they all contended for one lock file. There is
        // no file to put a lock beside in the first place: the name would be
        // taken literally and land in the working directory.
        let cwd = std::env::current_dir().expect("current directory");
        let stray = cwd.join(":memory:.lock");
        // `restrict_permissions` shares the same guard and would likewise create
        // a literal `:memory:` file without it; clean up after both so breaking
        // the guard on purpose (to check this test still fails) leaves no litter.
        let stray_db = cwd.join(":memory:");
        let _ = std::fs::remove_file(&stray);

        // Nothing below may panic before the cleanup, or a failing run leaves a
        // locked file behind: check and collect first, assert last.
        let first = open_db(":memory:").expect("first in-memory engine");
        let created = stray.exists();
        let second = open_db(":memory:");
        let coexist = second.is_ok();
        drop((first, second));
        let _ = std::fs::remove_file(&stray);
        let _ = std::fs::remove_file(&stray_db);

        assert!(!created, "an in-memory database created {}", stray.display());
        assert!(coexist, "two in-memory engines must be able to run at once");
    }

    #[test]
    fn file_uris_are_rejected() {
        // rusqlite enables SQLITE_OPEN_URI by default, so a `file:…` URI does
        // open a real, file-backed database — but the path it resolves to
        // cannot be recovered without parsing the URI's query parameters, so it
        // would get neither owner-only permissions nor a lock file. Refused
        // rather than handed back with both quietly missing.
        let temp = TempDb::new("file_uri");
        let uri = format!("file:{}", temp.path.display());

        let error = open_error(
            block_on(EncryptedDb::open(uri, vec![0x5a; 32])),
            "a file: URI must be refused",
        );
        assert!(error.contains("plain file path"), "unexpected error: {error}");

        // Refused before anything touched the filesystem.
        assert!(
            !temp.path.exists(),
            "a rejected open must not create the database"
        );
        assert!(
            !std::path::Path::new(&format!("{}.lock", temp.path.display())).exists(),
            "a rejected open must not create a lock file"
        );
    }

    #[cfg(unix)]
    #[test]
    fn the_lock_file_is_owner_only_and_survives_reopening() {
        use std::os::unix::fs::PermissionsExt;

        let temp = TempDb::new("lock_mode");
        let lock_path = std::path::PathBuf::from(format!("{}.lock", temp.path.display()));

        // Handing the file from one engine to the next, repeatedly: the lock file
        // is reused rather than recreated, because unlinking it would let the
        // next opener lock a fresh inode that guards nothing.
        for _ in 0..3 {
            let db = open_db(temp.as_str()).expect("open");
            let inode = std::fs::metadata(&lock_path).expect("stat lock file");
            assert_eq!(inode.permissions().mode() & 0o777, 0o600);
            drop(db);
            assert!(lock_path.exists(), "the lock file is never unlinked");
        }
    }

    #[cfg(unix)]
    #[test]
    fn database_file_is_owner_only() {
        use std::os::unix::fs::PermissionsExt;

        let temp = TempDb::new("permissions");
        let _db = open_db(temp.as_str()).expect("open");

        let mode = std::fs::metadata(&temp.path)
            .expect("stat database file")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600, "database file mode is {mode:o}");
    }

    #[cfg(unix)]
    #[test]
    fn existing_world_readable_database_is_tightened() {
        use std::os::unix::fs::PermissionsExt;

        let temp = TempDb::new("tighten");
        std::fs::write(&temp.path, b"").expect("create database file");
        std::fs::set_permissions(&temp.path, std::fs::Permissions::from_mode(0o644))
            .expect("relax permissions");

        let _db = open_db(temp.as_str()).expect("open");

        let mode = std::fs::metadata(&temp.path)
            .expect("stat database file")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600, "database file mode is {mode:o}");
    }

    /// Plant `<target>-wal`: the write-ahead log of a fresh database that
    /// encrypts with the target's key *and* salt, `page_size` bytes a page.
    /// Its frames hold one table, `planted`, with one row.
    fn plant_wal(target: &TempDb, page_size: u32) {
        let header = std::fs::read(&target.path).expect("read the target");
        let donor = TempDb::new("wal_donor");
        let conn = connect(donor.as_str()).expect("open the donor");
        // SQLCipher's raw key with an explicit salt: "x'<key><salt>'".
        let salt: String = header[..16].iter().map(|byte| format!("{byte:02x}")).collect();
        conn.execute_batch(&format!("PRAGMA key = \"x'{}{salt}'\";", "5a".repeat(32)))
            .expect("set the key and salt");
        conn.execute_batch(&format!(
            "PRAGMA cipher_page_size = {page_size};
             PRAGMA journal_mode = WAL;
             PRAGMA wal_autocheckpoint = 0;
             CREATE TABLE planted (x INTEGER);
             INSERT INTO planted VALUES (1);"
        ))
        .expect("write the donor through its WAL");
        // While the donor is open: closing it checkpoints the log and deletes it.
        std::fs::copy(
            format!("{}-wal", donor.as_str()),
            format!("{}-wal", target.as_str()),
        )
        .expect("plant the WAL");
    }

    #[test]
    fn a_planted_wal_with_smaller_pages_fails_authentication() {
        // A log next to the database is read whatever journal mode the file is
        // in, from the first read on: the key check in `open`, before
        // `apply_pragmas` leaves WAL mode. Until 3.54.0, SQLite read a frame
        // smaller than the database's page into the page buffer and left the
        // rest of it uninitialized (RUSTSEC-2026-0459 and -0502). The SQLite
        // bundled here zeroes the rest.
        //
        // The control: a log with the database's own key, salt and page size is
        // read, authenticated and applied. Without it, the refusal below could
        // as well be a log nobody reads.
        let control = TempDb::new("planted_wal_control");
        let db = open_db(control.as_str()).expect("create the database");
        store(&db, b"KeyPackage/original", b"value");
        drop(db);
        plant_wal(&control, 4096);
        let db = open_db(control.as_str()).expect("a log of the same page size opens");
        let planted: i64 = db
            .conn
            .lock()
            .unwrap()
            .query_row("SELECT count(*) FROM planted", [], |row| row.get(0))
            .expect("the planted log was applied");
        assert_eq!(planted, 1);
        drop(db);

        // The same key and salt with smaller pages. SQLCipher keeps each page's
        // IV and HMAC at its end, so they lie in the part the frame does not
        // fill, and the page fails authentication before any of it reaches a
        // query.
        let target = TempDb::new("planted_wal_small_pages");
        let db = open_db(target.as_str()).expect("create the database");
        store(&db, b"KeyPackage/original", b"value");
        drop(db);
        plant_wal(&target, 1024);
        let error = open_error(
            open_db(target.as_str()),
            "a log with smaller pages must not open",
        );
        assert!(
            error.contains("Encryption key verification failed"),
            "unexpected error: {error}"
        );

        // Availability only, and only while the file is there: without it the
        // database opens as it was.
        for suffix in ["-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", target.as_str()));
        }
        let db = open_db(target.as_str()).expect("the database itself is intact");
        let entries = block_on(db.load_global()).expect("load_global");
        assert_eq!(entries.len(), 1);
    }
}

#[cfg(all(test, target_arch = "wasm32"))]
mod web_tests {
    use super::*;
    use wasm_bindgen::{JsCast, JsValue};
    use wasm_bindgen_test::{wasm_bindgen_test, wasm_bindgen_test_configure};

    wasm_bindgen_test_configure!(run_in_browser);

    /// Two engines opening the same database at the same moment — the
    /// two-tab startup, in one page.
    ///
    /// `run_migrations` holds the cross-tab lock, so this is the shape that
    /// would deadlock if the lock were taken twice on one path or never
    /// released: the second open queues behind the first and must still
    /// finish. It also executes the whole Web open path of a new database:
    /// `crypto.subtle` key import, the round-trip key validation, and the version
    /// entry. No host-side test can reach any of it.
    #[wasm_bindgen_test]
    async fn concurrent_opens_of_one_database_both_finish() {
        let name = format!("openmls_frb_test_db_{}", js_sys::Date::now() as u64);

        let first = EncryptedDb::open(name.clone(), vec![7u8; 32]);
        let second = EncryptedDb::open(name.clone(), vec![7u8; 32]);
        let (first, second) = futures::future::join(first, second).await;

        first.expect("first open");
        second.expect("second open must not deadlock behind the first one's migration lock");

        // And the lock is free again: a migration lock that outlived `open`
        // would block every operation on this database for the rest of the
        // session. The short wait makes a still-held lock fail here rather
        // than sit out the production timeout.
        let after = crate::web_lock::acquire(&format!("openmls_frb:{name}"), 150)
            .await
            .expect("the migration lock must be released when open returns");
        assert!(after.is_held(), "this browser must expose navigator.locks");
    }

    #[wasm_bindgen_test]
    async fn opening_deletes_the_signature_keys_earlier_releases_stored() {
        let name = format!("openmls_frb_test_signers_{}", js_sys::Date::now() as u64);
        let open = || EncryptedDb::open(name.clone(), vec![7u8; 32]);
        let row = |key: &[u8]| (key.to_vec(), b"value".to_vec());

        let db = open().await.expect("open");
        let stored = StorageUpdates {
            upserts: vec![row(b"SignatureKeyPair[1]"), row(b"KeyPackage/kept"), row(b"Psk/kept")],
            deletes: Vec::new(),
        };
        db.save_updates(stored, None).await.expect("save");

        // A browser that cannot delete them must not keep the database shut.
        let end = roll_back_writes_to(&name);
        let refused = open().await;
        end.call0(&JsValue::NULL).expect("restore commit");
        let keys = |db: EncryptedDb| async move {
            let mut keys = db.keys_with_prefix(b"").await.expect("keys");
            keys.sort();
            keys
        };
        assert_eq!(keys(refused.expect("opens all the same")).await.len(), 3);

        let left = keys(open().await.expect("reopen")).await;
        assert_eq!(left, [b"KeyPackage/kept".to_vec(), b"Psk/kept".to_vec()]);
    }

    /// Has `crypto.subtle` note every buffer that holds something in the clear:
    /// what it is given to import or to encrypt, and what it returns decrypted.
    /// The object this returns counts the ones that held a value (`seen`), those
    /// that still do (`left`), and ends it (`end`).
    fn watch_the_clear() -> impl Fn(&str, &[u8]) -> f64 {
        let watch = js_sys::Function::new_no_args(
            "const subtle = SubtleCrypto.prototype, { importKey, encrypt, decrypt } = subtle;
             const noted = [];
             const note = (data) => {
               const now = ArrayBuffer.isView(data)
                 ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength)
                 : new Uint8Array(data);
               noted.push({ then: now.slice(), now });
             };
             subtle.importKey = function (format, data, ...rest) {
               note(data);
               return importKey.call(this, format, data, ...rest);
             };
             subtle.encrypt = function (algorithm, key, data) {
               note(data);
               return encrypt.call(this, algorithm, key, data);
             };
             subtle.decrypt = async function (...given) {
               const data = await decrypt.apply(this, given);
               note(data);
               return data;
             };
             const holds = (data, value) => ` ${data} `.includes(` ${value} `);
             const count = (which, value) => noted
               .filter((one) => holds(one[which].join(' '), value.join(' '))).length;
             return {
               seen: (value) => count('then', value),
               left: (value) => count('now', value),
               end: () => { Object.assign(subtle, { importKey, encrypt, decrypt }); return 0; },
             };",
        )
        .call0(&JsValue::NULL)
        .expect("watch crypto.subtle");
        move |what, value| {
            js_sys::Reflect::get(&watch, &what.into())
                .expect("a function of the watch's")
                .unchecked_into::<js_sys::Function>()
                .call1(&watch, &js_sys::Uint8Array::from(value))
                .expect(what)
                .as_f64()
                .expect("a number")
        }
    }

    /// The encryption key and every stored value pass through buffers of the
    /// browser's. None of them keeps what it held.
    #[wasm_bindgen_test]
    async fn no_secret_is_left_in_the_browsers_buffers() {
        // Like no other test's, because the tests share a page.
        let key: Vec<u8> = (100..132).collect();
        let secret = b"a secret that only this test stores";
        let name = format!("openmls_frb_test_wipe_{}", js_sys::Date::now() as u64);

        let watch = watch_the_clear();
        let db = EncryptedDb::open(name, key.clone()).await.expect("open");
        let stored = StorageUpdates {
            upserts: vec![(b"KeyPackage/wipe".to_vec(), secret.to_vec())],
            deletes: Vec::new(),
        };
        db.save_updates(stored, None).await.expect("save");
        assert_eq!(db.load_global().await.expect("load")[0].1, secret);
        watch("end", &[]);

        for (what, value, times) in
            [("the key", key.as_slice(), 1.0), ("the value", secret.as_slice(), 2.0)]
        {
            assert_eq!(watch("seen", value), times, "{what} went through the browser");
            assert_eq!(watch("left", value), 0.0, "{what} is still in a buffer of its");
        }
    }

    #[wasm_bindgen_test]
    async fn a_key_of_another_length_is_refused_with_its_length() {
        let error = EncryptedDb::open("never_opened".to_string(), vec![7u8; 16]).await.err();
        assert_eq!(error.as_deref(), Some("encryption_key must be 32 bytes, got 16"));
    }

    /// Has the browser roll back every write to the database `name`, the way it
    /// does when the disk or the origin's quota turns out to be full: each `put`
    /// succeeds, and the transaction is aborted when it commits. Returns the
    /// function that ends this. For one database, because the tests share a page.
    fn roll_back_writes_to(name: &str) -> js_sys::Function {
        js_sys::Function::new_with_args(
            "name",
            "const prototype = IDBTransaction.prototype, commit = prototype.commit;
             prototype.commit = function () {
               return this.db.name === name ? this.abort() : commit.call(this);
             };
             return () => { prototype.commit = commit; };",
        )
        .call1(&JsValue::NULL, &name.into())
        .expect("replace IDBTransaction.commit")
        .unchecked_into()
    }

    /// A write the browser rolled back has to fail. The caller would otherwise
    /// hand out a message or a commit whose state was never stored.
    #[wasm_bindgen_test]
    async fn a_write_the_browser_rolls_back_fails() {
        let name = format!("openmls_frb_test_full_{}", js_sys::Date::now() as u64);
        let open = || EncryptedDb::open(name.clone(), vec![7u8; 32]);
        let value = |v: &[u8]| StorageUpdates {
            upserts: vec![(b"KeyPackage/full".to_vec(), v.to_vec())],
            deletes: Vec::new(),
        };
        let refused = |what: &str, result: Result<(), String>| {
            let error = result.err().unwrap_or_else(|| panic!("{what} was reported as saved"));
            assert!(error.contains("rolled the write back"), "{what}: {error}");
        };

        // The first write of a new database is its schema version.
        let end = roll_back_writes_to(&name);
        refused("the schema version", open().await.map(|_| ()));
        end.call0(&JsValue::NULL).expect("restore commit");

        let db = open().await.expect("open once there is room");
        db.save_updates(value(b"first"), None).await.expect("save");

        let end = roll_back_writes_to(&name);
        refused("an update", db.save_updates(value(b"second"), None).await);
        let delete = StorageUpdates {
            upserts: Vec::new(),
            deletes: vec![b"KeyPackage/full".to_vec()],
        };
        refused("a deletion", db.save_updates(delete, None).await);
        end.call0(&JsValue::NULL).expect("restore commit");

        // Nothing of either was kept, and the database goes on working.
        let stored = || async { db.load_global().await.expect("load") };
        assert_eq!(stored().await, vec![(b"KeyPackage/full".to_vec(), b"first".to_vec())]);
        db.save_updates(value(b"second"), None).await.expect("save again");
        assert_eq!(stored().await, vec![(b"KeyPackage/full".to_vec(), b"second".to_vec())]);
    }
}
