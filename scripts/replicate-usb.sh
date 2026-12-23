#!/usr/bin/env bash
#
# Replicate this machine's deployed Edumintation setup onto a blank USB stick.
#
# Reads the deployed artifact retained at /var/lib/edumintation (ISO, base
# payload, baseline); finds installed packages that are not part of that base
# deployment; captures them as .deb files (from APT's cache, --deb-dir/--deb,
# or dpkg-repack); copies /srv/shared and optional --files; builds a temporary
# MINT_DATA payload tree with a freshly indexed debs/Packages.gz; and invokes
# scripts/write-usb.sh to write the bootable stick. Everything is offline.
#
# Usage:
#   sudo scripts/replicate-usb.sh --device /dev/sdX [options]
#
# Options:
#   --iso PATH             Installer ISO (default: first *.iso in
#                          /var/lib/edumintation/iso, else
#                          /var/lib/edumintation/iso/linuxmint-22.3-autoinstall.iso)
#   --payload DIR          Base payload (default: /var/lib/edumintation/payload)
#   --device /dev/sdX      Whole USB disk to overwrite (REQUIRED, DESTRUCTIVE)
#   --deb-dir DIR          Extra directory containing .deb files (repeatable)
#   --deb FILE             Extra .deb file (repeatable)
#   --files DIR            Folder whose contents go into MINT_DATA/files/
#                          (repeatable; symlinks dereferenced with a warning)
#   --no-shared            Keep base payload shared/ instead of cloning /srv/shared
#   --no-tui               Use plain prompts instead of whiptail/dialog
#   --packages-file FILE   Read selected package names from FILE (one per line)
#   --all-packages         Select all available delta packages (repacks missing debs)
#   --yes, -y              Skip confirmation prompts only (package selection still
#                          requires --packages-file, --all-packages, or interactive
#                          chooser on a TTY)
#   --dry-run              Preview only: verify retained artifact/baseline, report
#                          base drift, delta packages (availability and sizes),
#                          computed space, and shared/files plan; do not assemble a
#                          payload or write a USB stick (--device optional; --yes not
#                          required)
#   --keep-work            Keep the temporary work/payload tree after success
#   -h, --help             Show this help and exit
#
# Environment:
#   TMPDIR                 Parent directory for the temporary work/payload tree
#                          (default: /tmp). Needs several GB free for base payload,
#                          shared/, files/, and selected debs; a preflight check
#                          reports df details before copying.
#
# Examples:
#   sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdb
#   sudo scripts/replicate-usb.sh --device /dev/sdb --packages-file extras.txt --yes
#   sudo scripts/replicate-usb.sh --device /dev/sdb --all-packages --yes --keep-work
#
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

RETAINED_DIR="/var/lib/edumintation"

ISO=""
ISO_CUSTOM=0
PAYLOAD_DIR=""
PAYLOAD_CUSTOM=0
DEVICE=""
DEB_DIRS=()
DEB_FILES=()
FILES_DIRS=()
NO_SHARED=0
NO_TUI=0
PACKAGES_FILE=""
ALL_PACKAGES=0
YES=0
KEEP_WORK=0

WORK_DIR=""
TREE=""
WRITE_OK=0
DRY_RUN=0
ARTIFACT_CHECK_RESULT=""
DRIFT_CHANGED_COUNT=0
DRIFT_MISSING_COUNT=0
TREE_BYTES=0
ISO_BYTES=0
DEV_BYTES=0
DEV_MAJMIN=""
DEV_MODEL=""
DEV_SERIAL=""
DEV_WWN=""
DEV_BYID=""
BASE_PAYLOAD_BYTES=0
SHARED_BYTES=0
FILES_BYTES=0
SIZE_MARGIN=$(( 128 * 1024 * 1024 ))

IS_TTY=0
PICKER=""
DIALOG_H=22
DIALOG_W=78
DIALOG_LISTH=12

# Baseline / installed state / discovery / control metadata.
declare -A BASE_VER=()
declare -A BASE_PROV=()
declare -A INSTALLED=()
declare -a DELTA_PKGS=()
declare -A DELTA_MEMBER=()
declare -A DEB_FILE=()
declare -A DEB_VER=()
declare -A DEB_SIZE=()
declare -A DEB_ARCH=()
declare -A DEB_SECTION=()
declare -A DEB_DESC=()
declare -A DEB_DEPENDS=()
declare -A DEB_PREDEPENDS=()
declare -A DEB_PROVIDES=()
declare -A DEB_BREAKS=()
declare -A DEB_CONFLICTS=()
declare -A DEB_REPLACES=()
declare -A VERSION_DIFF=()
declare -A REPACKABLE=()
declare -A REPACK_FAILED=()
declare -A REPACKED_PKG=()
declare -A CAND_PROV=()
declare -A AVAILABLE=()
declare -A AVAIL_REASON=()
declare -A NO_DEB=()
declare -A TUI_ON=()

declare -a DESIRED=()
declare -a FINAL_SELECTED=()
declare -a CLOSURE_LIST=()
CLOSURE_FAIL=""
CLOSURE_FATAL=0

# Resolver globals (one resolver run at a time).
declare -A RS_VISITED=()
declare -a RS_ORDER=()
RS_FAIL=""
RS_FAIL_PKG=""

# ---------------------------------------------------------------------------
# Logging and usage.
# ---------------------------------------------------------------------------
log()  { printf 'replicate-usb: %s\n' "$*"; }
warn() { printf 'replicate-usb: WARNING: %s\n' "$*" >&2; }
die()  { printf 'replicate-usb: ERROR: %s\n' "$*" >&2; exit 1; }

# Print details and return 0 when the target disk (or any partition/holder of
# it) has layered block devices or active holders: LVM, dm-crypt, MD RAID,
# multipath, etc.  Returns 2 if lsblk failed.
device_holder_conflicts() {
    local device="$1" tree="" name type n h hb sl slave array_dir array
    local -a queue=()
    local -A seen=()
    local idx=0 conflicts=""
    if ! tree="$(lsblk -nrpo NAME,TYPE "$device" 2>/dev/null)"; then
        return 2
    fi
    while read -r name type; do
        [ -n "${name:-}" ] || continue
        if [ -n "${type:-}" ] && [ "$type" != "disk" ] && [ "$type" != "part" ]; then
            conflicts+="$name ($type)"$'\n'
        fi
        n="${name##*/}"
        if [ -z "${seen[$n]:-}" ]; then
            seen["$n"]=1
            queue+=("$n")
        fi
    done <<< "$tree"
    while [ "$idx" -lt "${#queue[@]}" ]; do
        n="${queue[$idx]}"
        idx=$((idx + 1))
        for h in /sys/class/block/"$n"/holders/*; do
            [ -e "$h" ] || continue
            hb="${h##*/}"
            conflicts+="/dev/$n is held by /dev/$hb"$'\n'
            if [ -z "${seen[$hb]:-}" ]; then
                seen["$hb"]=1
                queue+=("$hb")
            fi
        done
    done
    for sl in /sys/class/block/*/slaves/*; do
        [ -e "$sl" ] || continue
        slave="${sl##*/}"
        [ -n "${seen[$slave]:-}" ] || continue
        array_dir="${sl%/slaves/*}"
        array="${array_dir##*/}"
        conflicts+="/dev/$array uses /dev/$slave as a member/slave"$'\n'
    done
    printf '%s' "$conflicts"
    [ -n "$conflicts" ]
}

# List stable /dev/disk/by-id link names pointing at $device (if any).
device_by_id_names() {
    local device="$1" l target name
    for l in /dev/disk/by-id/*; do
        [ -L "$l" ] || continue
        target="$(realpath -e -- "$l" 2>/dev/null || true)"
        [ "$target" = "$device" ] || continue
        name="${l##*/}"
        printf '%s\n' "$name"
    done | LC_ALL=C sort | tr '\n' ' '
}

capture_device_identity() {
    DEV_MAJMIN="$(lsblk -dno MAJ:MIN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    [ -n "$DEV_MAJMIN" ] || die "cannot determine major:minor identity for $DEVICE"
    DEV_MODEL="$(lsblk -dno MODEL "$DEVICE" 2>/dev/null | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    DEV_SERIAL="$(lsblk -dno SERIAL "$DEVICE" 2>/dev/null | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    DEV_WWN="$(lsblk -dno WWN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    DEV_BYID="$(device_by_id_names "$DEVICE")"
}

# Re-resolve and re-verify the exact device identity captured by check_device,
# plus mounted/holder/swap/read-only state, before invoking write-usb.sh.
verify_device_identity() {
    local phase="$1" resolved ro majmin model serial wwn byid size
    local mounts holder_conflicts holder_rc swaps
    [ -n "${DEVICE:-}" ] || die "$phase: device path is empty"
    [ -e "$DEVICE" ] || die "$phase: $DEVICE is missing (device unplugged or node changed)"
    resolved="$(realpath -e -- "$DEVICE")" || die "$phase: could not resolve $DEVICE"
    [ "$resolved" = "$DEVICE" ] \
        || die "$phase: device path identity changed: $DEVICE now resolves to $resolved"
    [ -b "$DEVICE" ] || die "$phase: $DEVICE is no longer a block device"
    if [ -e "/sys/class/block/$(basename "$DEVICE")/partition" ]; then
        die "$phase: $DEVICE is now a partition, not a whole disk"
    fi
    ro="$(blockdev --getro "$DEVICE")" || die "$phase: blockdev --getro failed for $DEVICE"
    [ "$ro" = "0" ] || die "$phase: $DEVICE is now read-only"
    majmin="$(lsblk -dno MAJ:MIN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    [ "$majmin" = "$DEV_MAJMIN" ] \
        || die "$phase: $DEVICE major:minor changed (was '${DEV_MAJMIN}', now '${majmin:-unknown}')"
    model="$(lsblk -dno MODEL "$DEVICE" 2>/dev/null | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    [ "$model" = "$DEV_MODEL" ] \
        || die "$phase: $DEVICE model changed (was '${DEV_MODEL}', now '${model}')"
    serial="$(lsblk -dno SERIAL "$DEVICE" 2>/dev/null | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    [ "$serial" = "$DEV_SERIAL" ] \
        || die "$phase: $DEVICE serial changed (was '${DEV_SERIAL}', now '${serial}')"
    wwn="$(lsblk -dno WWN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    [ "$wwn" = "$DEV_WWN" ] \
        || die "$phase: $DEVICE WWN changed (was '${DEV_WWN}', now '${wwn}')"
    byid="$(device_by_id_names "$DEVICE")"
    [ "$byid" = "$DEV_BYID" ] \
        || die "$phase: $DEVICE /dev/disk/by-id identity changed (was '${DEV_BYID}', now '${byid}')"
    size="$(blockdev --getsize64 "$DEVICE")" || die "$phase: blockdev --getsize64 failed for $DEVICE"
    [ "$size" = "$DEV_BYTES" ] \
        || die "$phase: $DEVICE size changed (was $DEV_BYTES bytes, now $size bytes)"
    mounts="$(lsblk -nrpo NAME,MOUNTPOINTS "$DEVICE" 2>/dev/null | awk 'NF>1 && $2!="" {print $1" -> "$2}')" \
        || die "$phase: lsblk failed inspecting mounts on $DEVICE"
    if [[ -n "$mounts" ]]; then
        printf '%s\n' "$mounts" >&2
        die "$phase: refusing to continue: $DEVICE now has mounted filesystems"
    fi
    holder_rc=0
    holder_conflicts="$(device_holder_conflicts "$DEVICE")" || holder_rc=$?
    if [[ "$holder_rc" -eq 2 ]]; then
        die "$phase: lsblk failed enumerating block devices on $DEVICE"
    fi
    if [[ -n "$holder_conflicts" ]]; then
        printf '%s\n' "$holder_conflicts" >&2
        die "$phase: refusing to continue: $DEVICE now has layered block devices or active holders"
    fi
    swaps="$(swapon --show=NAME --noheadings 2>/dev/null)" \
        || die "$phase: swapon --show failed; cannot verify $DEVICE is not in use as swap"
    if grep -q "^${DEVICE}" <<< "$swaps"; then
        die "$phase: refusing to continue: $DEVICE is now in use as swap"
    fi
    log "device identity re-verified ($phase): $DEVICE maj:min=$DEV_MAJMIN model=${DEV_MODEL:-?} serial=${DEV_SERIAL:-?} size=$DEV_BYTES"
}

# Validate symlinks reachable from user-supplied payload inputs and warn before
# copying them into the payload tree (targets become regular files/directories;
# FAT32 cannot store links). Broken links, symlink loops, and links to special
# files (devices/FIFOs/sockets) are refused with the link and target named. A
# warning summary lists the count and first 20 path -> target samples.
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
            warn "$label: $count symlink(s) will be dereferenced when copying into the payload tree (targets become regular files/directories):"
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

die_usage() { printf 'replicate-usb: ERROR: %s\n' "$*" >&2; usage >&2; exit 2; }

usage() {
    awk '
        NR == 1 { next }
        /^#/ {
            line = $0
            sub(/^# ?/, "", line)
            if (!started && line == "") next
            started = 1
            print line
            next
        }
        { exit }
    ' "${BASH_SOURCE[0]}"
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

human_size() {
    local b="${1:-0}"
    awk -v b="$b" 'BEGIN {
        if (b >= 1073741824) printf "%.2f GB", b / 1073741824;
        else if (b >= 1048576) printf "%.1f MB", b / 1048576;
        else if (b >= 1024) printf "%.1f KB", b / 1024;
        else printf "%d B", b;
    }'
}

# ---------------------------------------------------------------------------
# Version helpers (always via dpkg --compare-versions).
# ---------------------------------------------------------------------------
version_compare() {
    local op="$1" a="$2" b="$3"
    case "$op" in
        "<<"|lt)  dpkg --compare-versions "$a" lt "$b" ;;
        "<="|le)  dpkg --compare-versions "$a" le "$b" ;;
        "="|eq)   dpkg --compare-versions "$a" eq "$b" ;;
        ">="|ge)  dpkg --compare-versions "$a" ge "$b" ;;
        ">>"|gt)  dpkg --compare-versions "$a" gt "$b" ;;
        "<")      dpkg --compare-versions "$a" lt "$b" ;;
        ">")      dpkg --compare-versions "$a" gt "$b" ;;
        *)        return 1 ;;
    esac
}

version_gt() {
    dpkg --compare-versions "$1" gt "$2"
}

version_satisfies() {
    local ver="$1" op="$2" req="$3"
    [[ -z "$op" ]] && return 0
    [[ -n "$ver" ]] || return 1
    version_compare "$op" "$ver" "$req"
}

# Parse one dependency atom ("foo:any (>= 1.2) <!nocheck>") into globals.
parse_dep_atom() {
    local atom
    atom="$(trim_ws "$1")"
    ATOM_NAME=""; ATOM_OP=""; ATOM_VER=""
    [[ -n "$atom" ]] || return 1
    if [[ "$atom" =~ ^([^[:space:]\(]+)([[:space:]]*\(([^\)]*)\))? ]]; then
        local name="${BASH_REMATCH[1]}"
        local constraint="${BASH_REMATCH[3]:-}"
        name="${name%%:*}"
        local op="" ver=""
        if [[ -n "${constraint//[[:space:]]/}" ]]; then
            if [[ "$constraint" =~ ^([<>=]+)[[:space:]]*(.*)$ ]]; then
                op="${BASH_REMATCH[1]}"
                ver="${BASH_REMATCH[2]}"
            fi
        fi
        ATOM_NAME="$name"
        ATOM_OP="$op"
        ATOM_VER="$(trim_ws "$ver")"
        return 0
    fi
    return 1
}

