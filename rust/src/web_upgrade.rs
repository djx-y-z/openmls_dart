//! Opening the web database, and upgrading one that an earlier release made.
//!
//! IndexedDB keeps a number with every database and never opens one with a
//! lower number than it has. Here that number is the format of the entries:
//!
//! - [`UNBOUND`], up to `openmls_frb` 3.0.0 (package 5.0.0): each value is
//!   encrypted on its own and bound to nothing, so whoever can write to the
//!   site's IndexedDB can put one entry's value in another's place without
//!   knowing the key.
//! - [`BOUND`]: each value is encrypted for its place ([`place_of`]) and opens
//!   in no other.
//!
//! The upgrade rewrites every entry, and an earlier release cannot open the
//! database afterwards. It must not lose anything on the way:
//!
//! - **It is one `versionchange` transaction, the number included.** Whatever
//!   ends it early leaves the database as it was: an error here, a full disk, a
//!   closed tab, a killed browser.
//! - **No write of it waits behind another request.** Firefox and Safari keep
//!   the data in SQLite, and SQLite takes a transaction back by itself when it
//!   cannot write, for one because the disk is full. What the browser has queued
//!   behind the request that failed then still runs, and a write among it is
//!   saved on its own: a value in the new format in a database that is in the
//!   old one again. Firefox has a guard against that since release 162.
//! - **It begins only if it can end.** Every entry is read and opened first, and
//!   the browser is asked whether the site has room for it ([`make_sure_of_room`]).
//!   Chrome would refuse only at the end, and what it has written until then goes
//!   on taking up the site's room for a while: calls that had enough before the
//!   attempt would have none after it.
//! - **It is checked while the old values are still there.** Each new value is
//!   opened before it is written and read back afterwards, and the entries are
//!   counted. The version entry comes last, so one that opens in the new format
//!   says that every other entry was done.
//! - **It runs in the callbacks of its requests and not in an `async`
//!   function.** The browser rolls a transaction back when an exception leaves
//!   one of its callbacks, and a panic is one (wasm32 traps). A future that
//!   panics is no business of the transaction's, which commits what it has as
//!   soon as nobody asks it for more.
//! - **If it does not succeed, the database stays in use as it is**, and the
//!   next engine tries again: `EncryptedDb::run_migrations`.
//! - **The new number counts only with entries in the new format.** Chrome can give
//!   a database the number of an upgrade that it is still taking back, see
//!   [`open_as_it_is`].
//! - **A database that was left between the two formats is not lost.** Nothing
//!   known leaves one, with the above. But in one of the format [`UNBOUND`] a
//!   value may be in either, and the upgrade completes it.
//!
//! A transaction also commits once its script waits for anything but the
//! database, `crypto.subtle` included, and so the upgrade brings a [`Cipher`]
//! that answers at once.

use std::cell::{Cell, RefCell};
use std::future::IntoFuture;
use std::rc::Rc;

use aes_gcm::{AeadInOut, Aes256Gcm, KeyInit};
use futures::future::Either;
use idb::event::VersionChangeEvent;
use idb::{DatabaseEvent, Event, ObjectStoreParams, Request};
use js_sys::{Array, Function, Object, Reflect, Uint8Array};
use wasm_bindgen::prelude::*;
use web_sys::{Blob, CryptoKey, DomException, IdbObjectStore, IdbRequest, IdbTransaction};
use zeroize::Zeroizing;

use crate::encrypted_db::{WASM_META_KEY, idb_get, wasm_decrypt};

/// The format in which values are encrypted for no place in particular. One that
/// is encrypted for its place is as good.
pub(crate) const UNBOUND: u32 = 1;

/// The format in which every value is encrypted for its place.
pub(crate) const BOUND: u32 = 2;

const STORE: &str = "mls_storage";

/// Length of the IV that every stored value begins with.
const IV: usize = 12;

/// What a value is encrypted for, besides the key: the database and the entry it
/// is stored under.
pub(crate) fn place_of(db_name: &str, entry: &[u8]) -> Vec<u8> {
    [&(db_name.len() as u32).to_be_bytes()[..], db_name.as_bytes(), entry].concat()
}

