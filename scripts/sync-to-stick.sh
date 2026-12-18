#!/usr/bin/env bash
# Sync staging/ changes onto an already-mounted MINT_DATA partition in place.
# No ISO rebuild, no reflash, no reformat, no root.
#
# Before any destructive change the target is verified to be a vfat filesystem
# labelled MINT_DATA. For a real sync the changes that --delete will remove or
# overwrite are printed, then confirmation is requested interactively or via
# --yes when stdin is not a TTY.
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
YES=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [--mount PATH] [--staging DIR] [--no-debs] [--dry-run] [--yes]

Copies staged changes from staging/ onto the mounted MINT_DATA partition in place.
  --mount PATH    MINT_DATA mount point (default: /media/\$USER/MINT_DATA,
                  or auto-mounted with udisksctl if present)
  --staging DIR   staging directory (default: $STAGING)
  --no-debs       skip .deb dependency resolution / repo sync
  --dry-run       show what would be copied, change nothing
  --yes, -y       skip the interactive 'Proceed? [y/N]' confirmation (required
                  when stdin is not a TTY)
  -h, --help      show this help and exit
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --mount)
            if [ $# -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then
                echo "sync-to-stick: --mount requires a path" >&2
                usage >&2
                exit 2
            fi
            MOUNT="$2"; shift 2 ;;
        --mount=*)
            MOUNT="${1#*=}"
            if [ -z "$MOUNT" ]; then
                echo "sync-to-stick: --mount requires a path" >&2
                usage >&2
                exit 2
            fi
            shift ;;
        --staging)
            if [ $# -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then
                echo "sync-to-stick: --staging requires a directory" >&2
                usage >&2
                exit 2
            fi
            STAGING="$2"; shift 2 ;;
        --staging=*)
            STAGING="${1#*=}"
            if [ -z "$STAGING" ]; then
                echo "sync-to-stick: --staging requires a directory" >&2
                usage >&2
                exit 2
            fi
            shift ;;
        --no-debs) NO_DEBS=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --yes|-y) YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "sync-to-stick: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

log() { echo "sync-to-stick: $*"; }
die() { echo "sync-to-stick: ERROR: $*" >&2; exit 1; }

[ -d "$STAGING" ] || die "staging directory not found: $STAGING"

if [ -z "$MOUNT" ]; then
    USER_NAME="${USER:-$(id -un)}"
    if [ -d "/media/$USER_NAME/MINT_DATA" ]; then
        MOUNT="/media/$USER_NAME/MINT_DATA"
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
RSYNC_DRY_OPTS=("${RSYNC_OPTS[@]}" --dry-run --itemize-changes)
if [ "$DRY_RUN" = 1 ]; then
    RSYNC_OPTS=("${RSYNC_DRY_OPTS[@]}")
fi

