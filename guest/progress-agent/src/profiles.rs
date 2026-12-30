//! Serialized host requests keep disk I/O and systemctl off the port's serve loop.
use std::collections::BTreeMap;
use std::io::{self, Write};
use std::os::fd::RawFd;
use std::os::unix::{fs::OpenOptionsExt, process::CommandExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;

use crate::{appname, codec, game_icon, port::Port};

enum Reply {
    Profiles(String),
    GameIcon(String),
}

pub struct Requests {
    tx: mpsc::Sender<(String, String)>,
    replies: mpsc::Receiver<Reply>,
    wake_r: RawFd,
}

impl Requests {
    pub fn new() -> Self {
        let (tx, requests) = mpsc::channel::<(String, String)>();
        let (reply, replies) = mpsc::channel();
        let mut fds = [-1; 2];
        if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_NONBLOCK | libc::O_CLOEXEC) } < 0 {
            fds = [-1; 2];
        }
        let wake = fds[1];
        std::thread::spawn(move || {
            for (verb, arg) in requests {
                let result = match verb.as_str() {
                    "profiles" => apply(&arg).map(|line| Some(Reply::Profiles(line))),
                    "game-icon" => Ok(game_icon::reply(&appname::steam_root(), &arg).map(Reply::GameIcon)),
                    "launch" if valid_appid(&arg) => detached("steam", &[&format!("steam://rungameid/{arg}")]).map(|_| None),
                    "restart-steam" if arg.is_empty() => detached("systemctl", &["--user", "restart", "steam.service"]).map(|_| None),
                    _ => Err(io::Error::new(io::ErrorKind::InvalidInput, "bad request")),
                };
                match result {
                    Ok(Some(response)) => {
                        let _ = reply.send(response);
                        unsafe { libc::write(wake, b"x".as_ptr().cast(), 1) };
                    }
                    Ok(None) => {}
                    Err(error) => eprintln!("fx-progress: {verb}: {error}"),
                }
            }
            unsafe { libc::close(wake) };
        });
        Self { tx, replies, wake_r: fds[0] }
    }

    pub fn request(&self, verb: &str, arg: &str) {
        let _ = self.tx.send((verb.into(), arg.into()));
    }

    pub fn wake_fd(&self) -> RawFd { self.wake_r }

    pub fn pump(&self, port: &mut Port) {
        let mut bytes = [0u8; 64];
        while unsafe { libc::read(self.wake_r, bytes.as_mut_ptr().cast(), bytes.len()) } > 0 {}
        for reply in self.replies.try_iter() {
            match reply {
                Reply::Profiles(line) => port.send(&line),
                Reply::GameIcon(line) => port.send_quiet(&line),
            }
        }
    }
}

impl Drop for Requests {
    fn drop(&mut self) { unsafe { libc::close(self.wake_r) }; }
}

fn valid_appid(appid: &str) -> bool {
    !appid.is_empty() && appid.bytes().all(|b| b.is_ascii_digit())
}

const ENV_PREFIXES: &[&str] = &[
    "VKD3D_", "DXVK_", "PROTON_", "WINE_", "MESA_", "RADV_", "VK_", "DXMT_", "MTL_", "STEAMAC_",
    "FEX_", "WMTR_", "EAC_", "MVK_", "SDL_", "MANGOHUD_", "STEAM_COMPAT_", "ENABLE_", "DISABLE_",
];
const ENV_EXACT: &[&str] = &[
    "MANGOHUD", "WINEDLLOVERRIDES", "WINEDEBUG", "WINEESYNC", "WINEFSYNC", "WINENTSYNC",
];

fn valid_env_word(word: &str) -> bool {
    let Some((name, val)) = word.split_once('=') else { return false };
    if !(ENV_EXACT.contains(&name) || ENV_PREFIXES.iter().any(|p| name.starts_with(p))) {
        return false;
    }
    if !name.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_') {
        return false;
    }
    if val.contains("%command%") {
        return false;
    }
    val.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.,:;+/=-".contains(&b))
}

