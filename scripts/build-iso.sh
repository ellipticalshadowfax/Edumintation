#!/usr/bin/env bash
# Remaster the stock Linux Mint 22.3 Cinnamon ISO with preseed files and
# automatic-install boot entries. Does NOT modify squashfs, vmlinuz or initrd.
# Usage:
#   scripts/build-iso.sh [-h|--help]
#   STOCK_ISO=/path/to/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh
#
# Environment overrides:
#   STOCK_ISO     Stock Linux Mint ISO input path
#   PRESEED_DIR   Directory of preseed files to overlay at /preseed
#   MAN_DIR       Directory of man pages to overlay at /preseed/man (default $PROJECT_DIR/man)
#   OUT_ISO       Output remastered ISO path
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

STOCK_ISO="${STOCK_ISO:-$PROJECT_DIR/linuxmint-22.3-cinnamon-64bit.iso}"
PRESEED_DIR="${PRESEED_DIR:-$PROJECT_DIR/preseed}"
MAN_DIR="${MAN_DIR:-$PROJECT_DIR/man}"
OUT_ISO="${OUT_ISO:-$PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso}"
TARGET_MAN_PAGES=(mint-driver-check.1 mint-user-limit.1 mint-first-steps.1 mint-autoinstall.7 verdad.1 freecad.1 prusa-slicer.1 calibre.1 openrocket.1 comaps.1)

AUTO_LABEL="Automatic Linux Mint 22.3 install"
BOOT_UUID=""
VOLID="Linux Mint 22.3 Cinnamon 64-bit"
TIMEOUT_SECS=5
TIMEOUT_TENTHS=50

die() { echo "build-iso: ERROR: $*" >&2; exit 1; }
info() { echo "build-iso: $*"; }

usage() {
    cat <<EOF
Usage: $(basename "$0") [-h|--help]

Remaster the stock Linux Mint 22.3 Cinnamon ISO with the preseed files and an
automatic-install boot entry.

Environment overrides:
  STOCK_ISO     Stock Linux Mint ISO input path
                (current: $STOCK_ISO)
  PRESEED_DIR   Directory of preseed files to overlay at /preseed
                (current: $PRESEED_DIR)
  MAN_DIR       Directory of man pages to overlay at /preseed/man
                (current: $MAN_DIR)
  OUT_ISO       Output remastered ISO path
                (current: $OUT_ISO)

Options:
  -h, --help    Show this help and exit
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "build-iso: ERROR: unknown argument: $1 (try --help)" >&2
            usage >&2
            exit 2
            ;;
    esac
done

[ -f "$STOCK_ISO" ] || die "stock ISO not found: $STOCK_ISO (set STOCK_ISO=/path/to/linuxmint-22.3-cinnamon-64bit.iso)"
command -v xorriso >/dev/null 2>&1 || die "xorriso is required (install: sudo apt-get install xorriso)"
command -v python3 >/dev/null 2>&1 || die "python3 is required (install: sudo apt-get install python3)"
command -v realpath >/dev/null 2>&1 || die "realpath is required (install: sudo apt-get install coreutils)"

# Never let the build delete or overwrite its own input ISO.
if [ -e "$OUT_ISO" ] && [ "$OUT_ISO" -ef "$STOCK_ISO" ]; then
    die "OUT_ISO must not be the same file as STOCK_ISO: $OUT_ISO"
fi
[ "$(realpath -m -- "$OUT_ISO")" != "$(realpath -m -- "$STOCK_ISO")" ] \
    || die "OUT_ISO must not be the same file as STOCK_ISO: $OUT_ISO"

# Validate mandatory preseed inputs before touching any output or work dir.
[ -d "$PRESEED_DIR" ] \
    || die "preseed directory not found: $PRESEED_DIR (set PRESEED_DIR=/path/to/preseed)"
missing_preseed=0
for required_preseed in mint.seed preinstall.sh provision.sh success.sh mint-driver-check.sh; do
    if [ ! -f "$PRESEED_DIR/$required_preseed" ]; then
        echo "build-iso: ERROR: mandatory preseed file missing: $PRESEED_DIR/$required_preseed" >&2
        missing_preseed=$((missing_preseed + 1))
    elif [ ! -s "$PRESEED_DIR/$required_preseed" ]; then
        echo "build-iso: ERROR: mandatory preseed file is empty: $PRESEED_DIR/$required_preseed" >&2
        missing_preseed=$((missing_preseed + 1))
    fi
done
[ "$missing_preseed" -eq 0 ] \
    || die "refusing to build ISO with missing/empty mandatory preseed files in $PRESEED_DIR (required: mint.seed, preinstall.sh, provision.sh, success.sh, mint-driver-check.sh)"

# Validate man pages that provisioning installs on the target.
[ -d "$MAN_DIR" ] || die "manual page directory not found: $MAN_DIR (set MAN_DIR=/path/to/man)"
for page in "${TARGET_MAN_PAGES[@]}"; do
    if [ ! -s "$MAN_DIR/$page" ]; then
        die "required man page missing or empty: $MAN_DIR/$page (needed for /preseed/man and target installation)"
    fi
done

mkdir -p "$(dirname "$OUT_ISO")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mint-build-iso.XXXXXX")"
# Build to a sibling temporary file so a failed or interrupted build never
# destroys a previously good output ISO; only mv over OUT_ISO on full success.
OUT_TMP="${OUT_ISO}.tmp.$$"
cleanup() {
    local rc=$?
    if [ -n "${OUT_TMP:-}" ] && [ -e "$OUT_TMP" ]; then
        rm -f -- "$OUT_TMP" || true
    fi
    rm -rf -- "$WORK" || true
    return "$rc"
}
trap cleanup EXIT
rm -f -- "$OUT_TMP"