/// AES-256-GCM that does not have to be awaited. What it seals, `crypto.subtle`
/// opens, and the other way round: `EncryptedDb::open` checks both, and without
/// that there is no upgrade.
///
/// Boxed, because it is wiped only where it lies in the end: every move would
/// leave a copy of the expanded key behind.
pub(crate) struct Cipher(Box<Aes256Gcm>);

impl Cipher {
    pub(crate) fn new(key: &[u8]) -> Result<Self, String> {
        let cipher = Aes256Gcm::new_from_slice(key).map(Box::new);
        cipher.map(Self).map_err(|e| format!("Invalid key: {e}"))
    }

    /// Encrypts a value as `wasm_encrypt` does: `IV || ciphertext || tag`.
    pub(crate) fn seal(&self, value: &[u8], place: &[u8]) -> Result<Vec<u8>, String> {
        let mut iv = [0u8; IV];
        getrandom::fill(&mut iv).map_err(|e| format!("getrandom failed: {e}"))?;
        // Encrypted where it lies, so no copy of the value is left behind.
        let mut sealed = Vec::with_capacity(IV + value.len() + 16);
        sealed.extend_from_slice(&iv);
        sealed.extend_from_slice(value);
        let tag = self
            .0
            .encrypt_inout_detached(&iv.into(), place, (&mut sealed[IV..]).into())
            .map_err(|e| format!("encrypt failed: {e}"))?;
        sealed.extend_from_slice(&tag);
        Ok(sealed)
    }

    /// `None` if the value was not sealed with this key for this place.
    pub(crate) fn open(&self, sealed: &[u8], place: &[u8]) -> Option<Zeroizing<Vec<u8>>> {
        let (iv, sealed) = sealed.split_at_checked(IV)?;
        let mut value = Zeroizing::new(sealed.to_vec());
        self.0.decrypt_in_place(iv.try_into().ok()?, place, &mut *value).ok()?;
        Some(value)
    }

    /// Opens a value as a database holds it that has not been upgraded.
    fn open_old(
        &self,
        stored: &[u8],
        db_name: &str,
        entry: &[u8],
    ) -> Result<Zeroizing<Vec<u8>>, String> {
        let bound = || self.open(stored, &place_of(db_name, entry));
        self.open(stored, b"").or_else(bound).ok_or_else(|| {
            // What kind of entry it is. The rest of a name can hold a group's ID.
            let kind = entry.iter().take_while(|byte| byte.is_ascii_alphabetic() || **byte == b'_');
            let kind: String = kind.map(|byte| char::from(*byte)).collect();
            format!("the entry {kind} does not open with this encryption key")
        })
    }
}

/// A connection to the database, closed on every way out.
///
/// The browser lets nobody upgrade or delete a database while a connection to
/// it is open. Up to `openmls_frb` 3.0.0 a call that failed halfway left its
/// connection to the garbage collector.
pub(crate) struct Connection(web_sys::IdbDatabase);

impl Drop for Connection {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl Connection {
    /// The number of the database, as the browser has it.
    fn number(&self) -> u32 {
        self.0.version() as u32
    }

    /// The entries, to read.
    pub(crate) fn read(&self) -> Result<idb::ObjectStore, String> {
        idb::Database::from(self.0.clone())
            .transaction(&[STORE], idb::TransactionMode::ReadOnly)
            .map_err(|e| format!("transaction failed: {e}"))?
            .object_store(STORE)
            .map_err(|e| format!("object_store failed: {e}"))
    }

