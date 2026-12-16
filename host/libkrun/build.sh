#!/bin/sh
# Build libkrun v1.19.8 + steamac patches for the macOS launcher.
#
#   host/libkrun/build.sh        build/refresh work/out/host/{lib,include}
#   host/libkrun/build.sh clean  drop the source/build tree (next build is from scratch)
#
# Inputs (all pinned):
#   libkrun        tag v1.19.8 (c4d283c2), github.com/libkrun/libkrun
#   patches/       applied in order (git format-patch series, see each header)
#   virglrenderer  host/virglrenderer/build.sh output in work/out/host (built first if
#                  missing); Venus over the steamac MoltenVK (host/moltenvk)
#   Rust           $RUST_TOOLCHAIN via rustup (deps need >= 1.87)
#   libepoxy       host/libepoxy/build.sh output (built first if missing)
#   Homebrew       dtc, xz, lld (init cross-link), pkgconf
#
# Features: make GPU=1 BLK=1 NET=1 INPUT=1 SND=1. v1.19.8 has no TIMESYNC make flag (the
# vsock timesync is always built). SND on macOS uses the CoreAudio virtio-snd backend from
# patch 0009 (no PipeWire); its debug knob STEAMAC_SND_DUMP=/path.wav records the playback
# guest PCM before speaker mapping (patch 0012 detects and routes output speakers).
# v1.19.8 already has what patches 0001, 0002, 0004, 0005, 0006 and 0025 of the v1.19.6
# series did (blob alignment, SME mask, virtio-input select/subsel and ABS_INFO, scanout-area
# read, imago 0.2.6) and gives reported free pages back to the host on macOS, which this
# fork's old 0026 (balloon) did; those patches are gone. 0001-0012 are upstream steamac's.
# Patches 0013-0024 and 0028/0029 are this fork's (each header says why):
# 0013/0015/0017/0018/0024/0029 rework the CoreAudio capture and control paths; 0029 bounds
# the microphone wait at 200 ms (then paced silence), fails a denied/restricted microphone
# without a HAL call, and hands STOP/RELEASE to the stream's worker. 0014 copies only each
# frame's damage, 0019 runs the input worker at user-interactive QoS, 0020 is VR audio region
# playback. GPU also has the wmtr context type (patch 0016, capset 30, host ABI 2) for a
# host executor library; it exists only with STEAMAC_WMTR=1 and a loadable STEAMAC_WMTR_LIB,
# so by default nothing changes. 0022 frees an arena blob's memory when the guest releases it.
# 0021 is now only the regression test that a discard/write-zeroes at a raw image's end
# keeps the disk size (imago 0.2.5+, which v1.19.8 pins). 0023 logs the block id/path and
# concrete initialization error behind -EINVAL (STEAMAC-15).
# Patches 0025-0028 are upstream steamac's 0015-0018: 0025 adds a DisplayID timing when the
# legacy EDID clock cannot hold the requested refresh (e.g. 3840x2160 at 240 Hz), 0026 the
# DisplayID 1.3 Display Parameters block. 0027 distinguishes local virtio-net socket bind
# failures from proxy connect failures (STEAMAC-82). 0028 exposes a non-realtime guest
# playback tap for Moonlight (this fork's version, on its capture rework).
# Patches 0030-0033 are upstream steamac's 0020, 0022, 0024 and 0025: 0030 makes the gpu
# unit tests of v1.19.8 compile (upstream 92d19994), 0031 adds the DisplayID timing when a
# side is above 4095 pixels (resizes up to 8192), 0032 uses Hypervisor-backed guest RAM so
# anonymous pages are not charged twice (libkrun#938), 0033 refreshes the macOS VMM fixtures.
# Upstream steamac's 0019, 0021 and 0023 (capture control bound, capture-stop mailbox,
# control watchdog) are not applied: they patch the capture and control code this fork
# reworks, and 0029 carries the 0019 behaviours.
# test/capture-guest.sh checks repeated capture failure/recovery and surviving playback
# inside a fresh throwaway VM.
# Patch 0034 is upstream steamac's 0027: it routes Neptune contexts (D3DMetal) to
# virglrenderer and advertises capset 7 only when the experimental renderer supports it.
# Upstream's 0026 (a capture START the host cannot honor records silence instead of IO_ERR)
# is not applied either: it patches upstream's capture rework, not this fork's 0029.
#
# Output (work/out/host):
#   lib/libkrun.1.dylib      install_name @rpath/libkrun.1.dylib, ad-hoc signed
#   lib/libkrun.dylib        -> libkrun.1.dylib
#   lib/pkgconfig/libkrun.pc
#   include/libkrun.h, include/libkrun_display.h, include/libkrun_input.h
# Binaries using it need an rpath to work/out/host/lib (it also loads
# @rpath/libvirglrenderer.1.dylib and @rpath/libMoltenVK.dylib from there) and the
# com.apple.security.hypervisor entitlement. The virtio-gpu unit tests run after the build,
# the smoke test in test/ is built, signed and run at the end. test/resize-test.sh is a
# separate live check of krun_display_resize on a clone of the guest disk.
# Installed files are written next to their destination and renamed over it (new inode),
# never rewritten in place: a running VM may have the dylib mapped.
set -eu

