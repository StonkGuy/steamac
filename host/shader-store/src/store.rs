//! The store itself: an SQLite index (WAL) of (namespace, key) -> value, small values inline and
//! large ones in `blobs/<id>`, each with its CRC-32. Reads come from a small pool of connections on
//! the calling thread; writes, last-use updates and eviction go to one writer thread in batched
//! transactions, so an engine's compile thread never waits for the disk.
//!
//! Crash safety: a large value is written to `tmp/` and renamed into `blobs/` before the
//! transaction that adds its row commits; at open, files without a row and rows without a file
//! are removed (files only once ORPHAN_AGE old: another process sharing the store may be between
//! its rename and its commit). A value whose CRC does not match is a miss and its entry is
//! deleted. A corrupt database or incompatible schema version is recreated: this is a cache.

use std::collections::HashMap;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, ErrorCode, OpenFlags, OptionalExtension, TransactionBehavior};

/// Values up to this size live in the database row, larger ones in `blobs/<id>`
pub const INLINE_MAX: usize = 256 * 1024;
pub const KEY_MAX: usize = 4096;
pub const NAMESPACE_MAX: usize = 64;
pub const VALUE_MAX: usize = 512 * 1024 * 1024;
const SCHEMA_VERSION: i32 = 2;
const READERS: usize = 4;
/// Eviction takes the store down to this share of the budget, so it does not run on every put
const EVICT_TARGET_PERCENT: u64 = 90;
/// Last-use updates and queued writes are committed at least this often
const FLUSH_INTERVAL: Duration = Duration::from_millis(1000);
const BATCH_MAX: usize = 512;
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
}

/// Milliseconds since the epoch; a clock before 1970 counts as 0
pub fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

enum Op {
    Put { ns: String, key: Vec<u8>, value: Vec<u8>, at: i64, app: u32 },
    Delete { id: i64 },
    Clear(Sender<bool>),
    ClearApp { app: u32, done: Sender<bool> },
    Evict,
    Flush(Sender<bool>),
    Close,
}

#[derive(Clone, Copy)]
struct Touch {
    at: i64,
    app: u32,
}

struct Shared {
    dir: PathBuf,
    readers: Mutex<Vec<Connection>>,
    touches: Mutex<HashMap<i64, Touch>>,
    budget: AtomicU64,
    app: AtomicU32,
    bytes: AtomicU64,
    entries: AtomicU64,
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

    fn blob_path(&self, id: i64) -> PathBuf {
        self.dir.join("blobs").join(id.to_string())
    }
}

pub struct Store {
    shared: Arc<Shared>,
    tx: Mutex<Sender<Op>>,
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
                let _ = fs::remove_file(dir.join(name));
            }
            let _ = fs::remove_dir_all(dir.join("blobs"));
            let _ = fs::remove_dir_all(dir.join("tmp"));
            fs::create_dir_all(dir.join("blobs"))?;
            let mut conn = open_connection(&db)?;
            ensure_schema(&mut conn)?;
            Ok(conn)
        }
        Err(e) => Err(Error::Sql(e)),
    }
}

/// Files of `blobs/` and `tmp/` that are not an entry's go once ORPHAN_AGE old (a crash between
/// the rename and the commit, or another process's write that never committed); rows of files
/// that are gone go at once (a file removed by hand)
fn reconcile(conn: &Connection, dir: &Path, orphan_age: Duration) -> Result<()> {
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
    let mut in_db = std::collections::HashSet::new();
    {
        let mut stmt = conn.prepare("SELECT id FROM entries WHERE in_file = 1")?;
        for id in stmt.query_map([], |r| r.get::<_, i64>(0))? {
            in_db.insert(id?);
        }
    }
    let mut on_disk = std::collections::HashSet::new();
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
    for id in in_db.difference(&on_disk) {
        conn.execute("DELETE FROM entries WHERE id = ?1", params![id])?;
    }
    Ok(())
}

impl Store {
    pub fn open(dir: &Path, budget: u64) -> Result<Store> {
        Store::open_with(dir, Options::new(budget))
    }

