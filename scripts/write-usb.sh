#!/usr/bin/env bash
# Write the remastered ISO to a USB stick and add a FAT32 MINT_DATA partition
# in the first free partition slot (usually 3).
#
# MINT_DATA carries the payload (debs/, apps/, files/, shared/), a plain copy
# of the ISO in ISO/<name>.iso, and the replicator tools in tools/
# (write-usb.sh, replicate-usb.sh and edumintation.sh when present in scripts/).
#
# SIZE FLOOR: the target must hold the ISO partitions plus the payload, the ISO
# file copy in MINT_DATA, and a 128 MiB margin. A 16 GB stick is the practical
# minimum; the pre-flight check refuses smaller devices before any write.
#
# PREFLIGHT: before any write the script verifies the payload repo index
# (debs/Packages.gz), required app payloads (verdad/freecad/prusaslicer
# AppImages, calibre and openrocket tarballs), the ISO (/preseed/provision.sh and autoinstall
# boot entry via xorriso), and warns if preseed files or config/packages.list
# are newer than the ISO/payload index it is about to write.
#
# SAFETY: With no arguments (or --help) this script only prints usage and does
# nothing. Writing requires an explicit whole-disk --device /dev/sdX, must run
# as root, and refuses partitions, mounted disks, the host root disk, non-USB
# or non-removable targets, read-only devices, swap devices and too-small
# devices. On a TTY without --yes it shows the device model/serial/size and asks
# for confirmation; when stdin is not a TTY, --yes is required.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

ISO="${ISO:-$PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso}"
PAYLOAD="${PAYLOAD:-$PROJECT_DIR/payload}"
PRESEED_DIR="${PRESEED_DIR:-$PROJECT_DIR/preseed}"
DEVICE=""
YES=0
COPY_PAYLOAD=1
COPIED_REPLICATE=0
COPIED_EDUMINTATION=0

# Device identity captured at validation time and re-verified before every
# destructive step (device nodes can be unplugged/re-enumerated while waiting
# at a prompt or running preflight checks).
DEV_BYTES=""
DEV_MAJMIN=""
DEV_MODEL=""
DEV_SERIAL=""
DEV_WWN=""
DEV_BYID=""
USB_LOCK_DIR=""

usage() {
    cat <<EOF
Usage: $(basename "$0") --device /dev/sdX [--yes] [options]

Write $ISO to a USB whole-disk device and create a MINT_DATA partition in the
first free partition slot (usually 3):
  1. run preflight checks (payload repo index, required app payloads, ISO
     /preseed/provision.sh + autoinstall boot entry, stale-artifact warnings)
  2. dd the hybrid ISO to the device (partitions 1/2 come from the ISO)
  3. append the MINT_DATA partition in the first free slot (usually 3) after
     the ISO, type 0x0c, 1 MiB aligned
  4. mkfs.vfat -F32 -n MINT_DATA on that partition
  5. mount it, copy payload/ (debs/, apps/, files/, shared/), copy the ISO to
     ISO/<name>.iso, and copy the tools to tools/ (write-usb.sh,
     replicate-usb.sh, and edumintation.sh when present)
  6. verify the copied ISO size, Packages.gz, required app dirs and tools,
     then unmount

The target must hold the ISO partitions plus payload/ + the ISO file copy
(~3.1 GB) in MINT_DATA + a 128 MiB margin; 16 GB is the practical floor.

Options:
  --device /dev/sdX   Whole-disk block device to overwrite (REQUIRED, DESTRUCTIVE)
  --yes, -y           Confirm non-interactively (required when stdin is not a
                      TTY; on a TTY without --yes the script prompts after
                      showing device model/serial/size)
  --iso PATH          Remastered ISO (default: $ISO)
  --payload DIR       Payload directory to copy (default: $PAYLOAD)
  --no-copy           Create/format MINT_DATA only and skip copying payload/,
                      ISO/<name>.iso and tools/ (MINT_DATA stays empty)
  -h, --help          Show this help and do nothing

Environment overrides:
  ISO=...             Remastered ISO (default: <repo>/out/linuxmint-22.3-autoinstall.iso)
  PAYLOAD=...         Payload directory to copy (default: <repo>/payload)
  PRESEED_DIR=...     Preseed directory checked for staleness against the ISO
                      (default: <repo>/preseed)
  EDUMINTATION_USB_LOCK_DIR=DIR
                      Directory whose inode is flock(2)-locked read-only (fd 9,
                      no lock file created) to serialize USB writers with
                      sync-to-stick.sh (default: /run/lock; if /run/lock is
                      missing the lock falls back to /tmp, which is shared with
                      any other flock user of /tmp)
  EDUMINTATION_USB_LOCK=DIR|PATH
                      Legacy alias for EDUMINTATION_USB_LOCK_DIR: an existing
                      directory is used directly; a legacy lock-file path uses
                      its parent directory (no lock file is created either way)

Without --device this script refuses to run. When stdin is not a TTY it also
requires --yes; otherwise the device model/serial/size is shown and confirmed
interactively before any write.
EOF
}

die() { echo "write-usb: ERROR: $*" >&2; exit 1; }
usage_die() { echo "write-usb: ERROR: $*" >&2; usage >&2; exit 2; }
info() { echo "write-usb: $*"; }
warn() { echo "write-usb: WARNING: $*" >&2; }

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

# Serialize writers across processes (write-usb.sh, sync-to-stick.sh, etc.).
# The lock is flock(2) on a stable directory inode (default /run/lock), opened
# read-only on fd 9: no lock file is created, truncated, written or chowned, so
# an unprivileged process cannot unlink a separate lock inode out from under
# root and there is no symlink/check-then-open race. Directory entries cannot
# be removed while the directory itself is flocked, and both root and non-root
# writers open the same inode. The fd stays open for the lifetime of the
# process; validation and all destructive operations happen while it is held.
# Fails fast if held.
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
            warn "EDUMINTATION_USB_LOCK=$legacy is a legacy lock-file path; locking its parent directory $dir instead (set EDUMINTATION_USB_LOCK_DIR to choose a directory)"
        fi
    else
        dir="/run/lock"
        if [ ! -d "$dir" ]; then
            warn "lock directory /run/lock is missing; falling back to /tmp (shared with other flock users on this host)"
            dir="/tmp"
        fi
    fi
    { exec 9<"$dir"; } 2>/dev/null \
        || die "cannot open lock directory $dir read-only for USB writer locking"
    if ! flock -n 9; then
        die "another Edumintation writer holds the USB lock on directory $dir; wait for it to finish and retry"
    fi
    USB_LOCK_DIR="$dir"
    info "acquired USB writer lock on directory: $dir"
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