# Append "provider|provided-version" entries for a Provides string to a map.
add_provides_entries() {
    local mapvar="$1" pkg="$2" str="$3"
    local -n map="$mapvar"
    [[ -n "${str//[[:space:]]/}" ]] || return 0
    local -a entries=()
    local entry
    IFS=',' read -ra entries <<< "$str"
    for entry in "${entries[@]}"; do
        entry="$(trim_ws "$entry")"
        [[ -n "$entry" ]] || continue
        parse_dep_atom "$entry" || continue
        local name="$ATOM_NAME" pver=""
        if [[ "$ATOM_OP" == "=" ]]; then pver="$ATOM_VER"; fi
        [[ -n "$name" ]] || continue
        local val="$pkg|$pver"
        local existing="${map[$name]:-}"
        if [[ -z "$existing" ]]; then
            map["$name"]="$val"
        else
            local hit=0 old
            for old in $existing; do
                if [[ "$old" == "$val" ]]; then hit=1; break; fi
            done
            [[ "$hit" -eq 1 ]] || map["$name"]="$existing $val"
        fi
    done
    return 0
}

# ---------------------------------------------------------------------------
# Root and tool checks.
# ---------------------------------------------------------------------------
require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        die "must run as root to read /var/lib/edumintation and write a USB disk; re-run with: sudo $0 ... (or pkexec $0 ...)"
    fi
}

require_tools() {
    local t
    for t in xorriso dpkg-deb dpkg-query dpkg-scanpackages gzip sha256sum \
             blockdev lsblk findmnt swapon dpkg realpath stat du find sort \
             awk grep sed tr head basename dirname mktemp cp mkdir rm \
             cmp readlink; do
        command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
    done
    command -v rsync >/dev/null 2>&1 || command -v cp >/dev/null 2>&1 \
        || die "rsync or cp is required"
    [[ -f "$SCRIPT_DIR/write-usb.sh" ]] \
        || die "write-usb.sh not found beside this script: $SCRIPT_DIR/write-usb.sh"
    if ! command -v dpkg-repack >/dev/null 2>&1; then
        die "dpkg-repack not found. It is part of the base Linux Mint image (package dpkg-repack / libdpkg-perl). Reinstall it from the Linux Mint installation media or an offline package; this replicator deliberately does not download or install packages."
    fi
}

# ---------------------------------------------------------------------------
# Argument parsing.
# ---------------------------------------------------------------------------
parse_args() {
    while (($#)); do
        case "$1" in
            --iso)
                [[ $# -ge 2 && -n "$2" && "${2#-}" == "$2" ]] \
                    || die_usage "--iso requires a path (got: ${2:-<missing>})"
                ISO="$2"; ISO_CUSTOM=1; shift 2 ;;
            --iso=*)
                ISO="${1#*=}"; [[ -n "$ISO" ]] || die_usage "--iso requires a path"
                ISO_CUSTOM=1; shift ;;
            --payload)
                [[ $# -ge 2 && -n "$2" && "${2#-}" == "$2" ]] \
                    || die_usage "--payload requires a directory (got: ${2:-<missing>})"
                PAYLOAD_DIR="$2"; PAYLOAD_CUSTOM=1; shift 2 ;;
            --payload=*)
                PAYLOAD_DIR="${1#*=}"; [[ -n "$PAYLOAD_DIR" ]] || die_usage "--payload requires a directory"
                PAYLOAD_CUSTOM=1; shift ;;
            --device)
                [[ $# -ge 2 && -n "$2" && "${2#-}" == "$2" ]] \
                    || die_usage "--device requires a path (got: ${2:-<missing>})"
                DEVICE="$2"; shift 2 ;;
            --device=*)
                DEVICE="${1#*=}"; [[ -n "$DEVICE" ]] || die_usage "--device requires a path"
                shift ;;
            --deb-dir)
                [[ $# -ge 2 && -n "$2" && "${2#-}" == "$2" ]] \
                    || die_usage "--deb-dir requires a directory (got: ${2:-<missing>})"
                DEB_DIRS+=("$2"); shift 2 ;;
            --deb-dir=*)
                local v="${1#*=}"; [[ -n "$v" ]] || die_usage "--deb-dir requires a directory"
                DEB_DIRS+=("$v"); shift ;;
            --deb)
                [[ $# -ge 2 && -n "$2" && "${2#-}" == "$2" ]] \
                    || die_usage "--deb requires a file (got: ${2:-<missing>})"
                DEB_FILES+=("$2"); shift 2 ;;
            --deb=*)
                local d="${1#*=}"; [[ -n "$d" ]] || die_usage "--deb requires a file"
                DEB_FILES+=("$d"); shift ;;
            --files)
                [[ $# -ge 2 && -n "$2" && "${2#-}" == "$2" ]] \
                    || die_usage "--files requires a directory (got: ${2:-<missing>})"
                FILES_DIRS+=("$2"); shift 2 ;;
            --files=*)
                local fd="${1#*=}"; [[ -n "$fd" ]] || die_usage "--files requires a directory"
                FILES_DIRS+=("$fd"); shift ;;
            --no-shared)
                NO_SHARED=1; shift ;;
            --no-tui)
                NO_TUI=1; shift ;;
            --packages-file)
                [[ $# -ge 2 && -n "$2" && "${2#-}" == "$2" ]] \
                    || die_usage "--packages-file requires a file (got: ${2:-<missing>})"
                PACKAGES_FILE="$2"; shift 2 ;;
            --packages-file=*)
                PACKAGES_FILE="${1#*=}"
                [[ -n "$PACKAGES_FILE" ]] || die_usage "--packages-file requires a file"
                shift ;;
            --all-packages)
                ALL_PACKAGES=1; shift ;;
            --dry-run)
                DRY_RUN=1; shift ;;
            --yes|-y)
                YES=1; shift ;;
            --keep-work)
                KEEP_WORK=1; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                die_usage "unknown argument: $1 (try --help)" ;;
        esac
    done
    if [[ "$ALL_PACKAGES" -eq 1 && -n "$PACKAGES_FILE" ]]; then
        die_usage "--all-packages and --packages-file are mutually exclusive"
    fi
}

default_iso() {
    local found=""
    if [[ -d "$RETAINED_DIR/iso" ]]; then
        found="$(find "$RETAINED_DIR/iso" -maxdepth 1 -type f -name '*.iso' -print 2>/dev/null | LC_ALL=C sort | head -n 1 || true)"
    fi
    if [[ -n "$found" ]]; then
        printf '%s\n' "$found"
    else
        printf '%s\n' "$RETAINED_DIR/iso/linuxmint-22.3-autoinstall.iso"
    fi
}

check_retained_paths() {
    local have_retained=0 repo_root
    repo_root="$(cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd || printf '%s' "$SCRIPT_DIR/..")"
    [[ -d "$RETAINED_DIR" ]] && have_retained=1
    if [[ "$have_retained" -eq 0 && "$ISO_CUSTOM" -eq 0 && "$PAYLOAD_CUSTOM" -eq 0 ]]; then
        die "retained deployment not found: $RETAINED_DIR (running from the repo on a machine without a retained installed deployment?). Suggestions: run on an installed Edumintation machine where /var/lib/edumintation exists, or pass explicit paths: --iso $repo_root/out/linuxmint-22.3-autoinstall.iso --payload $repo_root/payload (repo build output), or --iso /path/to.iso --payload /path/to/payload"
    fi
    if [[ "$have_retained" -eq 0 ]]; then
        warn "retained deployment not found: $RETAINED_DIR; using supplied --iso/--payload (baseline will be derived from the ISO manifest and payload Packages.gz)"
    fi
    if [[ ! -f "$ISO" ]]; then
        if [[ -f "$RETAINED_DIR/iso/linuxmint-22.3-autoinstall.iso" ]]; then
            die "ISO not found: $ISO; found default retained ISO at $RETAINED_DIR/iso/linuxmint-22.3-autoinstall.iso (pass --iso PATH)"
        fi
        die "ISO not found: $ISO; suggestions: pass --iso PATH (repo build output: $repo_root/out/linuxmint-22.3-autoinstall.iso), build it with scripts/build-iso.sh, or check $RETAINED_DIR/iso"
    fi
    if [[ ! -d "$PAYLOAD_DIR" ]]; then
        die "payload directory not found: $PAYLOAD_DIR; suggestions: pass --payload DIR (repo payload: $repo_root/payload), run scripts/refresh-payload.sh, or check $RETAINED_DIR/payload"
    fi
    if [[ "$have_retained" -eq 1 && "$PAYLOAD_CUSTOM" -eq 0 ]]; then
        if [[ -f "$RETAINED_DIR/baseline-packages.tsv" ]]; then
            log "retained baseline: $RETAINED_DIR/baseline-packages.tsv"
        else
            warn "retained baseline missing: $RETAINED_DIR/baseline-packages.tsv; will derive baseline from ISO manifest and payload Packages.gz"
        fi
    elif [[ "$have_retained" -eq 0 ]]; then
        warn "baseline-packages.tsv unavailable without $RETAINED_DIR; baseline will be derived from ISO manifest and payload Packages.gz"
    fi
}

# Fail early if TMPDIR/tmp cannot hold the temporary payload tree.
check_work_free_space() {
    local need_bytes="$1" label="${2:-work tree}"
    local parent
    parent="$(dirname -- "$WORK_DIR")"
    local df_out avail_kb need_kb
    df_out="$(df -Pk -- "$parent" 2>/dev/null)" || die "df failed checking free space for $parent"
    avail_kb="$(awk 'NR==2 { print $4 }' <<< "$df_out")"
    [[ "$avail_kb" =~ ^[0-9]+$ ]] || die "could not parse free space from df for $parent"
    need_kb=$(( (need_bytes + 1023) / 1024 ))
    if (( avail_kb < need_kb )); then
        local df_human
        df_human="$(df -h -- "$parent" 2>/dev/null || true)"
        die "insufficient free space in $parent (TMPDIR=${TMPDIR:-/tmp}) for $label: need $(human_size "$need_bytes"), available $(( avail_kb * 1024 )) bytes; set TMPDIR to a larger filesystem or free space. df -h $parent: $df_human"
    fi
    log "work space preflight OK in $parent (TMPDIR=${TMPDIR:-/tmp}): need $(human_size "$need_bytes"), available $(( avail_kb * 1024 )) bytes"
}

