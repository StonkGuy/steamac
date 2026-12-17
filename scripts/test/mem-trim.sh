#!/bin/bash
# SPDX-License-Identifier: MIT
# guest/layer/usr/lib/steamac/mem-trim (steamac.mem_trim= on the kernel command line) and its units:
#   default  no option: writes exactly "1" (clean page cache only) to drop_caches
#   off      steamac.mem_trim=0: drop_caches is not touched
#   other    another value (steamac.mem_trim=1) behaves like the default
#   units    the timer is enabled (timers.target.wants), fires once per boot after boot settles,
#            and starts the oneshot service that runs the script
#   games    "mem-trim games": nothing while a game scope exists or when none ever did; one trim (drop_caches 1,
#            compact_memory 1) on the first poll after the last game is gone, none on the next; off with
#            steamac.mem_trim=0; its service is enabled and runs "games"
# usage: scripts/test/mem-trim.sh
set -u
R=$(cd "$(dirname "$0")/../.." && pwd)/guest/layer
S=$R/usr/lib/steamac/mem-trim
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0; fail() { fails=$((fails + 1)); echo "FAIL [$1]: $2"; }
printf 'MemTotal: 8108884 kB\nMemFree: 1000 kB\n' > "$T/meminfo"

run() { # cmdline [apps]
    printf '%s\n' "$1" > "$T/cmdline"; rm -f "$T/drop"
    STEAMAC_CMDLINE=$T/cmdline STEAMAC_DROP_CACHES=$T/drop STEAMAC_MEMINFO=$T/meminfo \
        STEAMAC_APPS=${2:-$T/empty-apps} bash "$S" > "$T/out" 2>&1
}

run "console=hvc0 rootwait" || fail default "exit status $?"
[ "$(cat "$T/drop" 2>/dev/null)" = 1 ] || fail default "drop_caches got '$(cat "$T/drop" 2>/dev/null)', want 1"

run "console=hvc0 steamac.mem_trim=0 rootwait" || fail off "exit status $?"
[ -e "$T/drop" ] && fail off "drop_caches written although steamac.mem_trim=0"

run "steamac.mem_trim=1" || fail other "exit status $?"
[ "$(cat "$T/drop" 2>/dev/null)" = 1 ] || fail other "drop_caches not written"

U=$R/usr/lib/systemd/system
[ "$(readlink "$U/timers.target.wants/steamac-mem-trim.timer")" = ../steamac-mem-trim.timer ] || fail units "timer not enabled"
grep -qx 'OnBootSec=150s' "$U/steamac-mem-trim.timer" || fail units "timer is not a one-shot after boot"
grep -q '^OnUnitActiveSec\|^OnCalendar' "$U/steamac-mem-trim.timer" && fail units "timer repeats (must run once per boot)"
grep -qx 'Type=oneshot' "$U/steamac-mem-trim.service" && grep -qx 'ExecStart=/usr/lib/steamac/mem-trim' "$U/steamac-mem-trim.service" \
    || fail units "service does not run the script once"
[ -x "$S" ] && bash -n "$S" || fail units "script not executable or invalid"