# Re-resolve and re-verify the exact device identity captured earlier, plus
# mounted/holder/swap/read-only state, before any destructive step.
verify_device_identity() {
    local phase="$1" resolved ro majmin model serial wwn byid size
    local mounts holder_conflicts holder_rc swaps
    [ -n "${DEVICE:-}" ] || die "$phase: device path is empty"
    [ -e "$DEVICE" ] || die "$phase: $DEVICE is missing (device unplugged or node changed); aborting"
    resolved="$(realpath -e -- "$DEVICE")" || die "$phase: could not resolve $DEVICE"
    [ "$resolved" = "$DEVICE" ] \
        || die "$phase: device path identity changed: $DEVICE now resolves to $resolved; aborting"
    [ -b "$DEVICE" ] || die "$phase: $DEVICE is no longer a block device; aborting"
    if [ -e "/sys/class/block/$(basename "$DEVICE")/partition" ]; then
        die "$phase: $DEVICE is now a partition, not a whole disk; aborting"
    fi
    ro="$(blockdev --getro "$DEVICE")" || die "$phase: blockdev --getro failed for $DEVICE"
    [ "$ro" = "0" ] || die "$phase: $DEVICE is now read-only; aborting"
    majmin="$(lsblk -dno MAJ:MIN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    [ "$majmin" = "$DEV_MAJMIN" ] \
        || die "$phase: $DEVICE major:minor changed (was '${DEV_MAJMIN}', now '${majmin:-unknown}'); aborting"
    model="$(lsblk -dno MODEL "$DEVICE" 2>/dev/null | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    [ "$model" = "$DEV_MODEL" ] \
        || die "$phase: $DEVICE model changed (was '${DEV_MODEL}', now '${model}'); aborting"
    serial="$(lsblk -dno SERIAL "$DEVICE" 2>/dev/null | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    [ "$serial" = "$DEV_SERIAL" ] \
        || die "$phase: $DEVICE serial changed (was '${DEV_SERIAL}', now '${serial}'); aborting"
    wwn="$(lsblk -dno WWN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    [ "$wwn" = "$DEV_WWN" ] \
        || die "$phase: $DEVICE WWN changed (was '${DEV_WWN}', now '${wwn}'); aborting"
    byid="$(device_by_id_names "$DEVICE")"
    [ "$byid" = "$DEV_BYID" ] \
        || die "$phase: $DEVICE /dev/disk/by-id identity changed (was '${DEV_BYID}', now '${byid}'); aborting"
    size="$(blockdev --getsize64 "$DEVICE")" || die "$phase: blockdev --getsize64 failed for $DEVICE"
    [ "$size" = "$DEV_BYTES" ] \
        || die "$phase: $DEVICE size changed (was $DEV_BYTES bytes, now $size bytes); aborting"
    mounts="$(lsblk -nrpo NAME,MOUNTPOINTS "$DEVICE" 2>/dev/null | awk 'NF>1 && $2!="" {print $1" -> "$2}')" \
        || die "$phase: lsblk failed inspecting mounts on $DEVICE"
    if [ -n "$mounts" ]; then
        printf '%s\n' "$mounts" >&2
        die "$phase: refusing to continue: $DEVICE now has mounted filesystems"
    fi
    holder_rc=0
    holder_conflicts="$(device_holder_conflicts "$DEVICE")" || holder_rc=$?
    if [ "$holder_rc" -eq 2 ]; then
        die "$phase: lsblk failed enumerating block devices on $DEVICE"
    fi
    if [ -n "$holder_conflicts" ]; then
        printf '%s\n' "$holder_conflicts" >&2
        die "$phase: refusing to continue: $DEVICE now has layered block devices or active holders"
    fi
    swaps="$(swapon --show=NAME --noheadings 2>/dev/null)" \
        || die "$phase: swapon --show failed; cannot verify $DEVICE is not in use as swap"
    if grep -q "^${DEVICE}" <<< "$swaps"; then
        die "$phase: refusing to continue: $DEVICE is now in use as swap"
    fi
    info "device identity re-verified ($phase): $DEVICE maj:min=$DEV_MAJMIN model=${DEV_MODEL:-?} serial=${DEV_SERIAL:-?} size=$DEV_BYTES"
}

verify_part_device() {
    local phase="$1" pdev="$2" parent
    [ -b "$pdev" ] || die "$phase: partition device $pdev is missing; aborting"
    parent="$(lsblk -no PKNAME "$pdev" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    if [ -n "$parent" ] && [ "$parent" != "$(basename "$DEVICE")" ]; then
        die "$phase: $pdev belongs to /dev/$parent, not $DEVICE; aborting"
    fi
}

# Validate symlinks reachable from source paths and warn before copying them
# into FAT32. Symlinks to regular files/directories are allowed and will be
# dereferenced (FAT32 cannot store links, so copies contain regular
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

