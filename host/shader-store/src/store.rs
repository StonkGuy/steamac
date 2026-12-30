//! The store itself: an SQLite index (WAL) of (namespace, key) -> value, small values inline and
//! large ones in `blobs/<id>`, each with its CRC-32. Reads come from thread-local or pooled
//! read-only connections on the calling thread after a coherent in-memory key index check; writes,
//! last-use updates and eviction go to one writer thread in batched transactions, so an engine's
//! compile thread never waits for the disk.
//!
//! Crash safety: a large value is written to `tmp/` and renamed into `blobs/` before the
//! transaction that adds its row commits; at open, files without a row and rows without a file
//! are removed (files only once ORPHAN_AGE old: another process sharing the store may be between
//! its rename and its commit). A value whose CRC does not match is a miss and its entry is
//! deleted. A corrupt database or incompatible schema version is recreated: this is a cache.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::hash::{Hash, Hasher};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{fence, AtomicBool, AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, ErrorCode, OpenFlags, OptionalExtension, TransactionBehavior};

/// Values up to this size live in the database row, larger ones in `blobs/<id>`
pub const INLINE_MAX: usize = 256 * 1024;
pub const KEY_MAX: usize = 4096;
pub const NAMESPACE_MAX: usize = 64;
pub const VALUE_MAX: usize = 512 * 1024 * 1024;
const SCHEMA_VERSION: i32 = 2;
/// Eviction takes the store down to this share of the budget, so it does not run on every put
const EVICT_TARGET_PERCENT: u64 = 90;
/// Last-use updates and queued writes are committed at least this often
const FLUSH_INTERVAL: Duration = Duration::from_millis(1000);
const BATCH_MAX: usize = 512;
/// Cap on queued, uncommitted `put` bytes before cache writes are shed
pub const MAX_QUEUED_BYTES: usize = 64 * 1024 * 1024;
// Limit the normal backlog independently of the on-disk budget. A larger put may use the
// otherwise empty backlog, preserving the full VALUE_MAX range.
const PUT_LIMITS: PutLimits = PutLimits { bytes: MAX_QUEUED_BYTES, ops: BATCH_MAX };
const TOUCH_SHARDS: usize = 16;
const TOUCH_COOLDOWN_MS: i64 = 60_000;
/// Files no entry refers to are removed at open once this old (a younger one may be another
/// process's write that is about to commit)
pub const ORPHAN_AGE: Duration = Duration::from_secs(600);

#[derive(Clone, Copy, Debug)]
pub struct Options {
    pub budget: u64,
    pub orphan_age: Duration,
}

impl Options {
    pub fn new(budget: u64) -> Options {
        Options { budget, orphan_age: ORPHAN_AGE }
    }
}

#[derive(Debug)]
pub enum Error {
    Sql(rusqlite::Error),
    Io(io::Error),
    Invalid(&'static str),
    Busy,
    Closed,
}

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Error::Sql(e)
    }
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Sql(e) => write!(f, "sqlite: {e}"),
            Error::Io(e) => write!(f, "io: {e}"),
            Error::Invalid(what) => write!(f, "invalid {what}"),
            Error::Busy => write!(f, "shader write backlog full"),
            Error::Closed => write!(f, "store closed"),
        }
    }
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

/// Entries and their bytes of one game or namespace (Store::usage_by_app / usage_by_namespace)
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Usage {
    pub entries: u64,
    pub bytes: u64,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct Stats {
    pub entries: u64,
    pub bytes: u64,
    pub budget: u64,
    pub hits: u64,
    pub misses: u64,
    pub puts: u64,
    pub evicted: u64,
    pub corrupt: u64,
}

#[derive(Default)]
struct Counters {
    hits: AtomicU64,
    misses: AtomicU64,
    puts: AtomicU64,
    evicted: AtomicU64,
    corrupt: AtomicU64,
    dropped: AtomicU64,
}

/// Milliseconds since the epoch; a clock before 1970 counts as 0
pub fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

fn hash_key(ns: &str, key: &[u8]) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    ns.len().hash(&mut hasher);
    ns.as_bytes().hash(&mut hasher);
    key.len().hash(&mut hasher);
    key.hash(&mut hasher);
    hasher.finish()
}

fn reader_pool_cap() -> usize {
    std::thread::available_parallelism().map(|n| n.get().clamp(4, 32)).unwrap_or(8)
}

type ShmStamp = (u64, u64, [u32; 4]);

#[cfg(unix)]
struct ShmFile {
    file: File,
    dev: u64,
    ino: u64,
}

#[cfg(unix)]
impl ShmFile {
    fn open(path: &Path) -> Option<Self> {
        use std::os::unix::fs::MetadataExt;
        let file = File::open(path).ok()?;
        let meta = file.metadata().ok()?;
        Some(ShmFile { file, dev: meta.dev(), ino: meta.ino() })
    }

    /// Tear-free snapshot of SQLite's WalIndexHdr `(iChange, mxFrame, aSalt[0], aSalt[1])` via pread.
    /// Reads copy 1 -> Acquire fence -> copy 0, avoiding SIGBUS on -shm truncation/unlink.
    fn stamp(&self) -> Option<ShmStamp> {
        use std::os::unix::fs::FileExt;
        const WALINDEX_VERSION: u32 = 3_007_000;
        let mut b1 = [0u8; 48];
        let mut b0 = [0u8; 48];
        self.file.read_exact_at(&mut b1, 48).ok()?;
        fence(Ordering::Acquire);
        self.file.read_exact_at(&mut b0, 0).ok()?;
        if b0 != b1 {
            return None;
        }
        let word = |i: usize| -> u32 {
            let off = i * 4;
            u32::from_ne_bytes([b0[off], b0[off + 1], b0[off + 2], b0[off + 3]])
        };
        if word(0) != WALINDEX_VERSION || (word(3) & 0xff) != 1 {
            return None;
        }
        Some((self.dev, self.ino, [word(2), word(4), word(8), word(9)]))
    }
}

#[cfg(not(unix))]
struct ShmFile;

#[cfg(not(unix))]
impl ShmFile {
    fn open(_path: &Path) -> Option<Self> {
        None
    }
    fn stamp(&self) -> Option<ShmStamp> {
        None
    }
}

#[derive(Default)]
struct KeyIndex {
    hashes: HashSet<u64>,
    stamp: Option<ShmStamp>,
}

enum Op {
    Put {
        ns: String,
        key: Vec<u8>,
        value: Vec<u8>,
        at: i64,
        app: u32,
        // Fields drop in order: release admission only after freeing the payload.
        permit: PutPermit,
    },
    Delete { id: i64 },
    Clear(Option<u32>, Sender<bool>),
    Evict,
    Flush(Sender<bool>),
}

struct PutLimits {
    bytes: usize,
    ops: usize,
}

struct WriteQueue {
    limits: PutLimits,
    state: Mutex<QueueState>,
}

struct QueueState {
    tx: Option<Sender<Op>>,
    put_bytes: usize,
    puts: usize,
}