    /// A transaction to write in, which the browser reports as saved only once
    /// it has handed the data to the disk. Left to its default, a browser says so
    /// earlier, and a power cut then takes back what the application has
    /// already sent a message or a commit from.
    ///
    /// Neither `idb` nor the stable half of `web-sys` can ask for that, so this
    /// calls `IDBDatabase.transaction` itself. A browser that does not know the
    /// option ignores it.
    pub(crate) fn write(&self) -> Result<idb::Transaction, String> {
        let failed = |e: JsValue| format!("transaction failed: {}", told(&e));
        let options = Object::new();
        Reflect::set(&options, &"durability".into(), &"strict".into()).map_err(failed)?;
        let transaction: Function = Reflect::get(&self.0, &"transaction".into())
            .and_then(JsCast::dyn_into)
            .map_err(failed)?;
        transaction
            .call3(&self.0, &Array::of1(&STORE.into()), &"readwrite".into(), &options)
            .map_err(failed)?
            .try_into()
            .map_err(|e| format!("transaction failed: {e}"))
    }
}

/// Why the database was not opened. It is as it was, whatever the reason.
#[derive(Debug)]
pub(crate) enum NotOpened {
    /// There is none, and the request was not to make one.
    Missing,
    /// It has a higher number than the one asked for, or than this release knows.
    Newer(String),
    /// It has the number of an upgraded one, and its entries are in the old format.
    Behind,
    /// The browser did not get to it within the limit. The request cannot be
    /// taken back, and until its turn has come every later one waits as well.
    Held,
    Failed(String),
}

impl From<NotOpened> for String {
    fn from(error: NotOpened) -> Self {
        match error {
            NotOpened::Missing => DELETED.to_string(),
            NotOpened::Newer(error) => format!(
                "Database schema version is newer than supported {BOUND}. Update the app. ({error})"
            ),
            NotOpened::Behind => "This database has the number of an upgraded one, but its \
                                  entries are in the format of an earlier release. The browser \
                                  may still be taking back an upgrade that did not succeed. \
                                  Nothing in it has changed. Close the other tabs and try again"
                .to_string(),
            NotOpened::Held => "The browser did not open the database in time. Another tab of \
                                this site keeps it open, or other code in this page. Nothing in \
                                it has changed. Close the other tabs and try again"
                .to_string(),
            NotOpened::Failed(error) => error,
        }
    }
}

/// Opens the database `name` in the format `number`. Makes none if there is none,
/// and refuses one in an earlier format.
pub(crate) async fn open_existing(name: &str, number: u32) -> Result<Connection, NotOpened> {
    ask_for(name, Some(number), Asked::new(false, Err(MADE_AGAIN)), None).await
}

/// How long to leave the database alone before each request, as long as the browser gives
/// it a number that its entries are behind. A millisecond or two were enough for Chrome.
const PAUSES_MS: [u32; 7] = [0, 50, 100, 200, 400, 800, 1600];

/// Opens the database `name` in the format it is in, and says which one that is. Asks for
/// no number: for a higher one than it has, everybody else would have to close it first.
///
/// The number it has does not tell by itself. Chrome takes a large transaction back in the
/// background. Before that is done, and for as long as somebody keeps the database open or
/// goes on asking without a break, versions 109 and 113 give it the number that the upgrade
/// was to give it (119 and later wait instead). An engine that believed it would take the
/// old entries for those of another key. But a transaction waits until everything is taken
/// back, so an entry tells, and once the database has been left alone for a moment, the
/// number is right.
pub(crate) async fn open_as_it_is(
    name: &str,
    key: &CryptoKey,
    limit_ms: Option<u32>,
) -> Result<(Connection, u32), NotOpened> {
    for pause in PAUSES_MS {
        if pause > 0 {
            sleep(pause).await;
        }
        let opened = ask_for(name, None, Asked::new(false, Err(MADE_AGAIN)), limit_ms).await?;
        let number = opened.number();
        if number > BOUND {
            return Err(NotOpened::Newer(format!("its number is {number}")));
        }
        if number < BOUND || !is_behind(&opened, key).await.map_err(NotOpened::Failed)? {
            return Ok((opened, number));
        }
    }
    Err(NotOpened::Behind)
}

/// Whether the entries of a database with the number [`BOUND`] are in the format
/// [`UNBOUND`]. The version entry tells, and the first one in a database of a release
/// before 1.2.0 of the package, which has no version entry: a value that was encrypted
/// for its place does not open for none. Nor does one of another key or a damaged one,
/// and that is for the check of the key to find.
async fn is_behind(opened: &Connection, key: &CryptoKey) -> Result<bool, String> {
    let store = opened.read()?;
    let mut stored = idb_get(&store, Uint8Array::from(WASM_META_KEY).into()).await?;
    if stored.is_none() {
        let first = store
            .get_all_keys(None, Some(1))
            .map_err(|e| format!("get_all_keys failed: {e}"))?
            .await
            .map_err(|e| format!("get_all_keys.await failed: {e}"))?;
        let Some(first) = first.into_iter().next() else { return Ok(false) };
        stored = idb_get(&store, first).await?;
    }
    let Some(stored) = stored else { return Ok(false) };
    Ok(wasm_decrypt(key, &stored, &[]).await.map(Zeroizing::new).is_ok())
}

/// Opens the database `name` in the format [`BOUND`]. Makes one if there is
/// none, and upgrades one in the format [`UNBOUND`], or leaves it as it is if
/// there is a reason instead of a cipher. Gives up when the browser takes longer
/// than `limit_ms` to open it, but not once the upgrade has begun.
pub(crate) async fn open_or_upgrade(
    name: &str,
    key: &CryptoKey,
    cipher: Result<Cipher, &'static str>,
    limit_ms: u32,
) -> Result<Connection, NotOpened> {
    let limit = Some(limit_ms);
    let old = match open_as_it_is(name, key, limit).await {
        Ok((opened, BOUND)) => return Ok(opened),
        Ok((old, _)) => old,
        Err(NotOpened::Missing) => {
            return ask_for(name, Some(BOUND), Asked::new(true, Err(MADE_AGAIN)), limit).await;
        }
        Err(error) => return Err(error),
    };
    let cipher = cipher.map_err(|why| NotOpened::Failed(why.to_string()))?;
    let size = rehearse(old, name, &cipher).await.map_err(NotOpened::Failed)?;
    let limit_ms = limit_ms.min(ROOM_LIMIT_MS);
    make_sure_of_room(name, size, limit_ms).await.map_err(NotOpened::Failed)?;
    ask_for(name, Some(BOUND), Asked::new(true, Ok(cipher)), limit).await
}

const MADE_AGAIN: &str =
    "An earlier release has made this database again. Create the engine again";

pub(crate) const DELETED: &str = "The database of this engine has been deleted. Nothing was \
                                  saved. Create the engine again";

/// Reads and opens every entry, as the upgrade is going to, and returns how large
/// they are together. One that does not open is found here, and not when half of
/// the others have been written.
async fn rehearse(old: Connection, db_name: &str, cipher: &Cipher) -> Result<u64, String> {
    let store = old.read()?;
    let names = store
        .get_all_keys(None, None)
        .map_err(|e| format!("get_all_keys failed: {e}"))?
        .await
        .map_err(|e| format!("get_all_keys.await failed: {e}"))?;
    let mut size = 0;
    for name in names {
        let entry = Uint8Array::new(&name).to_vec();
        let stored = idb_get(&store, name).await?.ok_or("an entry is gone")?;
        cipher.open_old(&stored, db_name, &entry)?;
        size += (entry.len() + stored.len()) as u64;
    }
    Ok(size)
}

/// How much room the upgrade takes, in sizes of the database. Where Chrome keeps
/// it in LevelDB, it has the old values, the new ones and the notes for taking
/// them back side by side until it tidies up: three and a half sizes, measured.
const ROOM: u64 = 4;

/// What the room is asked for in.
const PIECE: u64 = 1 << 18;

/// How long the browser may take to say whether there is room. The next tab waits for
/// this one to open the database, and no longer than for the upgrade to begin.
const ROOM_LIMIT_MS: u32 = 10_000;

/// Fails if the browser would not let the site store [`ROOM`] times `bytes` on top
/// of what it has. How much the disk has left, no browser says.
///
/// `navigator.storage.estimate()` is no help: Chrome makes its answer up. But
/// before Chrome ends a transaction, it compares everything that was put in with
/// what the site may still store, also what was taken out again, and it writes no
/// blob before that. So one small blob is put many times into a database of its
/// own, which is cleared in the same transaction, and next to nothing is ever
/// written.
///
/// Firefox and Safari let go of what a failed transaction has written, so there the
/// answer says little. In Firefox it also costs little. Safari writes every piece
/// into a file of its own, and deletes them with the transaction. A private window of
/// Safari takes no blob and is asked with plain bytes, which it keeps in memory.
///
/// A browser that has not answered after `limit_ms` counts as one without room.
async fn make_sure_of_room(db_name: &str, bytes: u64, limit_ms: u32) -> Result<(), String> {
    let name = format!("openmls_frb_room:{db_name}");
    let pieces = ROOM * bytes / PIECE + 1;
    let factory = idb::Factory::new().map_err(|e| format!("Factory::new failed: {e}"))?;
    // The browser does these in turn. A browser that was killed may have left one,
    // and that would open without a question.
    let _ = factory.delete(&name);
    let asked = Asked { pieces, ..Asked::new(true, Err(MADE_AGAIN)) };
    let answer = ask_for(&name, Some(1), asked, Some(limit_ms)).await.map(drop);
    let _ = factory.delete(&name);
    answer.map_err(|refused| {
        let why = match refused {
            NotOpened::Held => "the browser did not say whether there is any".to_string(),
            refused => refused.into(),
        };
        let room = (pieces * PIECE).div_ceil(1 << 20);
        format!("it takes {room} MiB of free space for a while, and {why}")
    })
}

/// What a request for the database shares with the callbacks the browser runs
/// before it answers.
struct Asked {
    /// Make a database if there is none.
    new: bool,
    /// How many pieces of [`PIECE`] bytes a new one has to have room for.
    pieces: u64,
    /// Upgrades a database in an earlier format, or says why this request does
    /// not. Kept here and not in the callbacks: those of a transaction that is
    /// rolled back are never run, and would hold on to the key.
    cipher: RefCell<Result<Cipher, &'static str>>,
    /// There is no database, and none was made.
    missing: Cell<bool>,
    /// The database is being made or upgraded.
    begun: Cell<bool>,
    /// Nobody waits for the answer any more.
    given_up: Cell<bool>,
    /// The first reason for leaving the database as it was. The request itself
    /// is told no more than that it was aborted.
    refused: RefCell<Option<String>>,
}

/// Opens the database `name`. Without a `number` it is opened with the one it has.
async fn ask_for(
    name: &str,
    number: Option<u32>,
    asked: Asked,
    limit_ms: Option<u32>,
) -> Result<Connection, NotOpened> {
    let asked = Rc::new(asked);
    let mut request = idb::Factory::new()
        .map_err(|e| NotOpened::Failed(format!("Factory::new failed: {e}")))?
        .open(name, number)
        .map_err(|e| NotOpened::Failed(format!("Factory::open failed: {e}")))?;
    request.on_upgrade_needed({
        let (asked, name) = (asked.clone(), name.to_string());
        move |event| {
            let transaction = event.target().ok().and_then(|request| request.transaction());
            if let Err(error) = make_or_upgrade(&event, name, &asked) {
                asked.refuse(transaction.map(Into::into), error);
            }
        }
    });

    let opened = request.into_future();
    let opened = match limit_ms {
        None => opened.await,
        Some(ms) => match futures::future::select(opened, Box::pin(patience(ms))).await {
            Either::Left((opened, _)) => opened,
            // The upgrade may take as long as it needs, the question about room not.
            Either::Right((_, opened)) if asked.begun.get() && asked.pieces == 0 => opened.await,
            Either::Right((_, opened)) => {
                asked.given_up.set(true);
                asked.forget_the_key();
                wasm_bindgen_futures::spawn_local(async move {
                    if let Ok(database) = opened.await {
                        database.close();
                    }
                });
                return Err(NotOpened::Held);
            }
        },
    };
    asked.forget_the_key();
    opened.map(|database| Connection(database.into())).map_err(|e| {
        let refused = asked.refused.try_borrow_mut().ok().and_then(|mut refused| refused.take());
        match (refused, &e) {
            _ if asked.missing.get() => NotOpened::Missing,
            (Some(refused), _) => NotOpened::Failed(refused),
            (None, idb::Error::DomException(error)) if error.name() == "VersionError" => {
                NotOpened::Newer(error.message())
            }
            (None, _) => NotOpened::Failed(format!("open_request.await failed: {e}")),
        }
    })
}

impl Asked {
    fn new(new: bool, cipher: Result<Cipher, &'static str>) -> Self {
        Self {
            new,
            pieces: 0,
            cipher: RefCell::new(cipher),
            missing: Cell::default(),
            begun: Cell::default(),
            given_up: Cell::default(),
            refused: RefCell::default(),
        }
    }

