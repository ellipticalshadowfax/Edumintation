#!/usr/bin/env bash
# Write the remastered ISO to a USB stick and add a FAT32 MINT_DATA partition 3.
#
# SAFETY: With no arguments (or --help) this script only prints usage and does
# nothing. Writing requires BOTH an explicit whole-disk --device /dev/sdX and
# --yes, must run as root, and refuses mounted disks or the host root disk.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

ISO="${ISO:-$PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso}"
PAYLOAD="${PAYLOAD:-$PROJECT_DIR/payload}"
DEVICE=""
YES=0
COPY_PAYLOAD=1

usage() {
    cat <<EOF
Usage: $(basename "$0") --device /dev/sdX --yes [options]

Write $ISO to a USB whole-disk device and create partition 3 labelled MINT_DATA:
  1. dd the hybrid ISO to the device (partitions 1/2 come from the ISO)
  2. append partition 3 after the ISO, type 0x0c, 1 MiB aligned
  3. mkfs.vfat -F32 -n MINT_DATA on partition 3
  4. mount it and copy payload/ (debs/, apps/, files/)

Options:
  --device /dev/sdX   Whole-disk block device to overwrite (REQUIRED, DESTRUCTIVE)
  --yes               Confirm you really want to erase that device (REQUIRED)
  --iso PATH          Remastered ISO (default: $ISO)
  --payload DIR       Payload directory to copy (default: $PAYLOAD)
  --no-copy           Create/format MINT_DATA but skip copying payload/
  -h, --help          Show this help and do nothing

Without --device and --yes this script is a no-op.
EOF
}

die() { echo "write-usb: ERROR: $*" >&2; exit 1; }
info() { echo "write-usb: $*"; }

if [ "$#" -eq 0 ]; then
    usage
    exit 0
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        --device)
            [ "$#" -ge 2 ] || die "--device needs a value"
            DEVICE="$2"; shift 2 ;;
        --device=*)
            DEVICE="${1#*=}"; shift ;;
        --yes|-y)
            YES=1; shift ;;
        --iso)
            [ "$#" -ge 2 ] || die "--iso needs a value"
            ISO="$2"; shift 2 ;;
        --iso=*)
            ISO="${1#*=}"; shift ;;
        --payload)
            [ "$#" -ge 2 ] || die "--payload needs a value"
            PAYLOAD="$2"; shift 2 ;;
        --payload=*)
            PAYLOAD="${1#*=}"; shift ;;
        --no-copy)
            COPY_PAYLOAD=0; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            usage >&2
            die "unknown argument: $1" ;;
    esac
done

# No-op unless both required flags were supplied.
if [ -z "$DEVICE" ] || [ "$YES" -ne 1 ]; then
    usage
    echo >&2
    [ -z "$DEVICE" ] && echo "write-usb: refusing to run without --device /dev/sdX" >&2
    [ "$YES" -ne 1 ] && echo "write-usb: refusing to run without --yes" >&2
    exit 2
fi