# ---------------------------------------------------------------------------
# 1. Extract stock boot configuration files.
# ---------------------------------------------------------------------------
info "Extracting boot configuration from stock ISO"
xorriso -indev "$STOCK_ISO" -osirrox on \
    -extract /boot/grub/grub.cfg "$WORK/grub.cfg" \
    -extract /isolinux/live.cfg "$WORK/live.cfg" \
    -extract /isolinux/isolinux.cfg "$WORK/isolinux.cfg" \
    >/dev/null 2>&1 || die "failed to extract boot configs from $STOCK_ISO"
chmod u+w "$WORK/grub.cfg" "$WORK/live.cfg" "$WORK/isolinux.cfg"

# Read the casper boot UUID from the stock boot configs instead of pinning it.
BOOT_UUID="$(grep -Eoh 'uuid=[0-9a-fA-F-]+' "$WORK/grub.cfg" "$WORK/live.cfg" \
    | head -n 1 | cut -d= -f2 || true)"
[ -n "$BOOT_UUID" ] || die "could not determine boot uuid from stock ISO boot configs"

# ---------------------------------------------------------------------------
# 2. Edit GRUB (UEFI) and ISOLINUX (BIOS) configs.
#    - New automatic-install entry is first and default.
#    - Timeout ~5 s.
#    - All stock entries retained below it.
# ---------------------------------------------------------------------------
info "Patching GRUB and ISOLINUX boot entries"
python3 - "$WORK/grub.cfg" "$WORK/live.cfg" "$WORK/isolinux.cfg" \
    "$AUTO_LABEL" "$BOOT_UUID" "$TIMEOUT_SECS" "$TIMEOUT_TENTHS" <<'PY'
import re
import sys

grub_path, live_path, isolinux_path, auto_label, boot_uuid, timeout_secs, timeout_tenths = sys.argv[1:8]