    /// A callback that panicked may still hold it. Then it cannot be wiped.
    fn forget_the_key(&self) {
        if let Ok(mut cipher) = self.cipher.try_borrow_mut() {
            *cipher = Err("the upgrade is over");
        }
    }

    /// Puts the pieces into a new database, one over the other. Clears it then, and
    /// does not delete the one entry in it: Safari would forget the file it has made
    /// for a blob, and leave it.
    fn fill(&self, store: &IdbObjectStore, piece: &JsValue) -> Result<(), JsValue> {
        for _ in 0..self.pieces {
            store.put_with_key(piece, &0.into())?;
        }
        store.clear().map(drop)
    }

    /// Has the browser leave the database as it was, and keeps the reason.
    fn refuse(&self, transaction: Option<IdbTransaction>, reason: String) {
        self.refused.borrow_mut().get_or_insert(reason);
        if let Some(transaction) = transaction {
            let _ = transaction.abort();
        }
    }
}

/// What the browser runs when the database has a lower number than was asked
/// for, or none because it does not exist.
fn make_or_upgrade(
    event: &VersionChangeEvent,
    db_name: String,
    asked: &Rc<Asked>,
) -> Result<(), String> {
    if asked.given_up.get() {
        return Err("nobody waits for the database any more".to_string());
    }
    asked.begun.set(true);
    let found = event.old_version().map_err(|e| format!("old_version failed: {e}"))?;
    let transaction: IdbTransaction = event
        .target()
        .ok()
        .and_then(|request| request.transaction())
        .ok_or("the browser gave no transaction to upgrade the database in")?
        .into();

    // That there is no room can show only when the transaction ends, and only
    // the transaction is told so.
    let aborted = {
        let (asked, transaction) = (asked.clone(), transaction.clone());
        Closure::once_into_js(move || {
            let reason = transaction.error().map_or_else(
                || "it gave no reason".to_string(),
                |error| told(&error),
            );
            asked.refuse(None, format!("the browser left the database as it was: {reason}"));
        })
    };
    transaction.set_onabort(Some(aborted.unchecked_ref()));

    match found {
        0 if asked.new => {
            let store = event
                .database()
                .and_then(|database| database.create_object_store(STORE, ObjectStoreParams::new()))
                .map_err(|e| format!("create_object_store failed: {e}"))?;
            if asked.pieces > 0 { ask_for_room(store.into(), asked) } else { Ok(()) }
        }
        0 => {
            asked.missing.set(true);
            Err("there is none".to_string())
        }
        _ => {
            asked.cipher.borrow().as_ref().map_err(|why| why.to_string())?;
            let store = transaction
                .object_store(STORE)
                .map_err(|e| format!("object_store failed: {}", told(&e)))?;
            Rc::new(Upgrade {
                store,
                db_name,
                asked: asked.clone(),
                names: RefCell::default(),
                named: Cell::new(0),
            })
            .begin()
        }
    }
}

/// See [`make_sure_of_room`]. Puts one blob more than it asks for, to see whether the
/// browser takes any. Asks for nothing else before it is answered: a private window of
/// Safari loses track of its requests if it refuses a blob while another is under way.
fn ask_for_room(store: IdbObjectStore, asked: &Rc<Asked>) -> Result<(), String> {
    let failed = |e: JsValue| format!("a request about room failed: {}", told(&e));
    let bytes = Uint8Array::new_with_length(PIECE as u32);
    let blob = Blob::new_with_u8_array_sequence(&Array::of1(&bytes)).map_err(failed)?;

    let first = match store.put_with_key(&blob, &0.into()) {
        Err(error) if takes_no_blob(&error) => return asked.fill(&store, &bytes).map_err(failed),
        first => first.map_err(failed)?,
    };
    let answered = {
        let (asked, first) = (asked.clone(), first.clone());
        Closure::once_into_js(move |event: web_sys::Event| {
            let filled = match first.error().ok().flatten() {
                _ if asked.given_up.get() => Err("nobody waits for the answer any more".into()),
                None => asked.fill(&store, &blob),
                Some(error) if takes_no_blob(&error) => {
                    // After any other error the browser ends the transaction.
                    event.prevent_default();
                    asked.fill(&store, &bytes)
                }
                Some(_) => Ok(()),
            };
            if let Err(error) = filled {
                asked.refuse(Some(store.transaction()), failed(error));
            }
        })
    };
    first.set_onsuccess(Some(answered.unchecked_ref()));
    first.set_onerror(Some(answered.unchecked_ref()));
    Ok(())
}

/// Whether the browser refused a blob for being one, and not for want of room. Safari
/// does in a private window (WebKit bug 156347): up to version 18.3 `put` throws, and
/// later the request fails. It fails the same way when Safari cannot write the blob to
/// a full disk. The bytes may still pass then, because they are cleared before Safari
/// has to write them, and it is the upgrade that finds no room and is taken back.
fn takes_no_blob(error: &JsValue) -> bool {
    let name = error.dyn_ref().map(DomException::name);
    !matches!(name.as_deref(), Some("QuotaExceededError" | "AbortError"))
}

/// The upgrade from [`UNBOUND`] to [`BOUND`], as the callbacks of its one
/// transaction share it.
struct Upgrade {
    store: IdbObjectStore,
    db_name: String,
    asked: Rc<Asked>,
    /// The entries whose turn has not come.
    names: RefCell<std::vec::IntoIter<JsValue>>,
    /// How many entries the browser has named.
    named: Cell<usize>,
}

impl Upgrade {
    /// Checks the key against the version entry, as every release does, and
    /// then starts on the others. Databases of releases before 1.2.0 of the
    /// package have none, and there the first entry shows whether the key fits.
    fn begin(self: Rc<Self>) -> Result<(), String> {
        self.read(&Uint8Array::from(WASM_META_KEY), |upgrade, stored| {
            if let Some(stored) = stored {
                let version = upgrade.open(&stored, WASM_META_KEY)?;
                if ![UNBOUND, BOUND].iter().any(|known| *version == known.to_be_bytes()) {
                    return Err(format!("Corrupt schema version: {:?}", *version));
                }
            }
            let names = upgrade.store.get_all_keys();
            upgrade.ask(names, |upgrade, names| upgrade.start(Array::from(&names).to_vec()))
        })
    }

