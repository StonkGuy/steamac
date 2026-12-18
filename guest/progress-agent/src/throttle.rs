//! Background throttling of `steamwebhelper` while a game has focus and no
//! Steam UI or overlay is active on screen.
//!
//! Never sends `SIGSTOP` (CEF sockets and IPC must stay alive). When
//! `steamwebhelper` sits in an isolated cgroup v2 scope/group (no unrelated
//! processes share that group), caps `cpu.max` to `5000 100000` (5%).
//! Otherwise switches `steamwebhelper` threads to `SCHED_IDLE`, restoring
//! original scheduling policy, priority, and cgroup quotas as soon as
//! focus leaves the game, Steam UI opens, or the agent exits (`Drop`).
//!
//! Opt-out: `STEAMAC_NO_THROTTLE_STEAMWEBHELPER=1`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::PathBuf;

const ENV_OPT_OUT: &str = "STEAMAC_NO_THROTTLE_STEAMWEBHELPER";
const TARGET_COMM: &str = "steamwebhelper";
const QUOTA_VALUE: &str = "5000 100000";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ThreadSched {
    pub policy: i32,
    pub priority: i32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcEntry {
    pub pid: i32,
    pub comm: String,
    pub cgroup_rel: Option<String>,
    pub tids: Vec<i32>,
}

pub trait Ops {
    fn scan_procs(&self) -> Vec<ProcEntry>;
    fn read_cpu_max(&self, cgroup_rel: &str) -> Option<String>;
    fn write_cpu_max(&self, cgroup_rel: &str, value: &str) -> bool;
    fn get_thread_sched(&self, tid: i32) -> Option<ThreadSched>;
    fn set_thread_idle(&self, tid: i32) -> bool;
    fn restore_thread_sched(&self, tid: i32, orig: ThreadSched) -> bool;
}

pub struct RealOps {
    proc_root: PathBuf,
    cgroup_root: PathBuf,
}

impl RealOps {
    pub fn new() -> Self {
        Self {
            proc_root: PathBuf::from("/proc"),
            cgroup_root: PathBuf::from("/sys/fs/cgroup"),
        }
    }

    fn cpu_max_path(&self, cgroup_rel: &str) -> Option<PathBuf> {
        let trimmed = cgroup_rel.trim_start_matches('/');
        if trimmed.is_empty() {
            return None;
        }
        Some(self.cgroup_root.join(trimmed).join("cpu.max"))
    }
}

fn parse_cgroup_v2_rel(text: &str) -> Option<String> {
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("0::") {
            let rel = rest.trim();
            if !rel.is_empty() {
                return Some(rel.to_string());
            }
        }
    }
    None
}