# ---------------------------------------------------------------------------
# Safety and prerequisite checks (before touching the device).
# ---------------------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "must be run as root to write a block device and mount"
case "$DEVICE" in
    /dev/*) ;;
    *) die "--device must be an absolute /dev/... block device path" ;;
esac
[ -b "$DEVICE" ] || die "$DEVICE is not a block device"
if [ -e "/sys/class/block/$(basename "$DEVICE")/partition" ]; then
    die "$DEVICE is a partition; pass the whole disk (e.g. /dev/sdb, not /dev/sdb1)"
fi
[ "$(blockdev --getro "$DEVICE")" = "0" ] || die "$DEVICE is read-only"

# Refuse the disk hosting /.
ROOT_SRC="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
ROOT_DISK=""
if [ -n "$ROOT_SRC" ] && [ -b "$ROOT_SRC" ]; then
    ROOT_DISK="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -1 || true)"
fi
if [ -n "$ROOT_DISK" ] && [ "/dev/$ROOT_DISK" = "$DEVICE" ]; then
    die "refusing to overwrite $DEVICE: it hosts the running root filesystem"
fi

# Refuse if any partition/device on the target is mounted or used as swap.
MOUNTS="$(lsblk -nrpo NAME,MOUNTPOINTS "$DEVICE" 2>/dev/null | awk 'NF>1 && $2!="" {print $1" -> "$2}')"
if [ -n "$MOUNTS" ]; then
    echo "$MOUNTS" >&2
    die "refusing to overwrite $DEVICE: it has mounted filesystems"
fi
if swapon --show=NAME --noheadings 2>/dev/null | grep -q "^${DEVICE}"; then
    die "refusing to overwrite $DEVICE: it is in use as swap"
fi

[ -f "$ISO" ] || die "ISO not found: $ISO"
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    [ -d "$PAYLOAD" ] || die "payload directory not found: $PAYLOAD (use --no-copy to skip)"
fi

command -v sfdisk >/dev/null 2>&1 || die "sfdisk is required"
command -v mkfs.vfat >/dev/null 2>&1 || die "mkfs.vfat is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v rsync >/dev/null 2>&1 || command -v cp >/dev/null 2>&1 || die "rsync or cp is required"

# ---------------------------------------------------------------------------
# Compute partition 3 start: after the ISO / its last partition, 1 MiB aligned.
# ---------------------------------------------------------------------------
ISO_BYTES="$(stat -c %s "$ISO")"
ISO_SECTORS=$(( (ISO_BYTES + 511) / 512 ))
MAX_END=0
while IFS= read -r line; do
    start="$(sed -n 's/.*start=[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$line")"
    size="$(sed -n 's/.*size=[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$line")"
    [ -n "$start" ] && [ -n "$size" ] || continue
    end=$(( start + size ))
    [ "$end" -gt "$MAX_END" ] && MAX_END="$end"
done < <(sfdisk -d "$ISO" 2>/dev/null | grep -E ':[[:space:]]*start=' || true)

END_SECTOR="$ISO_SECTORS"
[ "$MAX_END" -gt "$END_SECTOR" ] && END_SECTOR="$MAX_END"
START_SECTOR=$(( (END_SECTOR + 2047) / 2048 * 2048 ))

DEV_BYTES="$(blockdev --getsize64 "$DEVICE")"
REQUIRED_BYTES=$(( START_SECTOR * 512 + 64 * 1024 * 1024 ))
if [ "$DEV_BYTES" -lt "$REQUIRED_BYTES" ]; then
    die "$DEVICE is too small: ${DEV_BYTES} bytes, need at least ${REQUIRED_BYTES} bytes for ISO + MINT_DATA"
fi

# Partition device node (sdX3, mmcblk0p3, nvme0n1p3, ...).
case "$DEVICE" in
    *[0-9]) PART3="${DEVICE}p3" ;;
    *)      PART3="${DEVICE}3" ;;
esac

echo
info "About to DESTROY all data on: $DEVICE"
info "  ISO:              $ISO ($ISO_BYTES bytes, $ISO_SECTORS sectors)"
info "  Device size:      $DEV_BYTES bytes"
info "  Partition 3:      start sector $START_SECTOR (1 MiB aligned), type 0x0c"
info "  MINT_DATA device: $PART3 (mkfs.vfat -F32 -n MINT_DATA)"
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    info "  Payload:          $PAYLOAD -> $PART3/"
else
    info "  Payload:          skipped (--no-copy)"
fi
echo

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

# ---------------------------------------------------------------------------
# 1. Write ISO.
# ---------------------------------------------------------------------------
info "Writing ISO to $DEVICE with dd"
dd if="$ISO" of="$DEVICE" bs=4M conv=fsync status=progress
sync

# ---------------------------------------------------------------------------
# 2. Add partition 3 (MBR type 0x0c) after the ISO.
# ---------------------------------------------------------------------------
info "Adding partition 3 at sector $START_SECTOR (type 0x0c)"
blockdev --rereadpt "$DEVICE" 2>/dev/null || true
udevadm settle 2>/dev/null || true

# --append keeps existing ISO partitions 1 and 2 and adds partition 3.
if ! printf 'start=%s, type=c\n' "$START_SECTOR" | sfdisk --append --no-reread "$DEVICE"; then
    die "sfdisk --append failed on $DEVICE"
fi

# The hybrid ISO also carries a GPT. Extend it with the same partition 3 and
# move its backup header to the end of the stick; otherwise the kernel may
# parse GPT and hide partition 3 (or complain about the backup header).
DEV_TOTAL_SECTORS=$(( DEV_BYTES / 512 ))
python3 - "$DEVICE" "$START_SECTOR" "$DEV_TOTAL_SECTORS" <<'PY'
import os, struct, sys, uuid, zlib

dev = sys.argv[1]
part_start = int(sys.argv[2])
total_sectors = int(sys.argv[3])

fd = os.open(dev, os.O_RDWR)
try:
    if total_sectors <= 0:
        total_sectors = os.lseek(fd, 0, os.SEEK_END) // 512

    def pread(lba, n):
        return os.pread(fd, n, lba * 512)

    def pwrite(lba, data):
        return os.pwrite(fd, data, lba * 512)

    hdr = pread(1, 512)
    if hdr[:8] != b'EFI PART':
        print('write-usb: no GPT header on device; keeping MBR partition table only')
        raise SystemExit(0)

    hsz = struct.unpack('<I', hdr[12:16])[0]
    h = bytearray(hdr[:hsz])
    cur, alt, first_usable, last_usable, diskguid, entlba, nent, entsz, entcrc = \
        struct.unpack('<QQQQ16sQIII', h[24:92])
    arr = bytearray(pread(entlba, nent * entsz))
    idx = 2

    if any(arr[idx * entsz:idx * entsz + 16]):
        print('write-usb: GPT already has partition 3')
        raise SystemExit(0)

    typeguid = bytes(arr[0:16])  # Microsoft basic data, same as ISO partition 1
    pguid = uuid.uuid4().bytes_le
    end_lba = ((total_sectors - 34) // 2048) * 2048 - 1
    if end_lba <= part_start:
        end_lba = total_sectors - 34
    name = 'MINT_DATA'.encode('utf-16le')
    entry = typeguid + pguid + struct.pack('<QQQ', part_start, end_lba, 0) + \
        name + b'\0' * (72 - len(name))
    arr[idx * entsz:(idx + 1) * entsz] = entry
    entcrc = zlib.crc32(bytes(arr)) & 0xffffffff

    ent_sectors = (nent * entsz + 511) // 512
    backup_ent_lba = total_sectors - 1 - ent_sectors
    backup_hdr_lba = total_sectors - 1
    new_last_usable = total_sectors - 34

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
    os.fsync(fd)
    print(f'write-usb: GPT extended with partition 3 ({part_start}..{end_lba})')
finally:
    os.close(fd)
PY

blockdev --rereadpt "$DEVICE" 2>/dev/null || partprobe "$DEVICE" 2>/dev/null || true
udevadm settle 2>/dev/null || true

for _ in $(seq 1 20); do
    [ -b "$PART3" ] && break
    sleep 0.5
done
[ -b "$PART3" ] || die "partition device $PART3 did not appear after sfdisk"

# ---------------------------------------------------------------------------
# 3. Format MINT_DATA FAT32.
# ---------------------------------------------------------------------------
info "Creating FAT32 filesystem MINT_DATA on $PART3"
mkfs.vfat -F32 -n MINT_DATA "$PART3"

# ---------------------------------------------------------------------------
# 4. Mount and copy payload/.
# ---------------------------------------------------------------------------
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    MNT="$(mktemp -d "${TMPDIR:-/tmp}/mint-data.XXXXXX")"
    info "Mounting $PART3 at $MNT"
    mount "$PART3" "$MNT"
    mkdir -p "$MNT/debs" "$MNT/apps" "$MNT/files"
    info "Copying payload from $PAYLOAD"
    # FAT32 has no symlinks/permissions: dereference symlinks, don't copy modes.
    if command -v rsync >/dev/null 2>&1; then
        rsync -rtL --no-owner --no-group --no-perms --modify-window=2 "$PAYLOAD"/ "$MNT"/
    else
        cp -rL --no-preserve=mode,ownership "$PAYLOAD"/. "$MNT"/
    fi
    sync
    umount "$MNT"
    rmdir "$MNT" 2>/dev/null || true
    MNT=""
fi

sync
info "Done. Device $DEVICE now has: partition 1/2 (ISO), partition 3 (MINT_DATA)."
info "Note: the ISO runs from partition 1/2; MINT_DATA is mounted by label at install time."