    fn start(self: &Rc<Self>, mut names: Vec<JsValue>) -> Result<(), String> {
        self.named.set(names.len());
        names.retain(|name| Uint8Array::new(name).to_vec() != WASM_META_KEY);
        self.names.replace(names.into_iter());
        self.next()
    }

    /// Asks for the next entry. The browser answers in the order it is asked, so
    /// by the time it does, the entry before is written and read back, and
    /// nothing is left that this one's new value would have to wait behind.
    fn next(self: &Rc<Self>) -> Result<(), String> {
        let Some(name) = self.names.borrow_mut().next() else { return self.finish() };
        self.read(&name.clone(), move |upgrade, stored| {
            let entry = Uint8Array::new(&name).to_vec();
            let value = upgrade.open(&stored.ok_or("an entry is gone")?, &entry)?;
            upgrade.write(&name, &entry, &value)?;
            upgrade.next()
        })
    }

    /// Every entry the browser has named is done. If it has named them all, the
    /// version entry may say so.
    fn finish(self: &Rc<Self>) -> Result<(), String> {
        self.ask(self.store.count(), |upgrade, count| {
            if count.as_f64() != Some(upgrade.named.get() as f64) {
                return Err("the browser did not name every entry".to_string());
            }
            let name = Uint8Array::from(WASM_META_KEY);
            upgrade.write(&name, WASM_META_KEY, &BOUND.to_be_bytes())
        })
    }