fn valid_env(env: &str) -> bool {
    if env.len() > 1024 || env.chars().any(char::is_control) {
        return false;
    }
    if env.is_empty() {
        return true;
    }
    if env.starts_with(' ') || env.ends_with(' ') || env.contains("  ") {
        return false;
    }
    env.split(' ').all(valid_env_word)
}

fn valid_profile_entry(appid: &str, profile: &serde_json::Value) -> bool {
    if !valid_appid(appid) {
        return false;
    }
    let Some(profile) = profile.as_object() else { return false };
    for (key, value) in profile {
        match key.as_str() {
            "gfx" if matches!(value.as_str(), Some("dxmt" | "gptk" | "vulkan")) => {}
            "env" if value.as_str().is_some_and(valid_env) => {}
            "dxmt_upscale" if value.as_f64().is_some_and(|v| v.is_finite() && v > 1.0 && v <= 2.0) => {}
            "dxmt_fps" if value.as_u64().is_some_and(|v| (1..=240).contains(&v)) => {}
            _ => return false,
        }
    }
    true
}

/// The games of a profile file whose own fields ("gfx": the default engine) are valid.
fn profile_games(root: &serde_json::Value) -> Option<&serde_json::Map<String, serde_json::Value>> {
    let root = root.as_object()?;
    if root.keys().any(|key| !matches!(key.as_str(), "v" | "gfx" | "games"))
        || root.get("v").and_then(|v| v.as_u64()) != Some(1)
        || root.get("gfx").is_some_and(|v| !matches!(v.as_str(), Some("dxmt" | "gptk")))
    {
        return None;
    }
    root.get("games")?.as_object()
}

#[cfg(test)]
fn validate(bytes: &[u8]) -> io::Result<()> {
    let bad = || io::Error::new(io::ErrorKind::InvalidInput, "invalid profile JSON");
    let root: serde_json::Value = serde_json::from_slice(bytes).map_err(|_| bad())?;
    let games = profile_games(&root).ok_or_else(bad)?;
    for (appid, profile) in games {
        if !valid_profile_entry(appid, profile) { return Err(bad()); }
    }
    Ok(())
}

fn sanitize(bytes: &[u8]) -> io::Result<Vec<u8>> {
    let bad = || io::Error::new(io::ErrorKind::InvalidInput, "invalid profile JSON");
    let root: serde_json::Value = serde_json::from_slice(bytes).map_err(|_| bad())?;
    let games = profile_games(&root).ok_or_else(bad)?;
    let mut kept = serde_json::Map::new();
    let mut skipped = false;
    for (appid, profile) in games {
        if valid_profile_entry(appid, profile) {
            kept.insert(appid.clone(), profile.clone());
        } else {
            eprintln!("fx-progress: skipping invalid profile for appid {appid:?}");
            skipped = true;
        }
    }
    if !skipped {
        return Ok(bytes.to_vec());
    }
    let mut clean = root.clone();
    clean["games"] = kept.into();
    serde_json::to_vec(&clean).map_err(|_| bad())
}

fn runtime() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(format!("/run/user/{}", unsafe { libc::getuid() }))).join("steamac")
}

static WRITE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn atomic_write(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path.parent().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "no parent"))?;
    std::fs::create_dir_all(parent)?;
    let pid = std::process::id();
    let tmp = loop {
        let seq = WRITE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let candidate = parent.join(format!(".game-profiles-{pid}-{seq}.tmp"));
        match std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&candidate) {
            Ok(mut file) => {
                let res = (|| {
                    file.write_all(bytes)?;
                    file.sync_all()
                })();
                if let Err(e) = res {
                    drop(file);
                    let _ = std::fs::remove_file(&candidate);
                    return Err(e);
                }
                break candidate;
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    };
    let result = std::fs::rename(&tmp, path);
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
        return result;
    }
    if let Ok(dir) = std::fs::File::open(parent) {
        let _ = dir.sync_all();
    }
    Ok(())
}

