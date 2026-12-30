#!/bin/sh
# Build KosmicKrisp (Mesa's Vulkan driver on Metal 4), steamac's alternative host Vulkan driver.
#
#   host/kosmickrisp/build.sh        build/refresh work/out/host/lib/libvulkan_kosmickrisp.dylib
#   host/kosmickrisp/build.sh clean  drop the source/build tree (next build is from scratch)
#
# Needs macOS 26+ on Apple silicon (Metal 4); ./build.sh host skips it on older macOS. MoltenVK
# (host/moltenvk) stays the default driver; the launcher selects KosmicKrisp with
# --vulkan-driver kosmickrisp (or Settings) on macOS 26+.
#
# See PATCHES.txt for patch origins, workarounds and regression cases.
#
# Two meson builds: (1) the host compiler tools mesa_clc + vtn_bindgen2 against Homebrew LLVM
# (shared) and SPIRV-LLVM-Translator, installed into work/build/host-kosmickrisp/clc; (2) the driver
# with -Dllvm=disabled -Dmesa-clc=system (its own kk_clc is built in-tree), release,
# -Db_ndebug=true (a Mesa assert reached from the guest would abort the VMM) and
# MACOSX_DEPLOYMENT_TARGET=26.0. The dylib links only system libraries and frameworks.
#
# The staged dylib is checked before installation: host/moltenvk/probe (required features) and
# host/moltenvk/repro (REPRO_DRIVER=kosmickrisp), both through the Khronos loader (Homebrew
# vulkan-loader, test only).
#
# Output (work/out/host):
#   lib/libvulkan_kosmickrisp.dylib   install_name @rpath/libvulkan_kosmickrisp.dylib, ad-hoc signed.
#                                     Exports only the loader-ICD interface (vk_icd*);
#                                     virglrenderer opens it through VKR_VULKAN_DRIVER (its 0013).
#   KOSMICKRISP.txt                   provenance (Mesa commit, patches, patch revision)
# Installed by temp file + rename (a running VM may have the old dylib mapped).
set -eu

MESA_REPO=https://gitlab.freedesktop.org/mesa/mesa.git
MESA_COMMIT=959338a325b2ef29977b68cd67fd34df39a97093
MAKO_VERSION=1.3.10
PYYAML_VERSION=6.0.3
PACKAGING_VERSION=25.0
BREW_DEPS="meson ninja pkgconf llvm spirv-llvm-translator spirv-tools vulkan-loader glslang"

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$root/work/build/host-kosmickrisp
src=$work/src
clc=$work/clc
out=$root/work/out/host

if [ "${1:-}" = clean ]; then
	rm -rf "$work"
	exit 0
fi

inputs=$(python3 "$root/scripts/guest-artifacts.py" begin kosmickrisp)
[ "$(uname -m)" = arm64 ] || { echo "KosmicKrisp needs Apple silicon" >&2; exit 1; }
macos=$(sw_vers -productVersion | cut -d. -f1)
[ "$macos" -ge 26 ] || { echo "KosmicKrisp needs macOS 26 or newer (Metal 4); this is macOS $macos" >&2; exit 1; }
# KK_SKIP_HOST_TESTS=1 skips the Metal compiler check and the probe/repro step below. KosmicKrisp
# compiles its MSL at runtime through the Metal API (no .metal sources or metallib in the meson
# files), so the driver builds with the Command Line Tools alone; only the probe/repro tests need
# Xcode (xcrun clang) and a MoltenVK build tree. Default behaviour is unchanged.
[ "${KK_SKIP_HOST_TESTS:-0}" = 1 ] || xcrun --find metal > /dev/null

# The driver includes <Metal/MTL4CommandQueue.h> and friends, so it needs an SDK with Metal 4
# (macOS 26+). A CLT install can lag the OS (its default SDK may still be 15.x), and the CLT
# compilers of that older SDK then reject the newer SDK's linker stubs. KK_SDKROOT picks an SDK
# explicitly (with the toolchain it ships next to, e.g. an SDK unpacked from a newer CLT); otherwise
# the newest SDK on the machine with the Metal 4 headers is used. The driver build takes it through
# SDKROOT + PATH below; the CLC-only first stage keeps the default tools.
default_sdk=$(xcrun --show-sdk-path 2> /dev/null || true)
sdk=${KK_SDKROOT:-}
if [ -z "$sdk" ]; then
	sdk_candidates="$default_sdk /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk \
/Applications/Xcode*.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX*.sdk"
	for s in $sdk_candidates; do
		[ -f "$s/System/Library/Frameworks/Metal.framework/Headers/MTL4CommandQueue.h" ] || continue
		if [ -z "$sdk" ] || [ "$s" -nt "$sdk" ]; then sdk=$s; fi
	done
fi
[ -n "$sdk" ] || { echo "no macOS SDK with the Metal 4 headers (<Metal/MTL4CommandQueue.h>)." >&2
	echo "Install Xcode or a current Command Line Tools (macOS 26+), or set KK_SDKROOT to such an SDK." >&2
	exit 1; }
