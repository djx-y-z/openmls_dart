//! A database of openmls 5.0.0 or earlier has to come through the upgrade whole,
//! or stay as it is and in use. `web_tests.js` is the other side of these tests:
//! it knows both formats and none of this crate's code.

use super::*;
use crate::api::config::MlsGroupConfig;
use crate::api::engine::MlsEngine;
use crate::api::keys::{MlsSignatureKeyPair, serialize_signer};
use crate::encrypted_db::{EncryptedDb, StorageUpdates, wasm_import_key};
use wasm_bindgen_futures::JsFuture;
use wasm_bindgen_test::{wasm_bindgen_test, wasm_bindgen_test_configure};

wasm_bindgen_test_configure!(run_in_browser);

const KEY: [u8; 32] = [7; 32];

type Rows = Vec<(Vec<u8>, Vec<u8>)>;

/// Calls a function of `web_tests.js`.
async fn try_peer(function: &str, given: &[JsValue]) -> Result<JsValue, String> {
    let peer = js_sys::eval(include_str!("web_tests.js")).expect("the script");
    let called = Reflect::get(&peer, &function.into())
        .expect("a function of the script")
        .unchecked_into::<Function>()
        .apply(&peer, &given.iter().collect());
    let promise = called.map(|answer| js_sys::Promise::resolve(&answer));
    match promise {
        Ok(promise) => JsFuture::from(promise).await,
        Err(error) => Err(error),
    }
    .map_err(|error| told(&error))
}

async fn peer(function: &str, given: &[JsValue]) -> JsValue {
    try_peer(function, given).await.unwrap_or_else(|error| panic!("{function}: {error}"))
}

fn bytes(bytes: &[u8]) -> JsValue {
    Uint8Array::from(bytes).into()
}

fn to_js(rows: &Rows) -> JsValue {
    let row = |(entry, value): &(Vec<u8>, Vec<u8>)| Array::of2(&bytes(entry), &bytes(value));
    rows.iter().map(row).collect::<Array>().into()
}

/// Has the peer write a database of format `number`.
async fn make(name: &str, rows: &Rows, number: u32, versioned: bool) {
    peer("make", &[name.into(), bytes(&KEY), to_js(rows), number.into(), versioned.into()]).await;
}

/// What the peer reads: the number, and every entry but the version entry, which
/// has to say the same.
async fn read(name: &str) -> (u32, Rows) {
    let read = Array::from(&peer("read", &[name.into(), bytes(&KEY)]).await);
    let number = read.get(0).as_f64().expect("a number") as u32;
    let mut rows: Rows = Array::from(&read.get(1))
        .iter()
        .map(|row| {
            let part = |at| Uint8Array::new(&Array::from(&row).get(at)).to_vec();
            (part(0), part(1))
        })
        .collect();
    let version = rows.iter().position(|(entry, _)| entry == WASM_META_KEY).expect("a version entry");
    assert_eq!(rows.remove(version).1, number.to_be_bytes(), "the version entry");
    (number, rows)
}

async fn raw(name: &str) -> String {
    peer("raw", &[name.into()]).await.as_string().expect("text")
}

/// No write may wait behind another request: see the head of `web_upgrade.rs`.
async fn assert_no_write_had_to_wait(name: &str) {
    assert_eq!(peer("behind", &[name.into()]).await, 0, "writes that waited");
}

async fn open(name: &str) -> Result<EncryptedDb, String> {
    EncryptedDb::open(name.to_string(), KEY.to_vec()).await
}

/// What `open` begins with, with a limit of the test's own.
async fn upgrade(name: &str, limit_ms: u32) -> Result<Connection, NotOpened> {
    let key = wasm_import_key(&KEY).await.expect("a key");
    open_or_upgrade(name, &key, Ok(Cipher::new(&KEY).expect("a key")), limit_ms).await
}

/// The request that `upgrade` ends with, and nothing before it.
async fn request_upgrade(name: &str, limit_ms: u32) -> Result<Connection, NotOpened> {
    let cipher = Cipher::new(&KEY).expect("a key");
    ask_for(name, Some(BOUND), Asked::new(true, Ok(cipher)), Some(limit_ms)).await
}

async fn open_with_another_key(name: &str) -> String {
    let opened = EncryptedDb::open(name.to_string(), vec![9; 32]).await;
    opened.err().expect("another key must not open the database")
}

async fn rows_of(db: &EncryptedDb) -> Result<Rows, String> {
    let mut rows = db.load_for_group(b"").await?;
    rows.sort();
    Ok(rows)
}

async fn save(db: &EncryptedDb, entry: &[u8], value: &[u8]) -> Result<(), String> {
    let updates =
        StorageUpdates { upserts: vec![(entry.to_vec(), value.to_vec())], deletes: Vec::new() };
    db.save_updates(updates, None).await
}

fn unique(what: &str) -> String {
    format!("openmls_frb_test_{what}_{}", js_sys::Math::random())
}

/// Entries of the given sizes, with names no text could have.
fn rows(sizes: &[usize]) -> Rows {
    let row = |(at, size): (usize, &usize)| {
        let entry = [b"Tree".as_slice(), &(at as u32).to_be_bytes(), &[0xff, 0x00]].concat();
        (entry, (0..*size).map(|byte| (byte * 7 + at) as u8).collect())
    };
    sizes.iter().enumerate().map(row).collect()
}

/// An engine that had to leave the database in the old format.
async fn open_without_upgrading(name: &str) -> EncryptedDb {
    peer("fault", &[name.into(), "versionchange".into(), "throws".into(), 1.into()]).await;
    let db = open(name).await.expect("opens all the same");
    peer("heal", &[name.into()]).await;
    assert_eq!(db.format(), UNBOUND);
    db
}

