#!/bin/bash
# aur-rebuild.sh - Check for AUR updates and library rebuilds
# Replaces rebuild.py using aurutils + rebuild-detector
#
# Usage:
#   ./aur-rebuild.sh              # Check for updates and build them
#   ./aur-rebuild.sh --dry-run    # Show what needs updating without building
#   ./aur-rebuild.sh --force PKG  # Force rebuild a specific package
#
# After running, sync to S3 with: ./update_sync.sh
#
# Every rebuild of an unchanged PKGBUILD (library rebuilds and --force) gets a
# decimal pkgrel bump: 3.2p4-1 is rebuilt as 3.2p4-1.1, then 1.2, and so on.
# pacman upgrades by version alone, so a rebuild at the same pkgver-pkgrel is
# never installed by any host, and its same-named file fails the checksum on any
# host that cached the old one. The maintainer's next AUR release (pkgrel 2, or
# a new pkgver) still sorts above the bump.
set -euo pipefail

REPO_NAME="jantman"
AURDEST="${AURDEST:-$HOME/.cache/aurutils/sync}"

# Packages to ignore (equivalent to IGNORE_PACKAGES in rebuild.py)
IGNORE_PACKAGES=(
    lego-git
    brother-mfc-j5945dw
    python-ajsonrpc
    entangle
)

# Packages checkrebuild flags on every run although rebuilding them changes
# nothing, so they are skipped by the library-rebuild loop only. Unlike
# IGNORE_PACKAGES, they still get AUR upgrades.
#  - cura-bin, edrawmax-bin, zoom: repackaged upstream binaries.
#  - meshlab: its plugins need libmeshlab-common.so from /usr/lib/meshlab with
#    no RPATH (the meshlab binary loads it first), so ldd always says "not
#    found". That hides a real soname break (GLEW 2.2 -> 2.3 in 2026); check by
#    hand, then ./aur-rebuild.sh --force meshlab if this prints anything:
#      LD_LIBRARY_PATH=/usr/lib/meshlab ldd /usr/lib/meshlab/plugins/*.so | grep 'not found'
NO_LIB_REBUILD=(
    cura-bin
    edrawmax-bin
    meshlab
    zoom
)

# Build --ignore arguments for aur sync
IGNORE_ARGS=()
for pkg in "${IGNORE_PACKAGES[@]}"; do
    IGNORE_ARGS+=("--ignore=$pkg")
done