    pub fn open_with(dir: &Path, options: Options) -> Result<Store> {
        let budget = options.budget;
        fs::create_dir_all(dir.join("blobs"))?;
        let writer_conn = open_index(dir)?;
        reconcile(&writer_conn, dir, options.orphan_age)?;
        let (entries, bytes): (i64, i64) =
            writer_conn.query_row("SELECT COUNT(*), COALESCE(SUM(size), 0) FROM entries", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?;
        let mut readers = Vec::with_capacity(READERS);
        for _ in 0..READERS {
            readers.push(open_connection(&dir.join("index.sqlite"))?);
        }
        let shared = Arc::new(Shared {
            dir: dir.to_path_buf(),
            readers: Mutex::new(readers),
            touches: Mutex::new(HashMap::new()),
            budget: AtomicU64::new(budget),
            app: AtomicU32::new(0),
            bytes: AtomicU64::new(bytes as u64),
            entries: AtomicU64::new(entries as u64),
            counters: Counters::default(),
            clock: AtomicU64::new(0),
        });
        let (tx, rx) = mpsc::channel();
        let writer_shared = shared.clone();
        let writer = std::thread::Builder::new()
            .name("shader-store writer".into())
            .spawn(move || Writer { shared: writer_shared, conn: writer_conn }.run(rx))?;
        let store = Store { shared, tx: Mutex::new(tx), writer: Mutex::new(Some(writer)) };
        store.send(Op::Evict);
        Ok(store)
    }

    fn send(&self, op: Op) -> bool {
        self.tx.lock().unwrap().send(op).is_ok()
    }

    pub fn set_app(&self, app: u32) {
        self.shared.app.store(app, Ordering::Relaxed);
    }

    pub fn set_budget(&self, budget: u64) {
        self.shared.budget.store(budget, Ordering::Relaxed);
        self.send(Op::Evict);
    }

    /// Fixes the store's clock (milliseconds since the epoch; 0: the real clock), for tests
    pub fn set_clock(&self, ms: u64) {
        self.shared.clock.store(ms, Ordering::Relaxed);
    }

    fn with_reader<T>(&self, f: impl FnOnce(&Connection) -> rusqlite::Result<T>) -> Result<T> {
        let conn = {
            let mut readers = self.shared.readers.lock().unwrap();
            readers.pop()
        };
        let conn = match conn {
            Some(c) => c,
            None => open_connection(&self.shared.dir.join("index.sqlite"))?,
        };
        let res = f(&conn);
        if res.is_ok() {
            let mut readers = self.shared.readers.lock().unwrap();
            if readers.len() < READERS {
                readers.push(conn);
            }
        }
        Ok(res?)
    }

    pub fn get(&self, ns: &str, key: &[u8]) -> Result<Option<Vec<u8>>> {
        check(ns, key, 0)?;
        let row = self.with_reader(|conn| {
            let mut stmt = conn.prepare_cached(
                "SELECT id, size, crc, value, in_file FROM entries WHERE ns = ?1 AND key = ?2",
            )?;
            stmt.query_row(params![ns, key], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, u32>(2)?,
                    r.get::<_, Option<Vec<u8>>>(3)?,
                    r.get::<_, bool>(4)?,
                ))
            })
            .optional()
        })?;
        let Some((id, size, crc, inline, in_file)) = row else {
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
                let app = self.shared.app.load(Ordering::Relaxed);
                self.shared.touches.lock().unwrap().insert(id, Touch { at: self.shared.now(), app });
                self.shared.counters.hits.fetch_add(1, Ordering::Relaxed);
                Ok(Some(v))
            }
            _ => {
                // Ids are never reused (AUTOINCREMENT): this deletes the damaged entry only
                self.shared.counters.corrupt.fetch_add(1, Ordering::Relaxed);
                self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
                self.send(Op::Delete { id });
                Ok(None)
            }
        }
    }

    /// Queues a value; a later get may miss until the writer committed it (flush waits)
    pub fn put(&self, ns: &str, key: &[u8], value: &[u8]) -> Result<()> {
        check(ns, key, value.len())?;
        self.shared.counters.puts.fetch_add(1, Ordering::Relaxed);
        let op = Op::Put {
            ns: ns.to_owned(),
            key: key.to_vec(),
            value: value.to_vec(),
            at: self.shared.now(),
            app: self.shared.app.load(Ordering::Relaxed),
        };
        if self.send(op) {
            Ok(())
        } else {
            Err(Error::Closed)
        }
    }

    /// Waits until everything queued so far is committed (and evicted down to the budget).
    /// Returns `false` if the store is closed or the batch/eviction failed.
    pub fn flush(&self) -> bool {
        let (tx, rx) = mpsc::channel();
        if self.send(Op::Flush(tx)) {
            rx.recv().unwrap_or(false)
        } else {
            false
        }
    }

    pub fn clear(&self) -> bool {
        let (tx, rx) = mpsc::channel();
        if self.send(Op::Clear(tx)) {
            rx.recv().unwrap_or(false)
        } else {
            false
        }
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
        let (tx, rx) = mpsc::channel();
        if self.send(Op::ClearApp { app, done: tx }) {
            rx.recv().unwrap_or(false)
        } else {
            false
        }
    }

    pub fn close(&self) {
        let writer = self.writer.lock().unwrap().take();
        if let Some(writer) = writer {
            self.send(Op::Close);
            let _ = writer.join();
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
        loop {
            let seq = STAGE_SEQ.fetch_add(1, Ordering::Relaxed);
            let path = tmp_dir.join(format!("stage.{pid}.{seq}"));
            let mut f = match fs::OpenOptions::new().write(true).create_new(true).open(&path) {
                Ok(f) => f,
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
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
        fs::rename(&self.path, dest)?;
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

fn restore_touches(shared: &Shared, touches: Vec<(i64, Touch)>) {
    if touches.is_empty() {
        return;
    }
    let mut map = shared.touches.lock().unwrap();
    for (id, touch) in touches {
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
}

impl Writer {
    fn run(mut self, rx: Receiver<Op>) {
        loop {
            let first = match rx.recv_timeout(FLUSH_INTERVAL) {
                Ok(op) => Some(op),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => Some(Op::Close),
            };
            let mut ops: Vec<Op> = first.into_iter().collect();
            while ops.len() < BATCH_MAX {
                match rx.try_recv() {
                    Ok(op) => ops.push(op),
                    Err(_) => break,
                }
            }
            let closing = ops.iter().any(|op| matches!(op, Op::Close));
            let mut waiters = Vec::new();
            let mut evict = false;
            let mut ok = match self.prepare_batch(ops, &mut waiters, &mut evict) {
                Ok(staged) => match self.batch(staged) {
                    Ok(()) => true,
                    Err(e) => {
                        eprintln!("shader-store: write batch failed: {e}");
                        false
                    }
                },
                Err(e) => {
                    eprintln!("shader-store: write batch staging failed: {e}");
                    false
                }
            };
            if evict || self.shared.bytes.load(Ordering::Relaxed) > self.shared.budget.load(Ordering::Relaxed) {
                if let Err(e) = self.evict() {
                    eprintln!("shader-store: eviction failed: {e}");
                    ok = false;
                }
            }
            for waiter in waiters {
                let _ = waiter.send(ok);
            }
            if closing {
                break;
            }
        }
    }

    fn prepare_batch(
        &mut self,
        ops: Vec<Op>,
        waiters: &mut Vec<Sender<bool>>,
        evict: &mut bool,
    ) -> Result<Vec<BatchOp>> {
        let mut staged = Vec::with_capacity(ops.len());
        let mut staging_err: Option<Error> = None;
        for op in ops {
            match op {
                Op::Flush(waiter) => waiters.push(waiter),
                Op::Evict => *evict = true,
                Op::Close => {}
                Op::Clear(done) => {
                    waiters.push(done);
                    staged.push(BatchOp::Clear);
                }
                Op::ClearApp { app, done } => {
                    waiters.push(done);
                    staged.push(BatchOp::ClearApp(app));
                }
                Op::Delete { id } => staged.push(BatchOp::Delete(id)),
                Op::Put { ns, key, value, at, app } => {
                    if staging_err.is_some() {
                        continue;
                    }
                    let size = value.len();
                    let crc = crc32fast::hash(&value);
                    let payload = if size > INLINE_MAX {
                        match StagedBlob::stage(&self.shared.dir, &value) {
                            Ok(blob) => StagedPayload::Staged(blob),
                            Err(e) => {
                                staging_err = Some(e.into());
                                continue;
                            }
                        }
                    } else {
                        StagedPayload::Inline(value)
                    };
                    staged.push(BatchOp::Put { ns, key, size, crc, payload, at, app });
                }
            }
        }
        if let Some(e) = staging_err {
            return Err(e);
        }
        Ok(staged)
    }

    fn batch(&mut self, ops: Vec<BatchOp>) -> Result<()> {
        let touches: Vec<(i64, Touch)> = self.shared.touches.lock().unwrap().drain().collect();
        let shared = self.shared.clone();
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
        let result = (|| -> Result<()> {
            // Reads happened before the ops queued after them: a game's clear or an eviction
            // in this batch must see who used an entry last
            {
                let mut stmt = tx
                    .prepare_cached("UPDATE entries SET last_used = MAX(last_used, ?2), app = ?3 WHERE id = ?1")?;
                for (id, touch) in &touches {
                    stmt.execute(params![id, touch.at, touch.app])?;
                }
            }
            for op in ops {
                match op {
                    BatchOp::Put { ns, key, size, crc, payload, at, app } => {
                        put(&tx, &shared, &mut files, &ns, &key, size, crc, payload, at, app)?
                    }
                    BatchOp::Delete(id) => delete(&tx, &shared, &mut files, id)?,
                    BatchOp::Clear => {
                        let ids: Vec<i64> = {
                            let mut stmt = tx.prepare_cached("SELECT id FROM entries")?;
                            let rows = stmt.query_map([], |r| r.get(0))?;
                            rows.collect::<rusqlite::Result<_>>()?
                        };
                        for id in ids {
                            delete(&tx, &shared, &mut files, id)?;
                        }
                    }
                    BatchOp::ClearApp(app) => {
                        let ids: Vec<i64> = {
                            let mut stmt = tx.prepare_cached("SELECT id FROM entries WHERE app = ?1")?;
                            let rows = stmt.query_map(params![app], |r| r.get(0))?;
                            rows.collect::<rusqlite::Result<_>>()?
                        };
                        for id in ids {
                            delete(&tx, &shared, &mut files, id)?;
                        }
                    }
                }
            }
            Ok(())
        })();
        match result.and_then(|()| tx.commit().map_err(Error::from)) {
            Ok(()) => {
                files.committed();
                Ok(())
            }
            Err(e) => {
                files.rolled_back();
                restore_touches(&shared, touches);
                let _ = self.recount();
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
        self.recount()?;
        let budget = self.shared.budget.load(Ordering::Relaxed);
        if self.shared.bytes.load(Ordering::Relaxed) <= budget {
            return Ok(());
        }
        let target = (budget as u128 * EVICT_TARGET_PERCENT as u128 / 100) as u64;
        let shared = self.shared.clone();
        while shared.bytes.load(Ordering::Relaxed) > target {
            let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let victims: Vec<i64> = {
                let mut stmt = tx.prepare_cached("SELECT id FROM entries ORDER BY last_used, id LIMIT 256")?;
                let rows = stmt.query_map([], |r| r.get(0))?;
                rows.collect::<rusqlite::Result<_>>()?
            };
            if victims.is_empty() {
                break;
            }
            let mut files = Files::default();
            for id in victims {
                if shared.bytes.load(Ordering::Relaxed) <= target {
                    break;
                }
                delete(&tx, &shared, &mut files, id)?;
                shared.counters.evicted.fetch_add(1, Ordering::Relaxed);
            }
            match tx.commit() {
                Ok(()) => files.committed(),
                Err(e) => {
                    files.rolled_back();
                    self.recount()?;
                    return Err(e.into());
                }
            }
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
    ns: &str,
    key: &[u8],
    size: usize,
    crc: u32,
    mut payload: StagedPayload,
    at: i64,
    app: u32,
) -> Result<()> {
    let old: Option<i64> = {
        let mut stmt = tx.prepare_cached("SELECT id FROM entries WHERE ns = ?1 AND key = ?2")?;
        stmt.query_row(params![ns, key], |r| r.get(0)).optional()?
    };
    if let Some(id) = old {
        delete(tx, shared, files, id)?;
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
    shared.bytes.fetch_add(size as u64, Ordering::Relaxed);
    shared.entries.fetch_add(1, Ordering::Relaxed);
    if let StagedPayload::Staged(blob) = &mut payload {
        let path = shared.blob_path(id);
        blob.move_to(&path)?;
        files.written.push(path);
    }
    Ok(())
}

fn delete(tx: &rusqlite::Transaction, shared: &Shared, files: &mut Files, id: i64) -> Result<()> {
    let row: Option<(i64, bool)> = {
        let mut stmt = tx.prepare_cached("SELECT size, in_file FROM entries WHERE id = ?1")?;
        stmt.query_row(params![id], |r| Ok((r.get(0)?, r.get(1)?))).optional()?
    };
    let Some((size, in_file)) = row else { return Ok(()) };
    {
        let mut stmt = tx.prepare_cached("DELETE FROM entries WHERE id = ?1")?;
        stmt.execute(params![id])?;
    }
    if in_file {
        files.removed.push(shared.blob_path(id));
    }
    shared.bytes.fetch_sub((size as u64).min(shared.bytes.load(Ordering::Relaxed)), Ordering::Relaxed);
    shared.entries.fetch_sub(1u64.min(shared.entries.load(Ordering::Relaxed)), Ordering::Relaxed);
    Ok(())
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

        let initial_handles: Vec<usize> = {
            let readers = s.shared.readers.lock().unwrap();
            assert_eq!(readers.len(), READERS);
            readers.iter().map(|c| unsafe { c.handle() as usize }).collect()
        };

        for _ in 0..50 {
            let apps = s.usage_by_app_cached().unwrap();
            assert_eq!(apps.len(), 2);
            let nss = s.usage_by_namespace_cached().unwrap();
            assert_eq!(nss.len(), 2);
        }

        let after_handles: Vec<usize> = {
            let readers = s.shared.readers.lock().unwrap();
            assert_eq!(readers.len(), READERS);
            readers.iter().map(|c| unsafe { c.handle() as usize }).collect()
        };
        let initial_set: std::collections::HashSet<usize> = initial_handles.into_iter().collect();
        let after_set: std::collections::HashSet<usize> = after_handles.into_iter().collect();
        assert_eq!(initial_set, after_set, "usage queries must reuse pooled reader connections");
    }
}