grub_linux_args = (
    "boot=casper automatic-ubiquity file=/cdrom/preseed/mint.seed "
    f"uuid={boot_uuid} username=mint hostname=mint "
    "iso-scan/filename=${iso_path} quiet splash noprompt --"
)
iso_append_args = (
    "boot=casper automatic-ubiquity file=/cdrom/preseed/mint.seed "
    f"initrd=/casper/initrd.lz uuid={boot_uuid} username=mint hostname=mint "
    "quiet splash noprompt --"
)

# --- grub.cfg ---
with open(grub_path, "r", encoding="utf-8") as f:
    grub = f.read()

if auto_label in grub:
    raise SystemExit("grub.cfg already contains the automatic entry; refusing to duplicate")

grub_header = (
    f"set default=0\n"
    f"set timeout={timeout_secs}\n\n"
    f'menuentry "{auto_label}" --class linuxmint {{\n'
    f"\tset gfxpayload=keep\n"
    f"\tlinux\t/casper/vmlinuz  {grub_linux_args}\n"
    f"\tinitrd\t/casper/initrd.lz\n"
    f"}}\n\n"
)
with open(grub_path, "w", encoding="utf-8") as f:
    f.write(grub_header + grub)

# --- live.cfg ---
with open(live_path, "r", encoding="utf-8") as f:
    live = f.read()

if auto_label in live:
    raise SystemExit("live.cfg already contains the automatic entry; refusing to duplicate")

# Set timeout to ~5 seconds (syslinux timeout is in tenths of a second).
if re.search(r"(?m)^\s*timeout\s+\d+\s*$", live):
    live = re.sub(r"(?m)^\s*timeout\s+\d+\s*$", f"timeout {timeout_tenths}", live, count=1)
else:
    live = f"timeout {timeout_tenths}\n" + live

# Only one entry may carry "menu default": strip the stock default first.
live = re.sub(r"(?m)^[ \t]*menu default[ \t]*\r?\n", "", live)

live_entry = (
    "label autoinstall\n"
    f"\tmenu label {auto_label}\n"
    "\tmenu default\n"
    "\tkernel /casper/vmlinuz\n"
    f"\tappend {iso_append_args}\n\n"
)

# Insert the automatic entry before the first stock label (label live).
m = re.search(r"(?m)^label\s+\S+", live)
if not m:
    raise SystemExit("could not find any label in live.cfg to insert before")
live = live[:m.start()] + live_entry + live[m.start():]

with open(live_path, "w", encoding="utf-8") as f:
    f.write(live)

# --- isolinux.cfg: keep vesamenu, explicitly select autoinstall menu ---
with open(isolinux_path, "r", encoding="utf-8") as f:
    isolinux = f.read()
if not re.search(r"(?m)^\s*default\s+vesamenu\.c32\s*$", isolinux):
    isolinux = "default vesamenu.c32\n" + isolinux
# Timeout is read from live.cfg (included here); add an explicit one for clarity
# only if not present anywhere.
if not re.search(r"(?m)^\s*timeout\s+\d+\s*$", isolinux):
    # live.cfg has the timeout; nothing else needed, but note it as a comment.
    pass
with open(isolinux_path, "w", encoding="utf-8") as f:
    f.write(isolinux)
PY

# ---------------------------------------------------------------------------
# 3. Prepare preseed overlay (preseed/ is read-only input).
#    An ISO without /preseed cannot autoinstall, so refuse to build one.
# ---------------------------------------------------------------------------
map_args=()
PRESEED_FILE_LIST="$WORK/preseed-files.list"
: > "$PRESEED_FILE_LIST"
[ -d "$PRESEED_DIR" ] \
    || die "preseed directory not found: $PRESEED_DIR (set PRESEED_DIR=/path/to/preseed)"
if [ -z "$(find "$PRESEED_DIR" -mindepth 1 -type f -print -quit 2>/dev/null || true)" ]; then
    die "preseed directory has no files: $PRESEED_DIR (refusing to build an ISO without /preseed)"
