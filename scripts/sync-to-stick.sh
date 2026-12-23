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
  EDUMINTATION_USB_LOCK_DIR=DIR
                  directory whose inode is flock(2)-locked read-only (fd 9, no
                  lock file created) to serialize writers with write-usb.sh
                  (default: /run/lock; if /run/lock is missing the lock falls
                  back to /tmp, which is shared with any other flock user of
                  /tmp)
  EDUMINTATION_USB_LOCK=DIR|PATH
                  legacy alias: an existing directory is used directly; a
                  legacy lock-file path locks its parent directory instead
                  (no lock file is created either way)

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
warn() { echo "sync-to-stick: WARNING: $*" >&2; }
die() { echo "sync-to-stick: ERROR: $*" >&2; exit 1; }

# Serialize writers across processes (write-usb.sh, sync-to-stick.sh, etc.).
# The lock is flock(2) on a stable directory inode (default /run/lock), opened
# read-only on fd 9: no lock file is created, truncated, written or chowned, so
# an unprivileged process cannot unlink a separate lock inode out from under
# root and there is no symlink/check-then-open race. Directory entries cannot
# be removed while the directory itself is flocked, and both root and non-root
# writers open the same inode. The fd stays open for the lifetime of the
# process; validation and all writes happen while it is held. Fails fast if
# held.
acquire_usb_lock() {
    local dir="" legacy="" parent=""
    command -v flock >/dev/null 2>&1 \
        || die "flock is required for safe cross-process locking (install: sudo apt-get install util-linux)"
    if [ -n "${EDUMINTATION_USB_LOCK_DIR:-}" ]; then
        dir="$EDUMINTATION_USB_LOCK_DIR"
        [ -d "$dir" ] || die "EDUMINTATION_USB_LOCK_DIR is not an existing directory: $dir"
    elif [ -n "${EDUMINTATION_USB_LOCK:-}" ]; then
        legacy="$EDUMINTATION_USB_LOCK"
        if [ -d "$legacy" ]; then
            dir="$legacy"
        else
            parent="$(dirname -- "$legacy")"
            [ -d "$parent" ] || die "EDUMINTATION_USB_LOCK=$legacy is not a directory and its parent $parent is not a directory; set EDUMINTATION_USB_LOCK_DIR to an existing directory"
            dir="$parent"
            log "WARNING: EDUMINTATION_USB_LOCK=$legacy is a legacy lock-file path; locking its parent directory $dir instead (set EDUMINTATION_USB_LOCK_DIR to choose a directory)"
        fi
    else
        dir="/run/lock"
        if [ ! -d "$dir" ]; then
            log "WARNING: lock directory /run/lock is missing; falling back to /tmp (shared with other flock users on this host)"
            dir="/tmp"
        fi
    fi
    { exec 9<"$dir"; } 2>/dev/null \
        || die "cannot open lock directory $dir read-only for USB writer locking"
    if ! flock -n 9; then
        die "another Edumintation writer holds the USB lock on directory $dir; wait for it to finish and retry"
    fi
    USB_LOCK_DIR="$dir"
    log "acquired USB writer lock on directory: $dir"
}