impl WriteQueue {
    fn reserve(self: &Arc<Self>, bytes: usize) -> Result<PutPermit> {
        let mut state = self.state.lock().unwrap();
        if state.tx.is_none() {
            return Err(Error::Closed);
        }
        if state.puts == self.limits.ops || (state.puts != 0 && state.put_bytes + bytes > self.limits.bytes) {
            return Err(Error::Busy);
        }
        state.put_bytes += bytes;
        state.puts += 1;
        Ok(PutPermit { queue: self.clone(), bytes })
    }

    fn send(&self, op: Op) -> bool {
        let mut state = self.state.lock().unwrap();
        let result = match &state.tx {
            Some(tx) => tx.send(op),
            None => Err(mpsc::SendError(op)),
        };
        // Once disconnection is observed, future puts can fail before copying.
        let disconnected = if result.is_err() { state.tx.take() } else { None };
        // A rejected put releases its permit, which takes this same lock.
        drop(state);
        drop(disconnected);
        result.is_ok()
    }

    fn close(&self) {
        let tx = self.state.lock().unwrap().tx.take();
        drop(tx);
    }
}

/// Accounts for a put from before the copy until its payload leaves the writer or is rejected.
struct PutPermit {
    queue: Arc<WriteQueue>,
    bytes: usize,
}

impl Drop for PutPermit {
    fn drop(&mut self) {
        let mut state = self.queue.state.lock().unwrap();
        state.put_bytes -= self.bytes;
        state.puts -= 1;
    }
}

#[derive(Clone, Copy)]
struct Touch {
    at: i64,
    app: u32,
}

static NEXT_STORE_ID: AtomicU64 = AtomicU64::new(1);

thread_local! {
    static TLS_READERS: RefCell<Vec<(u64, Weak<Shared>, Connection)>> = RefCell::new(Vec::new());
}

fn touch_shard(id: i64) -> usize {
    ((id as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 60) as usize
}

fn apply_signed_delta(atom: &AtomicU64, delta: i64) {
    if delta >= 0 {
        atom.fetch_add(delta as u64, Ordering::Relaxed);
    } else {
        let sub = delta.unsigned_abs();
        let _ = atom.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |cur| Some(cur.saturating_sub(sub)));
    }
}

struct Shared {
    store_id: u64,
    dir: PathBuf,
    readers: Mutex<Vec<Connection>>,
    reader_cap: usize,
    touches: [Mutex<HashMap<i64, Touch>>; TOUCH_SHARDS],
    key_index: RwLock<KeyIndex>,
    shm: RwLock<Option<ShmFile>>,
    budget: AtomicU64,
    app: AtomicU32,
    bytes: AtomicU64,
    entries: AtomicU64,
    coarse_now: AtomicI64,
    closed: AtomicBool,
    counters: Counters,
    /// For tests: the clock the store uses (0: the real one)
    clock: AtomicU64,
}

impl Shared {
    fn now(&self) -> i64 {
        match self.clock.load(Ordering::Relaxed) {
            0 => now_ms(),
            t => t as i64,
        }
    }

    fn coarse_or_test_now(&self) -> (i64, bool) {
        match self.clock.load(Ordering::Relaxed) {
            0 => {
                let c = self.coarse_now.load(Ordering::Relaxed);
                (if c != 0 { c } else { now_ms() }, false)
            }
            t => (t as i64, true),
        }
    }

    fn shm_stamp(&self) -> Option<ShmStamp> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let path = self.dir.join("index.sqlite-shm");
            let meta = fs::metadata(&path).ok()?;
            let (dev, ino) = (meta.dev(), meta.ino());
            {
                let guard = self.shm.read().unwrap_or_else(|e| e.into_inner());
                if let Some(shm) = guard.as_ref() {
                    if shm.dev == dev && shm.ino == ino {
                        return shm.stamp();
                    }
                }
            }
            let fresh = ShmFile::open(&path)?;
            let mut guard = self.shm.write().unwrap_or_else(|e| e.into_inner());
            if let Some(shm) = guard.as_ref() {
                if shm.dev == dev && shm.ino == ino {
                    return shm.stamp();
                }
            }
            let stamp = fresh.stamp();
            *guard = Some(fresh);
            stamp
        }
        #[cfg(not(unix))]
        {
            None
        }
    }

    fn blob_path(&self, id: i64) -> PathBuf {
        self.dir.join("blobs").join(id.to_string())
    }
}

pub struct Store {
    shared: Arc<Shared>,
    queue: Arc<WriteQueue>,
    writer: Mutex<Option<JoinHandle<()>>>,
}

fn open_connection(path: &Path) -> rusqlite::Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(Duration::from_secs(10))?;
    let mode: String = conn.pragma_query_value(None, "journal_mode", |r| r.get(0))?;
    if !mode.eq_ignore_ascii_case("wal") {
        conn.pragma_update(None, "journal_mode", "WAL")?;
    }
    conn.pragma_update(None, "synchronous", "NORMAL")?;
    Ok(conn)
}

fn open_reader_connection(path: &Path) -> rusqlite::Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(Duration::from_secs(5))?;
    conn.pragma_update(None, "query_only", true)?;
    conn.pragma_update(None, "mmap_size", 268_435_456i64)?;
    conn.pragma_update(None, "cache_size", -32_000i32)?;
    conn.pragma_update(None, "temp_store", "MEMORY")?;
    Ok(conn)
}

fn create_schema(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS entries (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             ns TEXT NOT NULL,
             key BLOB NOT NULL,
             size INTEGER NOT NULL,
             crc INTEGER NOT NULL,
             in_file INTEGER NOT NULL,
             created INTEGER NOT NULL,
             last_used INTEGER NOT NULL,
             app INTEGER NOT NULL,
             value BLOB,
             UNIQUE (ns, key));
         CREATE INDEX IF NOT EXISTS entries_last_used ON entries (last_used);
         CREATE INDEX IF NOT EXISTS entries_app_size ON entries (app, size);
         CREATE INDEX IF NOT EXISTS entries_ns_size ON entries (ns, size);",
    )?;
    conn.pragma_update(None, "user_version", SCHEMA_VERSION)
}

fn ensure_schema(conn: &mut Connection) -> rusqlite::Result<()> {
    let version: i32 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
    let has_table: bool = conn
        .query_row("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'entries'", [], |_| Ok(true))
        .optional()?
        .unwrap_or(false);
    if has_table && version == SCHEMA_VERSION {
        return Ok(());
    }
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let version: i32 = tx.pragma_query_value(None, "user_version", |r| r.get(0))?;
    let has_table: bool = tx
        .query_row("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'entries'", [], |_| Ok(true))
        .optional()?
        .unwrap_or(false);
    if !has_table {
        create_schema(&tx)?;
    } else if version == 1 {
        tx.execute_batch(
            "CREATE INDEX IF NOT EXISTS entries_app_size ON entries (app, size);
             CREATE INDEX IF NOT EXISTS entries_ns_size ON entries (ns, size);",
        )?;
        tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    } else if version != SCHEMA_VERSION {
        return Err(rusqlite::Error::InvalidQuery);
    }
    tx.commit()
}

fn is_corrupt_or_mismatch(err: &rusqlite::Error) -> bool {
    match err {
        rusqlite::Error::InvalidQuery => true,
        rusqlite::Error::SqliteFailure(e, _) => {
            matches!(e.code, ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase)
        }
        _ => false,
    }
}