# ---------------------------------------------------------------------------
# Target device safety checks (mirrors write-usb.sh).
# ---------------------------------------------------------------------------
check_device() {
    [[ -n "$DEVICE" ]] || die_usage "--device /dev/sdX is required (try --help)"
    case "$DEVICE" in
        /dev/*) ;;
        *) die "--device must be an absolute /dev/... block device path" ;;
    esac
    [[ -e "$DEVICE" ]] || die "$DEVICE does not exist"
    DEVICE="$(realpath -e -- "$DEVICE")" || die "could not resolve $DEVICE"
    [[ -b "$DEVICE" ]] || die "$DEVICE is not a block device"
    if [[ -e "/sys/class/block/$(basename "$DEVICE")/partition" ]]; then
        die "$DEVICE is a partition; pass the whole disk (e.g. /dev/sdb, not /dev/sdb1)"
    fi
    local ro
    ro="$(blockdev --getro "$DEVICE")" || die "blockdev --getro failed for $DEVICE"
    [[ "$ro" == "0" ]] || die "$DEVICE is read-only"

    local disk_name removable=0 transport="" udev_bus=""
    disk_name="$(basename "$DEVICE")"
    if [[ -r "/sys/block/$disk_name/removable" ]]; then
        removable="$(cat "/sys/block/$disk_name/removable" 2>/dev/null || echo 0)"
    fi
    transport="$(lsblk -dno TRAN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    if [[ "$transport" != "usb" ]] && command -v udevadm >/dev/null 2>&1; then
        udev_bus="$(udevadm info --query=property --name="$DEVICE" 2>/dev/null | sed -n 's/^ID_BUS=//p' | head -n 1 || true)"
        if [[ -n "$udev_bus" ]]; then transport="$udev_bus"; fi
    fi
    if [[ "$removable" != "1" && "$transport" != "usb" ]]; then
        die "refusing to overwrite $DEVICE: not a removable/USB device (removable=$removable, transport=${transport:-unknown})"
    fi

    local root_src root_disk=""
    root_src="$(findmnt -n -o SOURCE / 2>/dev/null)" \
        || die "findmnt failed resolving the root filesystem source; cannot verify $DEVICE is not the host root disk"
    if [[ -n "$root_src" && -b "$root_src" ]]; then
        root_disk="$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n 1 || true)"
        [[ -n "$root_disk" ]] || root_disk="$(basename "$root_src")"
    fi
    if [[ -n "$root_disk" && "/dev/$root_disk" == "$DEVICE" ]]; then
        die "refusing to overwrite $DEVICE: it hosts the running root filesystem"
    fi

    local mounts swaps holder_conflicts="" holder_rc=0
    mounts="$(lsblk -nrpo NAME,MOUNTPOINTS "$DEVICE" 2>/dev/null | awk 'NF>1 && $2!="" {print $1" -> "$2}')" \
        || die "lsblk failed inspecting mounts on $DEVICE"
    if [[ -n "$mounts" ]]; then
        printf '%s\n' "$mounts" >&2
        die "refusing to overwrite $DEVICE: it has mounted filesystems"
    fi
    holder_conflicts="$(device_holder_conflicts "$DEVICE")" || holder_rc=$?
    if [[ "$holder_rc" -eq 2 ]]; then
        die "lsblk failed enumerating block devices on $DEVICE"
    fi
    if [[ -n "$holder_conflicts" ]]; then
        printf '%s\n' "$holder_conflicts" >&2
        die "refusing to overwrite $DEVICE: it has layered block devices or active holders (LVM/dm-crypt/RAID/multipath)"
    fi
    swaps="$(swapon --show=NAME --noheadings 2>/dev/null)" \
        || die "swapon --show failed; cannot verify $DEVICE is not in use as swap"
    if grep -q "^${DEVICE}" <<< "$swaps"; then
        die "refusing to overwrite $DEVICE: it is in use as swap"
    fi
    DEV_BYTES="$(blockdev --getsize64 "$DEVICE")" \
        || die "blockdev --getsize64 failed for $DEVICE"
    [[ "$DEV_BYTES" =~ ^[0-9]+$ ]] || die "could not determine size of $DEVICE"
    capture_device_identity
}

# ---------------------------------------------------------------------------
# Retained artifact verification and payload inventory.
# ---------------------------------------------------------------------------
verify_payload_inventory() {
    local inv="$PAYLOAD_DIR/inventory.txt"
    local actual="$WORK_DIR/payload-inventory.actual"
    local expected="$WORK_DIR/payload-inventory.expected"
    # Same rule as provision.sh: sorted relative file list of payload/,
    # excluding inventory.txt itself; follow symlinks like the dereferenced copy.
    ( cd "$PAYLOAD_DIR" && find -L . -type f ! -path './inventory.txt' -printf '%P\n' | LC_ALL=C sort ) > "$actual" \
        || die "failed to enumerate payload files under $PAYLOAD_DIR"
    sed -e 's|^\./||' -e '/^$/d' "$inv" | LC_ALL=C sort > "$expected" \
        || die "failed to read $inv"
    if ! cmp -s "$expected" "$actual"; then
        if command -v diff >/dev/null 2>&1; then
            diff -u "$expected" "$actual" | head -n 40 >&2 || true
        fi
        die "payload inventory mismatch: $PAYLOAD_DIR does not match $inv (expected vs actual file list shown above)"
    fi
    log "payload inventory verified ($(wc -l < "$actual" | tr -d '[:space:]') files)"
}

verify_retained_artifact() {
    if [[ "$ISO_CUSTOM" -eq 0 && "$PAYLOAD_CUSTOM" -eq 0 ]]; then
        local fp="$RETAINED_DIR/fingerprint.sha256"
        if [[ -f "$fp" ]]; then
            log "verifying retained artifact against $fp"
            ( cd "$RETAINED_DIR" && sha256sum -c --quiet fingerprint.sha256 ) \
                || die "retained artifact verification failed ($fp mismatch); refusing to continue"
            log "retained artifact fingerprint verified"
            ARTIFACT_CHECK_RESULT="fingerprint verified against $fp"
            if [[ -f "$PAYLOAD_DIR/inventory.txt" ]]; then
                verify_payload_inventory
            else
                die "payload inventory missing: $PAYLOAD_DIR/inventory.txt (retained artifact incomplete)"
            fi
        else
            warn "no fingerprint.sha256 in $RETAINED_DIR; skipping retained artifact fingerprint check"
            ARTIFACT_CHECK_RESULT="no fingerprint.sha256 in $RETAINED_DIR (skipped)"
            if [[ -f "$PAYLOAD_DIR/inventory.txt" ]]; then
                verify_payload_inventory
            else
                warn "payload inventory missing: $PAYLOAD_DIR/inventory.txt; skipping inventory check"
            fi
        fi
    else
        if [[ ! -f "$RETAINED_DIR/fingerprint.sha256" ]]; then
            warn "custom --iso/--payload supplied and no $RETAINED_DIR/fingerprint.sha256; skipping artifact verification"
            ARTIFACT_CHECK_RESULT="skipped (custom --iso/--payload; no fingerprint.sha256)"
        else
            warn "custom --iso/--payload supplied; skipping verification against $RETAINED_DIR/fingerprint.sha256"
            ARTIFACT_CHECK_RESULT="skipped (custom --iso/--payload supplied)"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Package index parsing (Packages.gz) with awk.
# ---------------------------------------------------------------------------
parse_packages_gz() {
    local pkggz="$1" out="$2"
    : > "$out" || return 1
    gzip -dc -- "$pkggz" 2>/dev/null | awk -v OFS='\t' '
        function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
        function reset() { pkg=""; ver=""; dep=""; predep=""; prov=""; brk=""; conf=""; rep=""; last="" }
        function emit() {
            if (pkg != "") print pkg, ver, dep, predep, prov, brk, conf, rep
            reset()
        }
        BEGIN { reset() }
        /^$/ { emit(); next }
        /^Package:/    { pkg=trim(substr($0, 9));  last="pkg"; next }
        /^Version:/    { ver=trim(substr($0, 9));  last="ver"; next }
        /^Depends:/    { dep=trim(substr($0, 9));  last="dep"; next }
        /^Pre-Depends:/{ predep=trim(substr($0, 13)); last="predep"; next }
        /^Provides:/   { prov=trim(substr($0, 10)); last="prov"; next }
        /^Breaks:/     { brk=trim(substr($0, 8));  last="brk"; next }
        /^Conflicts:/  { conf=trim(substr($0, 11)); last="conf"; next }
        /^Replaces:/   { rep=trim(substr($0, 10)); last="rep"; next }
        /^[[:space:]]/ {
            line=trim($0)
            if (last == "dep") dep=dep " " line
            else if (last == "predep") predep=predep " " line
            else if (last == "prov") prov=prov " " line
            else if (last == "brk") brk=brk " " line
            else if (last == "conf") conf=conf " " line
            else if (last == "rep") rep=rep " " line
            next
        }
        /^[A-Za-z0-9-]+:/ { last="other"; next }
        END { emit() }
    ' > "$out"
}

# Parse a .deb control file into US-separated fields:
# pkg US ver US arch US section US shortdesc US depends US predepends US
# provides US breaks US conflicts US replaces
read_deb_control() {
    local deb="$1"
    dpkg-deb -f "$deb" 2>/dev/null | awk '
        function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
        BEGIN { pkg=""; ver=""; arch=""; section=""; desc=""; dep=""; predep=""; prov=""; brk=""; conf=""; rep=""; last="" }
        {
            if ($0 ~ /^[[:space:]]/) {
                line=trim($0)
                if (last == "dep") dep=dep " " line
                else if (last == "predep") predep=predep " " line
                else if (last == "prov") prov=prov " " line
                else if (last == "brk") brk=brk " " line
                else if (last == "conf") conf=conf " " line
                else if (last == "rep") rep=rep " " line
                next
            }
            i=index($0, ":")
            if (i == 0) next
            key=trim(substr($0, 1, i - 1))
            val=trim(substr($0, i + 1))
            if (key == "Package") { pkg=val; last="pkg" }
            else if (key == "Version") { ver=val; last="ver" }
            else if (key == "Architecture") { arch=val; last="arch" }
            else if (key == "Section") { section=val; last="section" }
            else if (key == "Description") { desc=val; last="other" }
            else if (key == "Depends") { dep=val; last="dep" }
            else if (key == "Pre-Depends") { predep=val; last="predep" }
            else if (key == "Provides") { prov=val; last="prov" }
            else if (key == "Breaks") { brk=val; last="brk" }
            else if (key == "Conflicts") { conf=val; last="conf" }
            else if (key == "Replaces") { rep=val; last="rep" }
            else last="other"
        }
        END {
            printf "%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n", \
                pkg, ver, arch, section, desc, dep, predep, prov, brk, conf, rep
        }
    '
}

# ---------------------------------------------------------------------------
# Baseline derivation.
# ---------------------------------------------------------------------------
extract_iso_file() {
    local src="$1" dst="$2"
    rm -f -- "$dst"
    xorriso -osirrox on -indev "$ISO" -extract "$src" "$dst" \
        >/dev/null 2>"$WORK_DIR/xorriso.err" || return 1
    return 0
}

load_exact_baseline() {
    local tsv="$1"
    BASE_VER=()
    local line name ver rest
    while IFS=$'\t' read -r name ver rest || [[ -n "${name:-}" ]]; do
        [[ -n "${name:-}" ]] || continue
        local trimmed
        trimmed="$(trim_ws "$name")"
        [[ -n "$trimmed" ]] || continue
        [[ "$trimmed" == \#* ]] && continue
        name="${trimmed%%:*}"
        ver="$(trim_ws "${ver:-}")"
        [[ -n "$name" && -n "$ver" ]] || continue
        BASE_VER["$name"]="$ver"
    done < "$tsv"
}

derive_baseline_fallback() {
    local manifest="$WORK_DIR/filesystem.manifest"
    local remove="$WORK_DIR/filesystem.manifest-remove"
    local manifest_tsv="$WORK_DIR/manifest.tsv"
    local remove_names="$WORK_DIR/manifest-remove.txt"
    local filtered="$WORK_DIR/baseline-manifest.tsv"

    if ! extract_iso_file /casper/filesystem.manifest "$manifest"; then
        [[ -s "$WORK_DIR/xorriso.err" ]] && cat "$WORK_DIR/xorriso.err" >&2
        die "failed to extract /casper/filesystem.manifest from $ISO with xorriso"
    fi
    if ! extract_iso_file /casper/filesystem.manifest-remove "$remove"; then
        warn "could not extract /casper/filesystem.manifest-remove from $ISO; treating it as empty"
        : > "$remove"
    fi
    chmod u+w -- "$manifest" "$remove" 2>/dev/null || true

    awk '/^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
         { name=$1; ver=$2; sub(/:.*/, "", name); if (name != "" && ver != "") print name "\t" ver }' \
        "$manifest" > "$manifest_tsv" || die "failed to parse $manifest"
    awk '/^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
         { name=$1; sub(/:.*/, "", name); if (name != "") print name }' \
        "$remove" > "$remove_names" || die "failed to parse $remove"

    awk -F'\t' -v OFS='\t' '
        FILENAME == ARGV[1] { rm[$1]=1; next }
        !($1 in rm) { print $1, $2 }
    ' "$remove_names" "$manifest_tsv" > "$filtered" || die "failed to filter manifest by manifest-remove"

    BASE_VER=()
    local name ver
    while IFS=$'\t' read -r name ver || [[ -n "${name:-}" ]]; do
        [[ -n "$name" && -n "$ver" ]] || continue
        BASE_VER["$name"]="$ver"
    done < "$filtered"

    local manifest_count=${#BASE_VER[@]}

    # Payload Packages.gz: union names, newer version overrides manifest.
    local payload_index="$WORK_DIR/payload-index.tsv"
    if [[ -f "$PAYLOAD_DIR/debs/Packages.gz" ]]; then
        parse_packages_gz "$PAYLOAD_DIR/debs/Packages.gz" "$payload_index" \
            || die "failed to parse $PAYLOAD_DIR/debs/Packages.gz"
        local pkg pver deps predeps provs brk conf rep
        while IFS=$'\t' read -r pkg pver deps predeps provs brk conf rep || [[ -n "${pkg:-}" ]]; do
            [[ -n "${pkg:-}" && -n "${pver:-}" ]] || continue
            pkg="${pkg%%:*}"
            if [[ -n "${BASE_VER[$pkg]:-}" ]]; then
                if version_gt "$pver" "${BASE_VER[$pkg]}"; then
                    BASE_VER["$pkg"]="$pver"
                fi
            else
                BASE_VER["$pkg"]="$pver"
            fi
        done < "$payload_index"
    else
        warn "payload has no debs/Packages.gz at $PAYLOAD_DIR/debs/Packages.gz; baseline uses ISO manifest only"
        : > "$payload_index"
    fi

    # base-updates.tsv (if present) is the authoritative deployed override.
    if [[ -f "$PAYLOAD_DIR/base-updates.tsv" ]]; then
        local upname upver rest
        while IFS=$'\t' read -r upname upver rest || [[ -n "${upname:-}" ]]; do
            [[ -n "${upname:-}" ]] || continue
            local t
            t="$(trim_ws "$upname")"
            [[ -n "$t" ]] || continue
            [[ "$t" == \#* ]] && continue
            upname="${t%%:*}"
            upver="$(trim_ws "${upver:-}")"
            [[ -n "$upname" && -n "$upver" ]] || continue
            BASE_VER["$upname"]="$upver"
        done < "$PAYLOAD_DIR/base-updates.tsv"
        log "applied base-updates.tsv version overrides from $PAYLOAD_DIR/base-updates.tsv"
    fi

    log "baseline derived from ISO manifest ($manifest_count entries after manifest-remove) + payload Packages.gz (${#BASE_VER[@]} total packages)"
}

build_baseline_provides() {
    BASE_PROV=()
    local idx="$WORK_DIR/payload-index.tsv"
    local pkg ver deps predeps provs brk conf rep
    if [[ -f "$idx" ]]; then
        while IFS=$'\t' read -r pkg ver deps predeps provs brk conf rep || [[ -n "${pkg:-}" ]]; do
            [[ -n "${pkg:-}" ]] || continue
            [[ -n "${BASE_VER[$pkg]:-}" ]] || continue
            [[ -n "${provs//[[:space:]]/}" ]] || continue
            add_provides_entries BASE_PROV "$pkg" "$provs"
        done < "$idx"
    fi
    # Best-effort provides map from the running system's installed baseline
    # packages (dpkg status has Provides for the full base, not just payload debs).
    local provfile="$WORK_DIR/installed-provides.tsv"
    if dpkg-query -W -f='${Package}\t${Provides}\n' > "$provfile" 2>/dev/null; then
        local provs2
        while IFS=$'\t' read -r pkg provs2 || [[ -n "${pkg:-}" ]]; do
            [[ -n "${pkg:-}" ]] || continue
            pkg="${pkg%%:*}"
            [[ -n "${BASE_VER[$pkg]:-}" ]] || continue
            [[ -n "${provs2//[[:space:]]/}" ]] || continue
            add_provides_entries BASE_PROV "$pkg" "$provs2"
        done < "$provfile"
    else
        warn "could not query installed Provides; baseline virtual packages are best effort"
    fi
}

derive_baseline() {
    local tsv=""
    if [[ "$PAYLOAD_CUSTOM" -eq 0 && -f "$RETAINED_DIR/baseline-packages.tsv" ]]; then
        tsv="$RETAINED_DIR/baseline-packages.tsv"
    fi
    if [[ -n "$tsv" ]]; then
        log "using exact deployed baseline: $tsv"
        load_exact_baseline "$tsv"
        # Still parse payload Packages.gz when available for Provides data.
        if [[ -f "$PAYLOAD_DIR/debs/Packages.gz" ]]; then
            parse_packages_gz "$PAYLOAD_DIR/debs/Packages.gz" "$WORK_DIR/payload-index.tsv" \
                || warn "failed to parse $PAYLOAD_DIR/debs/Packages.gz (continuing without payload provides)"
        fi
        if ((${#BASE_VER[@]} == 0)); then
            die "baseline file $tsv contains no name<TAB>version entries"
        fi
        log "baseline loaded from $tsv (${#BASE_VER[@]} packages)"
    else
        derive_baseline_fallback
        if ((${#BASE_VER[@]} == 0)); then
            die "baseline derivation produced no packages; refusing to continue (check $ISO)"
        fi
    fi
    build_baseline_provides
    log "baseline universe: ${#BASE_VER[@]} packages, ${#BASE_PROV[@]} virtual provides"
}

# ---------------------------------------------------------------------------
# Installed state and drift report.
# ---------------------------------------------------------------------------
load_installed() {
    local file="$WORK_DIR/installed.tsv"
    dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\t${Version}\n' > "$file" 2>/dev/null \
        || die "dpkg-query failed reading installed package state"
    INSTALLED=()
    local status pkg ver
    while IFS=$'\t' read -r status pkg ver || [[ -n "${status:-}" ]]; do
        [[ "$status" == ii* ]] || continue
        pkg="${pkg%%:*}"
        [[ -n "$pkg" ]] || continue
        INSTALLED["$pkg"]="$ver"
    done < "$file"
    log "installed packages (ii): ${#INSTALLED[@]}"
}

print_capped() {
    local title="$1"; shift
    local -a items=()
    if (($#)); then items=("$@"); fi
    local count=${#items[@]}
    (( count == 0 )) && return 0
    local cap=40 i
    log "  $title ($count):"
    for (( i=0; i<count && i<cap; i++ )); do
        log "    ${items[$i]}"
    done
    if (( count > cap )); then
        log "    ... ($(( count - cap )) more not shown)"
    fi
}

report_drift() {
    local -a changed=() missing=()
    local name
    for name in "${!BASE_VER[@]}"; do
        if [[ -z "${INSTALLED[$name]:-}" ]]; then
            missing+=("$name")
        elif [[ "${INSTALLED[$name]}" != "${BASE_VER[$name]}" ]]; then
            changed+=("$name (installed ${INSTALLED[$name]}, baseline ${BASE_VER[$name]})")
        fi
    done
    if ((${#changed[@]})); then
        mapfile -t changed < <(printf '%s\n' "${changed[@]}" | LC_ALL=C sort)
    fi
    if ((${#missing[@]})); then
        mapfile -t missing < <(printf '%s\n' "${missing[@]}" | LC_ALL=C sort)
    fi
    DRIFT_CHANGED_COUNT=${#changed[@]}
    DRIFT_MISSING_COUNT=${#missing[@]}
    log "baseline drift on this machine: ${#changed[@]} version difference(s), ${#missing[@]} missing/removed"
    print_capped "baseline packages at a different version (reported, not cloned)" ${changed[@]+"${changed[@]}"}
    print_capped "baseline packages not installed on this machine (reported, not cloned)" ${missing[@]+"${missing[@]}"}
}

collect_delta_candidates() {
    DELTA_MEMBER=()
    local -a tmp=()
    local name
    for name in "${!INSTALLED[@]}"; do
        if [[ -z "${BASE_VER[$name]:-}" ]]; then
            tmp+=("$name")
        fi
    done
    DELTA_PKGS=()
    if ((${#tmp[@]})); then
        mapfile -t DELTA_PKGS < <(printf '%s\n' "${tmp[@]}" | LC_ALL=C sort)
    fi
    for name in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        DELTA_MEMBER["$name"]=1
    done
    log "delta candidates (installed but not in baseline): ${#DELTA_PKGS[@]}"
}

# ---------------------------------------------------------------------------
# Deb discovery and metadata indexing.
# ---------------------------------------------------------------------------
index_deb_file() {
    local deb="$1"
    [[ -f "$deb" ]] || { warn "deb source is not a file: $deb"; return 1; }
    local parsed
    if ! parsed="$(read_deb_control "$deb")"; then
        warn "skipping invalid .deb: $deb"
        return 1
    fi
    [[ -n "$parsed" ]] || { warn "skipping .deb with no control data: $deb"; return 1; }
    local IFS=$'\037'
    local pkg ver arch section desc deps predeps prov brk conf rep
    read -r pkg ver arch section desc deps predeps prov brk conf rep <<< "$parsed"
    if [[ -z "$pkg" || -z "$ver" ]]; then
        warn "skipping .deb with missing Package/Version: $deb"
        return 1
    fi
    case "$arch" in
        amd64|all) ;;
        *)
            warn "ignoring .deb with unsupported architecture '$arch': $(basename -- "$deb")"
            return 0
            ;;
    esac

    local existing="${DEB_FILE[$pkg]:-}"
    if [[ -n "$existing" ]]; then
        local inst="${INSTALLED[$pkg]:-}"
        local oldver="${DEB_VER[$pkg]:-}"
        if [[ -n "$inst" && "$ver" == "$inst" && "$oldver" != "$inst" ]]; then
            : # replace with exact installed version
        elif [[ -n "$inst" && "$oldver" == "$inst" ]]; then
            return 0 # already have exact installed version
        elif [[ "$ver" == "$oldver" ]]; then
            return 0
        elif version_gt "$ver" "$oldver"; then
            : # replace with higher version
        else
            return 0
        fi
    fi

    DEB_FILE["$pkg"]="$deb"
    DEB_VER["$pkg"]="$ver"
    DEB_SIZE["$pkg"]="$(stat -Lc %s -- "$deb" 2>/dev/null || echo 0)"
    DEB_ARCH["$pkg"]="$arch"
    DEB_SECTION["$pkg"]="$section"
    DEB_DESC["$pkg"]="$desc"
    DEB_DEPENDS["$pkg"]="$deps"
    DEB_PREDEPENDS["$pkg"]="$predeps"
    DEB_PROVIDES["$pkg"]="$prov"
    DEB_BREAKS["$pkg"]="$brk"
    DEB_CONFLICTS["$pkg"]="$conf"
    DEB_REPLACES["$pkg"]="$rep"
    if [[ -n "${INSTALLED[$pkg]:-}" && "${INSTALLED[$pkg]}" != "$ver" ]]; then
        VERSION_DIFF["$pkg"]=1
    else
        VERSION_DIFF["$pkg"]=0
    fi
    return 0
}

discover_debs() {
    local list="$WORK_DIR/deb-sources.list"
    : > "$list"
    if [[ -d /var/cache/apt/archives ]]; then
        find /var/cache/apt/archives -maxdepth 1 -type f -name '*.deb' -print 2>/dev/null \
            | LC_ALL=C sort >> "$list" || true
    fi
    local d f
    for d in ${DEB_DIRS[@]+"${DEB_DIRS[@]}"}; do
        [[ -d "$d" ]] || die "--deb-dir not found or not a directory: $d"
        warn_symlink_derefs "--deb-dir $d" "$d"
        find -L "$d" -maxdepth 1 -type f -name '*.deb' -print 2>/dev/null \
            | LC_ALL=C sort >> "$list" || true
    done
    for f in ${DEB_FILES[@]+"${DEB_FILES[@]}"}; do
        [[ -e "$f" || -L "$f" ]] || die "--deb file not found: $f"
        warn_symlink_derefs "--deb $f" "$f"
        [[ -f "$f" ]] || die "--deb is not a regular file: $f"
        printf '%s\n' "$f" >> "$list"
    done
    local count=0
    while IFS= read -r f || [[ -n "${f:-}" ]]; do
        [[ -n "${f:-}" ]] || continue
        local abs
        abs="$(realpath -e -- "$f" 2>/dev/null || printf '%s' "$f")"
        index_deb_file "$abs" || true
        count=$((count + 1))
    done < "$list"
    log "scanned $count .deb source(s); indexed ${#DEB_FILE[@]} package deb(s)"
}

installed_field() {
    local pkg="$1" field="$2" fmt
    fmt='${'"$field"'}'
    dpkg-query -W -f="$fmt" "$pkg" 2>/dev/null | head -n 1 || true
}

# Load control fields for installed delta packages whose .deb is missing, so
# dependency resolution can reason about them (they can be repacked on demand).
load_missing_deb_controls() {
    local pkg
    for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        [[ -n "${DEB_FILE[$pkg]:-}" ]] && continue
        DEB_VER["$pkg"]="${INSTALLED[$pkg]:-}"
        DEB_ARCH["$pkg"]=""
        DEB_SECTION["$pkg"]="$(installed_field "$pkg" Section)"
        DEB_DESC["$pkg"]="$(installed_field "$pkg" Description)"
        DEB_DEPENDS["$pkg"]="$(installed_field "$pkg" Depends)"
        DEB_PREDEPENDS["$pkg"]="$(installed_field "$pkg" Pre-Depends)"
        DEB_PROVIDES["$pkg"]="$(installed_field "$pkg" Provides)"
        DEB_BREAKS["$pkg"]="$(installed_field "$pkg" Breaks)"
        DEB_CONFLICTS["$pkg"]="$(installed_field "$pkg" Conflicts)"
        DEB_REPLACES["$pkg"]="$(installed_field "$pkg" Replaces)"
        REPACKABLE["$pkg"]=1
    done
}

build_candidate_provides() {
    CAND_PROV=()
    local pkg
    for pkg in "${!DEB_VER[@]}"; do
        [[ -n "${BASE_VER[$pkg]:-}" ]] && continue
        [[ -n "${DEB_FILE[$pkg]:-}" ]] || [[ -n "${REPACKABLE[$pkg]:-}" && -z "${REPACK_FAILED[$pkg]:-}" ]] || continue
        [[ -n "${DEB_PROVIDES[$pkg]:-}" ]] || continue
        add_provides_entries CAND_PROV "$pkg" "${DEB_PROVIDES[$pkg]}"
    done
}

# Validate a dpkg-repack-produced .deb before adding it to the clone payload.
# dpkg-repack snapshots the live installed files, so without this a modified
# conffile (possibly containing secrets), a modified maintainer script, a
# retargeted symlink, or a file deleted from disk would be shipped silently.
# Requires the exact installed file list, unmodified contents according to the
# installed md5sums/conffile hashes, control maintainer scripts matching
# /var/lib/dpkg/info, and symlinks whose targets match installed paths and stay
# inside normal system locations.
validate_repacked_deb() {
    local pkg="$1" deb="$2"
    local dir valdir p listfile declared expected actual missing extra unlisted unpresent
    local md5file="" f sum path got chash cpath clines
    local linkpath linktarget installed_target norm
    local ctrl script extracted installed_script cand pkg_arch host_arch cfile
    local has_extracted has_installed
    local -a cands=()
    dir="$(dirname -- "$deb")"
    valdir="$dir/validate"

    got="$(dpkg-deb -f "$deb" Package 2>/dev/null || true)"
    if [[ "$got" != "$pkg" ]]; then
        warn "refusing repacked $pkg: Package field is '$got'"
        return 1
    fi
    got="$(dpkg-deb -f "$deb" Version 2>/dev/null || true)"
    if [[ -n "${INSTALLED[$pkg]:-}" && "$got" != "${INSTALLED[$pkg]}" ]]; then
        warn "refusing repacked $pkg: Version field '$got' does not match installed ${INSTALLED[$pkg]}"
        return 1
    fi

    rm -rf -- "$valdir"
    mkdir -p -- "$valdir/fs" || { warn "cannot create validation dir $valdir"; return 1; }
    listfile="$valdir/pkg.list"
    if ! dpkg-query -L "$pkg" > "$listfile" 2>/dev/null || [[ ! -s "$listfile" ]]; then
        warn "refusing repacked $pkg: cannot read installed package file list"
        rm -rf -- "$valdir"; return 1
    fi
    if ! dpkg-deb -x "$deb" "$valdir/fs" >/dev/null 2>&1; then
        warn "refusing repacked $pkg: .deb cannot be extracted for validation"
        rm -rf -- "$valdir"; return 1
    fi

    declared="$valdir/declared.files"
    expected="$valdir/expected.files"
    actual="$valdir/actual.files"
    : > "$declared"
    : > "$expected"
    # dpkg-query -L also emits non-path diversion notices (e.g. "package
    # diverts others to: /bin"); only lines starting with '/' are package
    # paths. The declared set is every such path; expected is the subset that
    # currently exists on the installed filesystem (lstat). Packages installed
    # with pruned optional files (locale/man pages) still list them in dpkg's
    # file list/md5sums, but dpkg-repack legitimately omits absent files.
    while IFS= read -r p || [[ -n "${p:-}" ]]; do
        [[ -n "${p:-}" ]] || continue
        [[ "$p" == /* ]] || continue
        [[ "$p" == "/" ]] && continue
        p="${p#/}"
        [[ -n "$p" && "$p" != "." ]] || continue
        printf '%s\n' "$p" >> "$declared"
        if [[ -d "/$p" && ! -L "/$p" ]]; then continue; fi
        if [[ -e "/$p" || -L "/$p" ]]; then
            printf '%s\n' "$p" >> "$expected"
        fi
    done < "$listfile"
    if ! ( cd "$valdir/fs" && find . \( -type f -o -type l \) -printf '%P\n' | LC_ALL=C sort ) > "$actual"; then
        warn "refusing repacked $pkg: cannot enumerate extracted files"
        rm -rf -- "$valdir"; return 1
    fi
    LC_ALL=C sort -u -o "$declared" "$declared" || { rm -rf -- "$valdir"; return 1; }
    LC_ALL=C sort -u -o "$expected" "$expected" || { rm -rf -- "$valdir"; return 1; }

    missing="$(LC_ALL=C comm -23 "$expected" "$actual" | head -n 5 || true)"
    if [[ -n "$missing" ]]; then
        warn "refusing repacked $pkg: files missing from .deb: $(printf '%s ' $missing)"
        rm -rf -- "$valdir"; return 1
    fi
    unlisted="$(LC_ALL=C comm -13 "$declared" "$actual" | head -n 5 || true)"
    if [[ -n "$unlisted" ]]; then
        warn "refusing repacked $pkg: .deb contains files outside the installed package's declared file list: $(printf '%s ' $unlisted)"
        rm -rf -- "$valdir"; return 1
    fi
    unpresent="$(LC_ALL=C comm -13 "$expected" "$actual" | head -n 5 || true)"
    if [[ -n "$unpresent" ]]; then
        warn "refusing repacked $pkg: .deb contains files not present on the installed filesystem: $(printf '%s ' $unpresent)"
        rm -rf -- "$valdir"; return 1
    fi

    # Reject lstat type changes (symlink <-> regular file) for every path that
    # exists on the installed filesystem: md5sums does not cover symlinks, so
    # comparing extracted contents alone would miss these swaps.
    while IFS= read -r f || [[ -n "${f:-}" ]]; do
        [[ -n "${f:-}" ]] || continue
        if [[ -L "/$f" ]]; then
            if [[ ! -L "$valdir/fs/$f" ]]; then
                warn "refusing repacked $pkg: .deb entry type differs from installed symlink: /$f (expected symlink, found regular file)"
                rm -rf -- "$valdir"; return 1
            fi
        elif [[ -f "/$f" ]]; then
            if [[ -L "$valdir/fs/$f" || ! -f "$valdir/fs/$f" ]]; then
                warn "refusing repacked $pkg: .deb entry type differs from installed regular file: /$f (expected regular file, found symlink or non-regular entry)"
                rm -rf -- "$valdir"; return 1
            fi
        fi
    done < "$expected"

    for f in "/var/lib/dpkg/info/$pkg.md5sums" "/var/lib/dpkg/info/${pkg}:amd64.md5sums"; do
        if [[ -f "$f" ]]; then md5file="$f"; break; fi
    done
    if [[ -z "$md5file" ]]; then
        warn "refusing repacked $pkg: no installed md5sums file to validate file contents (supply a pristine .deb)"
        rm -rf -- "$valdir"; return 1
    fi
    while IFS= read -r f || [[ -n "${f:-}" ]]; do
        [[ -n "${f:-}" ]] || continue
        sum="${f%% *}"
        path="${f#"$sum"  }"
        if [[ "$path" == "$f" ]]; then path="${f#"$sum" }"; fi
        # The package's recorded md5sums may name optional files that were
        # pruned/removed from the live filesystem (locale/man pages); lstat
        # absence means dpkg-repack legitimately omits them. Anything present
        # on disk must be present in the .deb as a regular file and match.
        if [[ ! -e "/$path" && ! -L "/$path" ]]; then
            continue
        fi
        if [[ -L "$valdir/fs/$path" || ! -f "$valdir/fs/$path" ]]; then
            warn "refusing repacked $pkg: md5sums-listed file is missing or not a regular file in .deb: $path"
            rm -rf -- "$valdir"; return 1
        fi
        got="$(md5sum -- "$valdir/fs/$path" | awk '{print $1}')"
        if [[ "$got" != "$sum" ]]; then
            warn "refusing repacked $pkg: file content differs from installed md5sums (modified file/conffile): $path; supply a pristine .deb"
            rm -rf -- "$valdir"; return 1
        fi
    done < "$md5file"

    clines="$(dpkg-query -W -f='${Conffiles}\n' "$pkg" 2>/dev/null || true)"
    while IFS= read -r f; do
        f="${f#"${f%%[![:space:]]*}"}"
        [[ -n "$f" ]] || continue
        cpath="${f%% *}"
        chash="${f#* }"
        chash="${chash%% *}"
        [[ "$cpath" == /* ]] || continue
        path="${cpath#/}"
        if ! LC_ALL=C grep -qxF -- "$path" "$actual" 2>/dev/null; then
            continue
        fi
        if [[ -L "$valdir/fs/$path" || ! -f "$valdir/fs/$path" ]]; then
            warn "refusing repacked $pkg: conffile is missing or not a regular file in .deb: $cpath"
            rm -rf -- "$valdir"; return 1
        fi
        got="$(md5sum -- "$valdir/fs/$path" | awk '{print $1}')"
        if [[ "$chash" =~ ^[0-9a-fA-F]{32}$ && "$got" != "$chash" ]]; then
            warn "refusing repacked $pkg: conffile differs from the installed package's recorded hash (modified conffile): $cpath; supply a pristine .deb"
            rm -rf -- "$valdir"; return 1
        fi
    done <<< "$clines"

    # Validate symlinks: target must match the installed package-owned path
    # exactly and must not resolve outside normal system locations.
    while IFS= read -r f || [[ -n "${f:-}" ]]; do
        [[ -n "${f:-}" ]] || continue
        [[ -L "$valdir/fs/$f" ]] || continue
        linkpath="/$f"
        if [[ ! -L "$linkpath" ]]; then
            warn "refusing repacked $pkg: .deb contains symlink where installed path is not a symlink: $linkpath"
            rm -rf -- "$valdir"; return 1
        fi
        linktarget="$(readlink -- "$valdir/fs/$f" 2>/dev/null || true)"
        installed_target="$(readlink -- "$linkpath" 2>/dev/null || true)"
        if [[ -z "$linktarget" || "$linktarget" != "$installed_target" ]]; then
            warn "refusing repacked $pkg: symlink target differs from installed path: $linkpath (deb -> '${linktarget}', installed -> '${installed_target}')"
            rm -rf -- "$valdir"; return 1
        fi
        if [[ "$linktarget" == /* ]]; then
            norm="$(realpath -m -- "$linktarget" 2>/dev/null || printf '%s' "$linktarget")"
        else
            norm="$(realpath -m -- "$(dirname -- "$linkpath")/$linktarget" 2>/dev/null || true)"
        fi
        case "$norm" in
            /usr|/usr/*|/etc|/etc/*|/lib|/lib/*|/lib32|/lib32/*|/lib64|/lib64/*|/libx32|/libx32/*|/bin|/bin/*|/sbin|/sbin/*|/opt|/opt/*|/var|/var/*|/run|/run/*|/dev|/dev/*)
                ;;
            *)
                warn "refusing repacked $pkg: symlink points outside expected system locations: $linkpath -> $linktarget (resolves to ${norm:-?})"
                rm -rf -- "$valdir"; return 1
                ;;
        esac
    done < "$actual"

    # Validate control-archive maintainer scripts/triggers/shlibs against the
    # installed package's /var/lib/dpkg/info copies (absence must match too).
    ctrl="$valdir/control"
    if ! dpkg-deb -e "$deb" "$ctrl" >/dev/null 2>&1; then
        warn "refusing repacked $pkg: .deb control archive cannot be extracted for validation"
        rm -rf -- "$valdir"; return 1
    fi
    pkg_arch="$(dpkg-query -W -f='${Architecture}' "$pkg" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    host_arch="$(dpkg --print-architecture 2>/dev/null || true)"
    for script in preinst postinst prerm postrm config triggers shlibs; do
        extracted="$ctrl/$script"
        installed_script=""
        cands=("/var/lib/dpkg/info/${pkg}.${script}")
        if [[ -n "$pkg_arch" ]]; then
            cands+=("/var/lib/dpkg/info/${pkg}:${pkg_arch}.${script}")
        fi
        if [[ -n "$host_arch" && "$host_arch" != "$pkg_arch" ]]; then
            cands+=("/var/lib/dpkg/info/${pkg}:${host_arch}.${script}")
        fi
        for cand in "${cands[@]}"; do
            if [[ -e "$cand" || -L "$cand" ]]; then
                installed_script="$cand"
                break
            fi
        done
        has_extracted=0
        has_installed=0
        if [[ -e "$extracted" || -L "$extracted" ]]; then has_extracted=1; fi
        if [[ -n "$installed_script" ]]; then has_installed=1; fi
        if [[ "$has_extracted" -ne "$has_installed" ]]; then
            if [[ "$has_extracted" -eq 1 ]]; then
                warn "refusing repacked $pkg: .deb contains control file '$script' not present in installed /var/lib/dpkg/info state"
            else
                warn "refusing repacked $pkg: installed control file '$script' ($installed_script) is missing from the .deb"
            fi
            rm -rf -- "$valdir"; return 1
        fi
        if [[ "$has_extracted" -eq 1 ]]; then
            if [[ ! -f "$extracted" || -L "$extracted" ]]; then
                warn "refusing repacked $pkg: control file '$script' in .deb is not a regular file"
                rm -rf -- "$valdir"; return 1
            fi
            if [[ ! -f "$installed_script" || -L "$installed_script" ]]; then
                warn "refusing repacked $pkg: installed control file '$installed_script' is not a regular file"
                rm -rf -- "$valdir"; return 1
            fi
            if ! cmp -s -- "$extracted" "$installed_script"; then
                warn "refusing repacked $pkg: control file '$script' differs from installed $installed_script"
                rm -rf -- "$valdir"; return 1
            fi
        fi
    done
    while IFS= read -r cfile; do
        [[ -n "$cfile" ]] || continue
        case "$cfile" in
            preinst|postinst|prerm|postrm|config|triggers|shlibs) ;;
            *)
                warn "refusing repacked $pkg: unexpected executable control member in .deb: $cfile"
                rm -rf -- "$valdir"; return 1
                ;;
        esac
    done < <(find "$ctrl" -mindepth 1 -type f -perm /111 -printf '%P\n' 2>/dev/null | LC_ALL=C sort)

    rm -rf -- "$valdir"
    return 0
}

repack_package() {
    local pkg="$1"
    if [[ -n "${REPACKED_PKG[$pkg]:-}" && -n "${DEB_FILE[$pkg]:-}" ]]; then
        return 0
    fi
    [[ -n "${INSTALLED[$pkg]:-}" ]] || { warn "cannot repack $pkg: it is not installed"; return 1; }
    local dir="$WORK_DIR/repack/$pkg"
    rm -rf -- "$dir"
    mkdir -p "$dir" || { warn "cannot create repack dir for $pkg"; return 1; }
    local logf="$dir/repack.log"
    if ! ( cd "$dir" && dpkg-repack "$pkg" >"$logf" 2>&1 ); then
        warn "dpkg-repack failed for $pkg: $(tail -n 2 "$logf" 2>/dev/null | tr '\n' ' ')"
        return 1
    fi
    local deb
    deb="$(find "$dir" -maxdepth 1 -type f -name '*.deb' -print 2>/dev/null | LC_ALL=C sort | head -n 1 || true)"
    [[ -n "$deb" ]] || { warn "dpkg-repack produced no .deb for $pkg"; return 1; }
    local gotpkg
    gotpkg="$(dpkg-deb -f "$deb" Package 2>/dev/null || true)"
    if [[ "$gotpkg" != "$pkg" ]]; then
        warn "dpkg-repack for $pkg produced unexpected package '$gotpkg'"
        return 1
    fi
    if ! validate_repacked_deb "$pkg" "$deb"; then
        return 1
    fi
    # Clear old metadata association (if any) so indexing stores the repacked deb.
    DEB_FILE["$pkg"]=""
    if ! index_deb_file "$deb"; then
        warn "failed to index repacked deb for $pkg: $deb"
        return 1
    fi
    REPACKED_PKG["$pkg"]=1
    log "repacked $pkg ($(basename -- "$deb"))"
    return 0
}

# ---------------------------------------------------------------------------
# Offline dependency closure + installability guard.
#
# Synthetic target universe = baseline version/provides maps + control data of
# delta packages (from their .deb, or from dpkg status when a missing deb will
# be repacked). Baseline packages are never upgraded: a requirement for a newer
# baseline version or a Breaks/Conflicts against the baseline makes the delta
# package unavailable. Limitations (best effort): virtual packages/Provides are
# resolved from available data, versioned provides only satisfy versioned
# dependencies when the Provides entry itself is versioned, and Replaces alone
# is not treated as a conflict (following Debian semantics).
# ---------------------------------------------------------------------------
rs_reset() {
    RS_VISITED=()
    RS_ORDER=()
    RS_FAIL=""
    RS_FAIL_PKG=""
}

is_delta_satisfier_available() {
    local pkg="$1"
    [[ -n "${BASE_VER[$pkg]:-}" ]] && return 1
    if [[ -n "${DEB_FILE[$pkg]:-}" ]]; then return 0; fi
    if [[ -n "${REPACKABLE[$pkg]:-}" && -z "${REPACK_FAILED[$pkg]:-}" ]]; then return 0; fi
    return 1
}

rs_check_conflict_field() {
    local pkg="$1" field="$2" label="$3"
    local -a entries=()
    local entry
    IFS=',' read -ra entries <<< "$field"
    for entry in "${entries[@]}"; do
        entry="$(trim_ws "$entry")"
        [[ -n "$entry" ]] || continue
        parse_dep_atom "$entry" || continue
        local name="$ATOM_NAME" op="$ATOM_OP" ver="$ATOM_VER"
        [[ "$name" == "$pkg" ]] && continue
        if [[ -n "${BASE_VER[$name]:-}" ]]; then
            if [[ -z "$op" ]] || version_satisfies "${BASE_VER[$name]}" "$op" "$ver"; then
                RS_FAIL="$pkg: $label against baseline package $name (${BASE_VER[$name]})${op:+ $op $ver}"
                return 1
            fi
        fi
        if [[ -z "$op" && -n "${BASE_PROV[$name]:-}" ]]; then
            RS_FAIL="$pkg: $label against baseline virtual package $name"
            return 1
        fi
    done
    return 0
}

rs_check_conflicts_baseline() {
    local pkg="$1"
    local brk="${DEB_BREAKS[$pkg]:-}"
    local conf="${DEB_CONFLICTS[$pkg]:-}"
    if [[ -n "${brk//[[:space:]]/}" ]]; then
        rs_check_conflict_field "$pkg" "$brk" "Breaks" || return 1
    fi
    if [[ -n "${conf//[[:space:]]/}" ]]; then
        rs_check_conflict_field "$pkg" "$conf" "Conflicts" || return 1
    fi
    return 0
}

rs_visit() {
    local pkg="$1"
    if [[ -n "${RS_VISITED[$pkg]:-}" ]]; then return 0; fi
    if [[ -z "${DEB_VER[$pkg]:-}" ]]; then
        RS_FAIL="$pkg: no control metadata available"
        RS_FAIL_PKG="$pkg"
        return 1
    fi
    RS_VISITED["$pkg"]=1
    RS_ORDER+=("$pkg")
    if ! rs_check_conflicts_baseline "$pkg"; then
        RS_FAIL_PKG="$pkg"
        return 1
    fi
    if ! rs_process_dep_string "$pkg" "${DEB_PREDEPENDS[$pkg]:-}" "Pre-Depends"; then
        return 1
    fi
    if ! rs_process_dep_string "$pkg" "${DEB_DEPENDS[$pkg]:-}" "Depends"; then
        return 1
    fi
    return 0
}

# Resolve one alternative atom. Returns 0 and sets RESOLVED_BY when satisfied,
# adding any required delta package to the closure via rs_visit.
resolve_atom() {
    local alt="$1" depender="$2"
    RESOLVED_BY=""
    LAST_ALT_REASON=""
    parse_dep_atom "$alt" || { LAST_ALT_REASON="cannot parse dependency '$alt'"; return 1; }
    local name="$ATOM_NAME" op="$ATOM_OP" ver="$ATOM_VER"

    # 1) Direct baseline package.
    if [[ -n "${BASE_VER[$name]:-}" ]]; then
        if version_satisfies "${BASE_VER[$name]}" "$op" "$ver"; then
            RESOLVED_BY="baseline:$name"
            return 0
        fi
        LAST_ALT_REASON="baseline package $name is ${BASE_VER[$name]}, requires $op $ver (baseline packages are never upgraded)"
        return 1
    fi

    # 2) Baseline virtual package (Provides).
    if [[ -n "${BASE_PROV[$name]:-}" ]]; then
        local entry provider pver
        for entry in ${BASE_PROV[$name]}; do
            provider="${entry%%|*}"
            pver="${entry#*|}"
            if [[ -z "$op" ]]; then
                RESOLVED_BY="baseline-provides:$name:$provider"
                return 0
            fi
            if [[ -n "$pver" ]] && version_satisfies "$pver" "$op" "$ver"; then
                RESOLVED_BY="baseline-provides:$name:$provider"
                return 0
            fi
        done
        LAST_ALT_REASON="baseline virtual package $name does not satisfy $op $ver"
    fi

    # 3) Delta package with a matching name.
    if is_delta_satisfier_available "$name"; then
        local dver="${DEB_VER[$name]:-}"
        if [[ -z "$dver" ]]; then
            LAST_ALT_REASON="delta package $name has unknown version"
        elif version_satisfies "$dver" "$op" "$ver"; then
            if [[ "$name" == "$depender" ]]; then
                RESOLVED_BY="delta:$name"
                return 0
            fi
            if rs_visit "$name"; then
                RESOLVED_BY="delta:$name"
                return 0
            fi
            LAST_ALT_REASON="delta dependency $name: $RS_FAIL"
        else
            LAST_ALT_REASON="delta package $name is $dver, requires $op $ver"
        fi
    fi

    # 4) Virtual package provided by an available delta package.
    if [[ -n "${CAND_PROV[$name]:-}" ]]; then
        local entry provider pver
        for entry in ${CAND_PROV[$name]}; do
            provider="${entry%%|*}"
            pver="${entry#*|}"
            if [[ "$provider" == "$depender" ]]; then
                RESOLVED_BY="delta-provides:$name:$provider"
                return 0
            fi
            if [[ -z "$op" ]]; then
                :
            elif [[ -n "$pver" ]] && version_satisfies "$pver" "$op" "$ver"; then
                :
            else
                continue
            fi
            is_delta_satisfier_available "$provider" || continue
            if rs_visit "$provider"; then
                RESOLVED_BY="delta-provides:$name:$provider"
                return 0
            fi
        done
        [[ -n "$LAST_ALT_REASON" ]] || LAST_ALT_REASON="no available delta provider for virtual package $name"
    fi

    if [[ -z "$LAST_ALT_REASON" ]]; then
        LAST_ALT_REASON="no baseline package or available delta .deb satisfies $name${op:+ ($op $ver)}"
    fi
    return 1
}

rs_process_dep_string() {
    local depender="$1" field="$2" label="$3"
    [[ -n "${field//[[:space:]]/}" ]] || return 0
    local -a groups=()
    local group
    IFS=',' read -ra groups <<< "$field"
    for group in "${groups[@]}"; do
        group="$(trim_ws "$group")"
        [[ -n "$group" ]] || continue
        local -a alts=()
        local alt
        IFS='|' read -ra alts <<< "$group"
        local satisfied=0
        local -a reasons=()
        for alt in "${alts[@]}"; do
            alt="$(trim_ws "$alt")"
            [[ -n "$alt" ]] || continue
            if resolve_atom "$alt" "$depender"; then
                satisfied=1
                break
            fi
            reasons+=("$alt: ${LAST_ALT_REASON:-unavailable}")
        done
        if [[ "$satisfied" -ne 1 ]]; then
            local joined=""
            local r
            for r in ${reasons[@]+"${reasons[@]}"}; do
                if [[ -n "$joined" ]]; then joined="$joined; "; fi
                joined="$joined$r"
            done
            RS_FAIL="$depender: $label not satisfied: $group (${joined:-unavailable})"
            RS_FAIL_PKG="$depender"
            return 1
        fi
    done
    return 0
}

rs_check_delta_conflicts() {
    local -a order=()
    if ((${#RS_ORDER[@]})); then order=("${RS_ORDER[@]}"); fi
    local pkg label field entry
    for pkg in ${order[@]+"${order[@]}"}; do
        for label in Breaks Conflicts; do
            if [[ "$label" == "Breaks" ]]; then
                field="${DEB_BREAKS[$pkg]:-}"
            else
                field="${DEB_CONFLICTS[$pkg]:-}"
            fi
            [[ -n "${field//[[:space:]]/}" ]] || continue
            local -a entries=()
            IFS=',' read -ra entries <<< "$field"
            for entry in "${entries[@]}"; do
                entry="$(trim_ws "$entry")"
                [[ -n "$entry" ]] || continue
                parse_dep_atom "$entry" || continue
                local name="$ATOM_NAME" op="$ATOM_OP" ver="$ATOM_VER"
                [[ "$name" == "$pkg" ]] && continue
                [[ -n "${RS_VISITED[$name]:-}" ]] || continue
                [[ -n "${BASE_VER[$name]:-}" ]] && continue
                local oversion="${DEB_VER[$name]:-}"
                if [[ -z "$op" ]] || version_satisfies "$oversion" "$op" "$ver"; then
                    RS_FAIL="$pkg: $label with selected delta package $name (${oversion:-unknown})${op:+ $op $ver}"
                    return 1
                fi
            done
        done
    done
    return 0
}

resolve_root_available() {
    local pkg="$1"
    rs_reset
    if ! rs_visit "$pkg"; then return 1; fi
    if ! rs_check_delta_conflicts; then return 1; fi
    return 0
}

compute_availability() {
    AVAILABLE=()
    AVAIL_REASON=()
    NO_DEB=()
    local pkg
    for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        if [[ -z "${DEB_FILE[$pkg]:-}" ]]; then
            AVAILABLE["$pkg"]=0
            NO_DEB["$pkg"]=1
            AVAIL_REASON["$pkg"]="no .deb found (pass --deb/--deb-dir or use --all-packages to repack)"
            continue
        fi
        if resolve_root_available "$pkg"; then
            AVAILABLE["$pkg"]=1
        else
            AVAILABLE["$pkg"]=0
            AVAIL_REASON["$pkg"]="$RS_FAIL"
        fi
    done
}

# Resolve dependency closure for roots, repacking missing debs as needed.
validate_and_closure() {
    local -a roots=()
    if (($#)); then roots=("$@"); fi
    CLOSURE_FAIL=""
    CLOSURE_FATAL=0
    CLOSURE_LIST=()
    if ((${#roots[@]} == 0)); then return 0; fi
    local attempt pkg
    for attempt in 1 2 3 4 5 6; do
        rs_reset
        for pkg in "${roots[@]}"; do
            if ! rs_visit "$pkg"; then
                CLOSURE_FAIL="$RS_FAIL"
                return 1
            fi
        done
        if ! rs_check_delta_conflicts; then
            CLOSURE_FAIL="$RS_FAIL"
            return 1
        fi
        local -a need_repack=()
        for pkg in "${RS_ORDER[@]}"; do
            if [[ -z "${DEB_FILE[$pkg]:-}" ]]; then
                need_repack+=("$pkg")
            fi
        done
        if ((${#need_repack[@]} == 0)); then
            mapfile -t CLOSURE_LIST < <(printf '%s\n' "${RS_ORDER[@]}" | LC_ALL=C sort)
            return 0
        fi
        local failed=0
        for pkg in "${need_repack[@]}"; do
            if ! repack_package "$pkg"; then
                REPACK_FAILED["$pkg"]=1
                CLOSURE_FAIL="dpkg-repack failed for required delta package $pkg; add its .deb with --deb/--deb-dir"
                CLOSURE_FATAL=1
                failed=1
            fi
        done
        build_candidate_provides
        if [[ "$failed" -eq 1 ]]; then return 1; fi
    done
    CLOSURE_FAIL="dependency closure did not converge after repacking"
    CLOSURE_FATAL=1
    return 1
}

# ---------------------------------------------------------------------------
# Driver/firmware classification and size calculations.
# ---------------------------------------------------------------------------
is_driver_pkg() {
    local pkg="$1"
    local section="${DEB_SECTION[$pkg]:-}"
    case "$pkg" in
        nvidia*|firmware*|*-microcode|linux-image*|linux-modules*|linux-headers*|linux-generic*|*-dkms)
            return 0 ;;
    esac
    case "${section,,}" in
        kernel|kernel-*|firmware|firmware-*) return 0 ;;
    esac
    return 1
}

dir_bytes() {
    local path="$1" mode="${2:-}"
    if [[ ! -d "$path" ]]; then
        printf '0\n'
        return 0
    fi
    local out
    if [[ "$mode" == "L" ]]; then
        out="$(du -sbL -- "$path" 2>/dev/null)" || out="0"
    else
        out="$(du -sb -- "$path" 2>/dev/null)" || out="0"
    fi
    out="${out%%[[:space:]]*}"
    [[ "$out" =~ ^[0-9]+$ ]] || out=0
    printf '%s\n' "$out"
}

file_bytes() {
    local n
    n="$(stat -Lc %s -- "$1" 2>/dev/null || echo 0)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$n"
}

compute_payload_base_bytes() {
    local total=0
    if [[ -d "$PAYLOAD_DIR/debs" ]]; then
        warn_symlink_derefs "payload/debs" "$PAYLOAD_DIR/debs"
        total=$(( total + $(dir_bytes "$PAYLOAD_DIR/debs" L) ))
    fi
    if [[ -d "$PAYLOAD_DIR/apps" ]]; then
        warn_symlink_derefs "payload/apps" "$PAYLOAD_DIR/apps"
        total=$(( total + $(dir_bytes "$PAYLOAD_DIR/apps" L) ))
    fi
    if [[ -f "$PAYLOAD_DIR/extra-packages.txt" || -L "$PAYLOAD_DIR/extra-packages.txt" ]]; then
        warn_symlink_derefs "payload/extra-packages.txt" "$PAYLOAD_DIR/extra-packages.txt"
        total=$(( total + $(file_bytes "$PAYLOAD_DIR/extra-packages.txt") ))
    fi
    if [[ -f "$PAYLOAD_DIR/base-updates.tsv" || -L "$PAYLOAD_DIR/base-updates.tsv" ]]; then
        warn_symlink_derefs "payload/base-updates.tsv" "$PAYLOAD_DIR/base-updates.tsv"
        total=$(( total + $(file_bytes "$PAYLOAD_DIR/base-updates.tsv") ))
    fi
    printf '%s\n' "$total"
}

compute_shared_bytes() {
    if [[ "$NO_SHARED" -eq 0 && -d /srv/shared ]]; then
        warn_symlink_derefs "/srv/shared" "/srv/shared"
        dir_bytes /srv/shared L
    elif [[ -d "$PAYLOAD_DIR/shared" ]]; then
        warn_symlink_derefs "payload/shared" "$PAYLOAD_DIR/shared"
        dir_bytes "$PAYLOAD_DIR/shared" L
    else
        printf '0\n'
    fi
}

compute_files_bytes() {
    local total=0 d
    for d in ${FILES_DIRS[@]+"${FILES_DIRS[@]}"}; do
        [[ -d "$d" ]] || die "--files path is not a directory: $d"
        warn_symlink_derefs "--files $d" "$d"
        total=$(( total + $(dir_bytes "$d" L) ))
    done
    printf '%s\n' "$total"
}

selected_bytes() {
    local total=0 pkg
    for pkg in ${1+"$@"}; do
        total=$(( total + ${DEB_SIZE[$pkg]:-0} ))
    done
    printf '%s\n' "$total"
}

budget_text() {
    local sel_count="$1" sel_bytes="$2" avail_count="$3"
    local total=$(( ISO_BYTES + BASE_PAYLOAD_BYTES + sel_bytes + SHARED_BYTES + FILES_BYTES ))
    local too_big=""
    if (( total + SIZE_MARGIN > DEV_BYTES )); then
        too_big="  ** TOO BIG: exceeds stick by $(human_size $(( total + SIZE_MARGIN - DEV_BYTES ))) (incl. margin) **"
    fi
    printf 'Extra packages found on this machine (not in the base install).\nSpace toggles items; Enter confirms. Selected: %d/%d packages (%s).\nSpace: ISO %s + base payload %s + selected %s + shared %s + files %s = %s\nStick %s (%s), required margin %s%s' \
        "$sel_count" "$avail_count" "$(human_size "$sel_bytes")" \
        "$(human_size "$ISO_BYTES")" "$(human_size "$BASE_PAYLOAD_BYTES")" \
        "$(human_size "$sel_bytes")" "$(human_size "$SHARED_BYTES")" \
        "$(human_size "$FILES_BYTES")" "$(human_size "$total")" \
        "$DEVICE" "$(human_size "$DEV_BYTES")" "$(human_size "$SIZE_MARGIN")" "$too_big"
}

# ---------------------------------------------------------------------------
# Interactive chooser (whiptail/dialog and plain fallback).
# ---------------------------------------------------------------------------
compute_dialog_dims() {
    local rows=24 cols=80
    if command -v tput >/dev/null 2>&1; then
        rows="$(tput lines 2>/dev/null || echo 24)"
        cols="$(tput cols 2>/dev/null || echo 80)"
    fi
    [[ "$rows" =~ ^[0-9]+$ ]] || rows=24
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
    (( rows < 12 )) && rows=12
    (( cols < 60 )) && cols=60
    DIALOG_H=$(( rows - 2 ))
    (( DIALOG_H > rows )) && DIALOG_H=$rows
    DIALOG_W=$(( cols - 4 ))
    (( DIALOG_W > cols )) && DIALOG_W=$cols
    DIALOG_LISTH=$(( DIALOG_H - 8 ))
    (( DIALOG_LISTH < 4 )) && DIALOG_LISTH=4
}

show_tui_msgbox() {
    local text="$1"
    compute_dialog_dims
    local h="$DIALOG_H"
    (( h > 18 )) && h=18
    "$PICKER" --title "replicate-usb" --msgbox "$text" "$h" "$DIALOG_W" 1>/dev/tty 2>/dev/tty || true
}

tui_row() {
    local pkg="$1"
    local desc="${DEB_DESC[$pkg]:-}"
    desc="${desc//$'\t'/ }"
    desc="${desc//$'\n'/ }"
    desc="${desc:0:70}"
    local mb flag status
    TUI_ROW_TAG="$pkg"
    if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]]; then
        mb="$(awk -v b="${DEB_SIZE[$pkg]:-0}" 'BEGIN { printf "%.1f", b / 1048576 }')"
        flag=""
        if [[ "${VERSION_DIFF[$pkg]:-0}" -eq 1 ]]; then
            flag=" [version differs (have ${DEB_VER[$pkg]}, installed ${INSTALLED[$pkg]})]"
        fi
        TUI_ROW_ITEM="$(printf '%-28s %7s MB  %s%s' "$pkg" "$mb" "$desc" "$flag")"
        if [[ "${TUI_ON[$pkg]:-0}" -eq 1 ]]; then status="on"; else status="off"; fi
    else
        local reason="${AVAIL_REASON[$pkg]:-unavailable}"
        reason="${reason//$'\t'/ }"
        reason="${reason//$'\n'/ }"
        reason="${reason:0:80}"
        TUI_ROW_ITEM="$(printf '%-28s %7s     %s [UNAVAILABLE: %s]' "$pkg" "-" "$desc" "$reason")"
        status="off"
    fi
    TUI_ROW_STATUS="$status"
}

run_tui_chooser() {
    local choice_file="$WORK_DIR/tui-choice.txt"
    local pkg tag rc
    local -a extras=() drivers=()
    local avail_count=0
    for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]]; then
            avail_count=$((avail_count + 1))
            TUI_ON["$pkg"]=1
        else
            TUI_ON["$pkg"]=0
        fi
        if is_driver_pkg "$pkg"; then drivers+=("$pkg"); else extras+=("$pkg"); fi
    done

    while true; do
        compute_dialog_dims
        local -a args=()
        local sel_count=0 sel_bytes=0
        for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
            if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 && "${TUI_ON[$pkg]:-0}" -eq 1 ]]; then
                sel_count=$((sel_count + 1))
                sel_bytes=$((sel_bytes + ${DEB_SIZE[$pkg]:-0}))
            fi
        done
        local text
        text="$(budget_text "$sel_count" "$sel_bytes" "$avail_count")"
        args+=(--title "Clone setup onto USB" --output-fd 3 --separate-output --checklist)
        args+=("$text" "$DIALOG_H" "$DIALOG_W" "$DIALOG_LISTH")
        args+=("@header-extra" "--- Extra packages (not in the base install) ---" "off")
        for pkg in ${extras[@]+"${extras[@]}"}; do
            tui_row "$pkg"
            args+=("$TUI_ROW_TAG" "$TUI_ROW_ITEM" "$TUI_ROW_STATUS")
        done
        if ((${#drivers[@]})); then
            args+=("@header-drivers" "--- Hardware drivers/firmware (installed on this machine) ---" "off")
            for pkg in "${drivers[@]}"; do
                tui_row "$pkg"
                args+=("$TUI_ROW_TAG" "$TUI_ROW_ITEM" "$TUI_ROW_STATUS")
            done
        fi
        : > "$choice_file"
        rc=0
        "$PICKER" "${args[@]}" 3>"$choice_file" 1>/dev/tty 2>/dev/tty || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            die "package selection cancelled"
        fi

        local -A picked=()
        local -a bad=()
        while IFS= read -r tag || [[ -n "${tag:-}" ]]; do
            [[ -n "${tag:-}" ]] || continue
            case "$tag" in @header-*) continue ;; esac
            if [[ -z "${DELTA_MEMBER[$tag]:-}" ]]; then
                bad+=("$tag (unknown package)")
                continue
            fi
            if [[ "${AVAILABLE[$tag]:-0}" -ne 1 ]]; then
                bad+=("$tag: ${AVAIL_REASON[$tag]:-unavailable}")
                continue
            fi
            picked["$tag"]=1
        done < "$choice_file"

        for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
            if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]]; then
                if [[ -n "${picked[$pkg]:-}" ]]; then TUI_ON["$pkg"]=1; else TUI_ON["$pkg"]=0; fi
            fi
        done

        if ((${#bad[@]})); then
            local bad_text=""
            local b
            for b in "${bad[@]}"; do bad_text="$bad_text  - $b"$'\n'; done
            show_tui_msgbox "These packages are unavailable and cannot be selected:"$'\n'"$bad_text"
            continue
        fi

        DESIRED=()
        for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
            [[ -n "${picked[$pkg]:-}" ]] && DESIRED+=("$pkg")
        done
        if validate_and_closure ${DESIRED[@]+"${DESIRED[@]}"}; then
            local -A desired_map=()
            for pkg in ${DESIRED[@]+"${DESIRED[@]}"}; do desired_map["$pkg"]=1; done
            local -a added=()
            local c
            for c in ${CLOSURE_LIST[@]+"${CLOSURE_LIST[@]}"}; do
                [[ -n "${desired_map[$c]:-}" ]] || added+=("$c")
            done
            if ((${#added[@]})); then
                local added_text=""
                for c in "${added[@]}"; do added_text="$added_text  - $c"$'\n'; done
                show_tui_msgbox "Also keeping required dependency package(s) selected:"$'\n'"$added_text"
                log "kept required dependency package(s): ${added[*]}"
            fi
            FINAL_SELECTED=("${CLOSURE_LIST[@]}")
            return 0
        fi
        if [[ "$CLOSURE_FATAL" -eq 1 ]]; then die "$CLOSURE_FAIL"; fi
        show_tui_msgbox "Selection is not installable:"$'\n'"$CLOSURE_FAIL"$'\n\n'"Adjust the selection and try again."
    done
}

print_plain_menu() {
    local pkg mb desc reason status
    local -a extras=() drivers=()
    for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        if is_driver_pkg "$pkg"; then drivers+=("$pkg"); else extras+=("$pkg"); fi
    done
    log "Extra packages found on this machine (not in the base install):"
    for pkg in ${extras[@]+"${extras[@]}"}; do
        if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]]; then
            mb="$(awk -v b="${DEB_SIZE[$pkg]:-0}" 'BEGIN { printf "%.1f", b / 1048576 }')"
            desc="${DEB_DESC[$pkg]:-}"
            log "  $pkg (${mb} MB) ${desc}"
            if [[ "${VERSION_DIFF[$pkg]:-0}" -eq 1 ]]; then
                log "    version differs (have ${DEB_VER[$pkg]}, installed ${INSTALLED[$pkg]})"
            fi
        else
            log "  $pkg [UNAVAILABLE: ${AVAIL_REASON[$pkg]:-unavailable}]"
        fi
    done
    if ((${#drivers[@]})); then
        log "Hardware drivers/firmware (installed on this machine):"
        for pkg in "${drivers[@]}"; do
            if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]]; then
                mb="$(awk -v b="${DEB_SIZE[$pkg]:-0}" 'BEGIN { printf "%.1f", b / 1048576 }')"
                desc="${DEB_DESC[$pkg]:-}"
                log "  $pkg (${mb} MB) ${desc}"
                if [[ "${VERSION_DIFF[$pkg]:-0}" -eq 1 ]]; then
                    log "    version differs (have ${DEB_VER[$pkg]}, installed ${INSTALLED[$pkg]})"
                fi
            else
                log "  $pkg [UNAVAILABLE: ${AVAIL_REASON[$pkg]:-unavailable}]"
            fi
        done
    fi
}

plain_chooser() {
    local pkg line
    local avail_count=0
    for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]] && avail_count=$((avail_count + 1))
    done
    while true; do
        print_plain_menu
        local def_avail=()
        for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
            [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]] && def_avail+=("$pkg")
        done
        local def_bytes=0
        if ((${#def_avail[@]})); then def_bytes="$(selected_bytes "${def_avail[@]}")"; fi
        local bt
        bt="$(budget_text "$avail_count" "$def_bytes" "$avail_count")"
        while IFS= read -r bl; do log "$bl"; done <<< "$bt"
        printf '%s' "replicate-usb: Select packages (comma-separated names, 'all', 'none'; Enter = all available): " >&2
        IFS= read -r line || die "EOF while reading package selection"
        line="$(trim_ws "$line")"
        if [[ -z "$line" || "$line" == "all" || "$line" == "ALL" ]]; then
            DESIRED=()
            if ((${#def_avail[@]})); then DESIRED=("${def_avail[@]}"); fi
        elif [[ "$line" == "none" || "$line" == "NONE" ]]; then
            DESIRED=()
        else
            local cleaned="${line//,/ }"
            local -a toks=()
            read -ra toks <<< "$cleaned" || true
            local -A picked=()
            local t ok=1
            for t in ${toks[@]+"${toks[@]}"}; do
                t="$(trim_ws "$t")"
                [[ -n "$t" ]] || continue
                t="${t%%:*}"
                if [[ -z "${INSTALLED[$t]:-}" || -n "${BASE_VER[$t]:-}" ]]; then
                    warn "'$t' is not an installed delta package"
                    ok=0
                    continue
                fi
                if [[ "${AVAILABLE[$t]:-0}" -ne 1 ]]; then
                    warn "'$t' cannot be selected: ${AVAIL_REASON[$t]:-unavailable}"
                    ok=0
                    continue
                fi
                picked["$t"]=1
            done
            if [[ "$ok" -ne 1 ]]; then
                warn "invalid selection; try again"
                continue
            fi
            DESIRED=()
            for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
                [[ -n "${picked[$pkg]:-}" ]] && DESIRED+=("$pkg")
            done
        fi
        if validate_and_closure ${DESIRED[@]+"${DESIRED[@]}"}; then
            local -A desired_map=()
            for pkg in ${DESIRED[@]+"${DESIRED[@]}"}; do desired_map["$pkg"]=1; done
            local -a added=()
            local c
            for c in ${CLOSURE_LIST[@]+"${CLOSURE_LIST[@]}"}; do
                [[ -n "${desired_map[$c]:-}" ]] || added+=("$c")
            done
            if ((${#added[@]})); then
                log "keeping required dependency package(s): ${added[*]}"
            fi
            FINAL_SELECTED=("${CLOSURE_LIST[@]}")
            return 0
        fi
        if [[ "$CLOSURE_FATAL" -eq 1 ]]; then die "$CLOSURE_FAIL"; fi
        warn "selection not installable: $CLOSURE_FAIL; try again"
    done
}

# ---------------------------------------------------------------------------
# Non-interactive selection.
# ---------------------------------------------------------------------------
select_all_available() {
    DESIRED=()
    local pkg drivers=0
    for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]]; then
            DESIRED+=("$pkg")
            if is_driver_pkg "$pkg"; then drivers=$((drivers + 1)); fi
        fi
    done
    log "selecting all ${#DESIRED[@]} available delta package(s) ($drivers hardware driver/firmware, included)"
}

read_packages_file_selection() {
    [[ -f "$PACKAGES_FILE" ]] || die "--packages-file not found: $PACKAGES_FILE"
    DESIRED=()
    local -A seen=()
    local line name
    while IFS= read -r line || [[ -n "${line:-}" ]]; do
        [[ -n "${line:-}" ]] || continue
        line="${line%%#*}"
        line="$(trim_ws "$line")"
        [[ -n "$line" ]] || continue
        name="${line%%:*}"
        name="$(trim_ws "$name")"
        [[ -n "$name" ]] || continue
        if [[ -z "${INSTALLED[$name]:-}" || -n "${BASE_VER[$name]:-}" ]]; then
            die "package '$name' from --packages-file is not an installed delta candidate (not installed or part of the base deployment)"
        fi
        if [[ -z "${DEB_FILE[$name]:-}" ]]; then
            if [[ -n "${REPACKABLE[$name]:-}" && -z "${REPACK_FAILED[$name]:-}" ]]; then
                log "package '$name' has no .deb; it will be repacked with dpkg-repack"
            else
                die "package '$name' is unavailable: ${AVAIL_REASON[$name]:-no .deb}"
            fi
        elif [[ "${AVAILABLE[$name]:-0}" -ne 1 ]]; then
            die "package '$name' is not installable against the deployed baseline: ${AVAIL_REASON[$name]:-unavailable}"
        fi
        if [[ -z "${seen[$name]:-}" ]]; then
            seen["$name"]=1
            DESIRED+=("$name")
        fi
    done < "$PACKAGES_FILE"
    if ((${#DESIRED[@]})); then
        mapfile -t DESIRED < <(printf '%s\n' "${DESIRED[@]}" | LC_ALL=C sort)
    fi
    log "read ${#DESIRED[@]} selected package(s) from $PACKAGES_FILE"
}

finalize_noninteractive_selection() {
    if validate_and_closure ${DESIRED[@]+"${DESIRED[@]}"}; then
        local -A desired_map=()
        local pkg
        for pkg in ${DESIRED[@]+"${DESIRED[@]}"}; do desired_map["$pkg"]=1; done
        local -a added=()
        local c
        for c in ${CLOSURE_LIST[@]+"${CLOSURE_LIST[@]}"}; do
            [[ -n "${desired_map[$c]:-}" ]] || added+=("$c")
        done
        if ((${#added[@]})); then
            log "auto-added required dependency package(s): ${added[*]}"
        fi
        FINAL_SELECTED=("${CLOSURE_LIST[@]}")
        return 0
    fi
    die "selected package set is not installable: $CLOSURE_FAIL"
}

# ---------------------------------------------------------------------------
# Files prompt (before chooser so sizes are known).
# ---------------------------------------------------------------------------
maybe_prompt_files() {
    [[ "$DRY_RUN" -eq 0 && "$IS_TTY" -eq 1 && "$YES" -eq 0 && ${#FILES_DIRS[@]} -eq 0 ]] || return 0
    local ans dir
    printf 'replicate-usb: Copy a folder into the admin home? [y/N] ' >&2
    IFS= read -r ans || ans=""
    case "$ans" in
        y|Y|yes|YES) ;;
        *) return 0 ;;
    esac
    printf 'replicate-usb: Folder path: ' >&2
    IFS= read -r dir || dir=""
    dir="$(trim_ws "$dir")"
    case "$dir" in
        "~") dir="$HOME" ;;
        "~/"*) dir="$HOME/${dir#\~/}" ;;
    esac
    [[ -n "$dir" ]] || { warn "no folder given; files/ will be empty"; return 0; }
    [[ -d "$dir" ]] || die "folder not found: $dir"
    FILES_DIRS+=("$(realpath -e -- "$dir")")
}

# ---------------------------------------------------------------------------
# Payload tree assembly.
# ---------------------------------------------------------------------------
warn_about_dotfiles() {
    local dir="$1"
    local topdots
    topdots="$(find -L "$dir" -mindepth 1 -maxdepth 1 -name '.*' -printf '%f\n' 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' || true)"
    if [[ -n "${topdots//[[:space:]]/}" ]]; then
        warn "files source $dir contains dotfiles: ${topdots% } (check for secrets such as .ssh/.gnupg before shipping)"
    fi
    local sensitive
    sensitive="$(find -L "$dir" \( -name '.ssh' -o -name '.gnupg' -o -name '.gnupg2' \) -print 2>/dev/null | head -n 10 || true)"
    if [[ -n "$sensitive" ]]; then
        while IFS= read -r s; do
            [[ -n "$s" ]] && warn "files source contains sensitive directory: $s"
        done <<< "$sensitive"
    fi
}

declare -A TREE_DEB_ENTRIES=()

index_tree_debs() {
    local debs="$1"
    TREE_DEB_ENTRIES=()
    local f pkg ver line out
    for f in "$debs"/*.deb; do
        [[ -e "$f" ]] || continue
        pkg=""
        ver=""
        out="$(dpkg-deb -f "$f" Package Version 2>/dev/null)" || continue
        while IFS= read -r line; do
            case "$line" in
                Package:*) pkg="${line#Package:}" ;;
                Version:*) ver="${line#Version:}" ;;
            esac
        done <<< "$out"
        pkg="$(trim_ws "$pkg")"
        ver="$(trim_ws "$ver")"
        [[ -n "$pkg" ]] || continue
        local entry="$ver"$'\t'"$f"
        if [[ -z "${TREE_DEB_ENTRIES[$pkg]:-}" ]]; then
            TREE_DEB_ENTRIES["$pkg"]="$entry"
        else
            TREE_DEB_ENTRIES["$pkg"]="${TREE_DEB_ENTRIES[$pkg]}"$'\n'"$entry"
        fi
    done
}

copy_base_payload() {
    local tree="$1"
    mkdir -p "$tree/debs" "$tree/apps" "$tree/files" "$tree/shared"
    if [[ -d "$PAYLOAD_DIR/debs" ]]; then
        warn_symlink_derefs "payload/debs" "$PAYLOAD_DIR/debs"
        cp -aL -- "$PAYLOAD_DIR/debs/." "$tree/debs/" || die "failed to copy base payload debs/"
    fi
    if [[ -d "$PAYLOAD_DIR/apps" ]]; then
        warn_symlink_derefs "payload/apps" "$PAYLOAD_DIR/apps"
        cp -aL -- "$PAYLOAD_DIR/apps/." "$tree/apps/" || die "failed to copy base payload apps/"
    fi
    if [[ -f "$PAYLOAD_DIR/extra-packages.txt" || -L "$PAYLOAD_DIR/extra-packages.txt" ]]; then
        warn_symlink_derefs "payload/extra-packages.txt" "$PAYLOAD_DIR/extra-packages.txt"
        [[ -f "$PAYLOAD_DIR/extra-packages.txt" ]] \
            || die "base payload extra-packages.txt is not a regular file (or is a broken symlink): $PAYLOAD_DIR/extra-packages.txt"
        cp -aL -- "$PAYLOAD_DIR/extra-packages.txt" "$tree/extra-packages.txt" || die "failed to copy extra-packages.txt"
    fi
    if [[ -f "$PAYLOAD_DIR/base-updates.tsv" || -L "$PAYLOAD_DIR/base-updates.tsv" ]]; then
        warn_symlink_derefs "payload/base-updates.tsv" "$PAYLOAD_DIR/base-updates.tsv"
        [[ -f "$PAYLOAD_DIR/base-updates.tsv" ]] \
            || die "base payload base-updates.tsv is not a regular file (or is a broken symlink): $PAYLOAD_DIR/base-updates.tsv"
        cp -aL -- "$PAYLOAD_DIR/base-updates.tsv" "$tree/base-updates.tsv" || die "failed to copy base-updates.tsv"
    fi
    if [[ "$NO_SHARED" -eq 0 && -d /srv/shared ]]; then
        warn_symlink_derefs "/srv/shared" "/srv/shared"
        rm -rf -- "$tree/shared"
        mkdir -p "$tree/shared"
        cp -aL -- /srv/shared/. "$tree/shared/" || die "failed to copy /srv/shared into payload tree"
        log "shared/: cloned /srv/shared contents (symlinks dereferenced)"
    elif [[ -d "$PAYLOAD_DIR/shared" ]]; then
        warn_symlink_derefs "payload/shared" "$PAYLOAD_DIR/shared"
        rm -rf -- "$tree/shared"
        mkdir -p "$tree/shared"
        cp -aL -- "$PAYLOAD_DIR/shared/." "$tree/shared/" || die "failed to copy base payload shared/"
        if [[ "$NO_SHARED" -eq 1 ]]; then
            log "shared/: keeping base payload shared/ (--no-shared; symlinks dereferenced)"
        else
            log "shared/: /srv/shared not present; keeping base payload shared/ (symlinks dereferenced)"
        fi
    else
        mkdir -p "$tree/shared"
        log "shared/: no /srv/shared or base shared/; empty"
    fi
    local fdir
    for fdir in ${FILES_DIRS[@]+"${FILES_DIRS[@]}"}; do
        [[ -d "$fdir" ]] || die "--files path is not a directory: $fdir"
        warn_symlink_derefs "--files $fdir" "$fdir"
        warn_about_dotfiles "$fdir"
        cp -aL -- "$fdir/." "$tree/files/" || die "failed to copy --files $fdir into payload tree"
        log "files/: copied contents of $fdir (symlinks dereferenced)"
    done
}

remove_same_package_tree_debs() {
    local debs="$1" pkg="$2" dest="$3"
    local entries="${TREE_DEB_ENTRIES[$pkg]:-}"
    [[ -n "$entries" ]] || return 0
    local ever epath
    while IFS=$'\t' read -r ever epath; do
        [[ -n "${epath:-}" ]] || continue
        [[ "$epath" == "$dest" ]] && continue
        if [[ -f "$epath" ]]; then
            rm -f -- "$epath" || die "failed to remove replaced deb $epath"
            log "deb: removed existing $(basename -- "$epath") ($ever) for selected $pkg ${DEB_VER[$pkg]}"
        fi
    done <<< "$entries"
    TREE_DEB_ENTRIES["$pkg"]=""
}

copy_selected_debs() {
    local tree="$1"; shift
    local -a sel=()
    if (($#)); then sel=("$@"); fi
    index_tree_debs "$tree/debs"
    local pkg src dest
    for pkg in ${sel[@]+"${sel[@]}"}; do
        src="${DEB_FILE[$pkg]:-}"
        [[ -n "$src" && -f "$src" ]] || die "selected package $pkg has no .deb file to copy"
        dest="$tree/debs/$(basename -- "$src")"
        remove_same_package_tree_debs "$tree/debs" "$pkg" "$dest"
        cp -fL -- "$src" "$dest" || die "failed to copy selected deb $src into payload tree"
        TREE_DEB_ENTRIES["$pkg"]="${DEB_VER[$pkg]}"$'\t'"$dest"
        log "deb: $pkg ${DEB_VER[$pkg]} -> $(basename -- "$dest")"
    done
}

write_extra_packages() {
    local tree="$1"; shift
    local tmp="$WORK_DIR/extra-packages.union.tmp"
    : > "$tmp"
    if [[ -f "$PAYLOAD_DIR/extra-packages.txt" ]]; then
        awk '
            { line=$0; sub(/\r$/, "", line); sub(/#.*/, "", line); gsub(/^[[:space:]]+|[[:space:]]+$/, "", line) }
            line != "" { print line }
        ' "$PAYLOAD_DIR/extra-packages.txt" >> "$tmp" || die "failed to read base extra-packages.txt"
    fi
    local pkg
    for pkg in ${1+"$@"}; do
        printf '%s\n' "$pkg" >> "$tmp"
    done
    LC_ALL=C sort -u "$tmp" > "$tree/extra-packages.txt" || die "failed to write extra-packages.txt"
    log "extra-packages.txt: $(wc -l < "$tree/extra-packages.txt" | tr -d '[:space:]') package(s) (sorted union)"
}

rebuild_packages_gz() {
    local tree="$1"
    local err="$WORK_DIR/dpkg-scanpackages.err"
    ( cd "$tree/debs" && dpkg-scanpackages -m . /dev/null 2>"$err" | gzip -9n > Packages.gz ) \
        || {
            [[ -s "$err" ]] && cat "$err" >&2
            die "failed to rebuild $tree/debs/Packages.gz (dpkg-scanpackages/gzip failed)"
        }
    gzip -t "$tree/debs/Packages.gz" || die "corrupt $tree/debs/Packages.gz after rebuild"
    local entries
    entries="$(gzip -dc "$tree/debs/Packages.gz" | grep -c '^Package:' || true)"
    log "Packages.gz rebuilt and verified ($entries package entries)"
}

assemble_payload_tree() {
    TREE="$WORK_DIR/payload-tree"
    rm -rf -- "$TREE"
    mkdir -p "$TREE"
    copy_base_payload "$TREE"
    copy_selected_debs "$TREE" ${FINAL_SELECTED[@]+"${FINAL_SELECTED[@]}"}
    write_extra_packages "$TREE" ${FINAL_SELECTED[@]+"${FINAL_SELECTED[@]}"}
    rebuild_packages_gz "$TREE"
}

# ---------------------------------------------------------------------------
# Preflight and write.
# ---------------------------------------------------------------------------
preflight_write() {
    [[ -f "$ISO" ]] || die "ISO not found: $ISO"
    ISO_BYTES="$(stat -Lc %s -- "$ISO")" || die "cannot stat ISO: $ISO"
    [[ "$ISO_BYTES" -gt 0 ]] || die "ISO is empty: $ISO"
    [[ -d "$TREE/debs" && -d "$TREE/apps" && -d "$TREE/files" && -d "$TREE/shared" ]] \
        || die "payload tree is incomplete: $TREE"
    [[ -f "$TREE/extra-packages.txt" ]] || die "payload tree missing extra-packages.txt"
    gzip -t "$TREE/debs/Packages.gz" 2>/dev/null \
        || die "payload tree Packages.gz is missing or invalid: $TREE/debs/Packages.gz"
    [[ -f "$SCRIPT_DIR/write-usb.sh" ]] \
        || die "write-usb.sh not found beside this script: $SCRIPT_DIR/write-usb.sh"
    verify_device_identity "payload preflight"

    local tree_bytes required
    tree_bytes="$(dir_bytes "$TREE" L)"
    required=$(( ISO_BYTES + tree_bytes + SIZE_MARGIN ))
    if (( DEV_BYTES < required )); then
        die "target $DEVICE is too small: $(human_size "$DEV_BYTES") available, need ISO $(human_size "$ISO_BYTES") + payload $(human_size "$tree_bytes") + $(human_size "$SIZE_MARGIN") margin = $(human_size "$required")"
    fi
    log "preflight OK: ISO $(human_size "$ISO_BYTES") + payload $(human_size "$tree_bytes") + margin $(human_size "$SIZE_MARGIN") <= $DEVICE $(human_size "$DEV_BYTES")"
    TREE_BYTES="$tree_bytes"
}

confirm_write() {
    [[ "$YES" -eq 1 ]] && return 0
    [[ "$IS_TTY" -eq 1 ]] || die "refusing to write $DEVICE without --yes in non-interactive mode"
    local dev_summary="model: ${DEV_MODEL:-unknown}, serial: ${DEV_SERIAL:-unknown}, size: $(human_size "$DEV_BYTES") ($DEV_BYTES bytes)"
    local msg="About to ERASE ALL DATA on $DEVICE ($dev_summary) and write the replicated Edumintation stick."
    msg="$msg"$'\n'"ISO: $ISO"$'\n'"Payload: $TREE"$'\n'"Selected packages: ${#FINAL_SELECTED[@]}"
    if [[ -n "$PICKER" ]]; then
        compute_dialog_dims
        "$PICKER" --title "Confirm write" --yesno "$msg" 15 "$DIALOG_W" 1>/dev/tty 2>/dev/tty \
            || die "aborted by user"
    else
        printf 'replicate-usb: %s\n' "$msg" >&2
        local ans
        printf 'replicate-usb: Write to %s (%s) and ERASE ALL DATA? [y/N] ' "$DEVICE" "$dev_summary" >&2
        IFS= read -r ans || ans=""
        case "$ans" in
            y|Y|yes|YES) ;;
            *) die "aborted by user" ;;
        esac
    fi
}

print_summary() {
    log "Done. Replicated setup written to $DEVICE"
    log "  target device: $DEVICE ($(human_size "$DEV_BYTES"))"
    log "  ISO: $ISO ($(human_size "$ISO_BYTES"))"
    log "  payload: $(human_size "${TREE_BYTES:-0}") (temporary tree: $TREE)"
    log "  selected packages (${#FINAL_SELECTED[@]}): ${FINAL_SELECTED[*]:-none}"
    if [[ "$NO_SHARED" -eq 0 && -d /srv/shared ]]; then
        log "  shared: cloned /srv/shared"
    else
        log "  shared: base payload shared/ (or empty)"
    fi
    if ((${#FILES_DIRS[@]})); then
        log "  files: ${FILES_DIRS[*]}"
    else
        log "  files: empty"
    fi
}

cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]]; then
        if [[ "${KEEP_WORK:-0}" -eq 1 ]]; then
            log "work tree kept: $WORK_DIR"
        elif [[ "${WRITE_OK:-0}" -eq 1 || "${DRY_RUN:-0}" -eq 1 ]]; then
            rm -rf -- "$WORK_DIR" || true
        else
            printf 'replicate-usb: work tree left for troubleshooting: %s\n' "$WORK_DIR" >&2
        fi
    fi
    exit "$rc"
}

dry_run_report() {
    local selected_bytes_total=0 pkg fdir
    local explicit_selection=0
    [[ "$ALL_PACKAGES" -eq 1 || -n "$PACKAGES_FILE" ]] && explicit_selection=1
    if ((${#FINAL_SELECTED[@]})); then
        selected_bytes_total="$(selected_bytes "${FINAL_SELECTED[@]}")"
    fi
    local total=$(( ISO_BYTES + BASE_PAYLOAD_BYTES + SHARED_BYTES + FILES_BYTES + selected_bytes_total ))

    log "dry-run: artifact verification: ${ARTIFACT_CHECK_RESULT:-not run}"
    log "dry-run: base drift: ${DRIFT_CHANGED_COUNT} version difference(s), ${DRIFT_MISSING_COUNT} missing/removed"

    if ((${#DELTA_PKGS[@]} == 0)); then
        log "dry-run: discovered delta packages: none"
    else
        log "dry-run: discovered delta packages (${#DELTA_PKGS[@]}):"
        for pkg in "${DELTA_PKGS[@]}"; do
            if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 ]]; then
                local size_text deb_note kind=""
                if [[ -n "${DEB_FILE[$pkg]:-}" ]]; then
                    size_text="$(human_size "${DEB_SIZE[$pkg]:-0}")"
                    deb_note="$(basename -- "${DEB_FILE[$pkg]}")"
                else
                    size_text="repack (size unknown)"
                    deb_note="dpkg-repack needed"
                fi
                if is_driver_pkg "$pkg"; then kind=" [driver/firmware]"; fi
                log "  $pkg ${DEB_VER[$pkg]:-?} $size_text [available]$kind ($deb_note)"
            else
                log "  $pkg ${DEB_VER[$pkg]:-${INSTALLED[$pkg]:-?}} [unavailable: ${AVAIL_REASON[$pkg]:-unavailable}]"
            fi
        done
    fi

    local avail_delta_bytes=0
    for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
        if [[ "${AVAILABLE[$pkg]:-0}" -eq 1 && -n "${DEB_FILE[$pkg]:-}" ]]; then
            avail_delta_bytes=$(( avail_delta_bytes + ${DEB_SIZE[$pkg]:-0} ))
        fi
    done

    log "dry-run: computed space:"
    log "  ISO: $(human_size "$ISO_BYTES") ($ISO)"
    log "  base payload: $(human_size "$BASE_PAYLOAD_BYTES") ($PAYLOAD_DIR)"
    if [[ "$explicit_selection" -eq 1 ]]; then
        log "  selected delta packages (${#FINAL_SELECTED[@]}): $(human_size "$selected_bytes_total")"
    else
        log "  selected delta packages: none specified (all available delta debs: $(human_size "$avail_delta_bytes"); pass --packages-file or --all-packages when writing)"
    fi
    log "  shared: $(human_size "$SHARED_BYTES")"
    log "  files: $(human_size "$FILES_BYTES")"
    log "  total: $(human_size "$total") + margin $(human_size "$SIZE_MARGIN") = $(human_size "$(( total + SIZE_MARGIN ))")"
    if [[ -n "$DEVICE" ]]; then
        if (( total + SIZE_MARGIN > DEV_BYTES )); then
            warn "dry-run: does NOT fit on $DEVICE ($(human_size "$DEV_BYTES")): need $(human_size "$(( total + SIZE_MARGIN ))")"
        else
            log "dry-run: fits on $DEVICE ($(human_size "$DEV_BYTES")) with $(human_size "$(( DEV_BYTES - total - SIZE_MARGIN ))") to spare"
        fi
    else
        log "dry-run: no --device supplied; stick capacity comparison skipped"
    fi

    if [[ "$NO_SHARED" -eq 1 ]]; then
        log "dry-run: shared plan: keep base payload shared/ (--no-shared), $(human_size "$SHARED_BYTES")"
    elif [[ -d /srv/shared ]]; then
        log "dry-run: shared plan: clone /srv/shared -> MINT_DATA/shared/, $(human_size "$SHARED_BYTES")"
    elif [[ -d "$PAYLOAD_DIR/shared" ]]; then
        log "dry-run: shared plan: keep base payload shared/ -> MINT_DATA/shared/, $(human_size "$SHARED_BYTES")"
    else
        log "dry-run: shared plan: empty"
    fi

    if ((${#FILES_DIRS[@]})); then
        log "dry-run: files plan: copy into MINT_DATA/files/ (symlinks dereferenced with a warning):"
        for fdir in "${FILES_DIRS[@]}"; do
            [[ -d "$fdir" ]] || die "--files path is not a directory: $fdir"
            warn_symlink_derefs "--files $fdir" "$fdir"
            warn_about_dotfiles "$fdir"
            log "  $fdir ($(human_size "$(dir_bytes "$fdir" L)"))"
        done
    else
        log "dry-run: files plan: empty (pass --files DIR to include files)"
    fi
}

# ---------------------------------------------------------------------------
# Main.
# ---------------------------------------------------------------------------
main() {
    if (($# == 0)); then
        usage
        exit 0
    fi
    parse_args "$@"

    [[ -n "$ISO" ]] || ISO="$(default_iso)"
    [[ -n "$PAYLOAD_DIR" ]] || PAYLOAD_DIR="$RETAINED_DIR/payload"

    [[ -t 0 && -t 1 ]] && IS_TTY=1
    if [[ "$NO_TUI" -eq 0 && "$IS_TTY" -eq 1 ]]; then
        if command -v whiptail >/dev/null 2>&1; then
            PICKER="whiptail"
        elif command -v dialog >/dev/null 2>&1; then
            PICKER="dialog"
        fi
    fi

    require_root
    require_tools

    check_retained_paths

    if [[ "$DRY_RUN" -eq 0 && "$YES" -eq 0 && "$IS_TTY" -eq 0 ]]; then
        die "refusing to write without --yes in non-interactive mode (use --yes, or run on a TTY)"
    fi

    if [[ -n "$DEVICE" ]]; then
        check_device
    elif [[ "$DRY_RUN" -eq 0 ]]; then
        die_usage "--device /dev/sdX is required (try --help)"
    fi

    ISO_BYTES="$(stat -Lc %s -- "$ISO")" || die "cannot stat ISO: $ISO"
    [[ "$ISO_BYTES" -gt 0 ]] || die "ISO is empty: $ISO"

    WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/replicate-usb.XXXXXX")" \
        || die "mktemp failed creating work directory under ${TMPDIR:-/tmp}"
    trap cleanup EXIT

    BASE_PAYLOAD_BYTES="$(compute_payload_base_bytes)"
    SHARED_BYTES="$(compute_shared_bytes)"
    if [[ "$DRY_RUN" -eq 0 ]]; then
        check_work_free_space "$(( BASE_PAYLOAD_BYTES + SHARED_BYTES + SIZE_MARGIN ))" "base payload + shared"
    fi

    verify_retained_artifact
    derive_baseline
    load_installed
    report_drift
    collect_delta_candidates
    discover_debs
    load_missing_deb_controls
    build_candidate_provides

    if [[ "$ALL_PACKAGES" -eq 1 ]]; then
        local pkg
        for pkg in ${DELTA_PKGS[@]+"${DELTA_PKGS[@]}"}; do
            if [[ -z "${DEB_FILE[$pkg]:-}" ]]; then
                log "repacking unavailable delta package without .deb: $pkg (--all-packages)"
                if ! repack_package "$pkg"; then
                    REPACK_FAILED["$pkg"]=1
                    warn "could not repack $pkg; it will be listed unavailable"
                fi
            fi
        done
        build_candidate_provides
    fi

    compute_availability

    BASE_PAYLOAD_BYTES="$(compute_payload_base_bytes)"
    SHARED_BYTES="$(compute_shared_bytes)"
    maybe_prompt_files
    FILES_BYTES="$(compute_files_bytes)"

    if [[ "$ALL_PACKAGES" -eq 1 ]]; then
        select_all_available
        finalize_noninteractive_selection
    elif [[ -n "$PACKAGES_FILE" ]]; then
        read_packages_file_selection
        finalize_noninteractive_selection
    elif [[ "$DRY_RUN" -eq 1 ]]; then
        log "dry-run: no explicit package selection (--packages-file/--all-packages not given)"
    else
        if [[ "$IS_TTY" -ne 1 ]]; then
            die "no explicit package selection and no TTY for interactive selection; pass --packages-file FILE or --all-packages (--yes only skips confirmation prompts)"
        fi
        if [[ -n "$PICKER" ]]; then
            run_tui_chooser
        else
            if [[ "$NO_TUI" -eq 1 ]]; then
                log "using plain prompts (--no-tui)"
            else
                log "whiptail/dialog not found; using plain prompts"
            fi
            plain_chooser
        fi
    fi

    if [[ -z "${FINAL_SELECTED[*]:-}" ]]; then
        log "no delta packages selected; cloned payload contains the base deployment only"
    else
        log "selected delta packages (${#FINAL_SELECTED[@]}): ${FINAL_SELECTED[*]}"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        dry_run_report
        log "dry-run: exiting without building a payload or writing a USB stick"
        return 0
    fi

    local selected_bytes_total=0
    if ((${#FINAL_SELECTED[@]})); then
        selected_bytes_total="$(selected_bytes "${FINAL_SELECTED[@]}")"
    fi
    check_work_free_space "$(( BASE_PAYLOAD_BYTES + SHARED_BYTES + FILES_BYTES + selected_bytes_total + SIZE_MARGIN ))" "payload tree (base + shared + files + selected debs)"

    assemble_payload_tree
    preflight_write
    confirm_write

    # Re-verify the exact device identity after confirmation/wait right before
    # the destructive handoff; write-usb.sh also re-checks under its lock.
    verify_device_identity "immediately before invoking write-usb.sh"
    log "invoking $SCRIPT_DIR/write-usb.sh --device $DEVICE --iso $ISO --payload $TREE --yes"
    if ! "$SCRIPT_DIR/write-usb.sh" --device "$DEVICE" --iso "$ISO" --payload "$TREE" --yes; then
        die "write-usb.sh failed; fix the cause and re-run replicate-usb.sh (work tree left at $TREE)"
    fi
    WRITE_OK=1
    print_summary
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