if [ "$#" -eq 0 ]; then
    usage
    exit 0
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        --device)
            if [ "$#" -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then
                usage_die "--device requires a path (got: ${2:-<missing>})"
            fi
            DEVICE="$2"; shift 2 ;;
        --device=*)
            DEVICE="${1#*=}"
            [ -n "$DEVICE" ] || usage_die "--device requires a path"
            shift ;;
        --yes|-y)
            YES=1; shift ;;
        --iso)
            if [ "$#" -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then
                usage_die "--iso requires a path (got: ${2:-<missing>})"
            fi
            ISO="$2"; shift 2 ;;
        --iso=*)
            ISO="${1#*=}"
            [ -n "$ISO" ] || usage_die "--iso requires a path"
            shift ;;
        --payload)
            if [ "$#" -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then
                usage_die "--payload requires a directory (got: ${2:-<missing>})"
            fi
            PAYLOAD="$2"; shift 2 ;;
        --payload=*)
            PAYLOAD="${1#*=}"
            [ -n "$PAYLOAD" ] || usage_die "--payload requires a directory"
            shift ;;
        --no-copy)
            COPY_PAYLOAD=0; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            usage_die "unknown argument: $1" ;;
    esac
done

# Refuse unless an explicit whole-disk device was supplied; when not on a TTY
# require --yes (on a TTY, --yes is optional and confirmation is prompted later
# after showing device model/serial/size).
if [ -z "$DEVICE" ]; then
    echo "write-usb: ERROR: refusing to run without --device /dev/sdX (try --help)" >&2
    exit 2
fi
if [ "$YES" -ne 1 ] && [ ! -t 0 ]; then
    echo "write-usb: ERROR: stdin is not a TTY; refusing to run without --yes (try --help)" >&2
    exit 2
fi

# ---------------------------------------------------------------------------
# Helpers for preflight/post-write validation.
# ---------------------------------------------------------------------------
verify_payload_tree() {
    local root="$1" context="$2"
    [ -d "$root" ] || die "$context: payload directory not found: $root"
    [ -d "$root/debs" ] || die "$context: missing $root/debs (run scripts/refresh-payload.sh)"
    [ -f "$root/debs/Packages.gz" ] || die "$context: missing $root/debs/Packages.gz (run scripts/refresh-payload.sh or sync-to-stick.sh)"
    gzip -t "$root/debs/Packages.gz" 2>/dev/null \
        || die "$context: corrupt $root/debs/Packages.gz (gzip -t failed; re-run scripts/refresh-payload.sh or sync-to-stick.sh)"
    local app
    for app in verdad freecad prusaslicer; do
        if [ ! -d "$root/apps/$app" ] \
            || [ -z "$(find -L "$root/apps/$app" -maxdepth 2 -type f -iname '*.AppImage' -print -quit 2>/dev/null)" ]; then
            die "$context: required app payload missing expected files: $root/apps/$app/*.AppImage (Verdad/FreeCAD/PrusaSlicer each need an AppImage; run scripts/refresh-payload.sh or stage it)"
        fi
    done
    if [ ! -d "$root/apps/calibre" ] \
        || [ -z "$(find -L "$root/apps/calibre" -maxdepth 2 -type f \( -iname '*.txz' -o -iname '*.tar.xz' -o -iname '*.tar.gz' -o -iname '*.tgz' -o -iname '*.tar.bz2' -o -iname '*.tar' \) -print -quit 2>/dev/null)" ]; then
        die "$context: required app payload missing expected files: $root/apps/calibre tarball (*.txz, *.tar.xz, *.tar.gz, *.tgz, *.tar.bz2, *.tar; run scripts/refresh-payload.sh)"
    fi
    if [ ! -d "$root/apps/openrocket" ] \
        || [ -z "$(find -L "$root/apps/openrocket" -maxdepth 2 -type f \( -iname '*.tar.gz' -o -iname '*.tgz' \) -print -quit 2>/dev/null)" ]; then
        die "$context: required app payload missing expected files: $root/apps/openrocket tarball (*.tar.gz, *.tgz; run scripts/refresh-payload.sh)"
    fi
}

validate_iso() {
    local iso_bytes="$1"
    if command -v xorriso >/dev/null 2>&1; then
        local work
        work="$(mktemp -d "${TMPDIR:-/tmp}/mint-write-usb-iso.XXXXXX")" \
            || die "could not create a temporary directory to validate ISO"
        if ! xorriso -indev "$ISO" -osirrox on -extract /preseed/provision.sh "$work/provision.sh" \
                >/dev/null 2>&1 || [ ! -s "$work/provision.sh" ]; then
            rm -rf -- "$work"
            die "ISO validation failed: /preseed/provision.sh is missing or empty in $ISO (is this the remastered ISO? rebuild with scripts/build-iso.sh)"
        fi
        xorriso -indev "$ISO" -osirrox on -extract /boot/grub/grub.cfg "$work/grub.cfg" \
            >/dev/null 2>&1 || true
        xorriso -indev "$ISO" -osirrox on -extract /isolinux/live.cfg "$work/live.cfg" \
            >/dev/null 2>&1 || true
        if ! grep -Eqs 'automatic-ubiquity|file=/cdrom/preseed/mint\.seed' "$work/grub.cfg" "$work/live.cfg"; then
            rm -rf -- "$work"
            die "ISO validation failed: no autoinstall boot entry (automatic-ubiquity / preseed/mint.seed) found in /boot/grub/grub.cfg or /isolinux/live.cfg of $ISO (rebuild with scripts/build-iso.sh)"
        fi
        rm -rf -- "$work"
        info "ISO validation passed (xorriso: /preseed/provision.sh and autoinstall boot entry present)"
    else
        warn "xorriso not found; cannot inspect ISO for /preseed/provision.sh and an autoinstall boot entry (install: sudo apt-get install xorriso)"
        if [ "$iso_bytes" -lt $(( 512 * 1024 * 1024 )) ]; then
            die "ISO is only $iso_bytes bytes; without xorriso this is too small to be a remastered Mint ISO (expected ~3.1 GB). Install xorriso (sudo apt-get install xorriso) or pass the correct --iso PATH"
        fi
        warn "falling back to ISO size check only ($iso_bytes bytes >= 512 MiB); install xorriso for full validation"
    fi
}