if [ "$DRY_RUN" = 0 ]; then
    FS_TYPE="$(findmnt -n -o FSTYPE --target "$MOUNT" 2>/dev/null || true)"
    FS_LABEL="$(findmnt -n -o LABEL --target "$MOUNT" 2>/dev/null || true)"
    if [ "${FS_TYPE,,}" != "vfat" ]; then
        die "$MOUNT is not a vfat filesystem (found: ${FS_TYPE:-unknown}); refusing to sync"
    fi
    if [ "$FS_LABEL" != "MINT_DATA" ]; then
        die "$MOUNT is not labelled MINT_DATA (found: ${FS_LABEL:-none}); refusing to sync"
    fi

    SUMMARY_FOUND=0
    summarize_rsync() {
        local src="$1" dest="$2"; shift 2
        local out line
        out="$(rsync "${RSYNC_DRY_OPTS[@]}" --delete "$@" "$src" "$dest" 2>/dev/null || true)"
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            case "$line" in
                \*deleting*)
                    SUMMARY_FOUND=1
                    log "  will delete:    $(printf '%s' "$line" | sed 's/^\*deleting[[:space:]]*//')"
                    ;;
                '>f'*)
                    case "$line" in
                        *+++++++++*) ;;
                        *)
                            SUMMARY_FOUND=1
                            log "  will overwrite: ${line#* }"
                            ;;
                    esac
                    ;;
            esac
        done <<<"$out"
    }

    log "Planned changes on $MOUNT:"
    if [ -d "$STAGING/files" ] && [ -d "$MOUNT/files" ] \
        && [ -n "$(find "$STAGING/files" -mindepth 1 -print -quit 2>/dev/null || true)" ]; then
        summarize_rsync "$STAGING/files/" "$MOUNT/files/" --exclude='.DS_Store'
    fi
    if [ -d "$STAGING/shared" ] && [ -d "$MOUNT/shared" ] \
        && [ -n "$(find "$STAGING/shared" -mindepth 1 -print -quit 2>/dev/null || true)" ]; then
        summarize_rsync "$STAGING/shared/" "$MOUNT/shared/"
    fi
    for appdir in "$STAGING/apps"/*/; do
        [ -d "$appdir" ] || continue
        app="$(basename "$appdir")"
        [ -n "$(find "$appdir" -mindepth 1 -print -quit 2>/dev/null || true)" ] || continue
        dest="$MOUNT/apps/$app"
        [ -d "$dest" ] && summarize_rsync "$appdir" "$dest/"
    done
    if [ "$SUMMARY_FOUND" -eq 0 ]; then
        log "  (no files will be deleted or overwritten)"
    fi

    if [ "$YES" -ne 1 ]; then
        if [ -t 0 ]; then
            printf 'sync-to-stick: Proceed? [y/N] ' >&2
            reply=""
            read -r reply || reply=""
            case "$reply" in
                y|Y|yes|YES) ;;
                *) die "aborted" ;;
            esac
        else
            die "stdin is not a TTY; re-run with --yes to proceed"
        fi
    fi
fi

# 1. Plain files -> home mirror.
if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$STAGING/files"
fi
if [ -d "$STAGING/files" ] && { [ "$DRY_RUN" = 1 ] || [ -n "$(find "$STAGING/files" -mindepth 1 -print -quit 2>/dev/null || true)" ]; }; then
    log "syncing files/ -> $MOUNT/files/"
    rsync "${RSYNC_OPTS[@]}" --delete --exclude='.DS_Store' "$STAGING/files/" "$MOUNT/files/" \
        || die "rsync failed: $STAGING/files/ -> $MOUNT/files/ (check free space/permissions on $MOUNT and re-run)"
fi

# 2. Shared read-only folder -> /srv/shared on the target.
if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$STAGING/shared"
fi
if [ -d "$STAGING/shared" ] && { [ "$DRY_RUN" = 1 ] || [ -n "$(find "$STAGING/shared" -mindepth 1 -print -quit 2>/dev/null || true)" ]; }; then
    log "syncing shared/ -> $MOUNT/shared/"
    rsync "${RSYNC_OPTS[@]}" --delete "$STAGING/shared/" "$MOUNT/shared/" \
        || die "rsync failed: $STAGING/shared/ -> $MOUNT/shared/ (check free space/permissions on $MOUNT and re-run)"
fi

# 3. App payload overrides.
if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$STAGING/apps"
fi
for appdir in "$STAGING/apps"/*/; do
    [ -d "$appdir" ] || continue
    app="$(basename "$appdir")"
    [ -n "$(find "$appdir" -mindepth 1 -print -quit 2>/dev/null || true)" ] || continue
    dest="$MOUNT/apps/$app"
    log "syncing apps/$app/ -> $dest/"
    if [ "$DRY_RUN" = 0 ]; then
        mkdir -p "$dest"
        # Replace old archives of the same kind so provision.sh picks the new one.
        old_appimages="$(find "$appdir" -maxdepth 1 -type f -iname '*.AppImage' -print -quit 2>/dev/null || true)"
        if [ -n "$old_appimages" ]; then
            rm -f "$dest"/*.AppImage
        fi
        old_archives="$(find "$appdir" -maxdepth 1 -type f \( -iname '*.txz' -o -iname '*.tar.gz' -o -iname '*.tar.xz' \) -print -quit 2>/dev/null || true)"
        if [ -n "$old_archives" ]; then
            rm -f "$dest"/*.txz "$dest"/*.tar.gz "$dest"/*.tar.xz
        fi
    fi
    rsync "${RSYNC_OPTS[@]}" --delete "$appdir" "$dest/" \
        || die "rsync failed: $appdir -> $dest/ (check free space on $MOUNT and re-run)"
done

# 4. Extra .deb drop-ins: resolve deps on this online workstation, then copy the
#    updated local repo + extra-packages.txt to the stick.
DEBS_SRC="$STAGING/debs"
if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$DEBS_SRC"
fi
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
        "$PROJECT_DIR/scripts/refresh-payload.sh" "${args[@]}" \
            || die "refresh-payload.sh failed while resolving staged .deb dependencies; $MOUNT/debs was not updated"
        log "copying updated repo index + extra packages -> $MOUNT/debs/"
        rsync "${RSYNC_OPTS[@]}" "$PROJECT_DIR/payload/debs/" "$MOUNT/debs/" \
            || die "rsync failed: $PROJECT_DIR/payload/debs/ -> $MOUNT/debs/ (check free space on $MOUNT and re-run)"
        if [ -f "$PROJECT_DIR/payload/extra-packages.txt" ]; then
            cp -f "$PROJECT_DIR/payload/extra-packages.txt" "$MOUNT/extra-packages.txt" \
                || die "failed to copy $PROJECT_DIR/payload/extra-packages.txt to $MOUNT/extra-packages.txt"
            log "extra packages: $(tr '\n' ' ' < "$MOUNT/extra-packages.txt")"
        fi
    fi
else
    log "no staged .debs; leaving stick repo untouched"
fi

if [ "$DRY_RUN" = 1 ]; then log "done (dry run)"; else log "done"; fi