[ -f "$sdk/System/Library/Frameworks/Metal.framework/Headers/MTL4CommandQueue.h" ] ||
	{ echo "KK_SDKROOT=$sdk has no Metal 4 headers (<Metal/MTL4CommandQueue.h>)" >&2; exit 1; }
toolchain=${KK_TOOLCHAIN:-}
if [ -z "$toolchain" ] && [ "$sdk" != "$default_sdk" ]; then
	# The toolchain that ships with that SDK (e.g. a newer CLT): its clang matches the SDK's stubs
	# and its ld reads them. Same layout as the active developer dir, wherever it lives.
	candidate=$(cd "$sdk/../../.." && pwd)
	[ -x "$candidate/usr/bin/clang" ] && toolchain=$candidate
fi
if [ -n "$toolchain" ]; then
	[ -x "$toolchain/usr/bin/clang" ] || { echo "KK_TOOLCHAIN=$toolchain has no usr/bin/clang" >&2; exit 1; }
elif [ "$sdk" != "$default_sdk" ]; then
	# An SDK unpacked apart from its compilers (KK_SDKROOT into a pkg image, KK_TOOLCHAIN unset):
	# the default compiler then has to understand the SDK's stubs; set KK_TOOLCHAIN to the matching
	# clang/ld if it does not. A normal CLT/Xcode install keeps both together, so this is not hit.
	echo "warning: no clang next to $sdk; set KK_TOOLCHAIN if the default compiler rejects its stubs" >&2
fi
echo ">> Metal 4 SDK: $sdk${toolchain:+ (toolchain: $toolchain/usr/bin)}"

for dep in $BREW_DEPS; do
	brew list --versions "$dep" > /dev/null 2>&1 || brew install "$dep"
done
# The first Python >= 3.10: a versioned name, else Homebrew's python3 (a newer release
# than the names below), else the one on PATH.
python=
for p in python3.14 python3.13 python3.12 python3.11 python3.10 "$(brew --prefix)/bin/python3" python3; do
	if command -v "$p" > /dev/null 2>&1 &&
		"$p" -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2> /dev/null; then
		python=$(command -v "$p")
		break
	fi
done
[ -n "$python" ] || { echo "Mesa needs Python >= 3.10 (brew install python)" >&2; exit 1; }

mkdir -p "$work"

# --- source at the pinned commit + patches
if [ ! -d "$src/.git" ]; then
	git init -q "$src"
	git -C "$src" remote add origin "$MESA_REPO"
fi
if ! git -C "$src" cat-file -e "$MESA_COMMIT^{commit}" 2> /dev/null; then
	git -C "$src" fetch -q --depth 1 origin "$MESA_COMMIT"
fi
git -C "$src" checkout -q -f --detach "$MESA_COMMIT"
git -C "$src" clean -q -fdx
for p in "$here"/patches/*.patch; do
	echo ">> applying $(basename "$p")"
	git -C "$src" apply --whitespace=nowarn "$p"
done
patch_rev=$(cat "$here"/patches/*.patch | shasum -a 256 | cut -c1-8)

# --- build-time python (Mesa needs Mako, PyYAML, packaging)
if [ ! -x "$work/venv/bin/python3" ] || ! "$work/venv/bin/python3" -c 'import sys; sys.exit(sys.version_info < (3, 10))'; then
	rm -rf "$work/venv"
	"$python" -m venv "$work/venv"
fi
"$work/venv/bin/pip" -q install "mako==$MAKO_VERSION" "pyyaml==$PYYAML_VERSION" "packaging==$PACKAGING_VERSION"

# --- (1) host compiler tools: mesa_clc + vtn_bindgen2
rm -rf "$work/build-clc" "$clc"
PATH="$work/venv/bin:$PATH:$(brew --prefix llvm)/bin" meson setup "$work/build-clc" "$src" \
	--prefix="$clc" --buildtype=release -Db_ndebug=true \
	-Dplatforms= -Dvulkan-drivers= -Dgallium-drivers= -Dopengl=false -Dglx=disabled \
	-Degl=disabled -Dgbm=disabled -Dzstd=disabled \
	-Dllvm=enabled -Dshared-llvm=enabled \
	-Dmesa-clc=enabled -Dinstall-mesa-clc=true \
	-Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true
PATH="$work/venv/bin:$PATH:$(brew --prefix llvm)/bin" ninja -C "$work/build-clc" install > /dev/null

# --- (2) the driver
# SDKROOT selects the Metal 4 SDK and PATH puts the matching clang/ld ahead of the default ones
# (only when that toolchain is not the active developer dir). Both reach the meson compiler probes
# and ninja; env restores PATH after the venv’s own prefix for the build-time python.
driver_path="$clc/bin:$work/venv/bin:$PATH"
[ -n "$toolchain" ] && driver_path="$toolchain/usr/bin:$driver_path"
rm -rf "$work/build"
env PATH="$driver_path" SDKROOT="$sdk" MACOSX_DEPLOYMENT_TARGET=26.0 meson setup "$work/build" "$src" \
	--buildtype=release -Db_ndebug=true \
	-Dsteamac-tests="$here/test" \
	-Dplatforms=macos -Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dopengl=false \
	-Dglx=disabled -Degl=disabled -Dgbm=disabled -Dzstd=disabled -Dexpat=disabled \
	-Dllvm=disabled -Dspirv-tools=disabled -Dmesa-clc=system -Dprecomp-compiler=enabled \
	--prefer-static
env PATH="$driver_path" SDKROOT="$sdk" MACOSX_DEPLOYMENT_TARGET=26.0 ninja -C "$work/build"
built=$work/build/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib

# Name every regression so a missing or empty suite fails the build.
PATH="$clc/bin:$work/venv/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=26.0 meson test -C "$work/build" \
	--suite steamac --num-processes 1 --print-errorlogs \
	util_queue_finish nir_object_ids compile_queue queue_history msl_text task_queue

# --- stage
stage=$work/stage
rm -rf "$stage"
mkdir -p "$stage/lib"
staged=$stage/lib/libvulkan_kosmickrisp.dylib
cp "$built" "$staged"
install_name_tool -id @rpath/libvulkan_kosmickrisp.dylib "$staged"
if otool -L "$staged" | sed 1,2d | grep -qv -e '^[[:space:]]*/usr/lib/' -e '^[[:space:]]*/System/'; then
	echo "libvulkan_kosmickrisp links non-system libraries:" >&2
	otool -L "$staged" >&2
	exit 1