impl Ops for RealOps {
    fn scan_procs(&self) -> Vec<ProcEntry> {
        let Ok(entries) = fs::read_dir(&self.proc_root) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else { continue };
            let Ok(pid) = name_str.parse::<i32>() else { continue };
            if pid <= 0 {
                continue;
            }
            let pdir = entry.path();
            let Ok(comm_raw) = fs::read_to_string(pdir.join("comm")) else { continue };
            let comm = comm_raw.trim_end_matches(['\n', '\r']).to_string();
            let cgroup_rel = fs::read_to_string(pdir.join("cgroup"))
                .ok()
                .and_then(|s| parse_cgroup_v2_rel(&s));
            let mut tids = Vec::new();
            if comm == TARGET_COMM {
                if let Ok(task_dir) = fs::read_dir(pdir.join("task")) {
                    for t in task_dir.flatten() {
                        if let Some(tid) = t.file_name().to_str().and_then(|s| s.parse::<i32>().ok()) {
                            tids.push(tid);
                        }
                    }
                }
                if tids.is_empty() {
                    tids.push(pid);
                }
            }
            out.push(ProcEntry { pid, comm, cgroup_rel, tids });
        }
        out
    }

    fn read_cpu_max(&self, cgroup_rel: &str) -> Option<String> {
        let path = self.cpu_max_path(cgroup_rel)?;
        let raw = fs::read_to_string(path).ok()?;
        let trimmed = raw.trim().to_string();
        (!trimmed.is_empty()).then_some(trimmed)
    }

    fn write_cpu_max(&self, cgroup_rel: &str, value: &str) -> bool {
        let Some(path) = self.cpu_max_path(cgroup_rel) else { return false };
        fs::write(path, value.as_bytes()).is_ok()
    }

    #[cfg(target_os = "linux")]
    fn get_thread_sched(&self, tid: i32) -> Option<ThreadSched> {
        #[repr(C)]
        struct KernelSchedParam {
            sched_priority: libc::c_int,
        }
        unsafe {
            let policy = libc::syscall(libc::SYS_sched_getscheduler, tid as libc::pid_t) as i32;
            if policy < 0 {
                return None;
            }
            let mut kparam = KernelSchedParam { sched_priority: 0 };
            if libc::syscall(libc::SYS_sched_getparam, tid as libc::pid_t, &mut kparam) != 0 {
                return None;
            }
            Some(ThreadSched { policy, priority: kparam.sched_priority })
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn get_thread_sched(&self, _tid: i32) -> Option<ThreadSched> {
        None
    }

    #[cfg(target_os = "linux")]
    fn set_thread_idle(&self, tid: i32) -> bool {
        #[repr(C)]
        struct KernelSchedParam {
            sched_priority: libc::c_int,
        }
        unsafe {
            let kparam = KernelSchedParam { sched_priority: 0 };
            libc::syscall(
                libc::SYS_sched_setscheduler,
                tid as libc::pid_t,
                libc::SCHED_IDLE as libc::c_int,
                &kparam,
            ) == 0
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn set_thread_idle(&self, _tid: i32) -> bool {
        false
    }

    #[cfg(target_os = "linux")]
    fn restore_thread_sched(&self, tid: i32, orig: ThreadSched) -> bool {
        #[repr(C)]
        struct KernelSchedParam {
            sched_priority: libc::c_int,
        }
        unsafe {
            let kparam = KernelSchedParam { sched_priority: orig.priority };
            libc::syscall(
                libc::SYS_sched_setscheduler,
                tid as libc::pid_t,
                orig.policy as libc::c_int,
                &kparam,
            ) == 0
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn restore_thread_sched(&self, _tid: i32, _orig: ThreadSched) -> bool {
        false
    }
}

fn is_shared_system_cgroup(rel: &str) -> bool {
    let trimmed = rel.trim_matches('/');
    if trimmed.is_empty() || trimmed == "init.scope" {
        return true;
    }
    let last = trimmed.rsplit('/').next().unwrap_or(trimmed);
    last.starts_with("user@") || last.starts_with("user-") || last.starts_with("session-") || last == "app.slice"
}

fn find_isolated_cgroups(procs: &[ProcEntry]) -> Vec<String> {
    let mut target_cgroups: HashSet<&str> = HashSet::new();
    let mut non_target_cgroups: HashSet<&str> = HashSet::new();

    for p in procs {
        let Some(cg) = p.cgroup_rel.as_deref() else { continue };
        if p.comm == TARGET_COMM {
            target_cgroups.insert(cg);
        } else {
            non_target_cgroups.insert(cg);
        }
    }

    let mut isolated: Vec<String> = target_cgroups
        .into_iter()
        .filter(|cg| !is_shared_system_cgroup(cg) && !non_target_cgroups.contains(cg))
        .map(str::to_string)
        .collect();
    isolated.sort();
    isolated
}

pub struct Throttler<O: Ops> {
    ops: O,
    disabled: bool,
    active: bool,
    saved_cgroups: BTreeMap<String, String>,
    saved_threads: HashMap<i32, ThreadSched>,
}

pub type SteamWebHelperThrottler = Throttler<RealOps>;

impl SteamWebHelperThrottler {
    pub fn new() -> Self {
        let disabled = std::env::var_os(ENV_OPT_OUT).is_some_and(|v| v == "1");
        if disabled {
            eprintln!("fx-progress: steamwebhelper throttling disabled ({ENV_OPT_OUT}=1)");
        }
        Self::with_ops(RealOps::new(), disabled)
    }
}

impl<O: Ops> Throttler<O> {
    pub fn with_ops(ops: O, disabled: bool) -> Self {
        Self {
            ops,
            disabled,
            active: false,
            saved_cgroups: BTreeMap::new(),
            saved_threads: HashMap::new(),
        }
    }

    #[cfg(test)]
    pub fn is_active(&self) -> bool {
        self.active
    }

    pub fn update(&mut self, should_throttle: bool, reason: &str) {
        if self.disabled || !should_throttle {
            if self.active || !self.saved_cgroups.is_empty() || !self.saved_threads.is_empty() {
                self.restore(reason);
            }
            return;
        }
        self.apply(reason);
    }

    fn apply(&mut self, reason: &str) {
        let procs = self.ops.scan_procs();
        let target_tids: Vec<i32> = procs
            .iter()
            .filter(|p| p.comm == TARGET_COMM)
            .flat_map(|p| p.tids.iter().copied())
            .collect();
        let live: HashSet<i32> = target_tids.iter().copied().collect();
        self.saved_threads.retain(|tid, _| live.contains(tid));

        if target_tids.is_empty() {
            if self.active {
                self.restore("steamwebhelper exited");
            }
            return;
        }

        let isolated = find_isolated_cgroups(&procs);
        let mut used_cgroup = false;
        if !isolated.is_empty() {
            for cg in &isolated {
                if !self.saved_cgroups.contains_key(cg) {
                    if let Some(orig) = self.ops.read_cpu_max(cg) {
                        if self.ops.write_cpu_max(cg, QUOTA_VALUE) {
                            self.saved_cgroups.insert(cg.clone(), orig);
                            used_cgroup = true;
                        }
                    }
                } else {
                    used_cgroup = true;
                }
            }
        }

        let mut newly_throttled = 0usize;
        if !used_cgroup {
            for tid in target_tids {
                if self.saved_threads.contains_key(&tid) {
                    continue;
                }
                if let Some(orig) = self.ops.get_thread_sched(tid) {
                    if self.ops.set_thread_idle(tid) {
                        self.saved_threads.insert(tid, orig);
                        newly_throttled += 1;
                    }
                }
            }
        }

        let was_active = self.active;
        self.active = !self.saved_cgroups.is_empty() || !self.saved_threads.is_empty();
        if !was_active && self.active {
            if !self.saved_cgroups.is_empty() {
                eprintln!(
                    "fx-progress: throttled steamwebhelper cgroup ({} scope(s), cpu.max={QUOTA_VALUE}; {reason})",
                    self.saved_cgroups.len()
                );
            } else {
                eprintln!(
                    "fx-progress: throttled steamwebhelper ({newly_throttled} thread(s) SCHED_IDLE; {reason})"
                );
            }
        }
    }

    pub fn restore(&mut self, reason: &str) {
        let had_state = self.active || !self.saved_cgroups.is_empty() || !self.saved_threads.is_empty();
        for (cg, orig) in std::mem::take(&mut self.saved_cgroups) {
            let _ = self.ops.write_cpu_max(&cg, &orig);
        }
        for (tid, orig) in std::mem::take(&mut self.saved_threads) {
            let _ = self.ops.restore_thread_sched(tid, orig);
        }
        self.active = false;
        if had_state {
            eprintln!("fx-progress: restored steamwebhelper scheduling ({reason})");
        }
    }
}

impl<O: Ops> Drop for Throttler<O> {
    fn drop(&mut self) {
        if self.active || !self.saved_cgroups.is_empty() || !self.saved_threads.is_empty() {
            self.restore("drop");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    struct MockOps {
        procs: Vec<ProcEntry>,
        cpu_max: RefCell<HashMap<String, String>>,
        cpu_writable: bool,
        threads: RefCell<HashMap<i32, ThreadSched>>,
        writes: RefCell<Vec<(String, String)>>,
        idle_calls: RefCell<Vec<i32>>,
        restore_calls: RefCell<Vec<(i32, ThreadSched)>>,
    }

    impl MockOps {
        fn new(procs: Vec<ProcEntry>) -> Self {
            Self {
                procs,
                cpu_max: RefCell::new(HashMap::new()),
                cpu_writable: true,
                threads: RefCell::new(HashMap::new()),
                writes: RefCell::new(Vec::new()),
                idle_calls: RefCell::new(Vec::new()),
                restore_calls: RefCell::new(Vec::new()),
            }
        }
    }

    impl Ops for MockOps {
        fn scan_procs(&self) -> Vec<ProcEntry> {
            self.procs.clone()
        }

        fn read_cpu_max(&self, cgroup_rel: &str) -> Option<String> {
            self.cpu_max.borrow().get(cgroup_rel).cloned()
        }

        fn write_cpu_max(&self, cgroup_rel: &str, value: &str) -> bool {
            if !self.cpu_writable {
                return false;
            }
            self.cpu_max.borrow_mut().insert(cgroup_rel.to_string(), value.to_string());
            self.writes.borrow_mut().push((cgroup_rel.to_string(), value.to_string()));
            true
        }

        fn get_thread_sched(&self, tid: i32) -> Option<ThreadSched> {
            self.threads.borrow().get(&tid).copied()
        }

        fn set_thread_idle(&self, tid: i32) -> bool {
            self.idle_calls.borrow_mut().push(tid);
            true
        }

        fn restore_thread_sched(&self, tid: i32, orig: ThreadSched) -> bool {
            self.restore_calls.borrow_mut().push((tid, orig));
            true
        }
    }

    #[test]
    fn isolated_cgroup_throttles_and_restores_on_unfocus_and_drop() {
        let iso_cg = "/user.slice/user-1000.slice/user@1000.service/app.slice/app-steamwebhelper.scope";
        let shared_cg = "/user.slice/user-1000.slice/user@1000.service/app.slice/gamescope.scope";
        let ops = MockOps::new(vec![
            ProcEntry {
                pid: 100,
                comm: "steamwebhelper".into(),
                cgroup_rel: Some(iso_cg.into()),
                tids: vec![100, 101],
            },
            ProcEntry {
                pid: 200,
                comm: "gamescope".into(),
                cgroup_rel: Some(shared_cg.into()),
                tids: vec![200],
            },
        ]);
        ops.cpu_max.borrow_mut().insert(iso_cg.into(), "max 100000".into());

        let mut th = Throttler::with_ops(ops, false);
        th.update(true, "game focused");
        assert!(th.is_active());
        assert_eq!(th.ops.read_cpu_max(iso_cg).as_deref(), Some(QUOTA_VALUE));
        assert!(th.ops.idle_calls.borrow().is_empty());

        // Focus returns to Steam UI -> immediate restore.
        th.update(false, "steam UI mapped");
        assert!(!th.is_active());
        assert_eq!(th.ops.read_cpu_max(iso_cg).as_deref(), Some("max 100000"));

        // Re-throttle and let Drop restore automatically.
        th.update(true, "game refocused");
        assert_eq!(th.ops.read_cpu_max(iso_cg).as_deref(), Some(QUOTA_VALUE));
        drop(th);
    }

    #[test]
    fn shared_cgroup_falls_back_to_sched_idle_and_restores() {
        let shared_cg = "/user.slice/user-1000.slice/user@1000.service/app.slice/steam.scope";
        let ops = MockOps::new(vec![
            ProcEntry {
                pid: 110,
                comm: "steamwebhelper".into(),
                cgroup_rel: Some(shared_cg.into()),
                tids: vec![110, 111],
            },
            ProcEntry {
                pid: 120,
                comm: "steam".into(),
                cgroup_rel: Some(shared_cg.into()),
                tids: vec![120],
            },
        ]);
        ops.cpu_max.borrow_mut().insert(shared_cg.into(), "max 100000".into());
        let orig0 = ThreadSched { policy: 0, priority: 0 };
        let orig1 = ThreadSched { policy: 0, priority: 0 };
        ops.threads.borrow_mut().insert(110, orig0);
        ops.threads.borrow_mut().insert(111, orig1);

        let mut th = Throttler::with_ops(ops, false);
        th.update(true, "game focused");
        assert!(th.is_active());
        assert!(th.ops.writes.borrow().is_empty(), "must not write cpu.max to shared cgroup");
        assert_eq!(*th.ops.idle_calls.borrow(), vec![110, 111]);

        // Calling update(true) again should not duplicate already-throttled TIDs.
        th.update(true, "heartbeat");
        assert_eq!(th.ops.idle_calls.borrow().len(), 2);

        // Exited TIDs are pruned from saved_threads before restore.
        th.ops.procs[0].tids = vec![111];
        th.update(true, "heartbeat after exit");
        assert_eq!(th.saved_threads.len(), 1);
        assert!(!th.saved_threads.contains_key(&110));

        th.update(false, "focus left game");
        assert!(!th.is_active());
        let restored = th.ops.restore_calls.borrow().clone();
        assert_eq!(restored, vec![(111, orig1)]);
    }

    #[test]
    fn drop_restores_thread_scheduling_and_opt_out_is_noop() {
        let shared_cg = "/user.slice/user-1000.slice/user@1000.service/app.slice";
        let ops = MockOps::new(vec![ProcEntry {
            pid: 300,
            comm: "steamwebhelper".into(),
            cgroup_rel: Some(shared_cg.into()),
            tids: vec![300],
        }]);
        let orig = ThreadSched { policy: 0, priority: 0 };
        ops.threads.borrow_mut().insert(300, orig);

        // Opt-out leaves processes completely untouched.
        let mut disabled = Throttler::with_ops(ops, true);
        disabled.update(true, "game focused");
        assert!(!disabled.is_active());
        assert!(disabled.ops.idle_calls.borrow().is_empty());

        let ops2 = MockOps::new(vec![ProcEntry {
            pid: 301,
            comm: "steamwebhelper".into(),
            cgroup_rel: Some(shared_cg.into()),
            tids: vec![301],
        }]);
        ops2.threads.borrow_mut().insert(301, orig);
        let mut active = Throttler::with_ops(ops2, false);
        active.update(true, "game focused");
        assert!(active.is_active());
        drop(active);
    }

    #[test]
    fn drop_executes_restore_for_isolated_cgroup() {
        let iso_cg = "/user.slice/user-1000.slice/user@1000.service/app.slice/steamwebhelper.scope";
        let restored = std::rc::Rc::new(RefCell::new(Vec::<(String, String)>::new()));
        struct DropOps {
            cg: String,
            log: std::rc::Rc<RefCell<Vec<(String, String)>>>,
        }
        impl Ops for DropOps {
            fn scan_procs(&self) -> Vec<ProcEntry> {
                vec![ProcEntry {
                    pid: 500,
                    comm: "steamwebhelper".into(),
                    cgroup_rel: Some(self.cg.clone()),
                    tids: vec![500],
                }]
            }
            fn read_cpu_max(&self, _: &str) -> Option<String> {
                Some("max 100000".into())
            }
            fn write_cpu_max(&self, cg: &str, v: &str) -> bool {
                self.log.borrow_mut().push((cg.to_string(), v.to_string()));
                true
            }
            fn get_thread_sched(&self, _: i32) -> Option<ThreadSched> {
                None
            }
            fn set_thread_idle(&self, _: i32) -> bool {
                false
            }
            fn restore_thread_sched(&self, _: i32, _: ThreadSched) -> bool {
                false
            }
        }
        {
            let mut th = Throttler::with_ops(
                DropOps { cg: iso_cg.into(), log: restored.clone() },
                false,
            );
            th.update(true, "game focused");
            assert!(th.is_active());
        }
        assert_eq!(
            *restored.borrow(),
            vec![
                (iso_cg.into(), QUOTA_VALUE.into()),
                (iso_cg.into(), "max 100000".into()),
            ]
        );
    }

    #[test]
    fn parses_cgroup_v2_line() {
        let sample = "1:name=systemd:/init.scope\n0::/user.slice/user-1000.slice/user@1000.service/app.slice/foo.scope\n";
        assert_eq!(
            parse_cgroup_v2_rel(sample).as_deref(),
            Some("/user.slice/user-1000.slice/user@1000.service/app.slice/foo.scope")
        );
    }
}