check_stale_artifacts() {
    local -a stale=()
    local f
    if [ -d "$PRESEED_DIR" ]; then
        while IFS= read -r f; do
            [ -n "$f" ] && stale+=("preseed file newer than ISO: $f")
        done < <(find "$PRESEED_DIR" -type f -newer "$ISO" -print 2>/dev/null | LC_ALL=C sort)
    else
        warn "PRESEED_DIR does not exist: $PRESEED_DIR; skipping preseed freshness check"
    fi
    if [ "$COPY_PAYLOAD" -eq 1 ] \
        && [ -f "$PROJECT_DIR/config/packages.list" ] \
        && [ -f "$PAYLOAD/debs/Packages.gz" ] \
        && [ "$PROJECT_DIR/config/packages.list" -nt "$PAYLOAD/debs/Packages.gz" ]; then
        stale+=("config/packages.list is newer than $PAYLOAD/debs/Packages.gz (run scripts/refresh-payload.sh)")
    fi
    ((${#stale[@]} > 0)) || return 0
    warn "STALE BUILD ARTIFACTS DETECTED:"
    for f in "${stale[@]}"; do
        warn "  - $f"
    done
    if [ "$YES" -eq 1 ]; then
        warn "--yes supplied: proceeding despite stale build artifacts (rebuild the ISO/payload afterwards if needed)"
    elif [ -t 0 ]; then
        local reply=""
        printf 'write-usb: WARNING: stale build artifacts (see above). Proceed anyway? [y/N] ' >&2
        read -r reply || reply=""
        case "$reply" in
            y|Y|yes|YES) ;;
            *) die "aborted because build artifacts are stale (nothing written)" ;;
        esac
    else
        die "build artifacts are stale and stdin is not a TTY; re-run with --yes to proceed anyway (nothing written)"
    fi
}

# ---------------------------------------------------------------------------
# Safety and prerequisite checks (before touching the device).
# ---------------------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "must be run as root to write a block device and mount"
acquire_usb_lock
case "$DEVICE" in
    /dev/*) ;;
    *) die "--device must be an absolute /dev/... block device path" ;;
esac
command -v realpath >/dev/null 2>&1 || die "realpath is required (install: sudo apt-get install coreutils)"
[ -e "$DEVICE" ] || die "$DEVICE does not exist"
DEVICE="$(realpath -e -- "$DEVICE")" || die "could not resolve $DEVICE"
[ -b "$DEVICE" ] || die "$DEVICE is not a block device"
if [ -e "/sys/class/block/$(basename "$DEVICE")/partition" ]; then
    die "$DEVICE is a partition; pass the whole disk (e.g. /dev/sdb, not /dev/sdb1)"
fi
RO="$(blockdev --getro "$DEVICE")" || die "blockdev --getro failed for $DEVICE"
[ "$RO" = "0" ] || die "$DEVICE is read-only"
DEV_BYTES="$(blockdev --getsize64 "$DEVICE")" \
    || die "blockdev --getsize64 failed for $DEVICE"
[[ "$DEV_BYTES" =~ ^[0-9]+$ ]] || die "could not determine size of $DEVICE"

# Refuse non-removable, non-USB disks (an unmounted internal disk must not pass).
DISK_NAME="$(basename "$DEVICE")"
REMOVABLE="0"
if [ -r "/sys/block/$DISK_NAME/removable" ]; then
    REMOVABLE="$(cat "/sys/block/$DISK_NAME/removable" 2>/dev/null || echo 0)"
fi
TRANSPORT=""
if command -v lsblk >/dev/null 2>&1; then
    TRANSPORT="$(lsblk -dno TRAN "$DEVICE" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
fi
if [ "$TRANSPORT" != "usb" ] && command -v udevadm >/dev/null 2>&1; then
    UDEV_BUS="$(udevadm info --query=property --name="$DEVICE" 2>/dev/null | sed -n 's/^ID_BUS=//p' | head -n 1 || true)"
    if [ -n "$UDEV_BUS" ]; then
        TRANSPORT="$UDEV_BUS"
    fi
fi
if [ "$REMOVABLE" != "1" ] && [ "$TRANSPORT" != "usb" ]; then
    die "refusing to overwrite $DEVICE: not a removable/USB device (removable=$REMOVABLE, transport=${TRANSPORT:-unknown})"
fi

# Refuse the disk hosting /.
ROOT_SRC="$(findmnt -n -o SOURCE / 2>/dev/null)" \
    || die "findmnt failed resolving the root filesystem source; cannot verify $DEVICE is not the host root disk"
ROOT_DISK=""
if [ -n "$ROOT_SRC" ] && [ -b "$ROOT_SRC" ]; then
    ROOT_DISK="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -1 || true)"
    [ -n "$ROOT_DISK" ] || ROOT_DISK="$(basename "$ROOT_SRC")"
fi
if [ -n "$ROOT_DISK" ] && [ "/dev/$ROOT_DISK" = "$DEVICE" ]; then
    die "refusing to overwrite $DEVICE: it hosts the running root filesystem"
fi

# Refuse if any partition/device on the target is mounted or used as swap.
MOUNTS="$(lsblk -nrpo NAME,MOUNTPOINTS "$DEVICE" 2>/dev/null | awk 'NF>1 && $2!="" {print $1" -> "$2}')" \
    || die "lsblk failed inspecting mounts on $DEVICE"
if [ -n "$MOUNTS" ]; then
    echo "$MOUNTS" >&2
    die "refusing to overwrite $DEVICE: it has mounted filesystems"
fi
# Refuse layered block devices (LVM/dm-crypt/RAID/multipath) even when
# unmounted; writing the raw disk would destroy active mappings/arrays.
HOLDER_RC=0
HOLDER_CONFLICTS="$(device_holder_conflicts "$DEVICE")" || HOLDER_RC=$?
if [ "$HOLDER_RC" -eq 2 ]; then
    die "lsblk failed enumerating block devices on $DEVICE"
fi
if [ -n "$HOLDER_CONFLICTS" ]; then
    echo "$HOLDER_CONFLICTS" >&2
    die "refusing to overwrite $DEVICE: it has layered block devices or active holders (LVM/dm-crypt/RAID/multipath)"
fi
SWAPS="$(swapon --show=NAME --noheadings 2>/dev/null)" \
    || die "swapon --show failed; cannot verify $DEVICE is not in use as swap"
if grep -q "^${DEVICE}" <<< "$SWAPS"; then
    die "refusing to overwrite $DEVICE: it is in use as swap"
fi
capture_device_identity

command -v sfdisk >/dev/null 2>&1 || die "sfdisk is required (install: sudo apt-get install util-linux)"
command -v mkfs.vfat >/dev/null 2>&1 || die "mkfs.vfat is required (install: sudo apt-get install dosfstools)"
command -v python3 >/dev/null 2>&1 || die "python3 is required (install: sudo apt-get install python3)"
command -v lsblk >/dev/null 2>&1 || die "lsblk is required (install: sudo apt-get install util-linux)"
command -v blockdev >/dev/null 2>&1 || die "blockdev is required (install: sudo apt-get install util-linux)"
command -v findmnt >/dev/null 2>&1 || die "findmnt is required (install: sudo apt-get install util-linux)"
command -v gzip >/dev/null 2>&1 || die "gzip is required to verify payload/debs/Packages.gz (install: sudo apt-get install gzip)"
command -v rsync >/dev/null 2>&1 || command -v cp >/dev/null 2>&1 || die "rsync or cp is required (install: sudo apt-get install rsync)"

[ -f "$ISO" ] || die "ISO not found: $ISO"
ISO_BYTES="$(stat -Lc %s -- "$ISO")" || die "cannot stat ISO: $ISO"
ISO_NAME="$(basename -- "$ISO")"
MIN_ISO_BYTES=$(( 1024 * 1024 ))
[ "$ISO_BYTES" -ge "$MIN_ISO_BYTES" ] \
    || die "ISO is too small to be a hybrid image: $ISO ($ISO_BYTES bytes, need at least $MIN_ISO_BYTES)"
ISO_PTABLE="$(sfdisk -d "$ISO")" \
    || die "ISO has no parseable hybrid partition table (sfdisk -d failed): $ISO"
grep -Eq ':[[:space:]]*start=' <<< "$ISO_PTABLE" \
    || die "ISO hybrid partition table contains no partitions: $ISO"
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    [ -d "$PAYLOAD" ] || die "payload directory not found: $PAYLOAD (use --no-copy to skip)"
    warn_symlink_derefs "payload preflight" "$PAYLOAD"
    verify_payload_tree "$PAYLOAD" "payload preflight"
fi
validate_iso "$ISO_BYTES"
check_stale_artifacts

# ---------------------------------------------------------------------------
# Pick partition number: first slot (1..4) free in both MBR and GPT tables.
# This replaces the old hardcoded partition 3 assumption.
# ---------------------------------------------------------------------------
PART_NUM="$(python3 - "$ISO" <<'PY'
import struct
import sys

path = sys.argv[1]
with open(path, 'rb') as f:
    mbr = f.read(512)
    if len(mbr) < 512 or mbr[510:512] != b'\x55\xaa':
        raise SystemExit('ISO has no valid MBR signature')
    used_mbr = set()
    for n in range(1, 5):
        e = mbr[446 + 16 * (n - 1):446 + 16 * n]
        if any(e):
            used_mbr.add(n)
    f.seek(512)
    hdr = f.read(512)
    has_gpt = len(hdr) >= 512 and hdr[:8] == b'EFI PART'
    used_gpt = set()
    nent = 0
    if has_gpt:
        entlba = struct.unpack('<Q', hdr[72:80])[0]
        nent = struct.unpack('<I', hdr[80:84])[0]
        entsz = struct.unpack('<I', hdr[84:88])[0]
        if nent > 4096 or entsz < 128 or entsz > 4096:
            raise SystemExit('ISO GPT header has implausible entry geometry')
        f.seek(entlba * 512)
        arr = f.read(nent * entsz)
        if len(arr) < nent * entsz:
            raise SystemExit('ISO GPT entry array is truncated')
        for i in range(nent):
            if any(arr[i * entsz:i * entsz + 16]):
                used_gpt.add(i + 1)
    for n in range(1, 5):
        if n in used_mbr:
            continue
        if has_gpt and (n in used_gpt or n > nent):
            continue
        print(n)
        break
    else:
        raise SystemExit('no free partition slot among MBR/GPT partitions 1..4')
PY
)" || die "cannot allocate a free partition slot for MINT_DATA in $ISO"
case "$PART_NUM" in
    [1-4]) ;;
    *) die "unexpected partition number selected: '$PART_NUM'" ;;
esac

# ---------------------------------------------------------------------------
# Compute MINT_DATA start: after the ISO / its last partition, 1 MiB aligned.
# ---------------------------------------------------------------------------
ISO_SECTORS=$(( (ISO_BYTES + 511) / 512 ))
MAX_END=0
while IFS= read -r line; do
    start="$(sed -n 's/.*start=[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$line")"
    size="$(sed -n 's/.*size=[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$line")"
    [ -n "$start" ] && [ -n "$size" ] || continue
    end=$(( start + size ))
    [ "$end" -gt "$MAX_END" ] && MAX_END="$end"
done < <(printf '%s\n' "$ISO_PTABLE" | grep -E ':[[:space:]]*start=' || true)

END_SECTOR="$ISO_SECTORS"
[ "$MAX_END" -gt "$END_SECTOR" ] && END_SECTOR="$MAX_END"
START_SECTOR=$(( (END_SECTOR + 2047) / 2048 * 2048 ))

REQUIRED_BYTES=$(( START_SECTOR * 512 + 64 * 1024 * 1024 ))
if [ "$DEV_BYTES" -lt "$REQUIRED_BYTES" ]; then
    die "$DEVICE is too small: ${DEV_BYTES} bytes, need at least ${REQUIRED_BYTES} bytes for ISO + MINT_DATA"
fi

# Pre-flight free-space check for MINT_DATA before the destructive dd:
# available bytes after the ISO partitions must cover the ISO file copy
# (ISO_BYTES, written into MINT_DATA/ISO/), the payload directory, and a
# 128 MiB margin. A 16 GB stick is the practical floor.
MINT_AVAIL_BYTES=$(( DEV_BYTES - START_SECTOR * 512 ))
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    PAYLOAD_BYTES="$(du -sbL -- "$PAYLOAD" | awk '{print $1}')" \
        || die "du failed sizing payload directory: $PAYLOAD"
    MINT_REQUIRED_BYTES=$(( ISO_BYTES + PAYLOAD_BYTES + 128 * 1024 * 1024 ))
    if [ "$MINT_AVAIL_BYTES" -lt "$MINT_REQUIRED_BYTES" ]; then
        die "$DEVICE is too small for MINT_DATA: ${MINT_AVAIL_BYTES} bytes available after the ISO, need at least ${MINT_REQUIRED_BYTES} bytes for ISO copy (${ISO_BYTES}) + payload (${PAYLOAD_BYTES}) + 128 MiB margin (16 GB stick is the practical floor)"
    fi
fi

# Partition device node for the chosen partition number (sdX3, mmcblk0p3, ...).
case "$DEVICE" in
    *[0-9]) PART_DEV="${DEVICE}p${PART_NUM}" ;;
    *)      PART_DEV="${DEVICE}${PART_NUM}" ;;
esac

DISK_INFO="$(lsblk -dno NAME,MODEL,SERIAL,SIZE "$DEVICE" 2>/dev/null | head -n 1 | sed 's/[[:space:]]\+/ /g' || true)"

echo
info "About to DESTROY all data on: $DEVICE"
info "  Disk (name/model/serial/size): ${DISK_INFO:-unknown}"
info "  ISO:              $ISO ($ISO_BYTES bytes, $ISO_SECTORS sectors)"
info "  Device size:      $DEV_BYTES bytes"
info "  Partition:        $PART_NUM (start sector $START_SECTOR, 1 MiB aligned, type 0x0c)"
info "  MINT_DATA device: $PART_DEV (mkfs.vfat -F32 -n MINT_DATA)"
echo

if [ "$COPY_PAYLOAD" -eq 1 ]; then
    info "  Payload:          $PAYLOAD -> $PART_DEV/ (plus ISO/$ISO_NAME and tools/)"
else
    info "  Payload:          skipped (--no-copy: MINT_DATA will be empty; no payload/, ISO/ or tools/)"
fi
echo

if [ "$YES" -ne 1 ]; then
    if [ -t 0 ]; then
        CONFIRM_REPLY=""
        printf 'write-usb: Type "yes" to permanently ERASE %s (%s) and write the installer: ' \
            "$DEVICE" "${DISK_INFO:-unknown}" >&2
        read -r CONFIRM_REPLY || CONFIRM_REPLY=""
        case "$CONFIRM_REPLY" in
            yes|YES|y|Y) ;;
            *) die "aborted by user (nothing written)" ;;
        esac
    else
        die "stdin is not a TTY; re-run with --yes to confirm erasing $DEVICE"
    fi
else
    info "  Confirmation:     --yes supplied (proceeding non-interactively)"
fi

MNT=""
cleanup() {
    rc=$?
    if [ -n "$MNT" ] && mountpoint -q "$MNT" 2>/dev/null; then
        sync || true
        umount "$MNT" || true
    fi
    [ -n "$MNT" ] && rmdir "$MNT" 2>/dev/null || true
    return $rc
}
trap cleanup EXIT

# Re-verify after any interactive prompt/wait (stale-artifact prompt and
# device confirmation) before the first destructive write.
verify_device_identity "after confirmation, before writing ISO (dd)"

# ---------------------------------------------------------------------------
# 1. Write ISO.
# ---------------------------------------------------------------------------
info "Writing ISO to $DEVICE with dd"
dd if="$ISO" of="$DEVICE" bs=4M conv=fsync status=progress \
    || die "dd failed writing $ISO to $DEVICE; device is partially written — fix the cause and re-run write-usb.sh to retry"
sync

# ---------------------------------------------------------------------------
# 2. Add MINT_DATA partition (MBR type 0x0c + matching GPT entry) after the ISO.
# ---------------------------------------------------------------------------
verify_device_identity "before adding MINT_DATA partition"
info "Adding partition $PART_NUM at sector $START_SECTOR (type 0x0c)"
DEV_TOTAL_SECTORS=$(( DEV_BYTES / 512 ))
python3 - "$DEVICE" "$START_SECTOR" "$DEV_TOTAL_SECTORS" "$PART_NUM" <<'PY' \
    || die "failed to add partition $PART_NUM to $DEVICE"
import os
import struct
import sys
import uuid
import zlib

dev = sys.argv[1]
part_start = int(sys.argv[2])
total_sectors = int(sys.argv[3])
part_num = int(sys.argv[4])
if not 1 <= part_num <= 4:
    raise SystemExit(f'write-usb: ERROR: invalid partition number {part_num}')

fd = os.open(dev, os.O_RDWR)
try:
    if total_sectors <= 0:
        total_sectors = os.lseek(fd, 0, os.SEEK_END) // 512

    def pread(lba, n):
        return os.pread(fd, n, lba * 512)

    def pwrite(lba, data):
        return os.pwrite(fd, data, lba * 512)

    def die(msg):
        raise SystemExit(f'write-usb: ERROR: {msg}')

    def chs(lba):
        cyl = lba // (255 * 63)
        if cyl > 1023:
            return b'\xfe\xff\xff'
        head = (lba // 63) % 255
        sec = lba % 63 + 1
        return bytes((head, ((cyl >> 2) & 0xc0) | sec, cyl & 0xff))

    mbr = bytearray(pread(0, 512))
    if len(mbr) < 512 or mbr[510:512] != b'\x55\xaa':
        die('no valid MBR signature on device')
    entry_off = 446 + 16 * (part_num - 1)
    if any(mbr[entry_off:entry_off + 16]):
        die(f'MBR partition slot {part_num} is already in use')

    hdr = pread(1, 512)
    has_gpt = len(hdr) >= 512 and hdr[:8] == b'EFI PART'
    if has_gpt:
        hsz = struct.unpack('<I', hdr[12:16])[0]
        h = bytearray(hdr[:hsz])
        cur, alt, first_usable, last_usable, diskguid, entlba, nent, entsz, entcrc = \
            struct.unpack('<QQQQ16sQIII', h[24:92])
        if part_num > nent:
            die(f'GPT has no entry for partition {part_num} (only {nent} entries)')
        arr = bytearray(pread(entlba, nent * entsz))
        idx = part_num - 1
        if any(arr[idx * entsz:idx * entsz + 16]):
            die(f'GPT partition entry {part_num} is already in use')

        ent_sectors = (nent * entsz + 511) // 512
        backup_ent_lba = total_sectors - 1 - ent_sectors
        backup_hdr_lba = total_sectors - 1
        # The backup entry array starts at backup_ent_lba, so the last usable
        # sector is the one immediately before it.
        new_last_usable = backup_ent_lba - 1
        if part_start > new_last_usable:
            die(f'partition start {part_start} is beyond the GPT usable area (last {new_last_usable})')
        end_lba = ((new_last_usable + 1) // 2048) * 2048 - 1
        if end_lba < part_start:
            end_lba = new_last_usable

        typeguid = None
        for i in range(nent):
            if any(arr[i * entsz:i * entsz + 16]):
                typeguid = bytes(arr[i * entsz:i * entsz + 16])
                break
        if typeguid is None:
            # Microsoft basic data GUID, stored in GPT byte order.
            typeguid = uuid.UUID('ebd0a0a2-b9e5-4433-87c0-68b6b72699c7').bytes_le
        pguid = uuid.uuid4().bytes_le
        name = 'MINT_DATA'.encode('utf-16le')
        if entsz < 56 + len(name):
            die(f'GPT entry size {entsz} is too small for the partition name')
        entry = typeguid + pguid + struct.pack('<QQQ', part_start, end_lba, 0) + \
            name + b'\0' * (entsz - 56 - len(name))
        arr[idx * entsz:idx * entsz + entsz] = entry
        entcrc = zlib.crc32(bytes(arr)) & 0xffffffff

        def fix_header(buf, my_lba, alt_lba, entry_lba, last_usable):
            b = bytearray(buf)
            struct.pack_into('<QQQQ', b, 24, my_lba, alt_lba, first_usable, last_usable)
            struct.pack_into('<Q', b, 72, entry_lba)
            struct.pack_into('<I', b, 88, entcrc)
            struct.pack_into('<I', b, 16, 0)
            crc = zlib.crc32(bytes(b[:hsz])) & 0xffffffff
            struct.pack_into('<I', b, 16, crc)
            return bytes(b)

        primary = fix_header(h, 1, backup_hdr_lba, entlba, new_last_usable)
        backup = fix_header(h, backup_hdr_lba, 1, backup_ent_lba, new_last_usable)

        pwrite(entlba, bytes(arr))
        pwrite(1, primary)
        pwrite(backup_ent_lba, bytes(arr))
        pwrite(backup_hdr_lba, backup)
    else:
        print('write-usb: no GPT header on device; keeping MBR partition table only')
        if part_start > total_sectors - 1:
            die(f'partition start {part_start} is beyond the end of the device')
        end_lba = total_sectors - 1

    size_sectors = end_lba - part_start + 1
    if end_lba > 0xffffffff or size_sectors > 0xffffffff:
        die('MINT_DATA partition exceeds the 32-bit MBR limit')
    mbr[entry_off:entry_off + 16] = struct.pack(
        '<B3sB3sII', 0, chs(part_start), 0x0c, chs(end_lba), part_start, size_sectors)
    pwrite(0, bytes(mbr))
    os.fsync(fd)
    if has_gpt:
        print(f'write-usb: partition {part_num} added to MBR+GPT ({part_start}..{end_lba})')
    else:
        print(f'write-usb: partition {part_num} added to MBR ({part_start}..{end_lba})')
finally:
    os.close(fd)
PY

blockdev --rereadpt "$DEVICE" 2>/dev/null || partprobe "$DEVICE" 2>/dev/null || true
udevadm settle 2>/dev/null || true

for _ in $(seq 1 20); do
    [ -b "$PART_DEV" ] && break
    sleep 0.5
done
[ -b "$PART_DEV" ] || die "partition device $PART_DEV did not appear after partition table update; re-plug the USB stick or run 'partprobe $DEVICE', then re-run write-usb.sh"

# ---------------------------------------------------------------------------
# 3. Format MINT_DATA FAT32.
# ---------------------------------------------------------------------------
verify_device_identity "before formatting MINT_DATA (mkfs.vfat)"
verify_part_device "before formatting MINT_DATA (mkfs.vfat)" "$PART_DEV"
info "Creating FAT32 filesystem MINT_DATA on $PART_DEV"
mkfs.vfat -F32 -n MINT_DATA "$PART_DEV" \
    || die "mkfs.vfat failed creating MINT_DATA on $PART_DEV (ISO is already written; check 'dmesg | tail' and re-run write-usb.sh)"

# ---------------------------------------------------------------------------
# 4. Mount and copy payload/.
# ---------------------------------------------------------------------------
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    verify_device_identity "before mounting MINT_DATA and copying payload"
    verify_part_device "before mounting MINT_DATA and copying payload" "$PART_DEV"
    warn_symlink_derefs "payload copy" "$PAYLOAD"
    MNT="$(mktemp -d "${TMPDIR:-/tmp}/mint-data.XXXXXX")"
    info "Mounting $PART_DEV at $MNT"
    mount "$PART_DEV" "$MNT" \
        || die "failed to mount $PART_DEV at $MNT (check 'dmesg | tail' for the filesystem error)"
    mkdir -p "$MNT/debs" "$MNT/apps" "$MNT/files" "$MNT/shared" "$MNT/ISO" "$MNT/tools" \
        || die "failed to create debs/apps/files/shared/ISO/tools directories in $MNT (check free space on $PART_DEV)"
    info "Copying payload from $PAYLOAD"
    # FAT32 has no symlinks/permissions: dereference symlinks (validated and
    # warned about above) so targets land as regular files/directories, and
    # don't copy modes.
    if command -v rsync >/dev/null 2>&1; then
        rsync -rtL --no-owner --no-group --no-perms --modify-window=2 "$PAYLOAD"/ "$MNT"/ \
            || die "rsync failed copying payload $PAYLOAD -> $PART_DEV (check free space on MINT_DATA; payload may be incomplete)"
    else
        cp -rL --no-preserve=mode,ownership "$PAYLOAD"/. "$MNT"/ \
            || die "cp failed copying payload $PAYLOAD -> $PART_DEV (check free space on MINT_DATA; payload may be incomplete)"
    fi
    info "Copying ISO to $MNT/ISO/$ISO_NAME"
    cp -- "$ISO" "$MNT/ISO/$ISO_NAME" \
        || die "cp failed copying ISO $ISO -> $PART_DEV/ISO/$ISO_NAME (check free space on MINT_DATA)"
    [ -f "$MNT/ISO/$ISO_NAME" ] \
        || die "ISO copy missing after cp: $PART_DEV/ISO/$ISO_NAME"
    ISO_COPY_BYTES="$(stat -c %s -- "$MNT/ISO/$ISO_NAME")" \
        || die "cannot stat ISO copy: $MNT/ISO/$ISO_NAME"
    [ "$ISO_COPY_BYTES" -eq "$ISO_BYTES" ] \
        || die "ISO copy size mismatch on $PART_DEV: got $ISO_COPY_BYTES bytes, expected $ISO_BYTES"
    info "Copying replicator tools from $SCRIPT_DIR to $MNT/tools"
    cp -- "$SCRIPT_DIR/write-usb.sh" "$MNT/tools/write-usb.sh" \
        || die "cp failed copying $SCRIPT_DIR/write-usb.sh -> $PART_DEV/tools/"
    chmod +x "$MNT/tools/write-usb.sh" 2>/dev/null \
        || info "NOTE: could not chmod +x $PART_DEV/tools/write-usb.sh (FAT32 ignores POSIX modes)"
    if [ -f "$SCRIPT_DIR/replicate-usb.sh" ]; then
        cp -- "$SCRIPT_DIR/replicate-usb.sh" "$MNT/tools/replicate-usb.sh" \
            || die "cp failed copying $SCRIPT_DIR/replicate-usb.sh -> $PART_DEV/tools/"
        COPIED_REPLICATE=1
        chmod +x "$MNT/tools/replicate-usb.sh" 2>/dev/null \
            || info "NOTE: could not chmod +x $PART_DEV/tools/replicate-usb.sh (FAT32 ignores POSIX modes)"
    else
        warn "$SCRIPT_DIR/replicate-usb.sh not found; MINT_DATA/tools/ will lack the replicator"
    fi
    if [ -f "$SCRIPT_DIR/edumintation.sh" ]; then
        cp -- "$SCRIPT_DIR/edumintation.sh" "$MNT/tools/edumintation.sh" \
            || die "cp failed copying $SCRIPT_DIR/edumintation.sh -> $PART_DEV/tools/"
        COPIED_EDUMINTATION=1
        chmod +x "$MNT/tools/edumintation.sh" 2>/dev/null \
            || info "NOTE: could not chmod +x $PART_DEV/tools/edumintation.sh (FAT32 ignores POSIX modes)"
    else
        info "note: $SCRIPT_DIR/edumintation.sh not present; not copied to tools/"
    fi

    info "Verifying copied payload, ISO and tools on $PART_DEV"
    verify_payload_tree "$MNT" "post-write verification"
    [ -f "$MNT/ISO/$ISO_NAME" ] \
        || die "post-write verification failed: $PART_DEV/ISO/$ISO_NAME is missing"
    [ "$(stat -c %s -- "$MNT/ISO/$ISO_NAME" 2>/dev/null || echo 0)" -eq "$ISO_BYTES" ] \
        || die "post-write verification failed: ISO copy size mismatch on $PART_DEV/ISO/$ISO_NAME"
    [ -f "$MNT/tools/write-usb.sh" ] \
        || die "post-write verification failed: $PART_DEV/tools/write-usb.sh is missing"
    if [ "$COPIED_REPLICATE" -eq 1 ]; then
        [ -f "$MNT/tools/replicate-usb.sh" ] \
            || die "post-write verification failed: $PART_DEV/tools/replicate-usb.sh is missing"
    fi
    if [ "$COPIED_EDUMINTATION" -eq 1 ]; then
        [ -f "$MNT/tools/edumintation.sh" ] \
            || die "post-write verification failed: $PART_DEV/tools/edumintation.sh is missing"
    fi
    sync
    umount "$MNT" \
        || die "failed to unmount $MNT; payload writes may not be flushed to $PART_DEV (run sync, then unmount $PART_DEV)"
    rmdir "$MNT" 2>/dev/null || true
    MNT=""
fi

sync
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    info "Done. Device $DEVICE now has: ISO partitions 1/2 and partition $PART_NUM (MINT_DATA)."
    info "Note: the ISO runs from partition 1/2; MINT_DATA is mounted by label at install time."
    tools_copied="tools/write-usb.sh"
    [ "$COPIED_REPLICATE" -eq 1 ] && tools_copied="$tools_copied, tools/replicate-usb.sh"
    [ "$COPIED_EDUMINTATION" -eq 1 ] && tools_copied="$tools_copied, tools/edumintation.sh"
    info "MINT_DATA ($PART_DEV) contains: payload/ (debs/, apps/, files/, shared/), ISO/$ISO_NAME, and $tools_copied."
else
    info "Done. Device $DEVICE now has: ISO partitions 1/2 and partition $PART_NUM (MINT_DATA)."
    info "MINT_DATA ($PART_DEV) is an empty FAT32 filesystem: --no-copy skipped payload/, ISO/ and tools/."
fi
