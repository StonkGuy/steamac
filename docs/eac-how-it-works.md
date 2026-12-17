# How EAC runs in the guest

## The chain

```
ARM64 Steam (SteamOS guest)
 └─ Steam's FEX compatibility tool (app 3127680)   fex-compat-tool run --
     └─ Steam Linux Runtime 4 (_v2-entry-point --verb=run)
         └─ Proton Experimental (Wine 11.0, x86-64)
             └─ VRChat (Windows depot) + EAC Linux client (Proton EasyAntiCheat Runtime, app 1826330)
```

The x86-64 Proton runs under the FEX inside Steam's tool, so replacing that FEX replaces the emulator for the whole chain.
The guest is Valve's ARM64 SteamOS (Steam Frame image) with its rootfs unmodified. Launcher scripts are in a separate
read-only layer; the runtime build, Steam configuration and backups live in the guest's home directory.

## Why the game needs Proton Experimental

On ARM64 Steam, VRChat installs the Android build (`VRChat.apk`, run by Valve's "Lepton" layer) by default. No FEX change
affects it. Forcing the compatibility tool to **Proton Experimental** selects the Windows depot (build 25738324), the build
with the EAC Linux client. The Proton EasyAntiCheat Runtime must be installed explicitly.

## Why Valve's FEX is not enough

EAC's Linux launcher injects its client into the game with `ptrace` and depends on Linux signal semantics. Valve's
FEX-2607-76-g37265b1 and stock FEX-2610 fail the research repo's three fidelity tests in the guest: `ptrace-inject` hangs
after `PASS: fork`, `signal-mask` fails, `signal-regs` fails (tgkill/kill/tkill). The launcher then never finishes and the
session never authenticates.

## What the patched FEX does

FEX-2611.1 with the EAC patches ([StonkGuy/FEX](https://github.com/StonkGuy/FEX/tree/eac-2611) tag `eac-2611.7`, built in the guest with `-DBUILD_STEAM_SUPPORT=ON`) emulates the x86-64 view of a `ptrace`
tracee, runs guest signal handlers with the Linux signal mask, and keeps registers set on syscall-entered handlers; patch
0002 stops pages that keep faulting on self-modifying code from being write-protected. Both `eac-tests.yml` (Arm64 + native x86-64 oracle) and live DXMT/Vulkan VRChat launches pass on `.3`, and `eac-tests.yml` passes on `.4`. Patch
descriptions and reasoning: [patches.md](https://github.com/StonkGuy/eac-arm64-emulation-poc/blob/master/docs/patches.md)
in the research repo.

| patch | what it is |
|---|---|
| 0001 | emulates the x86-64 view of a `ptrace` tracee, so the EAC launcher can inject its client |
| 0002 | stops write-protecting pages that keep faulting on self-modifying code |
| 0004 | cheaper code-range invalidation with ~200 threads |
| 0007 | runs guest signal handlers with the Linux signal mask |
| 0008 | keeps registers set on a handler entered from a syscall |
| 0010 | the emulated seccomp/SIGSYS path (`SECCOMP_RET_TRAP`): the handler's `rt_sigreturn` resumes past the trapped syscall instead of re-running it. It does not fix Wine's separate `install_bpf` / `sigsys_handler` livelock, which is upstream Wine (Proton #9827/#9164) |
| 0011–0020 | kernel-fidelity gaps a title or Wine can observe (debug registers, `/proc/<pid>/status`, `arch_prctl`, regsets, `restart_syscall`, the signal frame) |
| 0022, 0023, 0025, 0026 | what a second title's anti-tamper bootstrapper observes: host stack per SIGSYS trap, reads of FEX's own shadow-stack guard pages, the single-step trap after `iretq`, a thread exiting on its signal alt stack |
| 0033 | `/proc/<pid>/maps` lists only the emulated process's mappings (a launcher module that picks a library from its child's maps otherwise picks an AArch64 host library and fails with `210`) |
| 0035 | code pages the guest makes writable stay writable for other processes (a second process' write to shared code no longer faults forever; from yungtry's patch 0028, consumer The Division 2) |
| 0003, 0005, 0006, 0009, 0024 | diagnostics and profiling only — not fixes |

Required for VRChat: 0001 (to inject at all), 0002 (so the client finishes loading) and 0007 (to avoid Photon
time-outs). 0008 is a correctness fix in the same area, 0004 is performance, 0010 is the seccomp path a title's
anti-tamper can drive, and 0003/0005/0006/0009 are instrumentation you can drop.

The install script swaps the binaries, `FEXCompatTool`, `VERSIONS.txt` and `ConfigTemplate.json` into the tool, backs up
Valve's copies and can restore them. FEX-2610's Steam config template enables DiskCache (a stock FEX option).

Nothing fakes or short-circuits EAC's result; the EAC client is the stock one from the Proton EAC Runtime.

## Hardware TSO

The guest kernel (Linux 7.2.9-steamac, 4 KB pages) logs `CPU features: detected: TSO memory model (Apple)`.
`prctl(PR_SET_MEM_MODEL, TSO)` succeeds, and `FEXGetConfig --tso-emulation-info` reports Hardware TSO for GPR, memcpy and
vector memory ordering, so FEX pays no software cost for x86 memory ordering.