# in_list NEEDLE ITEM... -- true if NEEDLE is one of the ITEMs
in_list() {
    local needle=$1 item
    shift
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

# repo_version PKG -- the version of PKG in the local repo ([epoch:]pkgver-pkgrel), or empty
repo_version() {
    aur repo --database "$REPO_NAME" --list | awk -v p="$1" '$1 == p {print $2}'
}

# srcinfo_field DIR FIELD -- first value of FIELD in DIR/.SRCINFO, or empty
srcinfo_field() {
    awk -F' = ' -v f="$2" '$1 ~ "^[[:space:]]*" f "$" {print $2; exit}' "$1/.SRCINFO"
}

# bump_rebuild PKG -- rebuild PKG from its aurutils clone with a decimal pkgrel bump.
#
# Builds from a temporary copy, so the clone in $AURDEST stays identical to AUR
# (aur fetch merges fast-forward only, and a local edit there would block the
# next update). Fails unless the repo afterwards holds exactly the new version.
bump_rebuild() {
    local pkg=$1 dir="$AURDEST/$1" cur epoch pkgver pkgrel pb_ver new_rel expected tmp got

    # aur fetch clones/updates in the current directory, so run it from $AURDEST
    (cd "$AURDEST" && aur fetch "$pkg")
    if [[ ! -f "$dir/PKGBUILD" ]]; then
        echo "ERROR: no PKGBUILD for $pkg in $dir (split package? pass its pkgbase)" >&2
        return 1
    fi

    cur=$(repo_version "$pkg")
    tmp=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp'; trap - RETURN" RETURN
    cp -a "$dir/." "$tmp/"
    rm -rf "$tmp/.git"
    (cd "$tmp" && makepkg --printsrcinfo > .SRCINFO)

    epoch=$(srcinfo_field "$tmp" epoch)
    pkgver=$(srcinfo_field "$tmp" pkgver)
    pkgrel=$(srcinfo_field "$tmp" pkgrel)
    pb_ver="${epoch:+$epoch:}$pkgver-$pkgrel"

    if [[ -n "$cur" && $(vercmp "$cur" "$pb_ver") -ge 0 ]]; then
        if [[ "${cur%-*}" != "${epoch:+$epoch:}$pkgver" ]]; then
            echo "ERROR: $pkg: repo has $cur, newer than the AUR PKGBUILD's $pb_ver; not rebuilding" >&2
            return 1
        fi
        # Bump the repo's pkgrel: 1 -> 1.1, 1.1 -> 1.2
        local rel=${cur##*-}
        if [[ "$rel" == *.* ]]; then
            new_rel="${rel%.*}.$(( ${rel##*.} + 1 ))"
        else
            new_rel="$rel.1"
        fi
        sed -i "s/^pkgrel=.*/pkgrel=$new_rel/" "$tmp/PKGBUILD"
        (cd "$tmp" && makepkg --printsrcinfo > .SRCINFO)
        if [[ "$(srcinfo_field "$tmp" pkgrel)" != "$new_rel" ]]; then
            echo "ERROR: $pkg: could not set pkgrel=$new_rel in its PKGBUILD" >&2
            return 1
        fi
        expected="${epoch:+$epoch:}$pkgver-$new_rel"
    else
        # The PKGBUILD is already newer than the repo; build it as it is.
        expected="$pb_ver"
    fi

    echo "Rebuilding $pkg: ${cur:-<not in repo>} -> $expected"
    (cd "$tmp" && aur build --database "$REPO_NAME" --syncdeps --noconfirm)

    got=$(repo_version "$pkg")
    if [[ "$got" != "$expected" ]]; then
        echo "ERROR: $pkg: expected $expected in the repo after the build, found ${got:-nothing}" >&2
        return 1
    fi
}

if [[ "${1:-}" == "--dry-run" ]]; then
    echo "=== AUR packages with available updates ==="
    aur repo --database "$REPO_NAME" --upgrades "${IGNORE_ARGS[@]}" || true
    echo ""
    echo "=== Packages needing library rebuilds ==="
    checkrebuild | awk -v repo="$REPO_NAME" '$1 == repo' || true
    exit 0
fi

if [[ "${1:-}" == "--force" ]]; then
    shift
    if [[ $# -eq 0 ]]; then
        echo "Usage: $0 --force <package-name> [<package-name> ...]" >&2
        exit 1
    fi
    echo "=== Force rebuilding: $* ==="
    for pkg in "$@"; do
        bump_rebuild "$pkg"
    done
    echo ""
    echo "Done. Run ./update_sync.sh to sync to S3."
    exit 0
fi

# --- Step 1: Check and build AUR updates ---
echo "=== Checking for AUR updates ==="
aur sync --database "$REPO_NAME" --upgrades --no-view --no-confirm "${IGNORE_ARGS[@]}" "$@"

# --- Step 2: Check for library rebuilds ---
echo ""
echo "=== Checking for packages needing library rebuilds ==="
REBUILD_LIST=$(checkrebuild | awk -v repo="$REPO_NAME" '$1 == repo {print $2}' || true)

if [[ -n "$REBUILD_LIST" ]]; then
    echo "Packages needing rebuild:"
    echo "$REBUILD_LIST"
    echo ""
    for pkg in $REBUILD_LIST; do
        if in_list "$pkg" "${IGNORE_PACKAGES[@]}"; then
            echo "Skipping ignored package: $pkg"
            continue
        fi
        if in_list "$pkg" "${NO_LIB_REBUILD[@]}"; then
            echo "Skipping repackaged binary: $pkg"
            continue
        fi
        bump_rebuild "$pkg"
    done
else
    echo "No packages need library rebuilds."
fi

echo ""
echo "=== Done ==="
echo "Run ./update_sync.sh to sync to S3, then 'sudo pacman -Syu'."
echo "Afterwards this should list only: ${IGNORE_PACKAGES[*]} ${NO_LIB_REBUILD[*]}"
echo "  checkrebuild -i $REPO_NAME | awk '\$1 == \"$REPO_NAME\"'"
echo "Anything else listed is a rebuild that did not reach this host."