    /// Opens a value as the database holds it before the upgrade.
    fn open(&self, stored: &[u8], entry: &[u8]) -> Result<Zeroizing<Vec<u8>>, String> {
        let cipher = self.asked.cipher.borrow();
        cipher.as_ref().map_err(|why| why.to_string())?.open_old(stored, &self.db_name, entry)
    }

    /// Stores `value` in the new format and has it read back. If that is not what
    /// was written, no later request is answered any more.
    fn write(
        self: &Rc<Self>,
        name: &JsValue,
        entry: &[u8],
        value: &[u8],
    ) -> Result<(), String> {
        let place = place_of(&self.db_name, entry);
        let sealed = {
            let cipher = self.asked.cipher.borrow();
            let cipher = cipher.as_ref().map_err(|why| why.to_string())?;
            let sealed = cipher.seal(value, &place)?;
            if cipher.open(&sealed, &place).is_none_or(|opened| *opened != value) {
                return Err("an entry did not open again after it was encrypted".to_string());
            }
            sealed
        };
        self.store
            .put_with_key(&Uint8Array::from(&sealed[..]), name)
            .map_err(|e| format!("put failed: {}", told(&e)))?;
        self.read(name, move |_, stored| {
            if stored.as_ref() != Some(&sealed) {
                return Err("the browser did not keep an entry as it was written".to_string());
            }
            Ok(())
        })
    }