/// Values of every kind of size: none, around a block of the cipher, over the 64 KiB
/// from which Chrome keeps a value in a file of its own and over the megabyte from
/// which Firefox does, and many of them.
#[wasm_bindgen_test]
async fn an_upgraded_database_holds_what_it_held() {
    let sizes = [vec![0, 1, 15, 16, 17, 4096, 65_536, 70_000, 1_500_000], vec![50; 80]].concat();
    for (rows, versioned) in [
        (rows(&sizes), true),
        (rows(&sizes), false),
        (rows(&[10]), true),
        (Vec::new(), true),
        (Vec::new(), false),
    ] {
        let name = unique("имя \u{1f511} базы");
        make(&name, &rows, UNBOUND, versioned).await;
        let db = open(&name).await.expect("opens");
        assert_eq!(db.format(), BOUND);
        assert_eq!(rows_of(&db).await.expect("reads"), rows);
        assert_eq!(read(&name).await, (BOUND, rows.clone()));

        // It works on, and the next engine finds nothing left to do.
        save(&db, b"Tree", b"new").await.expect("saves");
        assert_no_write_had_to_wait(&name).await;
        let before = raw(&name).await;
        let with_new = [vec![(b"Tree".to_vec(), b"new".to_vec())], rows].concat();
        assert_eq!(rows_of(&open(&name).await.expect("opens again")).await, Ok(with_new.clone()));
        assert_eq!(raw(&name).await, before);
        assert_eq!(read(&name).await, (BOUND, with_new));
        peer("drop", &[name.into()]).await;
    }
}

/// Every request of the upgrade goes wrong in turn, in every way one can: it
/// throws, it fails, somebody aborts the transaction, the browser reads or writes
/// something else than it was told to, and Rust panics over the answer. The
/// database has to stay as it was to the last byte, and the engine has to work on
/// it as openmls 5.0.0 would. The next engine upgrades it.
#[wasm_bindgen_test]
async fn an_upgrade_that_fails_anywhere_changes_nothing() {
    let rows = rows(&[40, 0, 100]);
    let with_new = [vec![(b"Tree".to_vec(), b"new".to_vec())], rows.clone()].concat();
    for kind in ["throws", "fails", "aborts", "lies", "panics"] {
        for at in 1.. {
            let what = format!("request {at} {kind}");
            let name = unique("fault");
            make(&name, &rows, UNBOUND, true).await;
            let before = raw(&name).await;

            peer("fault", &[name.as_str().into(), "versionchange".into(), kind.into(), at.into()]).await;
            let db = open(&name).await.unwrap_or_else(|error| panic!("{what}: {error}"));
            let requests = peer("heal", &[name.as_str().into()]).await.as_f64().expect("a number");
            if requests < f64::from(at) {
                // The version entry, the names, three requests for each entry, the
                // count, and the new version entry.
                assert_eq!((requests, db.format()), (3.0 * 3.0 + 5.0, BOUND), "{what}");
                break;
            }
            // Nothing asks what `put` answers, so nothing can stumble over it.
            if (kind, db.format()) == ("panics", BOUND) {
                assert_eq!(read(&name).await, (BOUND, rows.clone()), "{what}");
                continue;
            }

            assert_eq!(db.format(), UNBOUND, "{what}");
            assert_eq!(raw(&name).await, before, "{what}");
            assert_eq!(rows_of(&db).await.as_ref(), Ok(&rows), "{what}");
            save(&db, b"Tree", b"new").await.unwrap_or_else(|error| panic!("{what}: {error}"));
            assert_eq!(read(&name).await, (UNBOUND, with_new.clone()), "{what}");

            let db = open(&name).await.unwrap_or_else(|error| panic!("{what}, then: {error}"));
            assert_eq!(db.format(), BOUND, "{what}");
            assert_eq!(rows_of(&db).await.as_ref(), Ok(&with_new), "{what}");
            assert_eq!(read(&name).await, (BOUND, with_new.clone()), "{what}");
            peer("drop", &[name.into()]).await;
        }
    }
}

/// What can go wrong before the upgrade does: any request with which it looks at the
/// entries. An entry that does not open, for one, is found before the first write.
#[wasm_bindgen_test]
async fn an_upgrade_looks_before_it_writes() {
    let rows = rows(&[40, 0, 100]);
    for kind in ["throws", "aborts", "lies"] {
        // The names, and then every entry. With a name less it still finds no fault.
        for at in if kind == "lies" { 2 } else { 1 }..=1 + rows.len() as u32 + 1 {
            let what = format!("request {at} {kind}");
            let name = unique("look");
            make(&name, &rows, UNBOUND, true).await;
            let before = raw(&name).await;
            peer("upgrades", &[name.as_str().into()]).await;

            peer("fault", &[name.as_str().into(), "readonly".into(), kind.into(), at.into()]).await;
            let db = open(&name).await.unwrap_or_else(|error| panic!("{what}: {error}"));
            peer("heal", &[name.as_str().into()]).await;
            assert_eq!(db.format(), UNBOUND, "{what}");
            assert_eq!(peer("upgrades", &[name.as_str().into()]).await, 0, "{what}");
            assert_eq!(raw(&name).await, before, "{what}");
            assert_eq!(rows_of(&db).await.as_ref(), Ok(&rows), "{what}");
            assert_eq!(open(&name).await.expect("upgrades").format(), BOUND, "{what}");
            peer("drop", &[name.into()]).await;
        }
    }
}