# Validate symlinks reachable from staged inputs and warn before copying them
# onto FAT32 MINT_DATA. Symlinks to regular files/directories are allowed and
# will be dereferenced (FAT32 cannot store links, so copies contain regular
# files/directories). Broken links, symlink loops, and links to special files
# (devices/FIFOs/sockets) are refused with the link and target named. A warning
# summary lists the count and first 20 path -> target samples.
declare -A SYMLINK_WARNED_PATHS=()
warn_symlink_derefs() {
    local label="$1"; shift
    local path link target parent_real target_real type rerr special sample
    local scan_tmp scan_err rc
    local -a samples=()
    local count=0 shown=0
    for path in "$@"; do
        [[ -e "$path" || -L "$path" ]] || continue
        if [[ -n "${SYMLINK_WARNED_PATHS[$path]:-}" ]]; then continue; fi
        SYMLINK_WARNED_PATHS["$path"]=1
        scan_tmp="$(mktemp "${TMPDIR:-/tmp}/edumintation-symlink-scan.XXXXXX")" \
            || die "$label: could not create temporary file to scan symlinks under $path"
        rc=0
        scan_err="$(find -L "$path" -xtype l -print0 2>&1 > "$scan_tmp")" || rc=$?
        if (( rc != 0 )); then
            rm -f -- "$scan_tmp"
            if [[ "$scan_err" == *"loop detected"* || "$scan_err" == *"symbolic links"* ]]; then
                die "$label: refusing symlink loop under $path: ${scan_err:-loop detected}"
            fi
            die "$label: cannot scan symlinks under $path: ${scan_err:-find failed}"
        fi
        while IFS= read -r -d '' link; do
            target="$(readlink -- "$link" 2>/dev/null || echo '?')"
            if [[ ! -e "$link" ]]; then
                rerr="$(realpath -e -- "$link" 2>&1 >/dev/null || true)"
                rm -f -- "$scan_tmp"
                if [[ "$rerr" == *"Too many levels"* || "$rerr" == *"symbolic links"* ]]; then
                    die "$label: refusing symlink loop: $link -> $target (target cannot be resolved)"
                fi
                die "$label: refusing broken symlink: $link -> $target (target does not exist; replace it with the real file or remove the link)"
            fi
            if [[ -d "$link" ]]; then
                if ! parent_real="$(realpath -e -- "$(dirname -- "$link")" 2>/dev/null)" \
                    || ! target_real="$(realpath -e -- "$link" 2>/dev/null)"; then
                    rm -f -- "$scan_tmp"
                    die "$label: refusing unresolvable directory symlink: $link -> $target"
                fi
                if [[ "$parent_real" == "$target_real" || "$parent_real" == "$target_real"/* ]]; then
                    rm -f -- "$scan_tmp"
                    die "$label: refusing directory symlink loop: $link -> $target (resolves to $target_real, an ancestor of $parent_real)"
                fi
            elif [[ ! -f "$link" ]]; then
                type="$(stat -Lc %F -- "$link" 2>/dev/null || echo 'special file')"
                rm -f -- "$scan_tmp"
                die "$label: refusing symlink to non-regular/non-directory special file ($type): $link -> $target"
            fi
            count=$((count + 1))
            if (( shown < 20 )); then
                samples+=("  $link -> $target")
                shown=$((shown + 1))
            fi
        done < "$scan_tmp"
        rm -f -- "$scan_tmp"
        special="$(find -L "$path" \( -type b -o -type c -o -type p -o -type s \) -print -quit 2>/dev/null || true)"
        if [[ -n "$special" ]]; then
            die "$label: refusing special file (device/FIFO/socket) in source: $special"
        fi
        if (( count > 0 )); then
            warn "$label: $count symlink(s) will be dereferenced when copying to FAT32 (targets become regular files/directories):"
            for sample in "${samples[@]}"; do
                printf '%s\n' "$sample" >&2
            done
            if (( count > shown )); then
                warn "  ... $((count - shown)) more symlink(s) not listed"
            fi
            count=0
            shown=0
            samples=()
        fi
    done
}

command -v rsync >/dev/null 2>&1 || die "rsync is required (install: sudo apt-get install rsync)"
command -v findmnt >/dev/null 2>&1 || die "findmnt is required (install: sudo apt-get install util-linux)"

[ -d "$STAGING" ] || die "staging directory not found: $STAGING (create it with: mkdir -p staging/files staging/shared staging/debs staging/apps, or pass --staging DIR / set STAGING=DIR)"

warn_symlink_derefs "staging/files" "$STAGING/files"
warn_symlink_derefs "staging/shared" "$STAGING/shared"
warn_symlink_derefs "staging/apps" "$STAGING/apps"
warn_symlink_derefs "staging/debs" "$STAGING/debs"

if [ "$DRY_RUN" -eq 0 ]; then
    acquire_usb_lock
fi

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

# Dereference symlinks in staged inputs so symlinked folders/files from
# elsewhere on the share are copied as real files (FAT32 MINT_DATA cannot store
# symlinks); warn_symlink_derefs above already validated and warned about them.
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
        old_appimages="$(find -L "$appdir" -maxdepth 1 -type f -iname '*.AppImage' -print -quit 2>/dev/null || true)"
        if [ -n "$old_appimages" ]; then
            rm -f "$dest"/*.AppImage
        fi
        old_archives="$(find -L "$appdir" -maxdepth 1 -type f \( -iname '*.txz' -o -iname '*.tar.gz' -o -iname '*.tar.xz' \) -print -quit 2>/dev/null || true)"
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
        warn_symlink_derefs "payload/debs" "$PROJECT_DIR/payload/debs"
        rsync "${RSYNC_OPTS[@]}" "$PROJECT_DIR/payload/debs/" "$MOUNT/debs/" \
            || die "rsync failed: $PROJECT_DIR/payload/debs/ -> $MOUNT/debs/ (check free space on $MOUNT and re-run)"
        if [ -f "$PROJECT_DIR/payload/extra-packages.txt" ] || [ -L "$PROJECT_DIR/payload/extra-packages.txt" ]; then
            warn_symlink_derefs "payload/extra-packages.txt" "$PROJECT_DIR/payload/extra-packages.txt"
            [ -f "$PROJECT_DIR/payload/extra-packages.txt" ] \
                || die "payload/extra-packages.txt is not a regular file (or is a broken symlink): $PROJECT_DIR/payload/extra-packages.txt"
            cp -fL "$PROJECT_DIR/payload/extra-packages.txt" "$MOUNT/extra-packages.txt" \
                || die "failed to copy $PROJECT_DIR/payload/extra-packages.txt to $MOUNT/extra-packages.txt"
            log "extra packages: $(tr '\n' ' ' < "$MOUNT/extra-packages.txt")"
        fi
    fi
else
    log "no staged .debs; leaving stick repo untouched"
fi

if [ "$DRY_RUN" = 1 ]; then log "done (dry run)"; else log "done"; fi
