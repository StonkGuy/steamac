# Release builds (GitHub Actions)

`.github/workflows/release.yml` builds the app from a tag with this repository's own scripts and attaches
these files to the tag's GitHub release:

| file | what |
|---|---|
| `FX-Steam-Launcher-<tag>-adhoc.dmg` | the app, signed ad hoc (`DIST_SIGN=adhoc`, see below) |
| `FX-Steam-Launcher-<tag>-adhoc.dmg.sha256` | its SHA-256 |
| `FX-Steam-Launcher-<tag>-gpl-sources.tar` | corresponding source of the GPL/LGPL parts (`scripts/gpl-sources.sh`) |
| `appcast.xml` | the in-app update feed, only with this fork's update key (see *In-app updates*) |

It runs when a `v*` tag is pushed, or by hand: Actions > **Release DMG** > Run workflow, with `ref` (the tag,
branch or commit to build) and optionally `release_tag` (an existing release to attach the files to; empty keeps
them as a workflow artifact only). It has no `pull_request` trigger, so code from a fork's pull request never runs
with this repository's token. Only the last job (`release`) gets `contents: write`; every other job reads.

## In-app updates

Upstream's in-app installer (Sparkle 2, `SparkleUpdates.swift`) installs an update only if the archive carries an
EdDSA signature from the key whose public half is in the running app (`SUPublicEDKey`), read from a feed signed
with the same key (`SURequireSignedFeed`). In Sparkle 2.10.1's validator (`SUUpdateValidator.m`) the Developer ID
team is only the fallback when that key changes, and an EdDSA-verified update only needs a valid code signature,
which an ad hoc one is; so one key has to sign every release. Not verified yet on a real install: that macOS lets
Sparkle's ad hoc installer replace the ad hoc app, and which permissions (microphone, Input Monitoring) it asks
for again afterwards. This fork never ships upstream's
feed or key (`dist.sh` and the app refuse both; `scripts/test/dist-verify.sh` checks the DMG): fxgl's feed would
replace a fork install with an upstream build.

| set in StonkGuy/steamac | what |
|---|---|
| variable `SPARKLE_PUBLIC_KEY` | this fork's EdDSA public key; `dist.sh` writes it, the feed URL (the `appcast.xml` asset of the latest release) and Sparkle's verification keys into the app |
| secret `SPARKLE_ED_PRIVATE_KEY` | the private half (`generate_keys -x <file>` prints it to a file; keep an offline copy: without it no installed copy can be updated in the app again) |

With both set, a release also gets `appcast.xml` (one item: the DMG, its EdDSA signature, `CFBundleVersion`
`X.Y.Z.N` for `vX.Y.Z-eac.N`), signed in the `app` job. Without the variable the app has no feed; its update check
then asks this fork's GitHub releases and opens the DMG in the browser. A copy built with a key only takes updates
signed with it, so the key is set once, before the first release that carries it.

## Jobs

GitHub's arm64 macOS runners cannot run Linux containers (no nested virtualization), and the guest images are
built in arm64 Linux containers. The build is therefore split over two kinds of runner:

| job | runner | steps (the scripts `./build.sh` runs) |
|---|---|---|
| `sysroot` | `ubuntu-24.04-arm` | `aarch64_sysroot` of `guest/neptune/toolchains.sh`: the Debian arm64 sysroot, exported from a container |
| `dxmt` | `macos-26`, Xcode 26.6 | `host/dxmt/build.sh fetch llvm native host pe`, `guest/neptune/build.sh` (its pinned LLVM-MinGW runs on macOS; it takes the sysroot of the job before) |
| `guest` | `ubuntu-24.04-arm` | `guest/kernel/build.sh`, `scripts/build-image.sh builder rootfs`, `guest/mesa/build.sh`, `scripts/build-image.sh initramfs` |
| `layer` | `ubuntu-24.04-arm` | `host/dxmt/build.sh fetch client payload`, `scripts/build-image.sh builder layer` |
| `app` | `macos-26`, Xcode 26.6 | `./build.sh host` (MoltenVK, KosmicKrisp, libepoxy, virglrenderer with the D3DMetal worker and adapter, libkrun, shader store, launcher, `bundle.sh`), launcher self-tests, `DIST_SIGN=adhoc host/launcher/dist.sh`, `scripts/test/dist-verify.sh --receipts` |
| `release` | `ubuntu-24.04` | `gh release upload` |

The x86 Mesa build and the DXMT guest client run in `linux/amd64` containers under QEMU user emulation on the
arm64 Linux runner, as they do under Rosetta in OrbStack on a Mac. The Mac's own build runs everything on one
machine; nothing here changes that.

## GPU tests