REPO=https://github.com/libkrun/libkrun.git
TAG=v1.19.8
COMMIT=c4d283c233bc0ae1993c289ec2a1b4da2242f1f8
RUST_TOOLCHAIN=${RUST_TOOLCHAIN:-1.90.0}
BREW_DEPS="dtc xz lld pkgconf"
export MACOSX_DEPLOYMENT_TARGET=15.0 # rustc and cc build scripts inherit this target
MAKE_FLAGS="GPU=1 BLK=1 NET=1 INPUT=1 SND=1"

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$root/work/build/host-libkrun
src=$work/src
out=$root/work/out/host

if [ "${1:-}" = clean ]; then
	rm -rf "$work"
	exit 0
fi

for dep in $BREW_DEPS; do
	brew list --versions "$dep" > /dev/null 2>&1 || brew install "$dep"
done
rustup toolchain list | grep -q "^$RUST_TOOLCHAIN-" ||
	rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal

if [ ! -f "$out/lib/libepoxy.0.dylib" ] || [ ! -f "$out/lib/pkgconfig/epoxy.pc" ]; then
	"$root/host/libepoxy/build.sh"
fi

if [ ! -f "$out/lib/pkgconfig/virglrenderer.pc" ]; then
	"$root/host/virglrenderer/build.sh"
fi

mkdir -p "$work" "$out/lib/pkgconfig" "$out/include"

# --- source at the pinned tag + patches (target/ and the auto-fetched Debian sysroot
#     for the init binary survive re-runs)
if [ ! -d "$src/.git" ]; then
	git init -q "$src"
	git -C "$src" remote add origin "$REPO"
fi
if ! git -C "$src" cat-file -e "$COMMIT^{commit}" 2> /dev/null; then
	git -C "$src" fetch -q --depth 1 origin "refs/tags/$TAG:refs/tags/$TAG"