/// Where the browser would not let the site store as much as the upgrade takes, it
/// does not begin: what it left behind would take the room of ordinary calls. One that
/// takes no blob can be asked as well.
///
/// Only the browser's own limit shows that the question is the right one, and no test
/// here can set that.
#[wasm_bindgen_test]
async fn an_upgrade_without_room_does_not_begin() {
    let rows = rows(&[40, 500_000]);
    let faults = [("throws", 1), ("aborts", 1), ("throws", 2), ("aborts", 9)];
    for (blobs, (kind, at)) in
        ["stored", "fail", "throw"].into_iter().flat_map(|blobs| faults.map(|fault| (blobs, fault)))
    {
        let what = format!("blobs: {blobs}, request {at} {kind}");
        let name = unique("room");
        let room = format!("openmls_frb_room:{name}");
        make(&name, &rows, UNBOUND, true).await;
        // What a browser leaves that was killed while it was being asked.
        make(&room, &Vec::new(), 1, false).await;
        let before = raw(&name).await;
        for name in [&name, &room] {
            peer("upgrades", &[name.as_str().into()]).await;
        }

        peer("blobs", &[blobs.into()]).await;
        peer("fault", &[room.as_str().into(), "versionchange".into(), kind.into(), at.into()]).await;
        let refused = open(&name).await;
        peer("heal", &[room.as_str().into()]).await;
        let left = raw(&name).await;
        let begun = peer("upgrades", &[name.as_str().into()]).await;
        peer("upgrades", &[room.as_str().into()]).await;
        let upgraded = open(&name).await;
        peer("blobs", &["stored".into()]).await;

        let db = refused.unwrap_or_else(|error| panic!("{what}: {error}"));
        assert_eq!(db.format(), UNBOUND, "{what}");
        assert_eq!(begun, 0, "{what}");
        assert_eq!(left, before, "{what}");
        let db = upgraded.unwrap_or_else(|error| panic!("{what}: {error}"));
        assert_eq!(db.format(), BOUND, "{what}");
        // One to see whether the browser takes it, eight pieces of a quarter of a
        // MiB for four times this, and one request that clears them.
        assert_eq!(peer("upgrades", &[room.as_str().into()]).await, 10, "{what}");
        assert_there_is_none(&room).await;
    }
}

/// The upgrade can wait until the next time, so a browser that does not say whether
/// there is room keeps no application waiting for longer than the limit. An answer
/// that comes after that leads to nothing more.
#[wasm_bindgen_test]
async fn a_question_about_room_without_an_answer_is_given_up() {
    let rows = rows(&[40, 100]);
    // The one blob, the one piece and the clearing, or just the blob.
    for (kind, requests) in [("lasts", 3), ("late", 1)] {
        let name = unique("silent");
        let room = format!("openmls_frb_room:{name}");
        make(&name, &rows, UNBOUND, true).await;
        let before = raw(&name).await;
        peer("fault", &[room.as_str().into(), "versionchange".into(), kind.into(), 1.into()]).await;
        let healed = async {
            peer("wait", &[1500.into()]).await;
            peer("heal", &[room.as_str().into()]).await;
            peer("wait", &[200.into()]).await;
        };
        let given_up = upgrade(&name, 500);
        let (given_up, ()) = futures::future::join(given_up, healed).await;
        let error = given_up.err().map(String::from).expect("no upgrade");
        assert!(error.contains("the browser did not say whether there is any"), "{kind}: {error}");
        assert_eq!(raw(&name).await, before, "{kind}");
        assert_eq!(peer("upgrades", &[room.as_str().into()]).await, requests, "{kind}");

        assert_eq!(open(&name).await.expect("opens").format(), BOUND, "{kind}");
        assert_eq!(read(&name).await, (BOUND, rows.clone()), "{kind}");
        assert_there_is_none(&room).await;
    }
}

/// Nothing known leaves a database half upgraded. If something does all the same,
/// all of it can still be read and written, and the next upgrade completes it.
#[wasm_bindgen_test]
async fn a_half_upgraded_database_is_not_lost() {
    let rows = rows(&[40, 0, 100]);
    let with_new = [vec![(b"Tree".to_vec(), b"new".to_vec())], rows.clone()].concat();
    let names: Vec<&[u8]> = rows.iter().map(|(entry, _)| &entry[..]).chain([WASM_META_KEY]).collect();
    for done in [&names[..1], &names[1..3], &names[..3], &names[3..], &names[..]] {
        let name = unique("half");
        make(&name, &rows, UNBOUND, true).await;
        let given = done.iter().map(|entry| bytes(entry)).collect::<Array>();
        assert_eq!(peer("bind", &[name.as_str().into(), bytes(&KEY), given.into()]).await, done.len());

        let before = raw(&name).await;
        let db = open_without_upgrading(&name).await;
        assert_eq!(rows_of(&db).await.as_ref(), Ok(&rows));
        assert_eq!(raw(&name).await, before);
        save(&db, b"Tree", b"new").await.expect("saves");
        assert_eq!(rows_of(&db).await.as_ref(), Ok(&with_new));

        let db = open(&name).await.expect("upgrades");
        assert_eq!((db.format(), rows_of(&db).await.as_ref()), (BOUND, Ok(&with_new)));
        assert_eq!(read(&name).await, (BOUND, with_new.clone()));
        peer("drop", &[name.into()]).await;
    }
}