fi
nm -gU "$staged" | grep -q ' _vk_icdGetInstanceProcAddr$'
codesign --force -s - "$staged"

# --- probe + repros on the staged dylib (Khronos loader, test only)
if [ "${KK_SKIP_HOST_TESTS:-0}" = 1 ]; then
	echo ">> host tests (probe + repro) skipped: KK_SKIP_HOST_TESTS=1"
else
icd=$work/stage/kosmickrisp_icd.json
printf '{"file_format_version": "1.0.1", "ICD": {"library_path": "%s", "api_version": "1.4.0"}}\n' \
	"$staged" > "$icd"
loader=$(brew --prefix vulkan-loader)/lib
probe=$work/probe
xcrun clang -std=c11 -Wall -Werror -O1 -I"$root/work/build/host-moltenvk/src/Package/Release/MoltenVK/include" \
	"$root/host/moltenvk/probe/probe.c" -L"$loader" -lvulkan -Wl,-rpath,"$loader" -o "$probe"
echo ">> probe: $staged"
VK_DRIVER_FILES=$icd "$probe"
echo ">> repro (REPRO_DRIVER=kosmickrisp)"
repro_log=$work/repro.log
REPRO_DRIVER=kosmickrisp "$root/host/moltenvk/repro/run.sh" "$staged" > "$repro_log" 2>&1 ||
	{ cat "$repro_log"; exit 1; }
grep -v '^	' "$repro_log" | grep -v 'Metal API Validation Enabled'
fi

# --- prepare provenance before installing the driver
mkdir -p "$out/lib"
{
	echo "KosmicKrisp for steamac (alternative host Venus driver)"
	echo
	echo "source:          $MESA_REPO"
	echo "commit:          $MESA_COMMIT (Mesa 26.3.2, 2026-12-09)"
	echo "patch revision:  $patch_rev (sha256 of host/kosmickrisp/patches/*.patch)"
	echo "driver:          $([ "${KK_SKIP_HOST_TESTS:-0}" = 1 ] || VK_DRIVER_FILES=$icd "$probe" 2> /dev/null | sed -n 's/^driver: *//p')"
	echo "Xcode:           $(xcodebuild -version 2> /dev/null | tr '\n' ' ')"
	echo "built:           $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo
	echo "Patches (host/kosmickrisp/patches):"
	for p in "$here"/patches/*.patch; do echo "  $(basename "$p")"; done
	echo
	cat "$here/PATCHES.txt"
	echo
	echo "Known gaps (host/moltenvk/repro/run.sh): transform feedback with strip geometry shaders and"
	echo "the overflow counter (draft !44928)."
} > "$out/KOSMICKRISP.txt.tmp.$$"

# --- install (temp + rename, never rewrite a mapped dylib in place)
lib=$out/lib/libvulkan_kosmickrisp.dylib
cp "$staged" "$lib.tmp.$$"
mv -f "$lib.tmp.$$" "$lib"
mv -f "$out/KOSMICKRISP.txt.tmp.$$" "$out/KOSMICKRISP.txt"
python3 "$root/scripts/guest-artifacts.py" finish kosmickrisp "$inputs"

echo ">> $lib"
otool -L "$lib"