fi
info "Overlaying preseed files from $PRESEED_DIR:"
(cd "$PRESEED_DIR" && find . -type f -printf '%P\n' | sort) | tee "$PRESEED_FILE_LIST" | sed 's/^/  \/preseed\//'
# Copy into a staging directory so the ISO tree gets a clean /preseed path.
mkdir -p "$WORK/preseed"
(cd "$PRESEED_DIR" && find . -mindepth 1 -maxdepth 1 -exec cp -a {} "$WORK/preseed/" \;)
map_args=(-map "$WORK/preseed" /preseed)
info "Overlaying man pages from $MAN_DIR under /preseed/man"
map_args+=(-map "$MAN_DIR" /preseed/man)

# ---------------------------------------------------------------------------
# 4. Build remastered ISO, replaying El Torito + isohybrid boot metadata.
# ---------------------------------------------------------------------------
info "Writing $OUT_TMP (will atomically replace $OUT_ISO on success)"
xorriso \
    -indev "$STOCK_ISO" \
    -outdev "$OUT_TMP" \
    -volid "$VOLID" \
    -map "$WORK/grub.cfg" /boot/grub/grub.cfg \
    -map "$WORK/isolinux.cfg" /isolinux/isolinux.cfg \
    -map "$WORK/live.cfg" /isolinux/live.cfg \
    "${map_args[@]}" \
    -assess_indev_features replay \
    -boot_image any replay \
    -commit \
    >"$WORK/xorriso-build.log" 2>&1 || { cat "$WORK/xorriso-build.log" >&2; die "xorriso build failed"; }

[ -s "$OUT_TMP" ] || die "output ISO was not created: $OUT_TMP"
[ -e "$OUT_ISO" ] && [ "$OUT_TMP" -ef "$OUT_ISO" ] && die "temporary output collides with existing output: $OUT_TMP"

# ---------------------------------------------------------------------------
# 5. Verify ISO: El Torito BIOS+UEFI, hybrid MBR/GPT, preseed files, entries.
# ---------------------------------------------------------------------------
info "Verifying output ISO"
TORITO_REPORT="$(xorriso -indev "$OUT_TMP" -report_el_torito plain 2>/dev/null)" \
    || die "xorriso failed to inspect El Torito report of output ISO: $OUT_TMP"
SYSAREA_REPORT="$(xorriso -indev "$OUT_TMP" -report_system_area plain 2>/dev/null)" \
    || die "xorriso failed to inspect system area report of output ISO: $OUT_TMP"

echo "$TORITO_REPORT" | grep -Eq '^El Torito boot img *: *[0-9]+ +BIOS +y' \
    || { echo "$TORITO_REPORT" >&2; die "El Torito BIOS boot image missing"; }
echo "$TORITO_REPORT" | grep -Eq '^El Torito boot img *: *[0-9]+ +UEFI +y' \
    || { echo "$TORITO_REPORT" >&2; die "El Torito UEFI boot image missing"; }
echo "$TORITO_REPORT" | grep -q '/isolinux/isolinux.bin' \
    || { echo "$TORITO_REPORT" >&2; die "isolinux boot path missing"; }
echo "$TORITO_REPORT" | grep -q '/boot/grub/efi.img' \
    || { echo "$TORITO_REPORT" >&2; die "GRUB EFI boot path missing"; }
echo "$SYSAREA_REPORT" | grep -Eq '^MBR partition[[:space:]]*:[[:space:]]+[1-4][[:space:]]+0x[0-9a-fA-F]{2}[[:space:]]+0x[0-9a-fA-F]{2}[[:space:]]+[0-9]+[[:space:]]+[1-9][0-9]*' \
    || { echo "$SYSAREA_REPORT" >&2; die "hybrid MBR partition entry missing (expected an MBR partition status/type/start/blocks row)"; }