/// What a Steam start reads: each game's engine and environment, and the default engine under "".
fn steam_projection(bytes: &[u8]) -> Option<BTreeMap<String, (Option<String>, Option<String>)>> {
    if bytes.is_empty() {
        return Some(BTreeMap::new());
    }
    let root: serde_json::Value = serde_json::from_slice(bytes).ok()?;
    let games = root.get("games")?.as_object()?;
    let mut projection = BTreeMap::new();
    if let Some(gfx) = root.get("gfx").and_then(|v| v.as_str()) {
        projection.insert(String::new(), (Some(gfx.to_owned()), None));
    }
    for (appid, profile) in games {
        let profile = profile.as_object()?;
        let gfx = profile.get("gfx").and_then(|v| v.as_str()).map(str::to_owned);
        let env = profile.get("env").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(str::to_owned);
        if gfx.is_some() || env.is_some() {
            projection.insert(appid.clone(), (gfx, env));
        }
    }
    Some(projection)
}

fn status(sha: &str, applied: &str, active: bool) -> &'static str {
    if active && sha != applied.trim() { "pending" } else { "applied" }
}

fn state_is_active(state: &str, runtime: &Path) -> bool {
    match state.trim() {
        "active" | "reloading" => true,
        "activating" => runtime.join("profiles-applied.sha256").exists(),
        _ => false,
    }
}

fn sync_status(bytes: &[u8], sha: &str, runtime: &Path, active: bool) -> &'static str {
    let applied = std::fs::read_to_string(runtime.join("profiles-applied.sha256")).unwrap_or_default();
    if status(sha, &applied, active) == "applied" {
        return "applied";
    }
    if let Ok(snapshot) = std::fs::read(runtime.join("game-profiles.json")) {
        if codec::sha256_hex(&snapshot) == applied.trim() {
            if let (Some(want), Some(have)) = (steam_projection(bytes), steam_projection(&snapshot)) {
                if want == have {
                    return "applied";
                }
            }
        }
    }
    "pending"
}

