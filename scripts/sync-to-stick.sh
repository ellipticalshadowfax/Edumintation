#!/usr/bin/env bash
# Sync staging/ changes onto an already-mounted MINT_DATA partition in place.
# No ISO rebuild, no reflash, no reformat, no root.
#
# Before any destructive change the target is verified to be a vfat filesystem
# labelled MINT_DATA (also under --dry-run). For a real sync the changes that
# --delete will remove or overwrite are printed, then confirmation is requested
# interactively or via --yes when stdin is not a TTY. --dry-run prints the same
# planned-change summary and the refresh-payload.sh commands it would run, and
# changes nothing (no prompt, no writes).
#
# Layout:
#   staging/files/**            -> $MNT/files/**        (mirrored to user's home at install)
#   staging/shared/**           -> $MNT/shared/**       (copied to /srv/shared, read-only for restricted user)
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
  --mount PATH    MINT_DATA mount point (default: /media/\$SUDO_USER/MINT_DATA or
                  /media/\$USER/MINT_DATA, or auto-mounted with udisksctl if present)
  --staging DIR   staging directory (default: $STAGING)
  --no-debs       skip .deb dependency resolution / repo sync
  --dry-run       show planned changes and commands, validate the target, change
                  nothing (no prompt, no writes)
  --yes, -y       skip the interactive 'Proceed? [y/N]' confirmation (required
                  when stdin is not a TTY for a real sync)
  -h, --help      show this help and exit

Environment:
  STAGING=DIR     staging directory (default: <repo>/staging; override with --staging)

Notes:
  Sync is in-place: no formatting, no ISO writes. It uses rsync --delete for
  files/, shared/ and apps/<app>/: files removed from staging are deleted from
  the stick. Caveat: an empty staging/<dir> is skipped, so clearing every file
  out of a staging directory does not propagate deletions to the stick.
  Staged .deb files are merged into the stick repo and never deleted.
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

command -v rsync >/dev/null 2>&1 || die "rsync is required (install: sudo apt-get install rsync)"
command -v findmnt >/dev/null 2>&1 || die "findmnt is required (install: sudo apt-get install util-linux)"

[ -d "$STAGING" ] || die "staging directory not found: $STAGING (create it with: mkdir -p staging/files staging/shared staging/debs staging/apps, or pass --staging DIR / set STAGING=DIR)"

if [ -z "$MOUNT" ]; then
    AUTO_MOUNT=""
    for candidate_user in "${SUDO_USER:-}" "${USER:-}" "$(id -un 2>/dev/null || true)"; do
        [ -n "$candidate_user" ] || continue
        candidate="/media/$candidate_user/MINT_DATA"
        if [ -d "$candidate" ]; then
            AUTO_MOUNT="$candidate"
            break
        fi
    done
    if [ -n "$AUTO_MOUNT" ]; then
        MOUNT="$AUTO_MOUNT"
    elif command -v udisksctl >/dev/null 2>&1 && [ -e /dev/disk/by-label/MINT_DATA ]; then
        MOUNT="$(udisksctl mount -b /dev/disk/by-label/MINT_DATA 2>/dev/null | sed -n 's/.* at \(.*\)\.$/\1/p')"
        if [ -z "$MOUNT" ] && command -v udisksctl >/dev/null 2>&1; then
            die "could not auto-mount MINT_DATA with udisksctl (install: sudo apt-get install udisks2; mount it manually and pass --mount PATH)"
        fi
    fi
fi
HINT_USER="${SUDO_USER:-${USER:-$(id -un 2>/dev/null || echo user)}}"
[ -n "$MOUNT" ] && [ -d "$MOUNT" ] || die "MINT_DATA not mounted for ${HINT_USER} (looked under /media/${HINT_USER}/MINT_DATA; mount it or pass --mount PATH)"
[ -d "$MOUNT/debs" ] && [ -d "$MOUNT/files" ] || die "$MOUNT does not look like MINT_DATA (missing debs/ or files/)"
log "MINT_DATA: $MOUNT"
log "staging:   $STAGING"

# Always validate target filesystem and label, including under --dry-run.
FS_TYPE="$(findmnt -n -o FSTYPE --target "$MOUNT" 2>/dev/null || true)"
FS_LABEL="$(findmnt -n -o LABEL --target "$MOUNT" 2>/dev/null || true)"
if [ "${FS_TYPE,,}" != "vfat" ]; then
    die "$MOUNT is not a vfat filesystem (found: ${FS_TYPE:-unknown}); refusing to sync"
fi
if [ "$FS_LABEL" != "MINT_DATA" ]; then
    die "$MOUNT is not labelled MINT_DATA (found: ${FS_LABEL:-none}); refusing to sync"
fi

# -L dereferences symlinks in staging so symlinked folders/files from elsewhere on
# the share are copied as real files (FAT32 MINT_DATA cannot store symlinks).
RSYNC_OPTS=(-rtL --no-perms --no-owner --no-group --modify-window=2)
RSYNC_DRY_OPTS=("${RSYNC_OPTS[@]}" --dry-run --itemize-changes)
if [ "$DRY_RUN" = 1 ]; then
    RSYNC_OPTS=("${RSYNC_DRY_OPTS[@]}")
