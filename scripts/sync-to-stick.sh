#!/usr/bin/env bash
# Sync staging/ changes onto an already-mounted MINT_DATA partition in place.
# No ISO rebuild, no reflash, no reformat, no root.
#
# Layout:
#   staging/files/**            -> $MNT/files/**        (mirrored to user's home at install)
#   staging/shared/**           -> $MNT/shared/**      (copied to /srv/shared, read-only for restricted user)
#   staging/debs/*.deb          -> resolved deps + added to $MNT/debs repo + extra-packages.txt
#   staging/apps/<app>/**       -> $MNT/apps/<app>/**  (replaces old AppImage/tarball in that app dir;
#                                                        e.g. apps/comaps/ prebuilt payload)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
STAGING="${STAGING:-$PROJECT_DIR/staging}"
MOUNT=""
DRY_RUN=0
NO_DEBS=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--mount PATH] [--staging DIR] [--no-debs] [--dry-run]

Copies staged changes from staging/ onto the mounted MINT_DATA partition in place.
  --mount PATH    MINT_DATA mount point (default: /media/\$USER/MINT_DATA,
                  or auto-mounted with udisksctl if present)
  --staging DIR   staging directory (default: $STAGING)
  --no-debs       skip .deb dependency resolution / repo sync
  --dry-run       show what would be copied, change nothing
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --mount) MOUNT="${2:-}"; shift 2 ;;
        --mount=*) MOUNT="${1#*=}"; shift ;;
        --staging) STAGING="${2:-}"; shift 2 ;;
        --staging=*) STAGING="${1#*=}"; shift ;;
        --no-debs) NO_DEBS=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "sync-to-stick: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

log() { echo "sync-to-stick: $*"; }
die() { echo "sync-to-stick: ERROR: $*" >&2; exit 1; }

[ -d "$STAGING" ] || die "staging directory not found: $STAGING"

if [ -z "$MOUNT" ]; then
    if [ -d "/media/$USER/MINT_DATA" ]; then
        MOUNT="/media/$USER/MINT_DATA"
    elif command -v udisksctl >/dev/null 2>&1 && [ -e /dev/disk/by-label/MINT_DATA ]; then
        MOUNT="$(udisksctl mount -b /dev/disk/by-label/MINT_DATA 2>/dev/null | sed -n 's/.* at \(.*\)\.$/\1/p')"
    fi
fi
[ -n "$MOUNT" ] && [ -d "$MOUNT" ] || die "MINT_DATA not mounted (mount it, or pass --mount PATH)"
[ -d "$MOUNT/debs" ] && [ -d "$MOUNT/files" ] || die "$MOUNT does not look like MINT_DATA (missing debs/ or files/)"
log "MINT_DATA: $MOUNT"
log "staging:   $STAGING"

# -L dereferences symlinks in staging so symlinked folders/files from elsewhere on
# the share are copied as real files (FAT32 MINT_DATA cannot store symlinks).
RSYNC_OPTS=(-rtL --no-perms --no-owner --no-group --modify-window=2)
if [ "$DRY_RUN" = 1 ]; then
    RSYNC_OPTS+=(--dry-run --itemize-changes)
fi

# 1. Plain files -> home mirror.
mkdir -p "$STAGING/files"
if [ "$DRY_RUN" = 1 ] || [ -n "$(find "$STAGING/files" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    log "syncing files/ -> $MOUNT/files/"
    rsync "${RSYNC_OPTS[@]}" --exclude='.DS_Store' "$STAGING/files/" "$MOUNT/files/"
fi

# 2. Shared read-only folder -> /srv/shared on the target.
mkdir -p "$STAGING/shared"
if [ "$DRY_RUN" = 1 ] || [ -n "$(find "$STAGING/shared" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    log "syncing shared/ -> $MOUNT/shared/"
    rsync "${RSYNC_OPTS[@]}" --delete "$STAGING/shared/" "$MOUNT/shared/"
fi

# 3. App payload overrides.
mkdir -p "$STAGING/apps"
for appdir in "$STAGING/apps"/*/; do
    [ -d "$appdir" ] || continue
    app="$(basename "$appdir")"
    [ -n "$(find "$appdir" -mindepth 1 -type f -print -quit 2>/dev/null)" ] || continue
    dest="$MOUNT/apps/$app"
    log "syncing apps/$app/ -> $dest/"
    if [ "$DRY_RUN" = 0 ]; then
        mkdir -p "$dest"
        # Replace old archives of the same kind so provision.sh picks the new one.
        if find "$appdir" -maxdepth 1 -type f -iname '*.AppImage' | grep -q .; then
            rm -f "$dest"/*.AppImage
        fi
        if find "$appdir" -maxdepth 1 -type f \( -iname '*.txz' -o -iname '*.tar.gz' -o -iname '*.tar.xz' \) | grep -q .; then
            rm -f "$dest"/*.txz "$dest"/*.tar.gz "$dest"/*.tar.xz
        fi
    fi
    rsync "${RSYNC_OPTS[@]}" "$appdir" "$dest/"
done

# 4. Extra .deb drop-ins: resolve deps on this online workstation, then copy the
#    updated local repo + extra-packages.txt to the stick.
DEBS_SRC="$STAGING/debs"
mkdir -p "$DEBS_SRC"
shopt -s nullglob
deb_files=("$DEBS_SRC"/*.deb)
shopt -u nullglob
if [ "$NO_DEBS" = 1 ]; then
    [ "${#deb_files[@]}" -eq 0 ] || log "skipping .deb sync (--no-debs)"
elif [ "${#deb_files[@]}" -gt 0 ]; then
    log "resolving ${#deb_files[@]} staged .deb file(s) (online, updates payload/debs)"
    if [ "$DRY_RUN" = 1 ]; then
        for deb in "${deb_files[@]}"; do
            log "would run: refresh-payload.sh --deb $(basename "$deb") --skip-apps --skip-files"
        done
    else
        args=(--skip-apps --skip-files)
        for deb in "${deb_files[@]}"; do
            args+=(--deb "$deb")
        done
        "$PROJECT_DIR/scripts/refresh-payload.sh" "${args[@]}"
        log "copying updated repo index + extra packages -> $MOUNT/debs/"
        rsync "${RSYNC_OPTS[@]}" "$PROJECT_DIR/payload/debs/" "$MOUNT/debs/"
        if [ -f "$PROJECT_DIR/payload/extra-packages.txt" ]; then
            cp -f "$PROJECT_DIR/payload/extra-packages.txt" "$MOUNT/extra-packages.txt"
            log "extra packages: $(tr '\n' ' ' < "$MOUNT/extra-packages.txt")"
        fi
    fi
else
    log "no staged .debs; leaving stick repo untouched"
fi

if [ "$DRY_RUN" = 1 ]; then log "done (dry run)"; else log "done"; fi
