#!/bin/sh
# Apply (or revert) the PREEMPT_RT patch series.
#
# Upstream ships RT two ways: one rolled-up patch file, and a tarball of the
# individual patches plus a `series` file giving their order. We take the
# series form so that patches for architectures this branch does not build
# can be left out.
#
# That is not just tidiness. RT trails the stable line by several point
# releases, and the patches most likely to go stale are the ones fixing
# arch code we never compile - as of 6.18.55, arch/arm/mm/fault.c had
# already been fixed upstream, so the rolled-up patch exited non-zero and
# failed the build over a file amd64 never sees.
#
# A patch is skipped when EVERY file it touches is under an architecture in
# $SKIP_ARCHES. A patch touching one of those plus anything else is still
# applied. Deciding from the patch's own contents means no hand-maintained
# skip list to update on the next RT bump.
#
# A patch the tree already has is skipped too. RT carries fixes that stable
# then takes in, so a series built for an older point release can contain
# them: printk-Postpone-kthread-startup.patch came with 6.18.57-rt9 and was
# in stable from 6.18.59. Such a patch reverses cleanly, with no fuzz; that
# is the test. A patch that is only partly in the tree still fails the build.
# The names of the patches skipped this way go to $PRESENT, and --revert
# leaves them alone: reverting one would take the fix out of the stable tree.
#
# Stable can also change the context around a patch so that it no longer
# applies, while the change it makes is still needed: on 6.18.66 a new
# prototype next to the 8250.h hunk of Reapply-serial-8250-Switch-to-nbcon-
# console.patch stopped every 6.18 series from applying. For such a patch,
# a copy with the context refreshed goes in $REFRESHED under the same name
# and is used in place of the series' copy, for --revert too. Each copy
# records the sha256 of the patch it was refreshed from in an
# "EVE-Refreshed-From: sha256:<hex>" line. If the series has no patch of
# that name, or its copy has a different sum, the script stops: the RT
# series has moved on, and the refreshed copy is to be re-checked or
# deleted, not applied over a patch it was not made from.
#
# Usage: apply-rt-patches.sh <series-tarball> [--revert]
#
# <series-tarball> is a local file, or a URL to fetch it from.

set -eu

SRC=${1:?usage: apply-rt-patches.sh <series-tarball> [--revert]}
MODE=${2:-apply}

SKIP_ARCHES='arm|arm64|powerpc|riscv|s390|mips|loongarch|sparc|xtensa|openrisc|parisc|alpha|m68k|sh|csky|hexagon|nios2|microblaze'
PRESENT=.rt-patches-in-tree

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

if [ -f "$SRC" ]; then
    tar xzf "$SRC" -C "$WORKDIR"
else
    echo "Fetching RT series from $SRC"
    curl -fsSL "$SRC" | tar xz -C "$WORKDIR"
fi

PDIR="$WORKDIR/patches"
[ -f "$PDIR/series" ] || { echo "ERROR: no patches/series in $SRC" >&2; exit 1; }

# series order, comments and blank lines stripped
SERIES=$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' -e 's/[[:space:]]*$//' "$PDIR/series")
[ -n "$SERIES" ] || { echo "ERROR: series file lists no patches" >&2; exit 1; }

REFRESHED=$(dirname "$0")/rt-refreshed
for r in "$REFRESHED"/*.patch; do
    [ -e "$r" ] || continue
    name=$(basename "$r")
    if ! printf '%s\n' "$SERIES" | grep -qxF "$name"; then
        echo "ERROR: $r has no counterpart in the series; delete it" >&2
        exit 1
    fi
    want=$(sed -n 's/^EVE-Refreshed-From: sha256:\([0-9a-f]\{64\}\)$/\1/p' "$r")
    if [ -z "$want" ]; then
        echo "ERROR: $r has no EVE-Refreshed-From: sha256:<hex> line" >&2
        exit 1
    fi
    have=$(sha256sum "$PDIR/$name" | cut -d' ' -f1)
    if [ "$have" != "$want" ]; then
        echo "ERROR: the series' $name is not the one $r was refreshed from" >&2
        echo "       (sha256 $have, expected $want); re-check or delete $r" >&2
        exit 1
    fi
    echo "  using refreshed copy: $name"
    cp "$r" "$PDIR/$name"
done

# A patch is for another architecture only if no file it touches lies
# outside $SKIP_ARCHES.
is_other_arch_only() {
    ! grep -E '^\+\+\+ b/' "$1" \
        | sed 's|^+++ b/||' \
        | grep -qvE "^arch/($SKIP_ARCHES)/"
}

if [ "$MODE" = "--revert" ]; then
    # reverse order, reverse direction; a failure here is a warning, since
    # the tree may have been only partly patched
    SERIES=$(printf '%s\n' "$SERIES" | sed '1!G;h;$!d')   # reverse, without tac
    PATCHARGS="-R -N"
    VERB="Reverting"
else
    PATCHARGS="-N"
    VERB="Applying"
    : > "$PRESENT"
fi

# Drive the loop from a file, not a pipe: a piped `while` runs in a subshell,
# where the counters would be lost and a failure could not abort the script.
printf '%s\n' "$SERIES" > "$WORKDIR/order"

applied=0
present=0
skipped=0
while IFS= read -r name; do
    f="$PDIR/$name"
    if [ ! -f "$f" ]; then
        echo "ERROR: '$name' is in series but not in the tarball" >&2
        exit 1
    fi
    if is_other_arch_only "$f"; then
        echo "  skip (other architectures only): $name"
        skipped=$((skipped + 1))
        continue
    fi
    if [ "$MODE" = "--revert" ]; then
        if [ -f "$PRESENT" ] && grep -qxF "$name" "$PRESENT"; then
            echo "  skip (in the tree before the series): $name"
            present=$((present + 1))
            continue
        fi
    elif patch -p1 --reverse --dry-run --silent --force --fuzz=0 < "$f" >/dev/null 2>&1; then
        echo "  skip (already in the tree): $name"
        printf '%s\n' "$name" >> "$PRESENT"
        present=$((present + 1))
        continue
    fi
    echo "  $VERB $name"
    if ! patch -p1 $PATCHARGS --no-backup-if-mismatch < "$f"; then
        if [ "$MODE" = "--revert" ]; then
            echo "WARNING: could not cleanly revert $name; check git status" >&2
        else
            echo "ERROR: failed to apply $name" >&2
            exit 1
        fi
    fi
    applied=$((applied + 1))
done < "$WORKDIR/order"

if [ "$MODE" = "--revert" ]; then
    rm -f "$PRESENT"
fi
echo "RT series: $applied patches $([ "$MODE" = --revert ] && echo reverted || echo applied), $present already in the tree, $skipped skipped as other-architecture."