fi

DEBS_SRC="$STAGING/debs"
shopt -s nullglob
deb_files=("$DEBS_SRC"/*.deb)
shopt -u nullglob

SUMMARY_FOUND=0
SUMMARY_DETAIL_LIMIT=20
summarize_rsync() {
    local label="$1" src="$2" dest="$3"; shift 3
    local out line added=0 changed=0 deleted=0
    local -a details=()
    out="$(rsync "${RSYNC_DRY_OPTS[@]}" --delete "$@" "$src" "$dest" 2>/dev/null || true)"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            \*deleting*)
                deleted=$((deleted + 1))
                if ((${#details[@]} < SUMMARY_DETAIL_LIMIT)); then
                    details+=("delete:  $(printf '%s' "$line" | sed 's/^\*deleting[[:space:]]*//')")
                fi
                ;;
            '>f+++++++++'*)
                added=$((added + 1))
                if ((${#details[@]} < SUMMARY_DETAIL_LIMIT)); then
                    details+=("add:     ${line#* }")
                fi
                ;;
            '>f'*)
                changed=$((changed + 1))
                if ((${#details[@]} < SUMMARY_DETAIL_LIMIT)); then
                    details+=("replace: ${line#* }")
                fi
                ;;
        esac
    done <<< "$out"
    if [ "$added" -eq 0 ] && [ "$changed" -eq 0 ] && [ "$deleted" -eq 0 ]; then
        log "  $label: no changes"
    else
        SUMMARY_FOUND=1
        log "  $label: $added new, $changed changed/replaced, $deleted deleted"
        local d
        for d in "${details[@]}"; do
            log "    $d"
        done
        local total=$((added + changed + deleted))
        if [ "$total" -gt "${#details[@]}" ]; then
            log "    ... $((total - ${#details[@]})) more change(s) not listed"
        fi
    fi
}

log "Planned changes on $MOUNT:"
if [ "$DRY_RUN" = 1 ]; then
    log "  (dry run: nothing will be written or deleted, no prompt)"
fi
if [ -d "$STAGING/files" ] \
    && [ -n "$(find "$STAGING/files" -mindepth 1 -print -quit 2>/dev/null || true)" ]; then
    if [ -d "$MOUNT/files" ]; then
        summarize_rsync "files/" "$STAGING/files/" "$MOUNT/files/" --exclude='.DS_Store'
    else
        log "  files/: will create $MOUNT/files and copy staged files"
        SUMMARY_FOUND=1
    fi
fi
if [ -d "$STAGING/shared" ] \
    && [ -n "$(find "$STAGING/shared" -mindepth 1 -print -quit 2>/dev/null || true)" ]; then
    if [ -d "$MOUNT/shared" ]; then
        summarize_rsync "shared/" "$STAGING/shared/" "$MOUNT/shared/"
    else
        log "  shared/: will create $MOUNT/shared and copy staged files"
        SUMMARY_FOUND=1
    fi
fi
for appdir in "$STAGING/apps"/*/; do
    [ -d "$appdir" ] || continue
    app="$(basename "$appdir")"
    [ -n "$(find "$appdir" -mindepth 1 -print -quit 2>/dev/null || true)" ] || continue
    dest="$MOUNT/apps/$app"
    if [ -d "$MOUNT/apps" ]; then
        summarize_rsync "apps/$app/" "$appdir" "$dest/"
    else
        log "  apps/$app/: will create $MOUNT/apps/$app and copy staged files"
        SUMMARY_FOUND=1
    fi
done
if [ "$NO_DEBS" = 1 ]; then
    [ "${#deb_files[@]}" -eq 0 ] || log "  debs/: ${#deb_files[@]} staged .deb(s) skipped (--no-debs)"
elif [ "${#deb_files[@]}" -gt 0 ]; then
    log "  debs/: ${#deb_files[@]} staged .deb(s) will be dependency-resolved and merged into $MOUNT/debs/"
    SUMMARY_FOUND=1
else
    log "  debs/: no staged .deb changes"
fi
if [ "$SUMMARY_FOUND" -eq 0 ]; then
    log "  (no staged changes detected)"
fi

if [ "$DRY_RUN" = 0 ]; then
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
if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$DEBS_SRC"
fi
if [ "$NO_DEBS" = 1 ]; then
    [ "${#deb_files[@]}" -eq 0 ] || log "skipping .deb sync (--no-debs)"
elif [ "${#deb_files[@]}" -gt 0 ]; then
    log "resolving ${#deb_files[@]} staged .deb file(s) (online, updates payload/debs)"
    if [ "$DRY_RUN" = 1 ]; then
        cmd="$(printf '%q' "$PROJECT_DIR/scripts/refresh-payload.sh") $(printf '%q' --skip-apps) $(printf '%q' --skip-files)"
        for deb in "${deb_files[@]}"; do
            cmd+=" $(printf '%q' --deb) $(printf '%q' "$deb")"
        done
        log "would run: $cmd"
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