fn apply(encoded: &str) -> io::Result<String> {
    let raw_bytes = codec::unbase64(encoded).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid base64"))?;
    let bytes = sanitize(&raw_bytes)?;
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/home/steamos"));
    let rt = runtime();
    persist(&bytes, &home, &rt)?;
    let sha = codec::sha256_hex(&bytes);
    let active = Command::new("systemctl")
        .args(["--user", "show", "-p", "ActiveState", "--value", "steam.service"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .is_some_and(|out| out.status.success() && state_is_active(&String::from_utf8_lossy(&out.stdout), &rt));
    Ok(format!("profiles-ok {sha} {}", sync_status(&bytes, &sha, &rt, active)))
}

fn persist(bytes: &[u8], home: &Path, runtime: &Path) -> io::Result<()> {
    atomic_write(&home.join(".config/steamac/game-profiles.json"), bytes)?;
    std::fs::create_dir_all(runtime)?;
    std::fs::write(runtime.join("profiles-synced"), b"")
}

fn detached(program: &str, args: &[&str]) -> io::Result<()> {
    // Inherit the session manager's DISPLAY and runtime directory, never a shell.
    let mut command = Command::new(program);
    command.args(args).env("XDG_RUNTIME_DIR", runtime().parent().unwrap())
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    unsafe { command.pre_exec(|| {
        if libc::setsid() < 0 { return Err(io::Error::last_os_error()); }
        Ok(())
    }); }
    let mut child = command.spawn()?;
    // Reap without waiting for Steam (or the restart job) in the request worker.
    std::thread::spawn(move || { let _ = child.wait(); });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profile_shape_and_words() {
        for valid in [
            r#"{"v":1,"games":{}}"#,
            r#"{"v":1,"games":{"570":{"gfx":"dxmt","env":"DXMT_CONFIG=d3d11.preferredMaxFrameRate=120;a=b PROTON_EAC_RUNTIME=/path/to/eac VKD3D_CONFIG=dxr"},"12":{}}}"#,
            r#"{"v":1,"games":{"894020":{"gfx":"dxmt","dxmt_upscale":1.5,"dxmt_fps":60}}}"#,
            r#"{"v":1,"games":{"894020":{"gfx":"dxmt","dxmt_upscale":2,"dxmt_fps":1}}}"#,
            r#"{"v":1,"games":{"894020":{"gfx":"dxmt","dxmt_upscale":1.25,"dxmt_fps":240}}}"#,
            r#"{"v":1,"games":{"438100":{"env":"FEX_TSO=0 WMTR_PRESENT=overlay MANGOHUD=1 WINEDLLOVERRIDES=d3d11=n"}}}"#,
            r#"{"v":1,"gfx":"dxmt","games":{"570":{"gfx":"gptk"},"12":{"gfx":"vulkan"}}}"#,
            r#"{"v":1,"gfx":"gptk","games":{}}"#,
        ] {
            validate(valid.as_bytes()).unwrap();
        }
        for bad in [
            r#"{"v":2,"games":{}}"#,
            r#"{"v":1,"games":[]}"#,
            r#"{"v":1,"games":{"../1":{}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"default"}}}"#,
            r#"{"v":1,"games":{"1":{"driver":"moltenvk"}}}"#,
            r#"{"v":1,"games":{"1":{"env":"FOO=1 command"}}}"#,
            r#"{"v":1,"games":{"1":{"env":"1BAD=x"}}}"#,
            r#"{"v":1,"games":{"1":{"env":"FOO=1\nBAR=2"}}}"#,
            r#"{"v":1,"games":{"1":{"env":"LD_PRELOAD=/tmp/evil.so"}}}"#,
            r#"{"v":1,"games":{"1":{"env":"PATH=/tmp"}}}"#,
            r#"{"v":1,"games":{"1":{"env":"DXVK_A=%command%"}}}"#,
            r#"{"v":1,"games":{"1":{"env":"DXVK_A=$(id)"}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_upscale":1.0}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_upscale":0.75}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_upscale":2.01}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_upscale":true}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_upscale":"1.5"}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_fps":0}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_fps":241}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_fps":60.5}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_fps":-1}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_fps":false}}}"#,
            r#"{"v":1,"games":{"1":{"gfx":"dxmt","dxmt_fps":"60"}}}"#,
            r#"{"v":1,"gfx":"gptk"}"#,
            r#"{"v":1,"gfx":"vulkan","games":{}}"#,
            r#"{"v":1,"gfx":null,"games":{}}"#,
            r#"{"v":1,"extra":"gptk","games":{}}"#,
        ] {
            assert!(validate(bad.as_bytes()).is_err(), "{bad}");
        }
        for bad in ["", "-1", "12/3", "１２", "1 2"] { assert!(!valid_appid(bad)); }
    }


    #[test]
    fn steam_active_states_include_activating_and_reloading() {
        let dir = std::env::temp_dir().join(format!("fx-profiles-state-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        for s in ["active", "reloading"] {
            assert!(state_is_active(s, &dir), "{s:?}");
        }
        assert!(!state_is_active("activating\n", &dir), "activating before profiles-applied.sha256 exists must not report active");
        std::fs::write(dir.join("profiles-applied.sha256"), "abc\n").unwrap();
        assert!(state_is_active("activating\n", &dir), "activating with applied marker is active");
        for s in ["inactive", "failed", "deactivating", ""] {
            assert!(!state_is_active(s, &dir), "{s:?}");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn sanitize_skips_invalid_game_without_dropping_valid_games() {
        let input = br#"{"v":1,"games":{"570":{"gfx":"dxmt","env":"FEX_TSO=0"},"999":{"env":"LD_PRELOAD=/tmp/bad.so"}}}"#;
        let out = sanitize(input).unwrap();
        let parsed: serde_json::Value = serde_json::from_slice(&out).unwrap();
        assert!(parsed["games"].get("570").is_some());
        assert!(parsed["games"].get("999").is_none());
    }

    #[test]
    fn sanitize_keeps_the_default_engine() {
        let out = sanitize(br#"{"v":1,"gfx":"gptk","games":{"570":{"gfx":"gptk"},"999":{"gfx":"bad"}}}"#).unwrap();
        let parsed: serde_json::Value = serde_json::from_slice(&out).unwrap();
        assert_eq!(parsed, serde_json::json!({"v": 1, "gfx": "gptk", "games": {"570": {"gfx": "gptk"}}}));
        assert!(sanitize(br#"{"v":1,"gfx":"vulkan","games":{}}"#).is_err());
    }

    #[test]
    fn pending_only_for_active_different_set() {
        assert_eq!(status("abc", "abc\n", true), "applied");
        assert_eq!(status("abc", "", true), "pending");
        assert_eq!(status("abc", "def", false), "applied");
    }

    #[test]
    fn dxmt_runtime_fields_do_not_require_steam_restart() {
        let dir = std::env::temp_dir().join(format!("fx-profiles-sync-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let snap = br#"{"v":1,"games":{"894020":{"gfx":"dxmt","dxmt_upscale":1.5}}}"#;
        std::fs::write(dir.join("game-profiles.json"), snap).unwrap();
        std::fs::write(dir.join("profiles-applied.sha256"), format!("{}\n", codec::sha256_hex(snap))).unwrap();

        let upscale_fps = br#"{"v":1,"games":{"894020":{"gfx":"dxmt","dxmt_upscale":2,"dxmt_fps":60}}}"#;
        assert_eq!(sync_status(upscale_fps, &codec::sha256_hex(upscale_fps), &dir, true), "applied");

        let cleared_dxmt_opts = br#"{"v":1,"games":{"894020":{"gfx":"dxmt"}}}"#;
        assert_eq!(sync_status(cleared_dxmt_opts, &codec::sha256_hex(cleared_dxmt_opts), &dir, true), "applied");

        let changed_gfx = br#"{"v":1,"games":{"894020":{"gfx":"vulkan"}}}"#;
        assert_eq!(sync_status(changed_gfx, &codec::sha256_hex(changed_gfx), &dir, true), "pending");

        let changed_default = br#"{"v":1,"gfx":"gptk","games":{"894020":{"gfx":"dxmt","dxmt_upscale":1.5}}}"#;
        assert_eq!(sync_status(changed_default, &codec::sha256_hex(changed_default), &dir, true), "pending");

        let changed_env = br#"{"v":1,"games":{"894020":{"gfx":"dxmt","env":"PROTON_LOG=1"}}}"#;
        assert_eq!(sync_status(changed_env, &codec::sha256_hex(changed_env), &dir, true), "pending");

        // Empty snapshot from steam-profiles-wait matches empty games object
        std::fs::write(dir.join("game-profiles.json"), b"").unwrap();
        std::fs::write(dir.join("profiles-applied.sha256"), format!("{}\n", codec::sha256_hex(b""))).unwrap();
        let empty = br#"{"v":1,"games":{}}"#;
        assert_eq!(sync_status(empty, &codec::sha256_hex(empty), &dir, true), "applied");
        assert_eq!(sync_status(upscale_fps, &codec::sha256_hex(upscale_fps), &dir, true), "pending");

        // Corrupt or mismatched snapshot forces pending
        std::fs::write(dir.join("profiles-applied.sha256"), "0000\n").unwrap();
        assert_eq!(sync_status(empty, &codec::sha256_hex(empty), &dir, true), "pending");

        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn persisted_set_is_exact_and_sync_is_boot_local() {
        let dir = std::env::temp_dir().join(format!("fx-profiles-{}", std::process::id()));
        let home = dir.join("home");
        let runtime = dir.join("runtime/steamac");
        let path = home.join(".config/steamac/game-profiles.json");
        let bytes = b"{ \"v\": 1, \"games\": {} }";
        validate(bytes).unwrap();
        persist(bytes, &home, &runtime).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
        assert!(runtime.join("profiles-synced").is_file());
        persist(b"{\"v\":1,\"games\":{}}", &home, &runtime).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"{\"v\":1,\"games\":{}}");
        assert_eq!(std::fs::read_dir(path.parent().unwrap()).unwrap().count(), 1);
        assert!(!runtime.join("profiles-applied.sha256").exists());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
