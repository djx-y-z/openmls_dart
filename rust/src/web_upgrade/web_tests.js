// The other side of the tests in `web_tests.rs`. It writes and reads databases of
// both formats with nothing of this crate's, and gets in the way of an upgrade.
globalThis.openmlsPeer ??= (() => {
  const STORE = 'mls_storage';
  const utf8 = (text) => new TextEncoder().encode(text);
  const VERSION = utf8('__openmls_schema_version__');
  const NEWER = 'openmls_frb_test_newer';

  const ask = (request) => new Promise((ok, no) => {
    request.onsuccess = () => ok(request.result);
    request.onerror = () => no(request.error);
  });

  // Runs `run` in one transaction. Without `make` the database has to exist.
  const use = async (name, run, number, make) => {
    const request = open.call(indexedDB, name, number);
    request.onupgradeneeded = () => (make ? make(request.result) : request.transaction.abort());
    const db = await ask(request);
    try {
      const transaction = db.transaction(STORE, 'readwrite');
      const done = new Promise((ok, no) => {
        transaction.oncomplete = ok;
        transaction.onabort = () => no(transaction.error);
      });
      const result = await run(transaction.objectStore(STORE), db);
      await done;
      return result;
    } finally {
      db.close();
    }
  };
  const make = (name, number, rows) => use(
    name,
    (store) => rows.forEach(([entry, stored]) => store.put(stored, entry)),
    number,
    (db) => db.createObjectStore(STORE),
  );
  const dump = (name) => use(name, async (store, db) => {
    const [entries, stored] = await Promise.all([ask(store.getAllKeys()), ask(store.getAll())]);
    return [db.version, entries.map((entry, at) => [new Uint8Array(entry), stored[at]])];
  });

  // Format 1 encrypts a value for nothing. Format 2 encrypts it for its place: the
  // length of the database's name, that name, and the entry's.
  const algorithm = (number, name, entry, iv) => {
    if (number === 1) return { name: 'AES-GCM', iv };
    const db = utf8(name);
    const length = new Uint8Array(4);
    new DataView(length.buffer).setUint32(0, db.length);
    return { name: 'AES-GCM', iv, additionalData: new Uint8Array([...length, ...db, ...entry]) };
  };
  const imported = (key) => crypto.subtle.importKey('raw', key, 'AES-GCM', false, ['encrypt', 'decrypt']);
  const seal = async (number, name, subtle, entry, value) => {
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const data = await crypto.subtle.encrypt(algorithm(number, name, entry, iv), subtle, value);
    const stored = new Uint8Array(12 + data.byteLength);
    stored.set(iv);
    stored.set(new Uint8Array(data), 12);
    return stored;
  };
  const unseal = async (number, name, subtle, entry, stored) => {
    const by = algorithm(number, name, entry, stored.slice(0, 12));
    return new Uint8Array(await crypto.subtle.decrypt(by, subtle, stored.slice(12)));
  };

  const changed = (answer) => {
    if (typeof answer === 'number') return answer + 1;
    if (Array.isArray(answer)) return answer.slice(1);
    const copy = new Uint8Array([...answer]);
    copy[copy.length - 1] ^= 1;
    return copy;
  };
  // Has Rust code that converts it end like a panic does: by an exception that
  // passes through it.
  const poison = { get length() { throw new Error('a panic, as far as Rust can tell'); } };

  const { setTimeout: timer } = globalThis;
  const stall = (ms) => { for (const until = performance.now() + ms; performance.now() < until;); };

  const { count } = IDBObjectStore.prototype;
  // Goes wrong the way `fault` says, instead of making the request.
  const spoilt = (fault, store, method, original, given) => {
    const { transaction } = store;
    const answered = (answer) => {
      const request = original.apply(store, given);
      Object.defineProperty(request, 'result', { get: () => answer(answers.call(request)) });
      return request;
    };
    switch (fault.kind) {
      case 'throws': throw new DOMException('as if there were no room', 'QuotaExceededError');
      case 'fails': return store.add(new Uint8Array(1), VERSION); // There is one, so this fails.
      case 'aborts': {
        const request = original.apply(store, given);
        transaction.abort();
        return request;
      }
      case 'lies': {
        if (method !== 'put') return answered(changed);
        return original.call(store, changed(given[0]), given[1]);
      }
      case 'panics': return answered(() => poison);
      // There is no such entry yet, the browser says.
      case 'misses': return answered(() => undefined);
      // Each answer from here on takes its time, as with a big database or a slow device.
      case 'drags': --fault.seen; return answered((answer) => (stall(40), answer));
      // Every request is answered, and the transaction does not end before `heal`. This
      // begins after the first answer: a private window of Safari loses track of its
      // requests when it refuses a blob while another request is under way.
      case 'lasts': {
        const request = original.apply(store, given);
        const on = () => { if (faults.get(transaction.db.name) === fault) count.call(store).onsuccess = on; };
        request.addEventListener('success', on);
        request.addEventListener('error', on);
        return request;
      }
      // The answer to this request comes only after `heal`.
      case 'late': {
        const request = original.apply(store, given);
        const held = (event) => {
          event.stopImmediatePropagation();
          event.preventDefault();
          const on = () => {
            if (faults.get(transaction.db.name) === fault) count.call(store).onsuccess = on;
            else request[`on${event.type}`](event);
          };
          on();
        };
        request.addEventListener('success', held);
        request.addEventListener('error', held);
        return request;
      }
      // The browser does everything it is told, saves it, and then says that it failed.
      case 'closes': transaction.db.close(); return original.apply(store, given);
    }
  };

  // A private window of Safari takes no blob. Up to version 18.3 `put` throws, and
  // later the request fails, as one does here that adds an entry a second time.
  let blobs = 'stored';
  const made = (store, original, given) => {
    if (blobs === 'stored' || !(given[0] instanceof Blob)) return original.apply(store, given);
    if (blobs === 'throw') throw new DOMException('BlobURLs are not yet supported.', 'DataCloneError');
    store.add(0, 0);
    return store.add(0, 0);
  };

  const faults = new Map();
  const upgrades = new Map();
  const behind = new Map();
  const unanswered = new WeakMap();
  const answers = Object.getOwnPropertyDescriptor(IDBRequest.prototype, 'result').get;
  for (const method of ['get', 'getAllKeys', 'count', 'put', 'delete', 'clear']) {
    const original = IDBObjectStore.prototype[method];
    IDBObjectStore.prototype[method] = function (...given) {
      const { transaction } = this;
      const { name } = transaction.db;
      const waiting = unanswered.get(transaction) ?? 0;
      const upgrade = transaction.mode === 'versionchange';
      if (upgrade) upgrades.set(name, (upgrades.get(name) ?? 0) + 1);
      if (upgrade && method === 'put' && late.has(name)) late.get(name).written = true;
      // This side's own writes are neither.
      const theirs = upgrade || transaction.durability === 'strict';
      if (theirs && waiting && ['put', 'delete'].includes(method)) behind.set(name, (behind.get(name) ?? 0) + 1);

      const fault = faults.get(name);
      const request = fault?.mode === transaction.mode && ++fault.seen === fault.at
        ? spoilt(fault, this, method, original, given)
        : made(this, original, given);
      unanswered.set(transaction, waiting + 1);
      const answered = () => unanswered.set(transaction, unanswered.get(transaction) - 1);
      request.addEventListener('success', answered);
      request.addEventListener('error', answered);
      return request;
    };
  }

  // Chrome 109 takes a large upgrade back in the background. Before that is done, and
  // for as long as somebody goes on asking without a break, it gives the database the
  // number that the upgrade was to give it, and a transaction finds the old entries.
  // This side's own requests go past this.
  const late = new Map();
  const { open } = IDBFactory.prototype;
  IDBFactory.prototype.open = function (...given) {
    const [name, number] = given;
    const lag = late.get(name);
    if (!lag) return open.apply(this, given);
    if (lag.since === undefined) {
      const request = open.apply(this, given);
      request.addEventListener('upgradeneeded', () => {
        const { transaction } = request;
        transaction.addEventListener('abort', () => { if (lag.written) lag.since = -Infinity; });
      });
      return request;
    }
    const now = performance.now();
    if (lag.asked && !lag.connections && now - lag.since >= lag.gap) {
      late.delete(name);
      return open.apply(this, given);
    }
    lag.asked = true;
    lag.since = now;
    if (number === 1) return open.call(this, NEWER, 1);
    const request = open.call(this, name, 1);
    request.addEventListener('success', () => {
      const db = request.result;
      Object.defineProperty(db, 'version', { value: 2 });
      lag.connections++;
      db.close = () => {
        lag.connections--;
        lag.since = performance.now();
        IDBDatabase.prototype.close.call(db);
      };
    });
    return request;
  };

  const durability = new Map();
  const begin = IDBDatabase.prototype.transaction;
  IDBDatabase.prototype.transaction = function (...given) {
    const transaction = begin.apply(this, given);
    if (transaction.mode === 'readwrite') durability.get(this.name)?.push(transaction.durability);
    return transaction;
  };

  return {
    // Writes a database of the format `number`, by default the way openmls 5.0.0
    // does. Releases before 1.2.0 wrote no version entry.
    async make(name, key, rows, number = 1, versioned = true) {
      const subtle = await imported(key);
      const version = new Uint8Array(4);
      new DataView(version.buffer).setUint32(0, number);
      await make(name, number, await Promise.all([...rows, ...(versioned ? [[VERSION, version]] : [])]
        .map(async ([entry, value]) => [entry, await seal(number, name, subtle, entry, value)])));
    },
    // Encrypts entries of a database of format 1 as format 2 does, and leaves its
    // number as it is.
    async bind(name, key, entries) {
      const subtle = await imported(key);
      const wanted = entries.map(String);
      const [, rows] = await dump(name);
      const bound = await Promise.all(rows.filter(([entry]) => wanted.includes(String(entry)))
        .map(async ([entry, stored]) => {
          const value = await unseal(1, name, subtle, entry, stored);
          if (String(entry) === String(VERSION)) value[3] = 2;
          return [entry, await seal(2, name, subtle, entry, value)];
        }));
      await use(name, (store) => bound.forEach(([entry, stored]) => store.put(stored, entry)));
      return bound.length;
    },
    // Writes a database from what is stored in it.
    lay: make,
    // The number of a database and its entries, decrypted in the format it names.
    async read(name, key) {
      const subtle = await imported(key);
      const [number, rows] = await dump(name);
      return [number, await Promise.all(rows.map(
        async ([entry, stored]) => [entry, await unseal(number, name, subtle, entry, stored)],
      ))];
    },
    // Every byte of a database, as something to compare.
    async raw(name) {
      const [number, rows] = await dump(name);
      const sums = rows.flat().map((bytes) => crypto.subtle.digest('SHA-256', bytes));
      return `${number}: ${(await Promise.all(sums)).map((sum) => new Uint8Array(sum).join('.'))}`;
    },
    // Copies a database as it is, under another name or number, over the one there.
    async copy(from, to, number) {
      const [, rows] = await dump(from);
      await ask(indexedDB.deleteDatabase(to));
      await make(to, number, rows);
    },
    // Puts what is stored under one name under another.
    move: (name, from, to) => use(name, (store) => {
      store.get(from).onsuccess = (event) => store.put(event.target.result, to);
    }),
    remove: (name, entry) => use(name, (store) => void store.delete(entry)),
    // Deletes a database. A connection somebody left open would block that. Safari
    // also says so of one that is just being closed, and goes on a moment later.
    drop: (name) => new Promise((ok, no) => {
      const request = indexedDB.deleteDatabase(name);
      request.onblocked = () => setTimeout(() => no(new Error('a connection is still open')), 1000);
      request.onsuccess = () => ok();
      request.onerror = () => no(request.error);
    }),
    hold: (name) => ask(open.call(indexedDB, name)),
    release: (db, after) => void setTimeout(() => db.close(), after),
    wait: (ms) => new Promise((ok) => setTimeout(ok, ms)),
    // What a page served over plain `http` finds.
    insecure(on) {
      if (on) Object.defineProperty(crypto, 'subtle', { value: undefined, configurable: true });
      else delete crypto.subtle;
    },
    // Without them, what a browser finds that is older than Web Locks.
    locks(there) {
      if (there) delete navigator.locks;
      else Object.defineProperty(navigator, 'locks', { value: undefined, configurable: true });
    },
    // Has the browser give a database of format 1 the number 2, from now on or once an
    // upgrade has been taken back. That ends when nobody has had it open or has asked for
    // it for `gap` ms.
    async lag(name, gap, now) {
      await make(NEWER, 2, []);
      late.set(name, { gap, since: now ? -Infinity : undefined, connections: 0 });
    },
    // Whether it still does, and the end of it.
    lags: (name) => late.delete(name),
    // From now on, blobs are `stored`, `fail`, or `throw`.
    blobs: (how) => void (blobs = how),
    // Has `crypto.subtle` refuse what it is given to decrypt for the `at`th time
    // from now on. Returns the end of it.
    refuse(at) {
      const { prototype } = SubtleCrypto;
      const { decrypt } = prototype;
      prototype.decrypt = function (...given) {
        return --at === 0 ? Promise.reject(new DOMException('', 'OperationError')) : decrypt.apply(this, given);
      };
      return () => { prototype.decrypt = decrypt; };
    },
    stall,
    // Has every timer run out twenty times as early, for waits that lead to nothing.
    hurry(on) {
      globalThis.setTimeout = on ? (run, ms, ...given) => timer(run, ms / 20, ...given) : timer;
    },
    // How many writes of the other side's have waited behind another request since
    // the last call.
    behind(name) {
      const seen = behind.get(name) ?? 0;
      behind.delete(name);
      return seen;
    },
    // How many requests the upgrades of a database have made since the last call.
    upgrades(name) {
      const seen = upgrades.get(name) ?? 0;
      upgrades.delete(name);
      return seen;
    },
    // From now on, request number `at` that a transaction of this mode makes goes
    // wrong. `heal` ends that and says how many requests there were.
    fault: (name, mode, kind, at) => void faults.set(name, { mode, kind, at, seen: 0 }),
    heal(name) {
      const { seen } = faults.get(name);
      faults.delete(name);
      return seen;
    },
    // The durability of every write since the last call.
    durability(name) {
      const seen = durability.get(name) ?? [];
      durability.set(name, []);
      return seen.join();
    },
  };
})();