A=$T/apps; mkdir -p "$A" "$T/empty-apps"
games() { # cmdline: one poll of "mem-trim games"
    printf '%s\n' "$1" > "$T/cmdline"; rm -f "$T/drop" "$T/compact"
    STEAMAC_CMDLINE=$T/cmdline STEAMAC_DROP_CACHES=$T/drop STEAMAC_COMPACT=$T/compact STEAMAC_MEMINFO=$T/meminfo \
        STEAMAC_APPS=$A STEAMAC_TRIM_STATE=$T/state STEAMAC_TRIM_POLLS=1 bash "$S" games > "$T/out" 2>&1
}
mkscope() { mkdir -p "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" > "$1/cgroup.procs" || : > "$1/cgroup.procs"; }
trimmed() { [ "$(cat "$T/drop" 2>/dev/null)" = 1 ] && [ "$(cat "$T/compact" 2>/dev/null)" = 1 ]; }
untouched() { [ ! -e "$T/drop" ] && [ ! -e "$T/compact" ]; }
rm -f "$T/state"
games "rootwait" || fail games "exit status $?"
untouched || fail games "trimmed although no game ever ran"
# app0 / app769 (Steam UI) and empty cgroup.procs must not count as a running game.
mkscope "$A/app-steam-app0-100.scope" 100
mkscope "$A/app-steam-app769-101.scope" 101
mkscope "$A/app-steam-app438100-empty.scope" ""
games "rootwait" && untouched || fail games "non-game scope triggered trim"
run "rootwait" "$A" || fail boot-nongame "exit status $?"
[ "$(cat "$T/drop" 2>/dev/null)" = 1 ] || fail boot-nongame "boot skipped for non-game scopes"
rm -rf "$A/app-steam-app0-100.scope" "$A/app-steam-app769-101.scope" "$A/app-steam-app438100-empty.scope"
mkscope "$A/app-steam-app438100-2792.scope" 2792
run "rootwait" "$A" || fail boot-game "exit status $?"
[ ! -e "$T/drop" ] || fail boot-game "boot dropped caches while a game was running"
games "rootwait" && untouched || fail games "trimmed while a game runs"
games "rootwait" && untouched || fail games "trimmed while a game runs (second poll)"
rm -rf "$A/app-steam-app438100-2792.scope"; mkscope "$A/app-steam-session.scope" 3000
games "rootwait" && trimmed || fail games "no trim after the game ended (drop '$(cat "$T/drop" 2>/dev/null)' compact '$(cat "$T/compact" 2>/dev/null)')"
grep -q 'game ended' "$T/out" || fail games "no log line for the trim"
games "rootwait" && untouched || fail games "trimmed again with no game started since"
mkscope "$A/app-steam-app438100-3001.scope" 3001; games "rootwait"; rm -rf "$A/app-steam-app438100-3001.scope"
games "console=hvc0 steamac.mem_trim=0" && untouched || fail games "trimmed although steamac.mem_trim=0"
[ "$(readlink "$U/multi-user.target.wants/steamac-mem-trim-games.service")" = ../steamac-mem-trim-games.service ] \
    || fail games "games service not enabled"
grep -qx 'ExecStart=/usr/lib/steamac/mem-trim games' "$U/steamac-mem-trim-games.service" || fail games "service does not run games"

# reclaim-memory --non-game must target only non-game cgroups, never live game scopes or drop_caches
RM_S=$R/usr/lib/steamac/reclaim-memory
[ -x "$RM_S" ] && bash -n "$RM_S" || fail reclaim "script not executable or invalid"
CG=$T/cg
mkdir -p "$CG/system.slice" "$CG/user.slice/user-1000.slice/user@1000.service/app.slice"
: > "$CG/system.slice/memory.reclaim"
UAPP=$CG/user.slice/user-1000.slice/user@1000.service/app.slice
mkscope "$UAPP/app-steam-app438100-2792.scope" 2792; : > "$UAPP/app-steam-app438100-2792.scope/memory.reclaim"
mkscope "$UAPP/app-steam-app769-101.scope" 101; : > "$UAPP/app-steam-app769-101.scope/memory.reclaim"
mkdir -p "$UAPP/steam.service"; printf '500\n' > "$UAPP/steam.service/cgroup.procs"; : > "$UAPP/steam.service/memory.reclaim"
rm -f "$T/rm_drop"
CGROUP=$CG STEAMAC_MEMINFO=$T/meminfo STEAMAC_DROP_CACHES=$T/rm_drop bash "$RM_S" --non-game 256 > "$T/rm_out" 2>&1 || fail reclaim "non-game exit $?"
[ ! -e "$T/rm_drop" ] || fail reclaim "non-game mode wrote drop_caches"
[ ! -s "$UAPP/app-steam-app438100-2792.scope/memory.reclaim" ] || fail reclaim "wrote memory.reclaim on active game scope"
[ -s "$CG/system.slice/memory.reclaim" ] || fail reclaim "did not reclaim system.slice"
[ -s "$UAPP/app-steam-app769-101.scope/memory.reclaim" ] || fail reclaim "did not reclaim Steam UI 769 scope"
[ -s "$UAPP/steam.service/memory.reclaim" ] || fail reclaim "did not reclaim steam.service"

[ $fails -eq 0 ] && echo "mem-trim: all PASS" || { echo "mem-trim: $fails FAIL"; exit 1; }