fi
test "$(git -C "$src" rev-parse "$TAG^{commit}")" = "$COMMIT"
git -C "$src" checkout -q -f --detach "$COMMIT"
git -C "$src" clean -q -fdx -e /target -e /linux-sysroot
for p in "$here"/patches/*.patch; do
	echo ">> applying $(basename "$p")"
	git -C "$src" apply "$p"
done

# --- build
(
	cd "$src"
	export RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
	export PKG_CONFIG_PATH="$out/lib/pkgconfig"
	# Do not fall back to Homebrew bottles; Cargo also tracks this pkg-config environment.
	export PKG_CONFIG_LIBDIR="$out/lib/pkgconfig"
	# No rustc strip: its llvm-objcopy debuginfo strip leaves LC_SYMTAB.stroff 4-byte aligned,
	# which ld and dyld reject for images built against the macOS 27 SDK ("mis-aligned LINKEDIT
	# string pool"; rust-lang/rust#157750, fixed in LLVM by llvm/llvm-project#203680).
	export CARGO_PROFILE_RELEASE_STRIP=false
	# shellcheck disable=SC2086
	make $MAKE_FLAGS
	make PREFIX="$out" libkrun.pc
	# Unit tests of the patched virtio-gpu code (EDID/display resize, blob scanouts).
	cd src/devices
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features gpu --lib -- virtio::gpu
	# Speaker detection/config consistency, PCM permutations, height routing and downmix.
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features snd --test macos_audio
	# CoreAudio backend: control requests and the pump stalling each other (patch 0017); the
	# microphone wait bound, the denied permission and the stuck capture stop (patch 0029).
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features gpu,snd --lib -- virtio::snd
	# The wmtr context frees an arena blob the guest released (patch 0022).
	(cd ../rutabaga_gfx &&
		RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
			cargo test -q --features gpu,virgl_renderer --lib -- wmtr)
	# A discard/write-zeroes at the end of a raw image keeps the disk size (patch 0021).
	cargo test -q --features blk --lib -- virtio::block
	# A missing proxy identifies connect (not bind), its endpoint path and errno (patch 0027).
	RUSTFLAGS="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib" \
		cargo test -q --features net --lib -- missing_proxy_reports_connect_operation_and_peer_path
	# Hypervisor-backed guest RAM and free-page block replacement (patches 0032/0033, v1.19.8's
	# reclaimer). The macOS VMM tests map guest memory, so the test binary needs the hypervisor
	# entitlement: built, signed, then run. Built with gpu like the shipped library: without it the
	# pause handle in resources.rs (patch 0011) has no Arc import and the test target does not compile.
	# gpu links libvirglrenderer, which only $out/lib has: the same -L as the device tests above.
	cd "$src"
	vmm_rustflags="-L native=$out/lib -C link-args=-Wl,-rpath,$out/lib"
	RUSTFLAGS="$vmm_rustflags" \
		cargo test -q -p krun-vmm --features gpu --lib --no-run # compiler errors readable in the log
	bin=$(RUSTFLAGS="$vmm_rustflags" \
		cargo test -q -p krun-vmm --features gpu --lib --no-run --message-format=json |
		sed -n 's/.*"executable":"\([^"]*\)".*/\1/p' | tail -1)
	codesign --force -s - --entitlements "$here/test/hypervisor.entitlements" "$bin"
	# A Mac without Hypervisor.framework support (GitHub's macOS runners are VMs without nested
	# virtualization) cannot run it; there it is built and signed only.
	if [ "$(sysctl -n kern.hv_support 2>/dev/null)" = 1 ]; then
		"$bin" -q
	else
		echo "libkrun: kern.hv_support is not 1, krun-vmm tests built but not run" >&2
	fi
)

# --- install (temp file + rename for every output)
lib=$out/lib/libkrun.1.dylib
cp "$src/target/release/libkrun.1.19.8.dylib" "$lib.tmp"
install_name_tool -id @rpath/libkrun.1.dylib "$lib.tmp"
codesign --force -s - "$lib.tmp"
mv -f "$lib.tmp" "$lib"
ln -sfh libkrun.1.dylib "$out/lib/libkrun.dylib.tmp"
mv -f "$out/lib/libkrun.dylib.tmp" "$out/lib/libkrun.dylib"
cp "$src/libkrun.pc" "$out/lib/pkgconfig/libkrun.pc.tmp"
mv -f "$out/lib/pkgconfig/libkrun.pc.tmp" "$out/lib/pkgconfig/libkrun.pc"
# Keep unchanged header timestamps so Swift can reuse its imported C module.
for h in libkrun.h libkrun_display.h libkrun_input.h; do
	[ ! -L "$out/include/$h" ] && cmp -s "$src/include/$h" "$out/include/$h" && continue
	cp "$src/include/$h" "$out/include/$h.tmp"
	mv -f "$out/include/$h.tmp" "$out/include/$h"
done

echo ">> $lib"
otool -L "$lib"

"$here/test/run.sh"
