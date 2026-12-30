#!/bin/sh
# Swap the patched FEX (Steam-mode build) into Valve's FEX compat tool (Steam app 3127680). Idempotent.
#   install-fex-tool.sh          install   (backs up the Valve files once, keyed by Valve's own VERSIONS.txt)
#   install-fex-tool.sh restore  put the Valve files back
#   install-fex-tool.sh status   print which build is installed
# STAGE=  stage dir from build-fex.sh    BACKUP=  where Valve's files are kept
set -eu
V=$HOME/.local/share/Steam/steamapps/common/FEX-Emu
N=${STAGE:-${WORK:-$HOME/fex-eac-work}/stage}
B=${BACKUP:-$HOME/fex-eac-work/valve-backup}
BINS="FEX FEXBash FEXGetConfig FEXOfflineCompiler FEXServer FEXServerManager FEXpidof"
# Files copied verbatim in both directions: the binaries, the compat tool wrapper, the version stamp and
# the config template (FEX-2610's template enables DiskCache, which the patched build expects).
FILES="FEXCompatTool VERSIONS.txt ConfigTemplate.json"
cur() { sed -n "s/^FEX describe\t//p" "$V/VERSIONS.txt"; }
new() { sed -n "s/^FEX describe\t//p" "$N/VERSIONS.txt"; }
need() { for b in $BINS; do [ -s "$1/usr/bin/$b" ] || { echo "$2: $1/usr/bin/$b missing or empty" >&2; exit 1; }; done
         for f in $FILES; do [ -s "$1/$f" ] || { echo "$2: $1/$f missing or empty" >&2; exit 1; }; done; }
# The backup is the one directory in $B, named after the describe string of the build it holds. That build is not
# always Valve's (FEX-...): a manually installed patched build has its own describe string, spaces included.
backup() { n=0; S=; for d in "$B"/*/; do [ -d "$d" ] || continue; n=$((n + 1)); S=${d%/}; done
           [ $n -le 1 ] || { echo "more than one backup in $B" >&2; exit 1; }; }
busy() { if pgrep -x FEXServer >/dev/null; then echo "FEXServer running: stop Steam games first (or wait for it to exit)" >&2; exit 1; fi; }
case "${1:-install}" in
status) echo "installed: $(cur)"; echo "staged:    $(new)"; for b in $BINS; do sha256sum "$V/usr/bin/$b" | cut -c1-12; done | tr "\n" " "; echo; exit 0;;
restore) backup
         # No backup means Valve's build was never replaced: an empty S would copy from / into the tool.
         [ -n "$S" ] || { echo "no backup in $B: Valve's build was never replaced, nothing to restore" >&2; exit 1; }
         busy; need "$S" "backup incomplete"
         [ "$(sed -n "s/^FEX describe\t//p" "$S/VERSIONS.txt")" = "${S##*/}" ] || { echo "backup mismatch: $S/VERSIONS.txt is not ${S##*/}" >&2; exit 1; }
         for b in $BINS; do cp "$S/usr/bin/$b" "$V/usr/bin/.$b.new" && mv -f "$V/usr/bin/.$b.new" "$V/usr/bin/$b"; done
         for f in $FILES; do cp "$S/$f" "$V/.$f.new" && mv -f "$V/.$f.new" "$V/$f"; done; echo "restored: $(cur)"; exit 0;;
esac
# Every file the swap will check/copy must exist first: otherwise cmp/cp acts on incomplete trees.
need "$N" "stage incomplete"; need "$V" "tool incomplete"
# Already installed when every managed file matches the staged build (the describe string is fixed at configure time, so a
# rebuild with a new patch can carry the old one).
same=1; for b in $BINS; do cmp -s "$N/usr/bin/$b" "$V/usr/bin/$b" || same=0; done
for f in $FILES; do cmp -s "$N/$f" "$V/$f" || same=0; done
[ $same = 1 ] && { echo "already installed: $(cur)"; exit 0; }
# FEXServer holds the old binaries open; swapping under it leaves a half-old, half-new tool.
busy
# Back up only once, while Valve's build is still in place: a later upgrade of the patched build must not
# overwrite (or add a second) backup with a patched build.
backup
if [ -z "$S" ]; then
  cur_desc=$(cur)
  case "$cur_desc" in
    ""|.|..|*/*) echo "invalid FEX describe string in $V/VERSIONS.txt: '$cur_desc'" >&2; exit 1 ;;
  esac
  S="$B/$cur_desc"; mkdir -p "$S/usr/bin"
  for b in $BINS; do cp "$V/usr/bin/$b" "$S/usr/bin/$b"; done; for f in $FILES; do cp "$V/$f" "$S/$f"; done
fi
# Copy everything first, then rename: a game Steam starts during the swap sees a mixed tool for
# microseconds instead of for the whole copy.
for b in $BINS; do cp "$N/usr/bin/$b" "$V/usr/bin/.$b.new"; done; for f in $FILES; do cp "$N/$f" "$V/.$f.new"; done
busy
for b in $BINS; do mv -f "$V/usr/bin/.$b.new" "$V/usr/bin/$b"; done; for f in $FILES; do mv -f "$V/.$f.new" "$V/$f"; done
# Verify the swap actually took, so a partial copy can never be reported as a successful install.
for b in $BINS; do cmp -s "$N/usr/bin/$b" "$V/usr/bin/$b" || { echo "install incomplete: $V/usr/bin/$b does not match the stage" >&2; exit 1; }; done
for f in $FILES; do cmp -s "$N/$f" "$V/$f" || { echo "install incomplete: $V/$f does not match the stage" >&2; exit 1; }; done
echo "installed: $(cur)  (Valve build backed up in $S)"
