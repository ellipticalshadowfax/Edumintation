#!/usr/bin/env bash
# Write the remastered ISO to a USB stick and add a FAT32 MINT_DATA partition
# in the first free partition slot (usually 3).
#
# MINT_DATA carries the payload (debs/, apps/, files/, shared/), a plain copy
# of the ISO in ISO/<name>.iso, and the replicator tools in tools/ (write-usb.sh
# and replicate-usb.sh copied from this script's own directory).
#
# SIZE FLOOR: the target must hold the ISO partitions plus the payload, the ISO
# file copy in MINT_DATA, and a 128 MiB margin. A 16 GB stick is the practical
# minimum; the pre-flight check refuses smaller devices before any write.
#
# SAFETY: With no arguments (or --help) this script only prints usage and does
# nothing. Writing requires BOTH an explicit whole-disk --device /dev/sdX and
# --yes (or -y), must run as root, and refuses mounted disks or the host root
# disk.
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

Write $ISO to a USB whole-disk device and create a MINT_DATA partition in the
first free partition slot (usually 3):
  1. dd the hybrid ISO to the device (partitions 1/2 come from the ISO)
  2. append the MINT_DATA partition in the first free slot (usually 3) after
     the ISO, type 0x0c, 1 MiB aligned
  3. mkfs.vfat -F32 -n MINT_DATA on that partition
  4. mount it and copy payload/ (debs/, apps/, files/, shared/), copy the ISO
     to ISO/<name>.iso, and copy the replicator tools to tools/
  5. verify the ISO copy size and unmount

The target must hold the ISO partitions plus payload/ + the ISO file copy
(~3.1 GB) in MINT_DATA + a 128 MiB margin; 16 GB is the practical floor.

Options:
  --device /dev/sdX   Whole-disk block device to overwrite (REQUIRED, DESTRUCTIVE)
  --yes, -y           Confirm you really want to erase that device (REQUIRED)
  --iso PATH          Remastered ISO (default: $ISO)
  --payload DIR       Payload directory to copy (default: $PAYLOAD)
  --no-copy           Create/format MINT_DATA but skip copying payload/
  -h, --help          Show this help and do nothing

Without both --device and --yes this script refuses to run.
EOF
}

die() { echo "write-usb: ERROR: $*" >&2; exit 1; }
usage_die() { echo "write-usb: ERROR: $*" >&2; usage >&2; exit 2; }
info() { echo "write-usb: $*"; }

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

# Refuse unless both required flags were supplied.
if [ -z "$DEVICE" ] || [ "$YES" -ne 1 ]; then
    if [ -z "$DEVICE" ]; then
        echo "write-usb: ERROR: refusing to run without --device /dev/sdX (try --help)" >&2
    fi
    if [ "$YES" -ne 1 ]; then
        echo "write-usb: ERROR: refusing to run without --yes (try --help)" >&2
    fi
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
command -v realpath >/dev/null 2>&1 || die "realpath is required"
[ -e "$DEVICE" ] || die "$DEVICE does not exist"
DEVICE="$(realpath -e -- "$DEVICE")" || die "could not resolve $DEVICE"
[ -b "$DEVICE" ] || die "$DEVICE is not a block device"
if [ -e "/sys/class/block/$(basename "$DEVICE")/partition" ]; then
    die "$DEVICE is a partition; pass the whole disk (e.g. /dev/sdb, not /dev/sdb1)"
fi
RO="$(blockdev --getro "$DEVICE")" || die "blockdev --getro failed for $DEVICE"
[ "$RO" = "0" ] || die "$DEVICE is read-only"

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
SWAPS="$(swapon --show=NAME --noheadings 2>/dev/null)" \
    || die "swapon --show failed; cannot verify $DEVICE is not in use as swap"
if grep -q "^${DEVICE}" <<< "$SWAPS"; then
    die "refusing to overwrite $DEVICE: it is in use as swap"
fi