The macOS runners are virtual machines whose GPU is a paravirtual Metal device. It lacks features that every
Apple-silicon Mac has (mesh shaders, which MoltenVK's geometry shaders use; Metal 4 for KosmicKrisp). On a
GitHub-hosted runner the workflow therefore sets `MVK_SKIP_REPRO=1` (`host/moltenvk/build.sh`: the probe still runs, the repros
do not) and `KK_SKIP_HOST_TESTS=1` (`host/kosmickrisp/build.sh`). The runners also have no nested virtualization
(`kern.hv_support` 0), so `host/libkrun/build.sh` builds and signs the `krun-hvf` tests but does not run them. Their
video encoder is paravirtual too: H.264 returns only key frames, so a failure of `--selftest-stream`'s H.264 encoder
check alone is a warning there (every other stream component still fails the job). Before a DMG is published, the skipped suites
run on a Mac against the dylibs inside it:

```sh
# from a checkout of the tag; the repros need vulkan/vulkan.h (brew install vulkan-headers vulkan-loader glslang)
m=$(mktemp -d); hdiutil attach -readonly -nobrowse -mountpoint "$m" FX-Steam-Launcher-<tag>-adhoc.dmg
mkdir -p /tmp/fw && cp "$m/FX Steam Launcher.app/Contents/Frameworks/"*.dylib /tmp/fw/   # run.sh takes no spaces
mkdir -p work/build/host-moltenvk/src/Package/Release/MoltenVK
ln -sfn "$(brew --prefix vulkan-headers)/include" work/build/host-moltenvk/src/Package/Release/MoltenVK/include
host/moltenvk/repro/run.sh /tmp/fw                                                   # MoltenVK
REPRO_DRIVER=kosmickrisp host/moltenvk/repro/run.sh /tmp/fw/libvulkan_kosmickrisp.dylib
```

## Why the guest images can move between machines

The receipts (`scripts/guest-artifacts.py`, `work/out/*.inputs.json`) record a hash of the selected
source files and a hash of the output bytes. Neither contains a path or a machine name. Each part
travels with its receipt, and the job that takes it checks both. The `app` job unpacks
the images built by `guest`/`layer` and `libwmtr_host.dylib` into its own checkout of the same commit. `bundle.sh` and `dist.sh` then check
the receipts against that checkout's sources and the unpacked bytes, as on a single machine. A changed source
file or a changed byte on the way fails the build there.

The guest Rust version and the initramfs' busybox-static version and copyright, which `host/launcher/licenses.sh`
needs, are files next to the images (`steamac-layer.img.rustc-version`, `initramfs.cpio.gz.busybox-*`); the receipts
cover them.

## Caches

LLVM 15 (`dxmt`, about 30 min), the kernel and Mesa (`guest`) are cached under keys made from their pins and build
scripts. A cache is saved as soon as its step succeeds. A restored kernel or Mesa counts only if its receipt
still matches the sources (`guest-artifacts.py check`); otherwise it is rebuilt. Valve's SteamOS rootfs (10 GiB,
needed only to verify Mesa) is not cached.

## Building an older tag

A tag older than the workflow is built by running the workflow from `main` with `ref` set to the tag. The
packaging scripts and the one test the tag lacks or has in an older form (`PACKAGING` in the workflow: `dist.sh`,
`licenses.sh`, `host/dxmt/build.sh`, `host/moltenvk/build.sh`, `dist-verify.sh`, `wmtr/tests/wmtr_loopback.m`) are
taken from the workflow's commit, and the log names each one. None of them is part of the app's code. Tags before
v1.14 lack the receipts and the Neptune client this workflow hands from job to job: build them with their own
workflow (Run workflow > Use workflow from: the tag).

## Ad hoc signature

`DIST_SIGN=adhoc host/launcher/dist.sh` signs the app as `bundle.sh` does for a local build (`codesign -s -`,
with the entitlements in `host/launcher/steamac-vm.entitlements`: hypervisor, disable-library-validation,
audio-input) and builds the same DMG, unsigned and not notarized. No Apple Developer account is involved.
macOS does not open such a download by itself. After the first attempt to open the app, allow it once in
System Settings > Privacy & Security > **Open Anyway**. Compare the DMG with its `.sha256` before that:
`shasum -a 256 -c FX-Steam-Launcher-<tag>-adhoc.dmg.sha256`.

`scripts/test/dist-verify.sh <dmg> [adhoc|developer-id]` checks a built DMG without starting a VM: layout,
`codesign --verify --deep --strict`, each Mach-O's signature kind, the entitlements, the Info.plist build identity,
and that no file names a `/Users/<name>` other than the build runner's. With `--receipts` it also checks the
bundled kernel, initramfs and layer against their receipts and the checkout.
