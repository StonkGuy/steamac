#!/bin/sh
# Build the patched FEX (StonkGuy/FEX, a pinned eac-* tag) inside the SteamOS guest and stage the runtime for
# install-fex-tool.sh. POSIX sh; needs the guest's clang 19, cmake, ninja, lld, git, python3. Re-running is safe.
set -eu

WORK=${WORK:-$HOME/fex-eac-work}
SRC=$WORK/FEX
STAGE=$WORK/stage
REPO=https://github.com/StonkGuy/FEX.git
FEX_EAC_TAG=eac-2611.4
FEX_EAC_SHA=75dc1d00789e8970429e0056538226d4f1d393dc

# Clone the exact tag shallowly unless the tree is already there.
if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$WORK"
  git clone --depth 1 --branch "$FEX_EAC_TAG" "$REPO" "$SRC"
fi
cd "$SRC"
git diff --quiet --ignore-submodules=none HEAD -- ||
  { echo "$SRC has local changes; leaving the source and staged runtime untouched." >&2; exit 1; }

# The tree must be the pinned commit. A tree from an older build-fex.sh (upstream FEX-2610 with the patch files
# applied by git am) or from another tag is not updated in place.
HEADSHA=$(git rev-parse HEAD)
if [ "$HEADSHA" != "$FEX_EAC_SHA" ]; then
  if { git cat-file -e "$FEX_EAC_TAG^{commit}" 2>/dev/null ||
       git fetch -q origin "refs/tags/$FEX_EAC_TAG:refs/tags/$FEX_EAC_TAG"; } &&
     [ "$(git rev-parse "$FEX_EAC_TAG^{commit}")" = "$FEX_EAC_SHA" ]; then
    git checkout -q "$FEX_EAC_TAG"
  else
    echo "$SRC is at $(git rev-parse --short HEAD), not $FEX_EAC_TAG ($FEX_EAC_SHA)." >&2
    echo "It is probably a tree from an older build-fex.sh. Remove it and run this script again:" >&2
    echo "  rm -rf '$SRC'" >&2
    exit 1
  fi
fi
[ "$(git rev-parse "$FEX_EAC_TAG^{commit}")" = "$FEX_EAC_SHA" ] ||
  { echo "$FEX_EAC_TAG is $(git rev-parse "$FEX_EAC_TAG^{commit}"), expected $FEX_EAC_SHA" >&2; exit 1; }
if grep -q 'path = External/fmt' .gitmodules 2>/dev/null; then
  git submodule update --init --recursive --depth 1 -- \
    Source/Common/cpp-optparse External/fmt External/drm-headers External/xxhash \
    External/jemalloc_glibc External/range-v3 External/unordered_dense External/rpmalloc
else
  git submodule update --init --recursive --depth 1
fi

# Release Steam-mode build: no tests, thunks or FEXConfig, Apple Silicon CPU tuning + ThinLTO, module scanning off for clang 19.
cmake -S . -B build-steam -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER=clang \
  -DCMAKE_CXX_COMPILER=clang++ \
  -DCMAKE_C_FLAGS_RELEASE="-O3 -flto=thin" \
  -DCMAKE_CXX_FLAGS_RELEASE="-O3 -flto=thin -fomit-frame-pointer" \
  -DBUILD_STEAM_SUPPORT=ON \
  -DBUILD_TESTING=OFF \
  -DBUILD_THUNKS=OFF \
  -DBUILD_FEXCONFIG=OFF \
  -DENABLE_LTO=ON \
  -DUSE_LINKER=lld \
  -DENABLE_ASSERTIONS=OFF \
  -DTUNE_CPU=apple-m1 \
  -DCMAKE_CXX_SCAN_FOR_MODULES=OFF \
  -DCMAKE_INSTALL_PREFIX=/usr

# Build and stage only the Runtime tools Valve ships, stripping staged copies.
cmake --build build-steam --target FEX FEXBash FEXGetConfig FEXOfflineCompiler FEXServer FEXServerManager FEXpidof FEXCompatTool \
  -j"${JOBS:-$(nproc)}"
rm -f "$STAGE/.steamac-fex-source"
DESTDIR=$STAGE cmake --install build-steam --component Runtime --strip
echo "$FEX_EAC_SHA" > "$STAGE/.steamac-fex-source.new" && mv -f "$STAGE/.steamac-fex-source.new" "$STAGE/.steamac-fex-source"

echo "staged: $STAGE ($FEX_EAC_TAG)"