    fn read(
        self: &Rc<Self>,
        name: &JsValue,
        then: impl FnOnce(Rc<Self>, Option<Vec<u8>>) -> Result<(), String> + 'static,
    ) -> Result<(), String> {
        self.ask(self.store.get(name), |upgrade, value| {
            then(upgrade, (!value.is_undefined()).then(|| Uint8Array::new(&value).to_vec()))
        })
    }

    /// Runs `then` with the answer to a request. Whatever goes wrong in it ends
    /// the upgrade. So does a request that fails, by the browser's own rules.
    fn ask(
        self: &Rc<Self>,
        request: Result<IdbRequest, JsValue>,
        then: impl FnOnce(Rc<Self>, JsValue) -> Result<(), String> + 'static,
    ) -> Result<(), String> {
        let failed = |e: JsValue| format!("a request to the database failed: {}", told(&e));
        let request = request.map_err(failed)?;
        let (upgrade, answered) = (self.clone(), request.clone());
        let callback = Closure::once_into_js(move || {
            let done = answered.result().map_err(failed);
            if let Err(error) = done.and_then(|answer| then(upgrade.clone(), answer)) {
                upgrade.asked.refuse(Some(upgrade.store.transaction()), error);
            }
        });
        request.set_onsuccess(Some(callback.unchecked_ref()));
        Ok(())
    }
}

/// An error of the browser's, in its own words.
fn told(error: &JsValue) -> String {
    error.dyn_ref::<DomException>().map_or_else(
        || format!("{error:?}"),
        |error| format!("{}: {}", error.name(), error.message()),
    )
}

/// Waits for `ms` in ten parts. After a device has slept, whatever was due in the
/// meantime comes at once, and with a single timer that would be the end of the
/// wait before the browser has had a chance to answer.
async fn patience(ms: u32) {
    for _ in 0..10 {
        sleep(ms / 10).await;
    }
}

async fn sleep(ms: u32) {
    let promise = js_sys::Promise::new(&mut |resolve, _| {
        if let Some(window) = web_sys::window() {
            let ms = i32::try_from(ms).unwrap_or(i32::MAX);
            let _ = window.set_timeout_with_callback_and_timeout_and_arguments_0(&resolve, ms);
        }
    });
    let _ = wasm_bindgen_futures::JsFuture::from(promise).await;
}

#[cfg(test)]
mod web_tests;