/// Opens the index, recreating the store only when the database is corrupt or has an
/// incompatible schema version (transient busy/I/O errors are propagated without wiping).
fn open_index(dir: &Path) -> Result<Connection> {
    let db = dir.join("index.sqlite");
    let attempt = || -> rusqlite::Result<Connection> {
        let mut conn = open_connection(&db)?;
        ensure_schema(&mut conn)?;
        Ok(conn)
    };
    match attempt() {
        Ok(conn) => Ok(conn),
        Err(e) if is_corrupt_or_mismatch(&e) => {
            for name in ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"] {
                if let Err(e) = fs::remove_file(dir.join(name)) {
                    if e.kind() != io::ErrorKind::NotFound {
                        return Err(e.into());
                    }
                }
            }
            fs::remove_dir_all(dir.join("blobs"))?;
            let _ = fs::remove_dir_all(dir.join("tmp"));
            fs::create_dir_all(dir.join("blobs"))?;
            fs::create_dir_all(dir.join("tmp"))?;
            let mut conn = open_connection(&db)?;
            ensure_schema(&mut conn)?;
            Ok(conn)
        }
        Err(e) => Err(Error::Sql(e)),
    }
}

fn delete_ids_chunk(tx: &rusqlite::Transaction, ids: &[i64]) -> rusqlite::Result<()> {
    if ids.is_empty() {
        return Ok(());
    }
    let mut sql = String::from("DELETE FROM entries WHERE id IN (");
    for i in 0..ids.len() {
        if i > 0 {
            sql.push(',');
        }
        sql.push('?');
    }
    sql.push(')');
    let mut stmt = tx.prepare(&sql)?;
    stmt.execute(rusqlite::params_from_iter(ids.iter()))?;
    Ok(())
}

/// Files of `blobs/` and `tmp/` that are not an entry's go once ORPHAN_AGE old (a crash between
/// the rename and the commit, or another process's write that never committed); rows of files
/// that are gone go at once (a file removed by hand)
fn reconcile(conn: &mut Connection, dir: &Path, orphan_age: Duration) -> Result<()> {
    fs::create_dir_all(dir.join("tmp"))?;
    let old = |entry: &fs::DirEntry| {
        entry
            .metadata()
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .is_some_and(|age| age >= orphan_age)
    };
    for entry in fs::read_dir(dir.join("tmp"))? {
        let entry = entry?;
        if old(&entry) {
            let _ = fs::remove_file(entry.path());
        }
    }
    let mut in_db = HashSet::new();
    {
        let mut stmt = conn.prepare("SELECT id FROM entries WHERE in_file = 1")?;
        for id in stmt.query_map([], |r| r.get::<_, i64>(0))? {
            in_db.insert(id?);
        }
    }
    let mut on_disk = HashSet::new();
    for entry in fs::read_dir(dir.join("blobs"))? {
        let entry = entry?;
        match entry.file_name().to_str().and_then(|n| n.parse::<i64>().ok()) {
            Some(id) if in_db.contains(&id) => {
                on_disk.insert(id);
            }
            _ if old(&entry) => {
                let _ = fs::remove_file(entry.path());
            }
            _ => {}
        }
    }
    let missing: Vec<i64> = in_db.difference(&on_disk).copied().collect();
    if !missing.is_empty() {
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        for chunk in missing.chunks(500) {
            delete_ids_chunk(&tx, chunk)?;
        }
        tx.commit()?;
    }
    Ok(())
}

fn load_key_hashes(conn: &Connection) -> rusqlite::Result<HashSet<u64>> {
    let mut stmt = conn.prepare("SELECT ns, key FROM entries")?;
    let mut hashes = HashSet::new();
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let ns = row.get_ref(0)?.as_str()?;
        let key = row.get_ref(1)?.as_blob()?;
        hashes.insert(hash_key(ns, key));
    }
    Ok(hashes)
}

fn refresh_key_index_consistent(conn: &Connection, shared: &Shared) {
    let s1 = shared.shm_stamp();
    let hashes = match load_key_hashes(conn) {
        Ok(h) => h,
        Err(_) => {
            let mut idx = shared.key_index.write().unwrap_or_else(|e| e.into_inner());
            idx.stamp = None;
            idx.hashes.clear();
            return;
        }
    };
    let s2 = shared.shm_stamp();
    let mut idx = shared.key_index.write().unwrap_or_else(|e| e.into_inner());
    idx.hashes = hashes;
    idx.stamp = if s1.is_some() && s1 == s2 { s1 } else { None };
}

impl Store {
    pub fn open(dir: &Path, budget: u64) -> Result<Store> {
        Store::open_with(dir, Options::new(budget))
    }

    pub fn open_with(dir: &Path, options: Options) -> Result<Store> {
        Self::open_inner(dir, options, PUT_LIMITS, Writer::run)
    }