command -v sfdisk >/dev/null 2>&1 || die "sfdisk is required"
command -v mkfs.vfat >/dev/null 2>&1 || die "mkfs.vfat is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v lsblk >/dev/null 2>&1 || die "lsblk is required"
command -v blockdev >/dev/null 2>&1 || die "blockdev is required"
command -v rsync >/dev/null 2>&1 || command -v cp >/dev/null 2>&1 || die "rsync or cp is required"

[ -f "$ISO" ] || die "ISO not found: $ISO"
ISO_BYTES="$(stat -c %s -- "$ISO")" || die "cannot stat ISO: $ISO"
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
fi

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

DEV_BYTES="$(blockdev --getsize64 "$DEVICE")" \
    || die "blockdev --getsize64 failed for $DEVICE"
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
    PAYLOAD_BYTES="$(du -sb -- "$PAYLOAD" | awk '{print $1}')" \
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
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    info "  Payload:          $PAYLOAD -> $PART_DEV/ (plus ISO/$ISO_NAME and tools/)"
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
dd if="$ISO" of="$DEVICE" bs=4M conv=fsync status=progress \
    || die "dd failed writing $ISO to $DEVICE; device is partially written — fix the cause and re-run write-usb.sh to retry"
sync

# ---------------------------------------------------------------------------
# 2. Add MINT_DATA partition (MBR type 0x0c + matching GPT entry) after the ISO.
# ---------------------------------------------------------------------------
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
info "Creating FAT32 filesystem MINT_DATA on $PART_DEV"
mkfs.vfat -F32 -n MINT_DATA "$PART_DEV" \
    || die "mkfs.vfat failed creating MINT_DATA on $PART_DEV (ISO is already written; check 'dmesg | tail' and re-run write-usb.sh)"

# ---------------------------------------------------------------------------
# 4. Mount and copy payload/.
# ---------------------------------------------------------------------------
if [ "$COPY_PAYLOAD" -eq 1 ]; then
    MNT="$(mktemp -d "${TMPDIR:-/tmp}/mint-data.XXXXXX")"
    info "Mounting $PART_DEV at $MNT"
    mount "$PART_DEV" "$MNT" \
        || die "failed to mount $PART_DEV at $MNT (check 'dmesg | tail' for the filesystem error)"
    mkdir -p "$MNT/debs" "$MNT/apps" "$MNT/files" "$MNT/shared" "$MNT/ISO" "$MNT/tools" \
        || die "failed to create debs/apps/files/shared/ISO/tools directories in $MNT (check free space on $PART_DEV)"
    info "Copying payload from $PAYLOAD"
    # FAT32 has no symlinks/permissions: dereference symlinks, don't copy modes.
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
    if [ -f "$SCRIPT_DIR/replicate-usb.sh" ]; then
        cp -- "$SCRIPT_DIR/replicate-usb.sh" "$MNT/tools/replicate-usb.sh" \
            || die "cp failed copying $SCRIPT_DIR/replicate-usb.sh -> $PART_DEV/tools/"
    else
        info "WARNING: $SCRIPT_DIR/replicate-usb.sh not found; MINT_DATA/tools/ will lack the replicator"
    fi
    chmod +x "$MNT/tools/write-usb.sh" 2>/dev/null \
        || info "NOTE: could not chmod +x $PART_DEV/tools/write-usb.sh (FAT32 ignores POSIX modes)"
    if [ -f "$MNT/tools/replicate-usb.sh" ]; then
        chmod +x "$MNT/tools/replicate-usb.sh" 2>/dev/null \
            || info "NOTE: could not chmod +x $PART_DEV/tools/replicate-usb.sh (FAT32 ignores POSIX modes)"
    fi
    sync
    umount "$MNT" \
        || die "failed to unmount $MNT; payload writes may not be flushed to $PART_DEV (run sync, then unmount $PART_DEV)"
    rmdir "$MNT" 2>/dev/null || true
    MNT=""
fi

sync
info "Done. Device $DEVICE now has: ISO partitions 1/2 and partition $PART_NUM (MINT_DATA)."
info "Note: the ISO runs from partition 1/2; MINT_DATA is mounted by label at install time."
info "MINT_DATA contains payload/, ISO/$ISO_NAME, and tools/ (write-usb.sh, replicate-usb.sh)."