info "El Torito + system area:"
echo "$TORITO_REPORT" | grep -E '^El Torito (boot img|img path)' | sed 's/^/  /'
echo "$SYSAREA_REPORT" | grep -E '^(System area summary|MBR partition  |MBR partition :)' | sed 's/^/  /'

# Verify extracted boot configs contain the auto entry plus stock entries.
mkdir -p "$WORK/verify-configs"
xorriso -indev "$OUT_TMP" -osirrox on \
    -extract /boot/grub/grub.cfg "$WORK/verify-configs/grub.cfg" \
    -extract /isolinux/live.cfg "$WORK/verify-configs/live.cfg" \
    -extract /isolinux/isolinux.cfg "$WORK/verify-configs/isolinux.cfg" \
    >/dev/null 2>&1 || die "failed to re-extract boot configs from output ISO"
grep -q "$AUTO_LABEL" "$WORK/verify-configs/grub.cfg" || die "auto entry missing from ISO grub.cfg"
grep -q "$AUTO_LABEL" "$WORK/verify-configs/live.cfg" || die "auto entry missing from ISO live.cfg"
grep -Eq "default[[:space:]]+vesamenu\\.c32" "$WORK/verify-configs/isolinux.cfg" || die "isolinux.cfg update missing from output ISO"
grep -q "Start Linux Mint 22.3 Cinnamon 64-bit" "$WORK/verify-configs/grub.cfg" || die "stock GRUB entry missing"
grep -q "label live" "$WORK/verify-configs/live.cfg" || die "stock ISOLINUX entry missing"
grep -q "file=/cdrom/preseed/mint.seed" "$WORK/verify-configs/grub.cfg" || die "seed arg missing from grub.cfg"
grep -q "file=/cdrom/preseed/mint.seed" "$WORK/verify-configs/live.cfg" || die "seed arg missing from live.cfg"

# Verify every source preseed file is present in the ISO with identical content.
[ -s "$PRESEED_FILE_LIST" ] || die "preseed file list is empty; refusing to claim a verified ISO"
mkdir -p "$WORK/verify-preseed"
while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    mkdir -p "$WORK/verify-preseed/$(dirname "$rel")"
    xorriso -indev "$OUT_TMP" -osirrox on \
        -extract "/preseed/$rel" "$WORK/verify-preseed/$rel" >/dev/null 2>&1 \
        || die "/preseed/$rel missing from output ISO"
    cmp -s "$PRESEED_DIR/$rel" "$WORK/verify-preseed/$rel" \
        || die "/preseed/$rel content differs in output ISO"
    info "  verified /preseed/$rel"
done < "$PRESEED_FILE_LIST"

# Verify the installed-target helper man pages made it into the ISO intact.
mkdir -p "$WORK/verify-man"
for page in "${TARGET_MAN_PAGES[@]}"; do
    xorriso -indev "$OUT_TMP" -osirrox on \
        -extract "/preseed/man/$page" "$WORK/verify-man/$page" >/dev/null 2>&1 \
        || die "/preseed/man/$page missing from output ISO"
    cmp -s "$MAN_DIR/$page" "$WORK/verify-man/$page" \
        || die "/preseed/man/$page content differs in output ISO"
    info "  verified /preseed/man/$page"
done

# Publish atomically only after every verification passed.
mv -f -- "$OUT_TMP" "$OUT_ISO" \
    || die "failed to move built ISO into place: $OUT_TMP -> $OUT_ISO (previous output, if any, was left untouched)"
OUT_TMP=""

SIZE_BYTES="$(stat -c %s "$OUT_ISO")" || die "could not stat output ISO: $OUT_ISO"
SIZE_SECTORS=$(( (SIZE_BYTES + 511) / 512 ))
SHA256="$(sha256sum "$OUT_ISO" | awk '{print $1}')" || die "sha256sum failed on output ISO: $OUT_ISO"
info "Done: $OUT_ISO"
info "  size: $SIZE_BYTES bytes ($SIZE_SECTORS sectors)"
info "  sha256: $SHA256"