/// The browser saves the upgrade and says that it failed. The database is as good
/// as any other upgraded one.
#[wasm_bindgen_test]
async fn an_upgrade_whose_answer_got_lost_counts() {
    let (name, rows) = (unique("answer"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    peer("fault", &[name.as_str().into(), "versionchange".into(), "closes".into(), 1.into()]).await;
    let db = open(&name).await.expect("opens");
    peer("heal", &[name.as_str().into()]).await;
    assert_eq!((db.format(), rows_of(&db).await.as_ref()), (BOUND, Ok(&rows)));
    assert_eq!(read(&name).await, (BOUND, rows));
}

/// Chrome 109 gives a database the number of a large upgrade for a while after it has
/// begun to take that back. An engine that believed the number would take the old
/// entries for those of another key. Two things were seen there: the second request
/// got the right number, or only one after a break did. A slower device may need a
/// longer one.
const LAGS: [(u32, bool); 5] =
    [(0, true), (15, true), (120, true), (0, false), (15, false)];

async fn lag(name: &str, gap: u32, now: bool) {
    peer("lag", &[name.into(), gap.into(), now.into()]).await;
}

/// Whether the browser had given up on the wrong number by itself.
async fn lagged(name: &str) -> bool {
    peer("lags", &[name.into()]).await == false
}

/// The upgrade fails when all entries are written, and the browser is slow to take
/// it back. The engine goes on in the old format as after any other failure.
#[wasm_bindgen_test]
async fn a_failed_upgrade_that_is_slowly_taken_back_is_no_upgrade() {
    let rows = rows(&[40, 100]);
    let mut wrong = Vec::new();
    for (gap, versioned) in LAGS {
        let name = unique("lag");
        make(&name, &rows, UNBOUND, versioned).await;
        let before = raw(&name).await;
        lag(&name, gap, false).await;
        let count = 2 + 3 * rows.len() as u32 + 1;
        peer("fault", &[name.as_str().into(), "versionchange".into(), "throws".into(), count.into()]).await;
        let opened = open(&name).await;
        peer("heal", &[name.as_str().into()]).await;
        let lagged = lagged(&name).await;
        let went = match opened {
            Ok(db) => Ok((db.format(), rows_of(&db).await)),
            Err(error) => Err(error),
        };
        if (&went, lagged) != (&Ok((UNBOUND, Ok(rows.clone()))), true) {
            wrong.push(format!("{gap} {versioned}: {went:?} {lagged}"));
        }
        assert_eq!(raw(&name).await, before, "{gap} {versioned}");
        assert_eq!(open(&name).await.expect("upgrades").format(), BOUND, "{gap} {versioned}");
        assert_eq!(read(&name).await, (BOUND, rows.clone()), "{gap} {versioned}");
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// The page is loaded again in the middle of the upgrade, and its new engine comes
/// while the browser still takes that back. It upgrades the database.
#[wasm_bindgen_test]
async fn an_upgrade_of_another_page_that_is_taken_back_is_done_again() {
    let rows = rows(&[40, 100]);
    let mut wrong = Vec::new();
    for (gap, versioned) in LAGS {
        let name = unique("lag_again");
        make(&name, &rows, UNBOUND, versioned).await;
        lag(&name, gap, true).await;
        let opened = open(&name).await;
        let lagged = lagged(&name).await;
        let went = match opened {
            Ok(db) => Ok((db.format(), rows_of(&db).await)),
            Err(error) => Err(error),
        };
        if (&went, lagged) != (&Ok((BOUND, Ok(rows.clone()))), true) {
            wrong.push(format!("{gap} {versioned}: {went:?} {lagged}"));
        }
        assert_eq!(open(&name).await.expect("opens").format(), BOUND, "{gap} {versioned}");
        assert_eq!(read(&name).await, (BOUND, rows.clone()), "{gap} {versioned}");
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// The same with an engine that works in the old format. It stays there.
#[wasm_bindgen_test]
async fn an_engine_in_the_old_format_follows_no_upgrade_that_is_taken_back() {
    let rows = rows(&[40, 100]);
    let mut wrong = Vec::new();
    for (gap, versioned) in LAGS {
        let name = unique("lag_old");
        make(&name, &rows, UNBOUND, versioned).await;
        let db = open_without_upgrading(&name).await;
        lag(&name, gap, true).await;
        let read = rows_of(&db).await;
        let lagged = lagged(&name).await;
        let went = (read, db.format(), save(&db, &rows[0].0, &rows[0].1).await);
        if (&went, lagged) != (&(Ok(rows.clone()), UNBOUND, Ok(())), true) {
            wrong.push(format!("{gap} {versioned}: {went:?} {lagged}"));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// If the number stays wrong, no engine works with the database, and the error says
/// that nothing is lost. After "decrypt failed" an application might delete it.
#[wasm_bindgen_test]
async fn a_number_that_is_not_taken_back_is_no_other_key() {
    let (name, rows) = (unique("lag_on"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let before = raw(&name).await;
    let old = open_without_upgrading(&name).await;
    peer("hurry", &[true.into()]).await;
    lag(&name, 1_000_000, false).await;
    peer("fault", &[name.as_str().into(), "versionchange".into(), "throws".into(), 9.into()]).await;
    let failed = open(&name).await;
    peer("heal", &[name.as_str().into()]).await;
    let (new, read) = (open(&name).await, rows_of(&old).await);
    peer("hurry", &[false.into()]).await;
    assert!(!lagged(&name).await);
    for error in [failed.err(), new.err(), read.err()] {
        let error = error.expect("a number that its entries are behind");
        assert!(error.contains("Nothing in it has changed"), "{error}");
    }

    assert_eq!(raw(&name).await, before);
    assert_eq!((rows_of(&old).await.as_ref(), old.format()), (Ok(&rows), UNBOUND));
    assert_eq!(open(&name).await.expect("opens").format(), BOUND);
    assert_eq!(self::read(&name).await, (BOUND, rows));
}

/// Without a cipher that agrees with the browser's there is no upgrade, and that is
/// all. A new database does not need one.
#[wasm_bindgen_test]
async fn a_cipher_that_disagrees_with_the_browsers_upgrades_nothing() {
    let (name, rows) = (unique("disagree"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let before = raw(&name).await;
    for (name, format, rows) in [(name, UNBOUND, rows), (unique("new"), BOUND, Vec::new())] {
        // The browser's own value first, and then the cipher's.
        let end: Function = peer("refuse", &[2.into()]).await.unchecked_into();
        let db = open(&name).await;
        end.call0(&JsValue::NULL).expect("the end of it");
        let db = db.expect("opens");
        assert_eq!((db.format(), rows_of(&db).await), (format, Ok(rows)));
        if format == UNBOUND {
            assert_eq!(raw(&name).await, before);
            assert_eq!(open(&name).await.expect("upgrades").format(), BOUND);
        }
    }
}

/// Another key changes nothing either, and does not shut the right one out: not
/// even where there is no version entry to tell the two apart.
#[wasm_bindgen_test]
async fn another_key_changes_nothing() {
    let rows = rows(&[40, 100]);
    for (number, versioned) in
        [(UNBOUND, true), (UNBOUND, false), (BOUND, true), (BOUND, false)]
    {
        let name = unique("key");
        make(&name, &rows, number, versioned).await;
        let before = raw(&name).await;
        let error = open_with_another_key(&name).await;
        assert!(error.contains("decrypt failed"), "{number} {versioned}: {error}");
        assert_eq!(raw(&name).await, before, "{number} {versioned}");

        assert_eq!(rows_of(&open(&name).await.expect("opens")).await.as_ref(), Ok(&rows));
        assert_eq!(read(&name).await, (BOUND, rows.clone()));
        peer("drop", &[name.into()]).await;
    }
}

/// Without Web Locks, another account's engine can write the version entry of a new
/// database right after this one has looked for it.
#[wasm_bindgen_test]
async fn a_version_entry_that_comes_late_counts() {
    let name = unique("late");
    open(&name).await.expect("a new one");
    let before = raw(&name).await;
    // An engine looks for it twice: for the format, and for the key.
    for at in [1, 2] {
        peer("fault", &[name.as_str().into(), "readonly".into(), "misses".into(), at.into()]).await;
        let error = open_with_another_key(&name).await;
        peer("heal", &[name.as_str().into()]).await;
        assert!(error.contains("decrypt failed"), "{at}: {error}");
        assert_eq!(raw(&name).await, before, "{at}");
    }
}

/// The two tabs of a browser that starts again with both open. Without Web Locks
/// both look at the database at the same time, and both want to upgrade it.
#[wasm_bindgen_test]
async fn two_engines_that_start_at_once_upgrade_once() {
    let rows = rows(&[40, 100]);
    for locks in [true, false] {
        let name = unique("two");
        make(&name, &rows, UNBOUND, true).await;
        peer("upgrades", &[name.as_str().into()]).await;

        peer("locks", &[locks.into()]).await;
        let (first, second) = futures::future::join(open(&name), open(&name)).await;
        peer("locks", &[true.into()]).await;
        for db in [first.expect("first"), second.expect("second")] {
            assert_eq!(db.format(), BOUND, "{locks}");
            assert_eq!(rows_of(&db).await.as_ref(), Ok(&rows), "{locks}");
        }
        assert_eq!(read(&name).await, (BOUND, rows.clone()), "{locks}");
        // What one upgrade asks for: the version, the names, three requests for each
        // entry, how many there are, and the new version, read back.
        let requests = peer("upgrades", &[name.as_str().into()]).await;
        assert_eq!(requests, 2 + 3 * rows.len() as u32 + 3, "{locks}");
        assert_there_is_none(&format!("openmls_frb_room:{name}")).await;
    }
}

/// An engine that had to stay in the old format, and then another tab upgrades the
/// database. A call that is in the middle of it saves nothing, and later ones go on.
#[wasm_bindgen_test]
async fn an_engine_in_the_old_format_follows_an_upgrade() {
    let (name, rows) = (unique("follow"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let behind = open_without_upgrading(&name).await;
    let purging = open_without_upgrading(&name).await;
    assert_eq!(rows_of(&behind).await.as_ref(), Ok(&rows));

    assert_eq!(open(&name).await.expect("upgrades").format(), BOUND);
    let before = raw(&name).await;
    let error = save(&behind, b"Tree", b"of before").await.expect_err("saved over the upgrade");
    assert!(error.contains("Another tab has upgraded the database"), "{error}");
    let nothing = StorageUpdates { upserts: Vec::new(), deletes: vec![rows[0].0.clone()] };
    let error = purging.save_updates_and_purge_group(nothing, b"x").await.expect_err("purged");
    assert!(error.contains("Another tab has upgraded the database"), "{error}");
    assert_eq!(raw(&name).await, before);

    assert_eq!(rows_of(&behind).await.as_ref(), Ok(&rows));
    assert_eq!(behind.format(), BOUND);
    save(&behind, b"Tree", b"of after").await.expect("saves");
    let with_new = [vec![(b"Tree".to_vec(), b"of after".to_vec())], rows].concat();
    assert_eq!(read(&name).await, (BOUND, with_new));
}

/// The browser upgrades nothing while a connection is open, and a request for that
/// cannot be taken back. One nobody waits for any more must change nothing when its
/// turn comes.
#[wasm_bindgen_test]
async fn an_upgrade_that_has_to_wait_is_given_up_and_done_later() {
    let (name, rows) = (unique("held"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let before = raw(&name).await;

    let held = peer("hold", &[name.as_str().into()]).await;
    let given_up = upgrade(&name, 2000).await;
    assert!(matches!(given_up, Err(NotOpened::Held)));
    peer("release", &[held, 0.into()]).await;
    peer("wait", &[200.into()]).await;
    assert_eq!(raw(&name).await, before);

    // One that is closed in time only holds it up.
    let held = peer("hold", &[name.as_str().into()]).await;
    peer("release", &[held, 200.into()]).await;
    assert_eq!(open(&name).await.expect("opens").format(), BOUND);
    assert_eq!(read(&name).await, (BOUND, rows));

    // Nor does a request nobody waits for make a database that is gone by then.
    let held = peer("hold", &[name.as_str().into()]).await;
    let dropped = try_peer("drop", &[name.as_str().into()]).await;
    assert!(dropped.is_err(), "the deletion has to wait for the connection");
    let given_up = request_upgrade(&name, 200).await;
    assert!(matches!(given_up, Err(NotOpened::Held)));
    peer("release", &[held, 0.into()]).await;
    peer("wait", &[200.into()]).await;
    assert_there_is_none(&name).await;
}

async fn assert_there_is_none(name: &str) {
    let opened = ask_for(name, None, Asked::new(false, Err(MADE_AGAIN)), Some(1000)).await;
    let error = opened.err().map(String::from).expect("there should be no database");
    assert_eq!(error, DELETED);
}

/// Other code in the page has the database open and closes it for nobody. An upgrade
/// would have to wait for that. One that does not come about does not, and the engine
/// works in the old format.
#[wasm_bindgen_test]
async fn a_connection_of_other_code_does_not_stop_the_old_format() {
    let (name, rows) = (unique("foreign"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let room = format!("openmls_frb_room:{name}");
    let held = peer("hold", &[name.as_str().into()]).await;
    peer("fault", &[room.as_str().into(), "versionchange".into(), "throws".into(), 1.into()]).await;
    let opened = open(&name).await;
    peer("heal", &[room.as_str().into()]).await;
    let db = opened.expect("opens in the old format");
    assert_eq!((db.format(), rows_of(&db).await), (UNBOUND, Ok(rows)));
    peer("release", &[held, 0.into()]).await;
}

/// A device sleeps for longer than the limit, and the browser can answer only a
/// moment after it is awake again. By then the limit must not be used up.
#[wasm_bindgen_test]
async fn a_device_that_slept_does_not_use_up_the_limit() {
    let (name, rows) = (unique("sleep"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let held = peer("hold", &[name.as_str().into()]).await;
    let opened = request_upgrade(&name, 1000);
    let slept = async {
        peer("stall", &[1200.into()]).await;
        peer("release", &[held, 100.into()]).await;
    };
    let (opened, ()) = futures::future::join(opened, slept).await;
    opened.map(drop).expect("upgraded");
    assert_eq!(read(&name).await, (BOUND, rows));
}

/// The limit is for the wait. An upgrade that has begun may take as long as it needs.
#[wasm_bindgen_test]
async fn an_upgrade_that_has_begun_is_not_given_up() {
    let (name, rows) = (unique("slow"), rows(&[40; 12]));
    make(&name, &rows, UNBOUND, true).await;
    peer("fault", &[name.as_str().into(), "versionchange".into(), "drags".into(), 1.into()]).await;
    // The browser lets a timer in between any two answers of 40 ms, and the limit is
    // ten of them long: over after ten of the forty.
    let opened = request_upgrade(&name, 200).await;
    opened.map(drop).expect("upgraded");
    peer("heal", &[name.as_str().into()]).await;
    assert_eq!(read(&name).await, (BOUND, rows));
}

/// Why the browser would not do it is in the error, which the console shows.
#[wasm_bindgen_test]
async fn a_failed_upgrade_names_the_browsers_reason() {
    let name = unique("reason");
    make(&name, &rows(&[40]), UNBOUND, true).await;
    peer("fault", &[name.as_str().into(), "versionchange".into(), "fails".into(), 3.into()]).await;
    let refused = upgrade(&name, 1000).await;
    peer("heal", &[name.as_str().into()]).await;
    let error = refused.err().map(String::from).expect("no upgrade");
    assert!(error.contains("left the database as it was: ConstraintError"), "{error}");
}

/// What the upgrade is for: a value does not open in another entry's place, nor in
/// another database's. One of the old format, which would, opens in none.
#[wasm_bindgen_test]
async fn a_value_opens_in_its_own_place_only() {
    let (name, rows) = (unique("place"), rows(&[40, 40]));
    make(&name, &rows, UNBOUND, true).await;
    let db = open(&name).await.expect("opens");

    for versioned in [true, false] {
        let old = unique("place_old");
        make(&old, &rows, UNBOUND, versioned).await;
        peer("copy", &[old.as_str().into(), old.as_str().into(), BOUND.into()]).await;
        peer("hurry", &[true.into()]).await;
        let opened = open(&old).await;
        peer("hurry", &[false.into()]).await;
        let error = opened.err().expect("values for no place");
        assert!(error.contains("still be taking back an upgrade"), "{error}");
    }

    // One value from before the upgrade, put back into the upgraded database.
    let mixed = unique("place_mixed");
    make(&mixed, &rows, UNBOUND, true).await;
    let given = Array::of2(&bytes(WASM_META_KEY), &bytes(&rows[0].0));
    peer("bind", &[mixed.as_str().into(), bytes(&KEY), given.into()]).await;
    peer("copy", &[mixed.as_str().into(), mixed.as_str().into(), BOUND.into()]).await;
    let opened = open(&mixed).await.expect("its version entry is right");
    let error = rows_of(&opened).await.expect_err("a value for no place");
    assert!(error.contains("decrypt failed"), "{error}");

    let copied = unique("place_copy");
    peer("copy", &[name.as_str().into(), copied.as_str().into(), BOUND.into()]).await;
    let error = open(&copied).await.err().expect("a copy under another name");
    assert!(error.contains("decrypt failed"), "{error}");

    let move_value = |from: &[u8], to: &[u8]| [name.as_str().into(), bytes(from), bytes(to)];
    peer("move", &move_value(&rows[0].0, &rows[1].0)).await;
    let error = rows_of(&db).await.expect_err("another entry's value");
    assert!(error.contains("decrypt failed"), "{error}");
    peer("move", &move_value(&rows[0].0, WASM_META_KEY)).await;
    let error = open(&name).await.err().expect("another entry's value as the version");
    assert!(error.contains("decrypt failed"), "{error}");
}

/// In the old format it does open, so what the version entry says has to be right.
#[wasm_bindgen_test]
async fn a_version_that_cannot_be_is_refused() {
    let (name, rows) = (unique("version"), rows(&[4]));
    make(&name, &rows, UNBOUND, true).await;
    peer("move", &[name.as_str().into(), bytes(&rows[0].0), bytes(WASM_META_KEY)]).await;
    let before = raw(&name).await;
    let error = open(&name).await.err().expect("no such version");
    assert!(error.contains("Corrupt schema version"), "{error}");
    assert_eq!(raw(&name).await, before);
}

/// An application deletes the database of one account and makes another's under the
/// same name, while an engine of the first still runs in another tab. One value of
/// that engine's in there would shut the second account out of all its groups. Nor
/// may there be one if the second account's tab was closed before it could write the
/// version entry, by which the first tells whose database it is.
#[wasm_bindgen_test]
async fn an_engine_keeps_out_of_a_database_with_another_key() {
    let of_the_second = |name: &str| EncryptedDb::open(name.to_string(), vec![9; 32]);
    for (upgraded, versioned) in [(true, true), (false, true), (true, false), (false, false)] {
        let name = unique("account");
        make(&name, &rows(&[40]), UNBOUND, true).await;
        let first =
            if upgraded { open(&name).await.expect("opens") } else { open_without_upgrading(&name).await };
        peer("drop", &[name.as_str().into()]).await;
        if versioned {
            of_the_second(&name).await.expect("the second account's");
        } else {
            make(&name, &Vec::new(), BOUND, false).await;
        }
        let before = raw(&name).await;
        // Whatever a call does, it begins with one of these.
        for error in [
            first.load_global().await.err(),
            first.load_for_group(b"").await.err(),
            first.keys_with_prefix(b"").await.err(),
        ] {
            let error = error.expect("another key's database");
            let why = if versioned { "decrypt failed" } else { DELETED };
            assert!(error.contains(why), "{error}");
        }
        assert_eq!(raw(&name).await, before);
        of_the_second(&name).await.expect("the second account's");
        assert_eq!(first.load_global().await.map_err(|e| e.contains("decrypt failed")), Err(true));
    }
}

#[wasm_bindgen_test]
async fn a_page_without_a_secure_context_is_told_so() {
    peer("insecure", &[true.into()]).await;
    let opened = open(&unique("insecure")).await;
    peer("insecure", &[false.into()]).await;
    let error = opened.err().expect("no engine without crypto.subtle");
    assert_eq!(error, "crypto.subtle requires a secure context (HTTPS or localhost)");
    open(&unique("secure")).await.expect("the browser's own again");
}

/// The database disappears under a running engine, or somebody else makes it again.
#[wasm_bindgen_test]
async fn an_engine_whose_database_was_replaced() {
    let (name, rows) = (unique("replaced"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let behind = open_without_upgrading(&name).await;
    let running = open(&name).await.expect("opens");

    // An earlier release's is not upgraded in passing, without the key check.
    peer("drop", &[name.as_str().into()]).await;
    make(&name, &rows, UNBOUND, true).await;
    let before = raw(&name).await;
    for error in [rows_of(&running).await.err(), save(&running, b"Tree", b"new").await.err()] {
        let error = error.expect("an earlier release's database");
        assert!(error.contains("Create the engine again"), "{error}");
    }
    assert_eq!(raw(&name).await, before);
    assert_eq!(rows_of(&open(&name).await.expect("upgrades")).await.as_ref(), Ok(&rows));

    // A later release's is left alone, whose entries do not open in any format of this one.
    let other = unique("later");
    make(&other, &rows, BOUND, true).await;
    peer("copy", &[other.as_str().into(), name.as_str().into(), (BOUND + 1).into()]).await;
    let before = raw(&name).await;
    for error in [
        open(&name).await.err(),
        rows_of(&running).await.err(),
        rows_of(&behind).await.err(),
    ] {
        let error = error.expect("a later release's database");
        assert!(error.contains("is newer than supported 2. Update the app"), "{error}");
    }
    assert_eq!(behind.format(), UNBOUND);
    assert_eq!(raw(&name).await, before);

    // One that disappears is not made again: neither with half a group in it, when
    // that was during a call, nor empty. Only a new engine makes one, and it may be
    // the next account's.
    peer("drop", &[name.as_str().into()]).await;
    let nothing = || StorageUpdates { upserts: Vec::new(), deletes: Vec::new() };
    for error in [
        save(&running, b"Tree", b"new").await.err(),
        rows_of(&running).await.err(),
        running.load_global().await.err(),
        running.keys_with_prefix(b"").await.err(),
        running.save_updates_and_purge_group(nothing(), b"group").await.err(),
    ] {
        let error = error.expect("there is no database");
        assert!(error.contains("has been deleted. Nothing was saved"), "{error}");
    }
    assert_there_is_none(&name).await;
    let next = EncryptedDb::open(name.clone(), vec![9; 32]).await.expect("the next account's");
    save(&next, b"Tree", b"new").await.expect("saves");
    assert_eq!(rows_of(&next).await, Ok(vec![(b"Tree".to_vec(), b"new".to_vec())]));
    assert!(rows_of(&running).await.is_err());
}

/// A write is all or nothing, and the browser reports it once the disk has it.
#[wasm_bindgen_test]
async fn a_write_is_whole_and_durable() {
    let (name, rows) = (unique("write"), rows(&[40, 100]));
    make(&name, &rows, UNBOUND, true).await;
    let db = open(&name).await.expect("opens");
    let before = raw(&name).await;
    let updates = || StorageUpdates {
        upserts: vec![(rows[0].0.clone(), vec![1]), (b"Tree".to_vec(), vec![2])],
        deletes: vec![rows[1].0.clone()],
    };
    for kind in ["throws", "fails", "aborts"] {
        for at in 1..=3 {
            peer("fault", &[name.as_str().into(), "readwrite".into(), kind.into(), at.into()]).await;
            let saved = db.save_updates(updates(), None).await;
            peer("heal", &[name.as_str().into()]).await;
            assert!(saved.is_err(), "request {at} {kind}");
            assert_eq!(raw(&name).await, before, "request {at} {kind}");
        }
    }

    peer("durability", &[name.as_str().into()]).await;
    db.save_updates(updates(), None).await.expect("saves");
    let durability = peer("durability", &[name.as_str().into()]).await;
    assert_eq!(durability.as_string().as_deref(), Some("strict"));
    let left = vec![(b"Tree".to_vec(), vec![2]), (rows[0].0.clone(), vec![1])];
    assert_eq!(read(&name).await, (BOUND, left));
    assert_no_write_had_to_wait(&name).await;
    // No connection is left open by any of this.
    peer("drop", &[name.into()]).await;
}

/// `made_by_5_0_0.json` is a database that openmls 5.0.0, as published, made in
/// Chrome: Alice's, with what the other members of her groups sent and knew after
/// that. It has a skipped message, a commit that waits for the server's answer,
/// two proposals that wait for a commit, a pre-shared key, a post-quantum group,
/// and a key package that waits for its Welcome. All of it has to go on, after the
/// upgrade and also in the old format when the upgrade fails.
#[wasm_bindgen_test]
async fn what_openmls_5_0_0_left_goes_on() {
    let left: serde_json::Value =
        serde_json::from_str(include_str!("made_by_5_0_0.json")).expect("the recording");
    let bytes_of = |base64: &serde_json::Value| -> Vec<u8> {
        let text = web_sys::window().expect("a page").atob(base64.as_str().expect("text"));
        text.expect("base64").chars().map(|char| char as u8).collect()
    };
    let rows: Rows = left["rows"]
        .as_array()
        .expect("rows")
        .iter()
        .map(|row| (bytes_of(&row[0]), bytes_of(&row[1])))
        .collect();
    let id = |group: &str| format!("group {group}").into_bytes();
    let signer = |group: &str| bytes_of(&left["signers"][group]);
    let config = MlsGroupConfig::default_config;

    for fails in [false, true] {
        let name = unique("5_0_0");
        peer("lay", &[name.as_str().into(), left["number"].as_f64().into(), to_js(&rows)]).await;
        let create = || MlsEngine::create(name.clone(), bytes_of(&left["key"]));
        if fails {
            peer("fault", &[name.as_str().into(), "versionchange".into(), "throws".into(), 9.into()]).await;
        }
        let alice = create().await.expect("opens");
        assert_eq!(alice.schema_version(), if fails { UNBOUND } else { BOUND });
        let is_at = async |engine: &MlsEngine, when: &str| {
            for (group, authenticator) in left[when].as_object().expect("groups") {
                let now = engine.group_epoch_authenticator(id(group)).await.expect(group);
                assert_eq!(now, bytes_of(authenticator), "{group}, {when}, {fails}");
            }
        };
        is_at(&alice, "now").await;

        for (group, message) in [
            ("talk", "second"),
            ("talk", "first"),
            ("talk", "of epoch 1"),
            ("talk", "of epoch 2"),
            ("talk", "commit"),
            ("talk", "of epoch 3"),
            ("psk", "proposal"),
            ("psk", "commit"),
            ("xwing", "of epoch 1"),
            ("xwing", "commit"),
        ] {
            let what = format!("{group}: {message}");
            let sent = bytes_of(&left["messages"][&what]);
            let read = alice.process_message(id(group), sent).await.expect(&what);
            let text = read.application_message;
            assert_eq!(text.is_none(), ["proposal", "commit"].contains(&message), "{what}");
            assert!(text.is_none_or(|text| text == message.as_bytes()), "{what}");
        }
        alice.merge_pending_commit(id("committing")).await.expect("the commit is accepted");
        let suite = alice.group_ciphersuite(id("talk")).await.expect("a suite");
        let welcome = bytes_of(&left["messages"]["waiting: welcome"]);
        alice.join_group_from_welcome(config(suite), welcome, None).await.expect("joins");
        is_at(&alice, "then").await;
        alice
            .commit_to_pending_proposals(id("proposing"), signer("proposing"))
            .await
            .expect("both proposals are committed");
        assert_eq!(alice.group_members(id("proposing")).await.expect("members").len(), 2);

        // Every group takes in somebody new, and the two understand each other.
        for group in left["signers"].as_object().expect("signers").keys() {
            let suite = async || alice.group_ciphersuite(id(group)).await.expect(group);
            let erin = MlsEngine::create(":memory:".to_string(), KEY.to_vec()).await.expect("Erin");
            let keys = MlsSignatureKeyPair::generate(suite().await).expect("keys");
            let hers = serialize_signer(suite().await, keys.private_key(), keys.public_key())
                .expect("a signer");
            let package = erin
                .create_key_package(
                    suite().await,
                    hers.clone(),
                    b"erin".to_vec(),
                    keys.public_key(),
                    None,
                )
                .await
                .expect("a key package");
            let added = alice
                .add_members(id(group), signer(group), vec![package.key_package_bytes])
                .await
                .expect(group);
            erin.join_group_from_welcome(config(suite().await), added.welcome, None)
                .await
                .expect(group);
            for (from, signer, to) in [(&alice, signer(group), &erin), (&erin, hers, &alice)] {
                let sent = from.create_message(id(group), signer, b"hello".to_vec(), None).await;
                let sent = sent.expect(group).ciphertext;
                let read = to.process_message(id(group), sent).await.expect(group);
                assert_eq!(read.application_message.as_deref(), Some(b"hello".as_slice()), "{group}");
            }
        }

        // The next engine finds every group where this one left it.
        if fails {
            peer("heal", &[name.as_str().into()]).await;
        }
        let again = create().await.expect("opens again");
        assert_eq!(again.schema_version(), BOUND);
        for group in left["signers"].as_object().expect("signers").keys() {
            let before = alice.group_epoch_authenticator(id(group)).await.expect(group);
            assert_eq!(again.group_epoch_authenticator(id(group)).await, Ok(before), "{group}");
        }
    }
}