    fn open_inner(
        dir: &Path,
        options: Options,
        limits: PutLimits,
        run: impl FnOnce(Writer, Receiver<Op>) + Send + 'static,
    ) -> Result<Store> {
        let budget = options.budget;
        fs::create_dir_all(dir.join("blobs"))?;
        let mut writer_conn = open_index(dir)?;
        reconcile(&mut writer_conn, dir, options.orphan_age)?;
        let (entries, bytes): (i64, i64) =
            writer_conn.query_row("SELECT COUNT(*), COALESCE(SUM(size), 0) FROM entries", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?;
        let reader_cap = reader_pool_cap();
        let mut readers = Vec::with_capacity(reader_cap);
        for _ in 0..reader_cap {
            readers.push(open_reader_connection(&dir.join("index.sqlite"))?);
        }
        let shm = ShmFile::open(&dir.join("index.sqlite-shm"));
        let touches = std::array::from_fn(|_| Mutex::new(HashMap::new()));
        let shared = Arc::new(Shared {
            store_id: NEXT_STORE_ID.fetch_add(1, Ordering::Relaxed),
            dir: dir.to_path_buf(),
            readers: Mutex::new(readers),
            reader_cap,
            touches,
            key_index: RwLock::new(KeyIndex::default()),
            shm: RwLock::new(shm),
            budget: AtomicU64::new(budget),
            app: AtomicU32::new(0),
            bytes: AtomicU64::new(bytes as u64),
            entries: AtomicU64::new(entries as u64),
            coarse_now: AtomicI64::new(now_ms()),
            closed: AtomicBool::new(false),
            counters: Counters::default(),
            clock: AtomicU64::new(0),
        });
        refresh_key_index_consistent(&writer_conn, &shared);

        let (tx, rx) = mpsc::channel();
        let queue = Arc::new(WriteQueue {
            limits,
            state: Mutex::new(QueueState { tx: Some(tx), put_bytes: 0, puts: 0 }),
        });
        let writer = Writer { shared: shared.clone(), conn: writer_conn, needs_recount: false };
        let writer = std::thread::Builder::new().name("shader-store writer".into()).spawn(move || run(writer, rx))?;
        queue.send(Op::Evict);
        Ok(Store { shared, queue, writer: Mutex::new(Some(writer)) })
    }

    pub fn set_app(&self, app: u32) {
        self.shared.app.store(app, Ordering::Relaxed);
    }

    pub fn set_budget(&self, budget: u64) {
        self.shared.budget.store(budget, Ordering::Relaxed);
        self.queue.send(Op::Evict);
    }

    /// Fixes the store's clock (milliseconds since the epoch; 0: the real clock), for tests
    pub fn set_clock(&self, ms: u64) {
        self.shared.clock.store(ms, Ordering::Relaxed);
    }

    pub fn queued_bytes(&self) -> usize {
        self.queue.state.lock().unwrap_or_else(|e| e.into_inner()).put_bytes
    }

    pub fn dropped(&self) -> u64 {
        self.shared.counters.dropped.load(Ordering::Relaxed)
    }

    fn with_reader<T>(&self, f: impl FnOnce(&Connection) -> rusqlite::Result<T>) -> Result<T> {
        let store_id = self.shared.store_id;
        let tls_conn = TLS_READERS.with(|cell| {
            let mut list = cell.borrow_mut();
            list.retain(|(_, w, _)| w.upgrade().is_some_and(|s| !s.closed.load(Ordering::Acquire)));
            if let Some(pos) = list.iter().position(|(id, _, _)| *id == store_id) {
                Some(list.swap_remove(pos).2)
            } else {
                None
            }
        });
        let conn = match tls_conn {
            Some(c) => c,
            None => {
                let pooled = {
                    let mut readers = self.shared.readers.lock().unwrap_or_else(|e| e.into_inner());
                    readers.pop()
                };
                match pooled {
                    Some(c) => c,
                    None => open_reader_connection(&self.shared.dir.join("index.sqlite"))?,
                }
            }
        };
        let res = f(&conn);
        if res.is_ok() && !self.shared.closed.load(Ordering::Acquire) {
            let overflow = TLS_READERS.with(|cell| {
                let mut list = cell.borrow_mut();
                if list.len() < 4 {
                    list.push((store_id, Arc::downgrade(&self.shared), conn));
                    None
                } else {
                    Some(conn)
                }
            });
            if let Some(conn) = overflow {
                let mut readers = self.shared.readers.lock().unwrap_or_else(|e| e.into_inner());
                if readers.len() < self.shared.reader_cap {
                    readers.push(conn);
                }
            }
        }
        Ok(res?)
    }

    fn record_touch(&self, id: i64, row_last_used: i64, row_app: u32) {
        let app = self.shared.app.load(Ordering::Relaxed);
        let (now, is_test_clock) = self.shared.coarse_or_test_now();
        let shard = &self.shared.touches[touch_shard(id)];
        if !is_test_clock && row_app == app && now.saturating_sub(row_last_used) < TOUCH_COOLDOWN_MS {
            if let Ok(map) = shard.try_lock() {
                if !map.contains_key(&id) {
                    return;
                }
            }
        }
        let mut map = shard.lock().unwrap_or_else(|e| e.into_inner());
        if !is_test_clock {
            if let Some(prev) = map.get(&id) {
                if prev.app == app && now.saturating_sub(prev.at) < TOUCH_COOLDOWN_MS {
                    return;
                }
            } else if row_app == app && now.saturating_sub(row_last_used) < TOUCH_COOLDOWN_MS {
                return;
            }
        }
        map.insert(id, Touch { at: now, app });
    }

    pub fn get(&self, ns: &str, key: &[u8]) -> Result<Option<Vec<u8>>> {
        check(ns, key, 0)?;
        if let Some(live_stamp) = self.shared.shm_stamp() {
            let h = hash_key(ns, key);
            let idx = self.shared.key_index.read().unwrap_or_else(|e| e.into_inner());
            if idx.stamp == Some(live_stamp) && !idx.hashes.contains(&h) {
                self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
                return Ok(None);
            }
        }

        let row = self.with_reader(|conn| {
            let mut stmt = conn.prepare_cached(
                "SELECT id, size, crc, value, in_file, last_used, app FROM entries WHERE ns = ?1 AND key = ?2",
            )?;
            stmt.query_row(params![ns, key], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, u32>(2)?,
                    r.get::<_, Option<Vec<u8>>>(3)?,
                    r.get::<_, bool>(4)?,
                    r.get::<_, i64>(5)?,
                    r.get::<_, u32>(6)?,
                ))
            })
            .optional()
        })?;
        let Some((id, size, crc, inline, in_file, row_last_used, row_app)) = row else {
            self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
            return Ok(None);
        };
        let value = if in_file {
            match fs::read(self.shared.blob_path(id)) {
                Ok(v) => Some(v),
                // Removed after a commit this read's snapshot predates (an overwrite, eviction or
                // clear) or by hand: a miss, not damage; open removes rows whose file is gone
                Err(_) => {
                    self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
                    return Ok(None);
                }
            }
        } else {
            inline
        };
        match value {
            Some(v) if v.len() as i64 == size && crc32fast::hash(&v) == crc => {
                self.record_touch(id, row_last_used, row_app);
                self.shared.counters.hits.fetch_add(1, Ordering::Relaxed);
                Ok(Some(v))
            }
            _ => {
                // Ids are never reused (AUTOINCREMENT): this deletes the damaged entry only
                self.shared.counters.corrupt.fetch_add(1, Ordering::Relaxed);
                self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
                self.queue.send(Op::Delete { id });
                Ok(None)
            }
        }
    }

    /// Queues a value without waiting for the writer. `Error::Busy` means it was not copied or
    /// queued. A later get may miss until the writer commits the value.
    pub fn put(&self, ns: &str, key: &[u8], value: &[u8]) -> Result<()> {
        check(ns, key, value.len())?;
        let permit = self.queue.reserve(ns.len() + key.len() + value.len()).inspect_err(|e| {
            if matches!(e, Error::Busy) {
                self.shared.counters.dropped.fetch_add(1, Ordering::Relaxed);
            }
        })?;
        let op = Op::Put {
            ns: ns.to_owned(),
            key: key.to_vec(),
            value: value.to_vec(),
            at: self.shared.now(),
            app: self.shared.app.load(Ordering::Relaxed),
            permit,
        };
        if self.queue.send(op) {
            self.shared.counters.puts.fetch_add(1, Ordering::Relaxed);
            Ok(())
        } else {
            Err(Error::Closed)
        }
    }

    /// Waits until everything queued so far is committed (and evicted down to the budget).
    /// Returns `false` if the store is closed or the batch/eviction failed.
    pub fn flush(&self) -> bool {
        let (tx, rx) = mpsc::channel();
        if self.queue.send(Op::Flush(tx)) {
            rx.recv().unwrap_or(false)
        } else {
            // If close disconnected the queue, the writer may still be draining it.
            drop(self.writer.lock().unwrap_or_else(|e| e.into_inner()));
            false
        }
    }

    pub fn clear(&self) -> bool {
        self.clear_entries(None)
    }

    fn clear_entries(&self, app: Option<u32>) -> bool {
        // A separate flush can land in a later batch and miss the clear's failure.
        let (tx, rx) = mpsc::channel();
        self.queue.send(Op::Clear(app, tx)) && rx.recv().unwrap_or(false)
    }

    pub fn stats(&self) -> Stats {
        let c = &self.shared.counters;
        Stats {
            entries: self.shared.entries.load(Ordering::Relaxed),
            bytes: self.shared.bytes.load(Ordering::Relaxed),
            budget: self.shared.budget.load(Ordering::Relaxed),
            hits: c.hits.load(Ordering::Relaxed),
            misses: c.misses.load(Ordering::Relaxed),
            puts: c.puts.load(Ordering::Relaxed),
            evicted: c.evicted.load(Ordering::Relaxed),
            corrupt: c.corrupt.load(Ordering::Relaxed),
        }
    }

    fn usage(&self, col: UsageColumn, flush: bool) -> Result<Vec<(rusqlite::types::Value, Usage)>> {
        if flush && !self.flush() {
            return Err(Error::Io(io::Error::other("flush failed")));
        }
        self.with_reader(|conn| {
            let mut stmt = conn.prepare_cached(col.sql())?;
            let rows = stmt.query_map([], |r| {
                Ok((r.get(0)?, Usage { entries: r.get::<_, i64>(1)? as u64, bytes: r.get::<_, i64>(2)? as u64 }))
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
    }

    fn map_app_usage(rows: Vec<(rusqlite::types::Value, Usage)>) -> Vec<(u32, Usage)> {
        rows.into_iter()
            .filter_map(|(v, u)| match v {
                rusqlite::types::Value::Integer(app) => Some((app as u32, u)),
                _ => None,
            })
            .collect()
    }

    fn map_namespace_usage(rows: Vec<(rusqlite::types::Value, Usage)>) -> Vec<(String, Usage)> {
        rows.into_iter()
            .filter_map(|(v, u)| match v {
                rusqlite::types::Value::Text(ns) => Some((ns, u)),
                _ => None,
            })
            .collect()
    }

    /// Entries and bytes by the game that used them last (0: Steam, gamescope and other use
    /// outside a game), largest first
    pub fn usage_by_app(&self) -> Result<Vec<(u32, Usage)>> {
        Ok(Self::map_app_usage(self.usage(UsageColumn::App, true)?))
    }

    /// Non-flushing snapshot of usage by app for live UI telemetry
    pub fn usage_by_app_cached(&self) -> Result<Vec<(u32, Usage)>> {
        Ok(Self::map_app_usage(self.usage(UsageColumn::App, false)?))
    }

    /// Entries and bytes by namespace (graphics path and format), largest first
    pub fn usage_by_namespace(&self) -> Result<Vec<(String, Usage)>> {
        Ok(Self::map_namespace_usage(self.usage(UsageColumn::Namespace, true)?))
    }

    /// Non-flushing snapshot of usage by namespace for live UI telemetry
    pub fn usage_by_namespace_cached(&self) -> Result<Vec<(String, Usage)>> {
        Ok(Self::map_namespace_usage(self.usage(UsageColumn::Namespace, false)?))
    }

    /// Removes the entries a game used last (0: those used outside a game)
    pub fn clear_app(&self, app: u32) -> bool {
        self.clear_entries(Some(app))
    }

    pub fn close(&self) {
        // Hold this lock through the join so concurrent flush/close calls wait for the drain.
        let mut writer = self.writer.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(writer) = writer.take() {
            self.queue.close();
            let _ = writer.join();
            self.shared.closed.store(true, Ordering::Release);
            self.shared.readers.lock().unwrap_or_else(|e| e.into_inner()).clear();
            let store_id = self.shared.store_id;
            TLS_READERS.with(|cell| {
                cell.borrow_mut().retain(|(id, w, _)| {
                    *id != store_id && w.upgrade().is_some_and(|s| !s.closed.load(Ordering::Acquire))
                });
            });
        }
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        self.close();
    }
}

#[derive(Clone, Copy)]
enum UsageColumn {
    App,
    Namespace,
}

impl UsageColumn {
    fn sql(self) -> &'static str {
        match self {
            UsageColumn::App => "SELECT app, COUNT(*), SUM(size) FROM entries GROUP BY app ORDER BY 3 DESC, 1",
            UsageColumn::Namespace => "SELECT ns, COUNT(*), SUM(size) FROM entries GROUP BY ns ORDER BY 3 DESC, 1",
        }
    }
}

fn check(ns: &str, key: &[u8], value_len: usize) -> Result<()> {
    if ns.is_empty() || ns.len() > NAMESPACE_MAX {
        return Err(Error::Invalid("namespace"));
    }
    if key.is_empty() || key.len() > KEY_MAX {
        return Err(Error::Invalid("key"));
    }
    if value_len > VALUE_MAX {
        return Err(Error::Invalid("value size"));
    }
    Ok(())
}

static STAGE_SEQ: AtomicU64 = AtomicU64::new(0);

struct StagedBlob {
    path: PathBuf,
    moved: bool,
}

impl StagedBlob {
    fn stage(dir: &Path, value: &[u8]) -> io::Result<Self> {
        let tmp_dir = dir.join("tmp");
        let pid = std::process::id();
        let mut retried_dir = false;
        loop {
            let seq = STAGE_SEQ.fetch_add(1, Ordering::Relaxed);
            let path = tmp_dir.join(format!("stage.{pid}.{seq}"));
            let mut f = match fs::OpenOptions::new().write(true).create_new(true).open(&path) {
                Ok(f) => f,
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) if e.kind() == io::ErrorKind::NotFound && !retried_dir => {
                    retried_dir = true;
                    fs::create_dir_all(&tmp_dir)?;
                    continue;
                }
                Err(e) => return Err(e),
            };
            if let Err(e) = f.write_all(value) {
                drop(f);
                let _ = fs::remove_file(&path);
                return Err(e);
            }
            return Ok(StagedBlob { path, moved: false });
        }
    }

    fn move_to(&mut self, dest: &Path) -> io::Result<()> {
        if let Err(e) = fs::rename(&self.path, dest) {
            if e.kind() == io::ErrorKind::NotFound {
                if let Some(parent) = dest.parent() {
                    fs::create_dir_all(parent)?;
                }
                fs::rename(&self.path, dest)?;
            } else {
                return Err(e);
            }
        }
        self.moved = true;
        Ok(())
    }
}

impl Drop for StagedBlob {
    fn drop(&mut self) {
        if !self.moved {
            let _ = fs::remove_file(&self.path);
        }
    }
}

enum StagedPayload {
    Inline(Vec<u8>),
    Staged(StagedBlob),
}

enum BatchOp {
    Put { ns: String, key: Vec<u8>, size: usize, crc: u32, payload: StagedPayload, at: i64, app: u32 },
    Delete(i64),
    Clear,
    ClearApp(u32),
}

enum Waiter {
    Flush(Sender<bool>),
    Control(Sender<bool>),
}

struct PreparedBatch {
    ops: Vec<BatchOp>,
    waiters: Vec<Waiter>,
    evict: bool,
    staging_failed: bool,
    permits: Vec<PutPermit>,
}

#[derive(Default)]
struct BatchDelta {
    entries: i64,
    bytes: i64,
}

fn drain_touches(shared: &Shared) -> Vec<(i64, Touch)> {
    let mut all = Vec::new();
    for shard in &shared.touches {
        let mut map = shard.lock().unwrap_or_else(|e| e.into_inner());
        all.extend(map.drain());
    }
    all
}

fn restore_touches(shared: &Shared, touches: Vec<(i64, Touch)>) {
    if touches.is_empty() {
        return;
    }
    for (id, touch) in touches {
        let mut map = shared.touches[touch_shard(id)].lock().unwrap_or_else(|e| e.into_inner());
        map.entry(id)
            .and_modify(|cur| {
                if touch.at > cur.at {
                    *cur = touch;
                }
            })
            .or_insert(touch);
    }
}

struct Writer {
    shared: Arc<Shared>,
    conn: Connection,
    needs_recount: bool,
}

impl Writer {
    fn run(mut self, rx: Receiver<Op>) {
        let mut ops = Vec::new();
        loop {
            let closing = match rx.recv_timeout(FLUSH_INTERVAL) {
                Ok(op) => {
                    ops.push(op);
                    ops.extend(rx.try_iter().take(BATCH_MAX - 1));
                    false
                }
                Err(RecvTimeoutError::Timeout) => false,
                Err(RecvTimeoutError::Disconnected) => true,
            };
            self.process(&mut ops);
            if closing {
                break;
            }
        }
    }

    fn process(&mut self, ops: &mut Vec<Op>) {
        self.shared.coarse_now.store(now_ms(), Ordering::Relaxed);
        let prepared = self.prepare_batch(ops);
        let batch_ok = match self.batch(prepared.ops) {
            Ok(()) => true,
            Err(e) => {
                eprintln!("shader-store: write batch failed: {e}");
                false
            }
        };
        // Return all put permits even after a failed transaction, before waking callers.
        drop(prepared.permits);
        let mut evict_ok = true;
        if prepared.evict || self.shared.bytes.load(Ordering::Relaxed) > self.shared.budget.load(Ordering::Relaxed) {
            if let Err(e) = self.evict() {
                eprintln!("shader-store: eviction failed: {e}");
                evict_ok = false;
            }
        }
        for waiter in prepared.waiters {
            let _ = match waiter {
                Waiter::Control(tx) => tx.send(batch_ok && evict_ok),
                Waiter::Flush(tx) => tx.send(batch_ok && evict_ok && !prepared.staging_failed),
            };
        }
    }

    fn prepare_batch(&mut self, ops: &mut Vec<Op>) -> PreparedBatch {
        let mut out = Vec::with_capacity(ops.len());
        let mut waiters = Vec::new();
        let mut evict = false;
        let mut staging_failed = false;
        let mut permits = Vec::new();
        for op in ops.drain(..) {
            match op {
                Op::Flush(waiter) => waiters.push(Waiter::Flush(waiter)),
                Op::Evict => evict = true,
                Op::Clear(app, done) => {
                    waiters.push(Waiter::Control(done));
                    out.push(app.map_or(BatchOp::Clear, BatchOp::ClearApp));
                }
                Op::Delete { id } => out.push(BatchOp::Delete(id)),
                Op::Put { ns, key, value, at, app, permit } => {
                    let size = value.len();
                    let crc = crc32fast::hash(&value);
                    let payload = if size > INLINE_MAX {
                        match StagedBlob::stage(&self.shared.dir, &value) {
                            Ok(blob) => StagedPayload::Staged(blob),
                            Err(e) => {
                                eprintln!("shader-store: blob staging failed (skipping put): {e}");
                                staging_failed = true;
                                continue;
                            }
                        }
                    } else {
                        StagedPayload::Inline(value)
                    };
                    permits.push(permit);
                    out.push(BatchOp::Put { ns, key, size, crc, payload, at, app });
                }
            }
        }
        PreparedBatch { ops: out, waiters, evict, staging_failed, permits }
    }

    fn batch(&mut self, ops: Vec<BatchOp>) -> Result<()> {
        if self.needs_recount && self.recount().is_ok() {
            self.needs_recount = false;
        }
        let touches = drain_touches(&self.shared);
        if ops.is_empty() && touches.is_empty() {
            return Ok(());
        }
        let shared = self.shared.clone();
        let pre_stamp = shared.shm_stamp();
        // IMMEDIATE: take the write lock first (waiting for another process' writer up to the busy
        // timeout); a deferred transaction that reads first fails at once when it upgrades
        let tx = match self.conn.transaction_with_behavior(TransactionBehavior::Immediate) {
            Ok(tx) => tx,
            Err(e) => {
                restore_touches(&shared, touches);
                return Err(e.into());
            }
        };
        let mut files = Files::default();
        let mut delta = BatchDelta::default();
        let mut added_hashes = Vec::new();
        let mut cleared_all = false;
        let mut need_index_rebuild = false;
        let result = (|| -> Result<()> {
            // Reads happened before the ops queued after them: a game's clear or an eviction
            // in this batch must see who used an entry last
            if !touches.is_empty() {
                let mut stmt = tx
                    .prepare_cached("UPDATE entries SET last_used = MAX(last_used, ?2), app = ?3 WHERE id = ?1")?;
                for (id, touch) in &touches {
                    stmt.execute(params![id, touch.at, touch.app])?;
                }
            }
            for op in ops {
                match op {
                    BatchOp::Put { ns, key, size, crc, payload, at, app } => {
                        let replaced = put(&tx, &shared, &mut files, &mut delta, &ns, &key, size, crc, payload, at, app)?;
                        if replaced {
                            need_index_rebuild = true;
                        } else {
                            added_hashes.push(hash_key(&ns, &key));
                        }
                    }
                    BatchOp::Delete(id) => {
                        if delete(&tx, &shared, &mut files, &mut delta, id)? {
                            need_index_rebuild = true;
                        }
                    }
                    BatchOp::Clear => {
                        let mut deleted_blobs = Vec::new();
                        {
                            let mut stmt = tx.prepare_cached("SELECT id FROM entries WHERE in_file = 1")?;
                            let rows = stmt.query_map([], |r| r.get::<_, i64>(0))?;
                            for id in rows {
                                deleted_blobs.push(id?);
                            }
                        }
                        let (count, total_bytes): (i64, i64) = tx.query_row(
                            "SELECT COUNT(*), COALESCE(SUM(size), 0) FROM entries",
                            [],
                            |r| Ok((r.get(0)?, r.get(1)?)),
                        )?;
                        tx.execute("DELETE FROM entries", [])?;
                        for id in deleted_blobs {
                            files.removed.push(shared.blob_path(id));
                        }
                        delta.entries -= count;
                        delta.bytes -= total_bytes;
                        cleared_all = true;
                        added_hashes.clear();
                        need_index_rebuild = false;
                    }
                    BatchOp::ClearApp(app) => {
                        let mut deleted_blobs = Vec::new();
                        {
                            let mut stmt = tx.prepare_cached("SELECT id FROM entries WHERE app = ?1 AND in_file = 1")?;
                            let rows = stmt.query_map(params![app], |r| r.get::<_, i64>(0))?;
                            for id in rows {
                                deleted_blobs.push(id?);
                            }
                        }
                        let (count, total_bytes): (i64, i64) = tx.query_row(
                            "SELECT COUNT(*), COALESCE(SUM(size), 0) FROM entries WHERE app = ?1",
                            params![app],
                            |r| Ok((r.get(0)?, r.get(1)?)),
                        )?;
                        tx.execute("DELETE FROM entries WHERE app = ?1", params![app])?;
                        for id in deleted_blobs {
                            files.removed.push(shared.blob_path(id));
                        }
                        delta.entries -= count;
                        delta.bytes -= total_bytes;
                        need_index_rebuild = true;
                    }
                }
            }
            Ok(())
        })();
        match result.and_then(|()| tx.commit().map_err(Error::from)) {
            Ok(()) => {
                files.committed();
                apply_signed_delta(&shared.entries, delta.entries);
                apply_signed_delta(&shared.bytes, delta.bytes);
                let post_stamp = shared.shm_stamp();
                let clean_single_step = matches!(
                    (pre_stamp, post_stamp),
                    (Some((d1, i1, a)), Some((d2, i2, b))) if d1 == d2 && i1 == i2 && b[0] == a[0].wrapping_add(1) && b[2] == a[2] && b[3] == a[3]
                );
                if need_index_rebuild {
                    refresh_key_index_consistent(&self.conn, &shared);
                } else {
                    let mut idx = shared.key_index.write().unwrap_or_else(|e| e.into_inner());
                    if cleared_all {
                        idx.hashes.clear();
                        idx.hashes.extend(added_hashes);
                        idx.stamp = if clean_single_step { post_stamp } else { None };
                    } else if clean_single_step && idx.stamp == pre_stamp {
                        idx.hashes.extend(added_hashes);
                        idx.stamp = post_stamp;
                    } else {
                        drop(idx);
                        refresh_key_index_consistent(&self.conn, &shared);
                    }
                }
                Ok(())
            }
            Err(e) => {
                files.rolled_back();
                restore_touches(&shared, touches);
                if self.recount().is_err() {
                    self.needs_recount = true;
                } else {
                    self.needs_recount = false;
                }
                refresh_key_index_consistent(&self.conn, &shared);
                Err(e)
            }
        }
    }

    fn recount(&self) -> Result<()> {
        let mut stmt = self.conn.prepare_cached("SELECT COUNT(*), COALESCE(SUM(size), 0) FROM entries")?;
        let (entries, bytes): (i64, i64) = stmt.query_row([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        self.shared.entries.store(entries as u64, Ordering::Relaxed);
        self.shared.bytes.store(bytes as u64, Ordering::Relaxed);
        Ok(())
    }

    /// Least recently used entries go until the store is at EVICT_TARGET_PERCENT of the budget.
    /// The total is recounted first: another process may have written to the same store.
    fn evict(&mut self) -> Result<()> {
        if let Err(e) = self.recount() {
            self.needs_recount = true;
            return Err(e);
        }
        self.needs_recount = false;
        let budget = self.shared.budget.load(Ordering::Relaxed);
        let mut running_bytes = self.shared.bytes.load(Ordering::Relaxed);
        if running_bytes <= budget {
            return Ok(());
        }
        let target = (budget as u128 * EVICT_TARGET_PERCENT as u128 / 100) as u64;
        let shared = self.shared.clone();
        let mut evicted_any = false;
        while running_bytes > target {
            let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let victims: Vec<(i64, i64, bool)> = {
                let mut stmt =
                    tx.prepare_cached("SELECT id, size, in_file FROM entries ORDER BY last_used, id LIMIT 256")?;
                let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
                rows.collect::<rusqlite::Result<_>>()?
            };
            if victims.is_empty() {
                break;
            }
            let mut files = Files::default();
            let mut victim_ids = Vec::with_capacity(victims.len());
            let mut bytes_freed: i64 = 0;
            for (id, size, in_file) in victims {
                if running_bytes <= target {
                    break;
                }
                victim_ids.push(id);
                if in_file {
                    files.removed.push(shared.blob_path(id));
                }
                bytes_freed += size;
                running_bytes = running_bytes.saturating_sub(size.max(0) as u64);
            }
            if victim_ids.is_empty() {
                break;
            }
            delete_ids_chunk(&tx, &victim_ids)?;
            let evict_count = victim_ids.len() as u64;
            match tx.commit() {
                Ok(()) => {
                    files.committed();
                    apply_signed_delta(&shared.entries, -(evict_count as i64));
                    apply_signed_delta(&shared.bytes, -bytes_freed);
                    shared.counters.evicted.fetch_add(evict_count, Ordering::Relaxed);
                    evicted_any = true;
                }
                Err(e) => {
                    files.rolled_back();
                    if self.recount().is_err() {
                        self.needs_recount = true;
                    }
                    refresh_key_index_consistent(&self.conn, &shared);
                    return Err(e.into());
                }
            }
        }
        if evicted_any {
            refresh_key_index_consistent(&self.conn, &shared);
        }
        Ok(())
    }
}

/// Files a transaction wrote and the files of the entries it deleted. A deleted entry's file
/// stays until the commit (a reader whose snapshot predates it still finds it, and a rollback
/// keeps the row); a written file goes again if the transaction does not commit.
#[derive(Default)]
struct Files {
    written: Vec<PathBuf>,
    removed: Vec<PathBuf>,
}

impl Files {
    fn committed(self) {
        for path in self.removed {
            let _ = fs::remove_file(path);
        }
    }

    fn rolled_back(self) {
        for path in self.written {
            let _ = fs::remove_file(path);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn put(
    tx: &rusqlite::Transaction,
    shared: &Shared,
    files: &mut Files,
    delta: &mut BatchDelta,
    ns: &str,
    key: &[u8],
    size: usize,
    crc: u32,
    mut payload: StagedPayload,
    at: i64,
    app: u32,
) -> Result<bool> {
    let old: Option<i64> = {
        let mut stmt = tx.prepare_cached("SELECT id FROM entries WHERE ns = ?1 AND key = ?2")?;
        stmt.query_row(params![ns, key], |r| r.get(0)).optional()?
    };
    let mut replaced = false;
    if let Some(id) = old {
        replaced = delete(tx, shared, files, delta, id)?;
    }
    let (inline, in_file) = match &payload {
        StagedPayload::Inline(v) => (Some(v.as_slice()), false),
        StagedPayload::Staged(_) => (None, true),
    };
    {
        let mut stmt = tx.prepare_cached(
            "INSERT INTO entries (ns, key, size, crc, value, in_file, created, last_used, app)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7, ?8)",
        )?;
        stmt.execute(params![ns, key, size as i64, crc, inline, in_file, at, app])?;
    }
    let id = tx.last_insert_rowid();
    delta.bytes += size as i64;
    delta.entries += 1;
    if let StagedPayload::Staged(blob) = &mut payload {
        let path = shared.blob_path(id);
        blob.move_to(&path)?;
        files.written.push(path);
    }
    Ok(replaced)
}

fn delete(
    tx: &rusqlite::Transaction,
    shared: &Shared,
    files: &mut Files,
    delta: &mut BatchDelta,
    id: i64,
) -> Result<bool> {
    let row: Option<(i64, bool)> = {
        let mut stmt = tx.prepare_cached("SELECT size, in_file FROM entries WHERE id = ?1")?;
        stmt.query_row(params![id], |r| Ok((r.get(0)?, r.get(1)?))).optional()?
    };
    let Some((size, in_file)) = row else { return Ok(false) };
    {
        let mut stmt = tx.prepare_cached("DELETE FROM entries WHERE id = ?1")?;
        stmt.execute(params![id])?;
    }
    if in_file {
        files.removed.push(shared.blob_path(id));
    }
    delta.bytes -= size;
    delta.entries -= 1;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usage_reuses_reader_pool_connections() {
        let dir = tempfile::tempdir().unwrap();
        let s = Store::open(dir.path(), 1 << 30).unwrap();
        s.set_app(100);
        s.put("kk-msl", b"k1", b"v1").unwrap();
        s.set_app(200);
        s.put("dxmt", b"k2", b"v2").unwrap();
        assert!(s.flush());

        let expected_cap = reader_pool_cap();
        {
            let readers = s.shared.readers.lock().unwrap();
            assert_eq!(readers.len(), expected_cap);
        }

        let mut seen = HashSet::new();
        for _ in 0..50 {
            let apps = s.usage_by_app_cached().unwrap();
            assert_eq!(apps.len(), 2);
            let nss = s.usage_by_namespace_cached().unwrap();
            assert_eq!(nss.len(), 2);
            s.with_reader(|conn| {
                seen.insert(unsafe { conn.handle() as usize });
                Ok(())
            })
            .unwrap();
        }
        assert_eq!(seen.len(), 1, "repeated queries on one thread must reuse one thread-local reader");
        assert!(s.shared.readers.lock().unwrap().len() <= expected_cap);
    }

    const WAIT: Duration = Duration::from_secs(5);
    const OPTIONS: Options = Options { budget: 1 << 30, orphan_age: ORPHAN_AGE };

    #[test]
    fn bounded_put_bytes_include_the_writer_batch_and_preserve_jumbo_values() {
        let dir = tempfile::tempdir().unwrap();
        let (held, holding) = mpsc::channel();
        let (resume, paused) = mpsc::channel();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: 12, ops: 4 }, move |mut writer, rx| {
            let mut ops = vec![rx.recv_timeout(WAIT).unwrap(), rx.recv_timeout(WAIT).unwrap()];
            held.send(()).unwrap();
            paused.recv_timeout(WAIT).unwrap();
            ops.extend(rx.try_iter());
            writer.process(&mut ops);
            // Hold the jumbo put until clear_app queues its clear at full put capacity.
            ops.push(rx.recv_timeout(WAIT).unwrap());
            held.send(()).unwrap();
            ops.push(rx.recv_timeout(WAIT).unwrap());
            writer.process(&mut ops);
            writer.run(rx);
        })
        .unwrap();

        store.put("n", b"a", b"123456").unwrap(); // 8 bytes including namespace and key
        holding.recv_timeout(WAIT).unwrap();
        store.put("n", b"b", b"12").unwrap(); // the full 12-byte budget
        assert!(matches!(store.put("n", b"c", b""), Err(Error::Busy)));
        assert!(matches!(store.put("n", b"j", b"12345678901"), Err(Error::Busy)));
        assert_eq!(store.stats().puts, 2);
        let (waiter, flushed) = mpsc::channel();
        assert!(store.queue.send(Op::Flush(waiter)), "flush bypasses the saturated put limit");
        resume.send(()).unwrap();
        flushed.recv_timeout(WAIT).unwrap();
        assert_eq!(store.get("n", b"a").unwrap().as_deref(), Some(&b"123456"[..]));
        assert_eq!(store.get("n", b"b").unwrap().as_deref(), Some(&b"12"[..]));
        assert_eq!(store.get("n", b"c").unwrap(), None);

        store.set_app(1);
        store.put("n", b"j", b"12345678901").unwrap();
        holding.recv_timeout(WAIT).unwrap();
        assert!(matches!(store.put("n", b"c", b""), Err(Error::Busy)));
        assert!(store.clear_app(0));
        assert_eq!(store.get("n", b"a").unwrap(), None);
        assert_eq!(store.get("n", b"b").unwrap(), None);
        assert_eq!(store.get("n", b"j").unwrap().as_deref(), Some(&b"12345678901"[..]));
        store.put("n", b"c", b"").unwrap();
        store.flush();
        assert_eq!(store.get("n", b"c").unwrap(), Some(Vec::new()));
    }

    #[test]
    fn bounded_put_concurrent_producers_and_close_drain() {
        let dir = tempfile::tempdir().unwrap();
        let (closed, closing) = mpsc::channel();
        let (resume, paused) = mpsc::channel();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: 400, ops: 3 }, move |mut writer, rx| {
            let mut ops: Vec<_> = rx.into_iter().collect();
            closed.send(()).unwrap();
            paused.recv_timeout(WAIT).unwrap();
            writer.process(&mut ops);
        })
        .unwrap();
        let start = std::sync::Barrier::new(8);
        let accepted = std::thread::scope(|scope| {
            let (store, start) = (&store, &start);
            let writers: Vec<_> = (0..8u8)
                .map(|key| {
                    scope.spawn(move || {
                        start.wait();
                        match store.put("n", &[key], b"") {
                            Ok(()) => Some(key),
                            Err(Error::Busy) => None,
                            Err(e) => panic!("unexpected put error: {e}"),
                        }
                    })
                })
                .collect();
            writers.into_iter().filter_map(|task| task.join().unwrap()).collect::<Vec<_>>()
        });
        assert_eq!(accepted.len(), 3);
        assert_eq!(store.stats().puts, 3);

        std::thread::scope(|scope| {
            let closer = scope.spawn(|| store.close());
            closing.recv_timeout(WAIT).unwrap();
            assert!(matches!(store.put("n", b"late", b""), Err(Error::Closed)));
            resume.send(()).unwrap();
            closer.join().unwrap();
        });
        let reopened = Store::open_with(dir.path(), OPTIONS).unwrap();
        for key in 0..8u8 {
            assert_eq!(reopened.get("n", &[key]).unwrap().is_some(), accepted.contains(&key));
        }
        assert_eq!(reopened.get("n", b"late").unwrap(), None);
    }

    #[test]
    fn bounded_put_recovers_after_a_failed_write() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: INLINE_MAX, ops: 1 }, Writer::run).unwrap();
        // A missing tmp/ is recreated: only a file in its place makes staging fail
        fs::remove_dir(dir.path().join("tmp")).unwrap();
        fs::write(dir.path().join("tmp"), b"").unwrap();
        let blob = vec![0x67; INLINE_MAX + 1];
        store.put("n", b"fails", &blob).unwrap();
        store.flush();
        assert_eq!(store.get("n", b"fails").unwrap(), None);

        fs::remove_file(dir.path().join("tmp")).unwrap();
        store.put("n", b"recovers", &blob).unwrap();
        store.flush();
        assert_eq!(store.get("n", b"recovers").unwrap(), Some(blob));
    }

    #[test]
    fn bounded_put_rejects_a_disconnected_writer() {
        let dir = tempfile::tempdir().unwrap();
        let (stopped, done) = mpsc::channel();
        let (stop, running) = mpsc::channel();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: 2, ops: 1 }, move |_, rx| {
            running.recv_timeout(WAIT).unwrap();
            drop(rx);
            stopped.send(()).unwrap();
        })
        .unwrap();
        stop.send(()).unwrap();
        done.recv_timeout(WAIT).unwrap();

        assert!(matches!(store.put("n", b"a", b""), Err(Error::Closed)));
        assert_eq!(store.queue.state.lock().unwrap().puts, 0);
        assert!(matches!(store.put("n", b"b", b""), Err(Error::Closed)));
        assert_eq!(store.stats().puts, 0);
        assert!(!store.clear());
        assert!(!store.clear_app(0));
        store.flush();
        store.close();
    }
}
