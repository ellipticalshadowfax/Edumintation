#!/usr/bin/env bash
# QEMU/KVM test harness for the Linux Mint 22.3 remastered ISO.
#
# Creates qcow2 target disk(s), a FAT32 MINT_DATA image populated from
# payload/ plus the ISO file in ISO/ (or dummy dirs if payload is not ready),
# boots the ISO with
# -nic none in BIOS or UEFI mode, and provides monitor helpers:
#   start | stop | status | screenshot [file] | key <combo>... | type <text>
#   hmp <cmd> | qmp <json> | check-installed <qcow2> | boot-installed | clean
#
# Destructive actions (--fresh and clean) print what will be deleted and prompt
# before deleting; non-interactive runs require --yes.
set -euo pipefail
# Keep the work directory, VM disks/logs and QMP/HMP Unix sockets private to
# the invoking user (QEMU sockets inherit this umask).
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRATCH="${SCRATCH:-${XDG_CACHE_HOME:-$HOME/.cache}/mint-autoinstall/scratch}"

ACTION=""
POSITIONAL=()
ENV_MODE="${MODE:-}"
ENV_NAME="${NAME:-}"
ENV_WORK="${WORK:-}"
MODE="${MODE:-bios}"
NAME="${NAME:-}"
NAME_FLAG=0
MODE_FLAG=0
WORK="${WORK:-}"
WORK_FLAG=0
ISO="${ISO:-$PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso}"
PAYLOAD="${PAYLOAD:-$PROJECT_DIR/payload}"
TARGETS="${TARGETS:-1}"
TARGET_SIZE="${TARGET_SIZE:-40G}"
MEM="${MEM:-4096}"
SMP="${SMP:-2}"
DATA_SIZE="${DATA_SIZE:-512M}"
TARGET_RESERVE_GIB="${TARGET_RESERVE_GIB:-20}"
FRESH=0
HOLD_MS="${HOLD_MS:-100}"
YES=0
BOOT_INSTALLED=0
QMP_SOCK=""
HMP_SOCK=""

die() { echo "test-vm: ERROR: $*" >&2; exit 1; }
info() { echo "test-vm: $*"; }

# WORK/run.env is plain KEY=value lines with percent-escaped values.  It is
# parsed with shell builtins only (never sourced or eval'd).
runenv_encode() {
    local s="$1"
    s="${s//%/%25}"
    s="${s//$'\n'/%0A}"
    s="${s//$'\r'/%0D}"
    printf '%s' "$s"
}

runenv_decode() {
    local s="$1"
    s="${s//%0A/$'\n'}"
    s="${s//%0D/$'\r'}"
    s="${s//%25/%}"
    printf '%s' "$s"
}

runenv_get() {
    local file="$1" key="$2" line k v
    [ -r "$file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            *=*)
                k="${line%%=*}"
                if [ "$k" = "$key" ]; then
                    v="${line#*=}"
                    runenv_decode "$v"
                    return 0
                fi
                ;;
        esac
    done < "$file"
    return 1
}

usage() {
    local work_default="$WORK"
    if [ -z "$work_default" ]; then
        if [ -n "$NAME" ]; then
            work_default="$SCRATCH/mint-vm-$NAME"
        else
            work_default="$SCRATCH/mint-vm-$MODE"
        fi
    fi
    cat <<EOF
Usage: $(basename "$0") <action> [options] [args]

Actions:
  start                 Create disks/MINT_DATA image if needed and boot the ISO
  stop                  Shut down the VM and remove its pid file
  status                Show whether the VM is running and its work directory
  screenshot [FILE]     Save a PNG screenshot (default: WORK/screenshot-<ts>.png)
  key <combo> ...       Send HMP sendkey combos, e.g. key down ret
  type <text>           Type ASCII text (sendkey mapping for letters/digits)
  hmp <command>         Send a raw HMP monitor command
  qmp <json>            Send a QMP command (e.g. '{"execute":"query-status"}')
  clean                 Stop the VM and delete its work directory (confirmation
                        required; --yes for non-interactive use)
  check-installed DISK  Try to inspect an installed qcow2 via guestfish (may be
                        blocked if host /boot/vmlinuz is unreadable)
  boot-installed        Boot target1.qcow2 directly (no ISO) for visual checks

  status, stop, screenshot, key, type, hmp and qmp default to the active VM
  (recorded in $SCRATCH/mint-vm-current, or the only running
  $SCRATCH/mint-vm-*/qemu.pid) when --mode/--name/--work are not given.
  start refuses to run if any VM under $SCRATCH is already running.

Options:
  --scratch DIR         Scratch root for VM work dirs (default: $SCRATCH)
  --mode bios|uefi      Firmware mode (default: $MODE)
  --iso PATH            Remastered ISO (default: $ISO)
  --payload DIR         Payload directory to copy into MINT_DATA (default: $PAYLOAD)
  --work DIR            Work directory (default: $work_default)
  --name NAME           Use work dir $SCRATCH/mint-vm-<NAME> (instead of --mode)
  --targets N           Number of qcow2 target disks to create (default: $TARGETS)
  --target-size SIZE    Virtual size per target disk (default: $TARGET_SIZE)
  --mem MB              RAM in MiB (default: $MEM)
  --smp N               vCPUs (default: $SMP)
  --data-size SIZE      MINT_DATA image size (default: $DATA_SIZE; auto-enlarged
                        to fit payload + ISO copy in ISO/ + margin)
  --fresh               Recreate target disks and MINT_DATA image on start
                        (prints what will be deleted; prompts unless --yes)
  --hold-ms N           Key hold time for sendkey (default: $HOLD_MS)
  --yes, -y             Skip confirmation prompts for --fresh and clean
                        (required when stdin is not a TTY)
  -h, --help            Show this help

Environment (options override these):
  SCRATCH=DIR           Scratch root (default: ${XDG_CACHE_HOME:-$HOME/.cache}/mint-autoinstall/scratch)
  MODE=bios|uefi        Firmware mode (default: bios)
  NAME=NAME             Work dir $SCRATCH/mint-vm-<NAME> (used when WORK unset)
  WORK=DIR              Explicit work directory (overrides NAME/MODE)
  ISO=PATH              Remastered ISO (default: $PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso)
  PAYLOAD=DIR           Payload directory (default: $PROJECT_DIR/payload)
  TARGETS=N             Number of target disks (default: 1)
  TARGET_SIZE=SIZE      Virtual size per target disk (default: 40G)
  MEM=MB                RAM in MiB (default: 4096)
  SMP=N                 vCPUs (default: 2)
  DATA_SIZE=SIZE        MINT_DATA image size (default: 512M)
  TARGET_RESERVE_GIB=N  qcow2 growth reserved per new target disk (default: 20)
  HOLD_MS=MS            Key hold time in ms for sendkey (default: 100)

Examples:
  $(basename "$0") start --mode bios
  $(basename "$0") screenshot --mode bios /tmp/bios.png
  $(basename "$0") key --mode bios down
  $(basename "$0") key --mode bios ret
  $(basename "$0") stop --mode bios
EOF
}

die_usage() {
    echo "test-vm: ERROR: $*" >&2
    usage >&2
    exit 2
}

confirm() {
    local prompt="$1" reply=""
    if [ "$YES" -eq 1 ]; then
        return 0
    fi
    if [ -t 0 ]; then
        printf 'test-vm: %s [y/N] ' "$prompt" >&2
        read -r reply || reply=""
        case "$reply" in
            y|Y|yes|YES) return 0 ;;
            *) return 1 ;;
        esac
    fi
    die "stdin is not a TTY; re-run with --yes to confirm: $prompt"
}

# ---------------------------------------------------------------------------
# Parse arguments. Options may appear before or after the action.
# ---------------------------------------------------------------------------
need_value() {
    local opt="$1" count="$2" val="${3:-}"
    if [ "$count" -lt 2 ] || [ -z "$val" ] || [ "${val#-}" != "$val" ]; then
        die_usage "option $opt requires a value (got: ${val:-<missing>})"
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --scratch)     need_value "$1" "$#" "${2:-}"; SCRATCH="$2"; shift 2 ;;
        --scratch=*)   SCRATCH="${1#*=}"; shift ;;
        --mode)        need_value "$1" "$#" "${2:-}"; MODE="$2"; MODE_FLAG=1; shift 2 ;;
        --mode=*)      MODE="${1#*=}"; MODE_FLAG=1; shift ;;
        --iso)         need_value "$1" "$#" "${2:-}"; ISO="$2"; shift 2 ;;
        --iso=*)       ISO="${1#*=}"; shift ;;
        --payload)     need_value "$1" "$#" "${2:-}"; PAYLOAD="$2"; shift 2 ;;
        --payload=*)   PAYLOAD="${1#*=}"; shift ;;
        --work)        need_value "$1" "$#" "${2:-}"; WORK="$2"; WORK_FLAG=1; shift 2 ;;
        --work=*)      WORK="${1#*=}"; WORK_FLAG=1; shift ;;
        --name)        need_value "$1" "$#" "${2:-}"; NAME="$2"; NAME_FLAG=1; shift 2 ;;
        --name=*)      NAME="${1#*=}"; NAME_FLAG=1; shift ;;
        --targets)     need_value "$1" "$#" "${2:-}"; TARGETS="$2"; shift 2 ;;
        --targets=*)   TARGETS="${1#*=}"; shift ;;
        --target-size) need_value "$1" "$#" "${2:-}"; TARGET_SIZE="$2"; shift 2 ;;
        --target-size=*) TARGET_SIZE="${1#*=}"; shift ;;
        --mem)         need_value "$1" "$#" "${2:-}"; MEM="$2"; shift 2 ;;
        --mem=*)       MEM="${1#*=}"; shift ;;
        --smp)         need_value "$1" "$#" "${2:-}"; SMP="$2"; shift 2 ;;
        --smp=*)       SMP="${1#*=}"; shift ;;
        --data-size)   need_value "$1" "$#" "${2:-}"; DATA_SIZE="$2"; shift 2 ;;
        --data-size=*) DATA_SIZE="${1#*=}"; shift ;;
        --hold-ms)     need_value "$1" "$#" "${2:-}"; HOLD_MS="$2"; shift 2 ;;
        --hold-ms=*)   HOLD_MS="${1#*=}"; shift ;;
        --fresh)       FRESH=1; shift ;;
        --yes|-y)      YES=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        --)            shift; while [ "$#" -gt 0 ]; do POSITIONAL+=("$1"); shift; done ;;
        -*)            die_usage "unknown option: $1 (try --help)" ;;
        *)
            if [ -z "$ACTION" ]; then
                ACTION="$1"
            else
                POSITIONAL+=("$1")
            fi
            shift ;;
    esac
done

ACTION="${ACTION:-help}"
case "$MODE" in
    bios|uefi) ;;
    *) die_usage "--mode must be bios or uefi (got: $MODE)" ;;
esac

if [ "$NAME_FLAG" -eq 1 ] && [ -z "$NAME" ]; then
    die_usage "--name must not be empty"
fi
case "$NAME" in
    */*|*..*) die_usage "--name must not contain '/' or '..': $NAME" ;;
esac

is_pos_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -gt 0 ]
}

is_pos_size() {
    local s="${1//[[:space:]]/}"
    s="${s,,}"
    [[ "$s" =~ ^([0-9]+(\.[0-9]+)?)([kmgt]?i?b?)$ ]] || return 1
    awk -v n="${BASH_REMATCH[1]}" 'BEGIN { exit (n + 0 > 0) ? 0 : 1 }'
}

is_pos_int "$TARGETS" || die_usage "--targets must be a positive integer (got: $TARGETS)"
is_pos_int "$MEM" || die_usage "--mem must be a positive integer (got: $MEM)"
is_pos_int "$SMP" || die_usage "--smp must be a positive integer (got: $SMP)"
is_pos_int "$HOLD_MS" || die_usage "--hold-ms must be a positive integer (got: $HOLD_MS)"
is_pos_size "$TARGET_SIZE" || die_usage "--target-size must be a positive size (got: $TARGET_SIZE)"
is_pos_size "$DATA_SIZE" || die_usage "--data-size must be a positive size (got: $DATA_SIZE)"
case "${TARGET_RESERVE_GIB:-}" in
    ''|*[!0-9]*) die_usage "TARGET_RESERVE_GIB must be a non-negative integer (got: ${TARGET_RESERVE_GIB:-<empty>})" ;;
esac


# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
require_tools() {
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
    done
}

pid_is_qemu() {
    local pid="${1:-}" expected_work="${2:-}"
    [ -n "$pid" ] || return 1
    case "$pid" in
        *[!0-9]*) return 1 ;;
    esac
    [ -d "/proc/$pid" ] || return 1
    # Identify QEMU by its kernel comm name or executable basename.  Do NOT
    # accept any cmdline that merely contains "qemu-system": that would let a
    # stale/recycled pidfile stop an unrelated process (editor, grep, ...).
    local comm="" exe="" base=""
    comm="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
    exe="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
    base="${exe##*/}"
    case "$comm" in
        qemu-system-*|qemu-kvm) ;;
        *)
            case "$base" in
                qemu-system-*|qemu-kvm) ;;
                *) return 1 ;;
            esac
            ;;
    esac
    if [ -n "$expected_work" ]; then
        local wanted="${expected_work%/}" cmdline=""
        cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
        case "$cmdline" in
            *"$wanted/"*) ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

vm_pid() {
    local pidf="$WORK/qemu.pid"
    if [ -f "$pidf" ]; then
        local pid
        pid="$(cat "$pidf" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && pid_is_qemu "$pid" "$WORK"; then
            echo "$pid"
            return 0
        fi
    fi
    return 1
}

find_running_vms_under_scratch() {
    local pidf pid dir
    [ -d "$SCRATCH" ] || return 0
    while IFS= read -r pidf; do
        [ -n "$pidf" ] || continue
        pid="$(cat "$pidf" 2>/dev/null || true)"
        dir="$(dirname -- "$pidf")"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && pid_is_qemu "$pid" "$dir"; then
            printf '%s\t%s\n' "$dir" "$pid"
        fi
    done < <(find "$SCRATCH" -maxdepth 3 -type f -name qemu.pid 2>/dev/null | sort)
}

resolve_work_dir() {
    local curfile="$SCRATCH/mint-vm-current" current="" pid="" line=""
    local -a running=()

    if [ "$MODE_FLAG" -eq 1 ] || [ "$NAME_FLAG" -eq 1 ] || [ "$WORK_FLAG" -eq 1 ] \
        || [ -n "$ENV_MODE" ] || [ -n "$ENV_NAME" ] || [ -n "$ENV_WORK" ]; then
        if [ -z "$WORK" ]; then
            if [ -n "$NAME" ]; then
                WORK="$SCRATCH/mint-vm-$NAME"
            else
                WORK="$SCRATCH/mint-vm-$MODE"
            fi
        fi
        return 0
    fi

    case "$ACTION" in
        status|stop|screenshot|shot|key|sendkey|type|hmp|qmp|clean)
            local marker_dir=""
            if [ -f "$curfile" ]; then
                IFS= read -r marker_dir < "$curfile" || true
                if [ -n "$marker_dir" ] && [ -f "$marker_dir/qemu.pid" ]; then
                    pid="$(cat "$marker_dir/qemu.pid" 2>/dev/null || true)"
                    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && pid_is_qemu "$pid" "$marker_dir"; then
                        WORK="$marker_dir"
                        return 0
                    fi
                fi
            fi
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                running+=("$line")
            done < <(find_running_vms_under_scratch)
            if [ "${#running[@]}" -eq 1 ]; then
                WORK="${running[0]%%$'\t'*}"
                return 0
            elif [ "${#running[@]}" -gt 1 ]; then
                local listing="" l
                for l in "${running[@]}"; do
                    listing="$listing  ${l%%$'\t'*} (pid ${l#*$'\t'})"$'\n'
                done
                die "multiple VMs are running under $SCRATCH; pass --work DIR (or --name/--mode) to choose one:"$'\n'"$listing"
            fi
            # No VM is running.  If an active/last-VM marker exists, keep it
            # authoritative so clean/stop act on that work dir instead of
            # falling back to mint-vm-$MODE (which may be a different VM).
            if [ -n "$marker_dir" ]; then
                WORK="$marker_dir"
                return 0
            fi
            ;;
    esac
    if [ -n "$NAME" ]; then
        WORK="$SCRATCH/mint-vm-$NAME"
    else
        WORK="$SCRATCH/mint-vm-$MODE"
    fi
}

resolve_work_dir
QMP_SOCK="$WORK/qmp.sock"
HMP_SOCK="$WORK/hmp.sock"

validate_sock_path() {
    local p="$1" len
    len=${#p}
    case "$p" in
        *,*) die "socket path must not contain commas: $p (choose a different --work/SCRATCH path)" ;;
    esac
    if [ "$len" -ge 100 ]; then
        die "socket path is too long ($len bytes, limit <100): $p (choose a shorter --work/SCRATCH path)"
    fi
}
if [ "$ACTION" != "help" ]; then
    validate_sock_path "$QMP_SOCK"
    validate_sock_path "$HMP_SOCK"
fi

clear_active_marker() {
    local curfile="$SCRATCH/mint-vm-current" cur=""
    [ -f "$curfile" ] || return 0
    IFS= read -r cur < "$curfile" || true
    if [ "$cur" = "$WORK" ]; then
        rm -f "$curfile"
    fi
}

STARTED_PID=""
cleanup_started_vm() {
    local p pidlist=() alive _
    [ -n "${STARTED_PID:-}" ] && pidlist+=("$STARTED_PID")
    if [ -s "$WORK/qemu.pid" ]; then
        p="$(cat "$WORK/qemu.pid" 2>/dev/null || true)"
        [ -n "$p" ] && pidlist+=("$p")
    fi
    if [ "${#pidlist[@]}" -gt 0 ]; then
        for p in "${pidlist[@]}"; do
            if pid_is_qemu "$p" "$WORK"; then
                kill "$p" 2>/dev/null || true
            fi
        done
        for _ in $(seq 1 20); do
            alive=0
            for p in "${pidlist[@]}"; do
                if pid_is_qemu "$p" "$WORK"; then alive=1; fi
            done
            [ "$alive" -eq 0 ] && break
            sleep 0.1
        done
        for p in "${pidlist[@]}"; do
            if pid_is_qemu "$p" "$WORK"; then
                kill -9 "$p" 2>/dev/null || true
            fi
        done
    fi
    rm -f "$WORK/qemu.pid" "$QMP_SOCK" "$HMP_SOCK" 2>/dev/null || true
}

hmp_send() {
    local cmd="$1"
    python3 - "$HMP_SOCK" "$cmd" <<'PY'
import socket, sys, time
sock_path, cmd = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(2.0)
s.connect(sock_path)
s.settimeout(0.2)
try:
    initial = s.recv(65536)
except socket.timeout:
    initial = b""
s.sendall((cmd + "\n").encode())
out = b""
deadline = time.time() + 1.5
while time.time() < deadline:
    try:
        d = s.recv(65536)
        if not d:
            break
        out += d
        # Stop once we have seen a prompt after command output.
        if out.count(b"(qemu)") >= 2:
            break
    except socket.timeout:
        if out:
            break
s.close()
# Strip the echoed command and prompts for readability.
text = (initial + out).decode("utf-8", "replace")
sys.stdout.write(text)
PY
}

qmp_send() {
    local payload="$1"
    python3 - "$QMP_SOCK" "$payload" <<'PY'
import json, socket, sys
sock_path, payload = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5.0)
s.connect(sock_path)
f = s.makefile("rwb", buffering=0)

def read_message():
    while True:
        line = f.readline()
        if not line:
            raise SystemExit("test-vm: ERROR: QMP connection closed")
        msg = json.loads(line.decode())
        if "event" in msg:
            continue
        return msg

# Greeting
read_message()
f.write(json.dumps({"execute": "qmp_capabilities"}).encode() + b"\n")
read_message()
try:
    cmd = json.loads(payload)
except json.JSONDecodeError:
    cmd = {"execute": payload}
f.write(json.dumps(cmd).encode() + b"\n")
resp = read_message()
print(json.dumps(resp, indent=2))
PY
}

# ---------------------------------------------------------------------------
# Build the FAT32 MINT_DATA image from payload/ without mounting.
# ---------------------------------------------------------------------------
parse_size_kb() {
    local s="$1"
    s="${s//[[:space:]]/}"
    s="${s,,}"
    if [[ ! "$s" =~ ^([0-9]+(\.[0-9]+)?)([kmgt]?i?b?)$ ]]; then
        return 1
    fi
    local num="${BASH_REMATCH[1]}"
    local suffix="${BASH_REMATCH[3]}"
    case "$suffix" in
        ""|b)     awk -v n="$num" 'BEGIN { printf "%d\n", int(n / 1024) }' ;;
        k|kb|kib) awk -v n="$num" 'BEGIN { printf "%d\n", int(n) }' ;;
        m|mb|mib) awk -v n="$num" 'BEGIN { printf "%d\n", int(n * 1024) }' ;;
        g|gb|gib) awk -v n="$num" 'BEGIN { printf "%d\n", int(n * 1024 * 1024) }' ;;
        t|tb|tib) awk -v n="$num" 'BEGIN { printf "%d\n", int(n * 1024 * 1024 * 1024) }' ;;
        *)        return 1 ;;
    esac
}

# Compute the final MINT_DATA image size (same auto-enlargement rule used by
# build_data_image) and store DATA_IMAGE_KB / DATA_IMAGE_SIZE.
data_image_plan() {
    local size="$DATA_SIZE"
    local payload_size_kb=0 iso_size_kb=0 iso_present=0 size_kb needed_kb new_mb

    size_kb="$(parse_size_kb "$size")" || die "invalid --data-size: $size (use e.g. 512M, 512MiB, 3G, 3GB)"
    if [ -d "$PAYLOAD" ]; then
        payload_size_kb="$(du -sk "$PAYLOAD" | awk '{print $1}')" \
            || die "du failed sizing payload directory: $PAYLOAD"
    fi
    if [ -f "$ISO" ]; then
        iso_present=1
        iso_size_kb="$(du -sk "$ISO" | awk '{print $1}')" \
            || die "du failed sizing ISO: $ISO"
    fi
    if [ "$payload_size_kb" -gt 0 ] || [ "$iso_present" -eq 1 ]; then
        needed_kb=$(( (payload_size_kb + iso_size_kb) * 3 / 2 + 128 * 1024 ))
        if [ "$needed_kb" -gt "$size_kb" ]; then
            new_mb=$(( (needed_kb + 1023) / 1024 ))
            size="${new_mb}M"
            size_kb=$(( new_mb * 1024 ))
            info "Payload (${payload_size_kb} KiB) + ISO (${iso_size_kb} KiB); enlarging MINT_DATA to $size"
        fi
    fi
    DATA_IMAGE_KB="$size_kb"
    DATA_IMAGE_SIZE="$size"
}

build_data_image() {
    local img="$WORK/mint_data.img"
    local iso_present=0
    if [ -z "${DATA_IMAGE_KB:-}" ] || [ -z "${DATA_IMAGE_SIZE:-}" ]; then
        data_image_plan
    fi
    local size="$DATA_IMAGE_SIZE"
    if [ -f "$ISO" ]; then iso_present=1; fi

    rm -f "$img"
    truncate -s "$size" "$img" \
        || die "truncate failed creating MINT_DATA image $img (size $size; check free space in $WORK)"
    mkfs.vfat -F32 -n MINT_DATA "$img" >/dev/null \
        || die "mkfs.vfat failed creating FAT32 MINT_DATA image $img ($size)"

    local src="$PAYLOAD"
    local dummy="$WORK/dummy-payload"
    if [ ! -d "$src" ] || [ -z "$(find "$src" -mindepth 1 -print -quit 2>/dev/null)" ]; then
        info "payload/ is missing or empty; creating dummy MINT_DATA layout"
        rm -rf "$dummy"
        mkdir -p "$dummy/debs" "$dummy/apps" "$dummy/files"
        printf 'placeholder: payload not built yet\n' > "$dummy/debs/README.placeholder.txt"
        printf 'placeholder: payload not built yet\n' > "$dummy/apps/README.placeholder.txt"
        printf 'placeholder: payload not built yet\n' > "$dummy/files/README.placeholder.txt"
        src="$dummy"
    else
        info "Populating MINT_DATA from $PAYLOAD"
    fi

    # Copy each top-level entry recursively into the FAT image root.
    shopt -s dotglob nullglob
    local entry
    for entry in "$src"/*; do
        mcopy -i "$img" -s "$entry" ::/ \
            || die "mcopy failed copying $entry into MINT_DATA image $img (check image size: --data-size $DATA_SIZE)"
    done
    shopt -u dotglob nullglob

    # Ensure the expected top-level directories exist.
    local d
    for d in debs apps files shared ISO tools; do
        mmd -i "$img" "::/$d" 2>/dev/null || true
    done

    # Copy the ISO file into MINT_DATA/ISO/ so provisioning exercises the
    # retention path; skip gracefully only if the ISO file is absent.
    if [ "$iso_present" -eq 1 ]; then
        local iso_base
        iso_base="$(basename -- "$ISO")"
        mmd -i "$img" "::/ISO" 2>/dev/null || true
        info "Copying ISO $ISO into MINT_DATA ::/ISO/$iso_base"
        mcopy -i "$img" "$ISO" "::/ISO/$iso_base" \
            || die "mcopy failed copying ISO $ISO into MINT_DATA image $img (check image size: --data-size $DATA_SIZE)"
    else
        info "ISO not found: $ISO; skipping ISO/ copy into MINT_DATA"
    fi

    # Populate MINT_DATA/tools/ the way write-usb.sh does, so the QEMU install
    # exercises the replicator retention/carry path end to end.
    local tool
    for tool in write-usb.sh replicate-usb.sh; do
        if [ -f "$SCRIPT_DIR/$tool" ]; then
            mcopy -i "$img" "$SCRIPT_DIR/$tool" "::/tools/$tool" \
                || die "mcopy failed copying $SCRIPT_DIR/$tool into MINT_DATA image $img ::/tools/$tool"
        else
            info "WARNING: $SCRIPT_DIR/$tool not found; MINT_DATA/tools/ will lack $tool"
        fi
    done
    sync
    info "MINT_DATA image ready: $img ($size)"
}

# ---------------------------------------------------------------------------
# Locate OVMF firmware (UEFI mode)
# ---------------------------------------------------------------------------
find_ovmf() {
    OVMF_CODE=""
    OVMF_VARS=""
    local code vars
    for pair in \
        "/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd" \
        "/usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd" \
        "/usr/share/ovmf/OVMF_CODE.fd:/usr/share/ovmf/OVMF_VARS.fd"; do
        code="${pair%%:*}"
        vars="${pair##*:}"
        if [ -r "$code" ] && [ -r "$vars" ]; then
            OVMF_CODE="$code"
            OVMF_VARS="$vars"
            return 0
        fi
    done
    if [ -r /usr/share/ovmf/OVMF.fd ]; then
        OVMF_CODE="/usr/share/ovmf/OVMF.fd"
        OVMF_VARS=""
        return 0
    fi
    return 1
}

# Return the nearest existing ancestor of a path (for df on a not-yet-created WORK).
nearest_existing_dir() {
    local d="${1:-}"
    if [ -z "$d" ]; then printf '/\n'; return 0; fi
    d="$(realpath -m -- "$d" 2>/dev/null || printf '%s' "$d")"
    while [ ! -d "$d" ]; do
        local parent
        parent="$(dirname -- "$d")"
        if [ "$parent" = "$d" ]; then break; fi
        d="$parent"
    done
    printf '%s\n' "${d:-/}"
}

# Refuse before creating any VM asset when the host filesystem lacks room for
# the auto-sized MINT_DATA image plus expected qcow2 growth per target disk.
check_disk_space_preflight() {
    local work_real base free_kb required_kb=0 reclaim_kb=0 data_kb=0
    local target_kb reserve_kb candidates=0 i disk f kb avail_kb
    local need_note req_g avail_g

    work_real="$(realpath -m -- "$WORK" 2>/dev/null || printf '%s' "$WORK")"
    base="$(nearest_existing_dir "$work_real")"
    free_kb="$(df -Pk "$base" 2>/dev/null | awk 'NR==2 {print $4}')"
    case "${free_kb:-}" in
        ''|*[!0-9]*) die "could not determine free disk space for $base (df -Pk failed)" ;;
    esac

    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        data_image_plan
        data_kb="$DATA_IMAGE_KB"
        required_kb=$(( required_kb + data_kb ))
        # build_data_image always rm -f's and recreates mint_data.img, so its
        # current allocated blocks are reclaimable on a non-fresh re-run too.
        if [ -f "$WORK/mint_data.img" ]; then
            kb="$(du -sk -- "$WORK/mint_data.img" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
            case "${kb:-}" in ''|*[!0-9]*) kb=0 ;; esac
            reclaim_kb=$(( reclaim_kb + kb ))
        fi
    fi

    target_kb="$(parse_size_kb "$TARGET_SIZE")" || die "invalid --target-size: $TARGET_SIZE"
    reserve_kb=$(( TARGET_RESERVE_GIB * 1024 * 1024 ))
    if [ "$reserve_kb" -gt "$target_kb" ]; then reserve_kb="$target_kb"; fi
    for i in $(seq 1 "$TARGETS"); do
        disk="$WORK/target${i}.qcow2"
        if [ ! -f "$disk" ] || [ "$FRESH" -eq 1 ]; then
            candidates=$((candidates + 1))
            required_kb=$(( required_kb + reserve_kb ))
        fi
    done
    if [ "$FRESH" -eq 1 ]; then
        for f in "$WORK"/target*.qcow2 "$WORK/OVMF_VARS.fd"; do
            [ -f "$f" ] || continue
            kb="$(du -sk -- "$f" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
            case "${kb:-}" in ''|*[!0-9]*) kb=0 ;; esac
            reclaim_kb=$(( reclaim_kb + kb ))
        done
    fi
    if [ "$BOOT_INSTALLED" -eq 1 ] && [ "$candidates" -eq 0 ]; then
        info "disk-space preflight OK: booting existing target1.qcow2 (no new VM assets)"
        return 0
    fi
    required_kb=$(( required_kb + 131072 ))  # 128 MiB metadata/firmware margin
    avail_kb=$(( free_kb + reclaim_kb ))
    need_note="data image $((data_kb / 1024)) MiB + ${candidates} target(s) x $((reserve_kb / 1024)) MiB reserve + 128 MiB margin"
    if [ "$required_kb" -gt "$avail_kb" ]; then
        req_g="$(awk -v k="$required_kb" 'BEGIN { printf "%.1f", k / 1048576 }')"
        avail_g="$(awk -v k="$avail_kb" 'BEGIN { printf "%.1f", k / 1048576 }')"
        die "not enough free disk space on $base for VM assets: need ${required_kb} KiB (${req_g} GiB: ${need_note}), only ${avail_kb} KiB available (${avail_g} GiB: ${free_kb} KiB free + ${reclaim_kb} KiB reclaimable). Free space, reduce --targets/--target-size, or set TARGET_RESERVE_GIB."
    fi
    info "disk-space preflight OK: need ${required_kb} KiB on $base, ${avail_kb} KiB available (${free_kb} free + ${reclaim_kb} reclaimable; ${need_note})"
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
preflight_start() {
    require_tools qemu-system-x86_64 qemu-img python3
    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        [ -f "$ISO" ] || die "ISO not found: $ISO (run scripts/build-iso.sh first)"
        require_tools mkfs.vfat mcopy mmd mdir
    fi
    [ "$TARGETS" -ge 1 ] 2>/dev/null || die "--targets must be a positive integer"
    if [ "$MODE" = "uefi" ]; then
        find_ovmf || die "OVMF firmware not found on host (checked /usr/share/OVMF and /usr/share/ovmf); UEFI mode unavailable"
        [ -r "$OVMF_CODE" ] || die "OVMF firmware not readable: $OVMF_CODE"
        if [ -n "$OVMF_VARS" ]; then
            [ -r "$OVMF_VARS" ] || die "OVMF vars template not readable: $OVMF_VARS"
        fi
    fi
    check_disk_space_preflight
}

action_start() {
    local existing_pid
    if existing_pid="$(vm_pid)"; then
        die "a VM is already running in $WORK (pid $existing_pid); run 'stop' or 'clean' first"
    fi
    local running line listing=""
    while IFS= read -r running; do
        [ -n "$running" ] || continue
        listing="$listing  ${running%%$'\t'*} (pid ${running#*$'\t'})"$'\n'
    done < <(find_running_vms_under_scratch)
    if [ -n "$listing" ]; then
        die "a VM is already running under $SCRATCH; stop it before starting another:"$'\n'"$listing"
    fi

    preflight_start

    if [ "$FRESH" -eq 1 ]; then
        local fresh_files=() f
        for f in "$WORK"/target*.qcow2 "$WORK/mint_data.img" "$WORK/OVMF_VARS.fd"; do
            [ -e "$f" ] && fresh_files+=("$f")
        done
        info "--fresh will delete:"
        if [ "${#fresh_files[@]}" -gt 0 ]; then
            for f in "${fresh_files[@]}"; do
                info "  $f"
            done
        else
            info "  (nothing to delete in $WORK)"
        fi
        confirm "Recreate disks/images in $WORK?" || die "aborted"
        if [ "${#fresh_files[@]}" -gt 0 ]; then
            rm -f "${fresh_files[@]}"
        fi
    fi
    mkdir -p "$WORK"
    chmod 700 "$WORK" || die "failed to set private permissions on work directory: $WORK"

    # For boot-installed, validate the existing disk before creating anything.
    if [ "$BOOT_INSTALLED" -eq 1 ]; then
        [ -f "$WORK/target1.qcow2" ] || die "target1.qcow2 not found in $WORK (install first or avoid --fresh)"
    fi

    # Target disks (qcow2, sparse).
    local i
    for i in $(seq 1 "$TARGETS"); do
        local disk="$WORK/target${i}.qcow2"
        if [ ! -f "$disk" ]; then
            info "Creating target disk $disk ($TARGET_SIZE)"
            qemu-img create -f qcow2 "$disk" "$TARGET_SIZE" >/dev/null \
                || die "qemu-img create failed for $disk (size $TARGET_SIZE; check free space in $WORK)"
        fi
    done

    # MINT_DATA FAT32 image (not needed when booting an installed disk).
    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        build_data_image
    fi

    # Virtualization backend.
    local accel="kvm" cpu="host" machine="q35"
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
        accel="kvm"; cpu="host"
    else
        info "WARNING: /dev/kvm not available; falling back to TCG (slow)"
        accel="tcg"; cpu="max"
    fi

    local boot_order="d"
    [ "$BOOT_INSTALLED" -eq 1 ] && boot_order="c"
    local qemu_args=(
        -name "mint-test-$MODE"
        -machine "${machine},accel=${accel}"
        -cpu "$cpu"
        -smp "$SMP"
        -m "$MEM"
        -display none
        -vga std
        -nic none
        -boot "order=$boot_order"
        -qmp "unix:$QMP_SOCK,server=on,wait=off"
        -monitor "unix:$HMP_SOCK,server=on,wait=off"
        -serial "file:$WORK/serial.log"
        -pidfile "$WORK/qemu.pid"
    )
    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        qemu_args+=(
            -cdrom "$ISO"
            -drive "if=none,id=payload,file=$WORK/mint_data.img,format=raw"
            -device "qemu-xhci,id=xhci"
            -device "usb-storage,drive=payload,bus=xhci.0"
        )
    fi
    for i in $(seq 1 "$TARGETS"); do
        qemu_args+=(-drive "file=$WORK/target${i}.qcow2,format=qcow2,if=virtio")
    done

    if [ "$MODE" = "uefi" ]; then
        if [ -n "$OVMF_VARS" ]; then
            if [ ! -f "$WORK/OVMF_VARS.fd" ] || [ "$FRESH" -eq 1 ]; then
                cp "$OVMF_VARS" "$WORK/OVMF_VARS.fd" \
                    || die "failed to copy OVMF_VARS $OVMF_VARS to $WORK/OVMF_VARS.fd"
                chmod u+w "$WORK/OVMF_VARS.fd"
            fi
            qemu_args+=(
                -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE"
                -drive "if=pflash,format=raw,unit=1,file=$WORK/OVMF_VARS.fd"
            )
            info "UEFI firmware: $OVMF_CODE + $OVMF_VARS"
        else
            qemu_args+=(-bios "$OVMF_CODE")
            info "UEFI firmware: $OVMF_CODE (single-file)"
        fi
    fi

    printf '%q ' qemu-system-x86_64 "${qemu_args[@]}" > "$WORK/qemu.cmd"
    printf '\n' >> "$WORK/qemu.cmd"
    {
        printf 'ACTION=%s\n' "$(runenv_encode start)"
        printf 'MODE=%s\n' "$(runenv_encode "$MODE")"
        printf 'ISO=%s\n' "$(runenv_encode "$ISO")"
        printf 'WORK=%s\n' "$(runenv_encode "$WORK")"
    } > "$WORK/run.env"

    info "Starting QEMU ($MODE, accel=$accel, RAM=${MEM}M, cpus=$SMP)"
    rm -f "$WORK/qemu.pid" "$QMP_SOCK" "$HMP_SOCK"
    local launcher=(setsid)
    command -v setsid >/dev/null 2>&1 || launcher=()
    STARTED_PID=""
    trap 'cleanup_started_vm; exit 130' INT
    trap 'cleanup_started_vm; exit 143' TERM
    nohup "${launcher[@]}" qemu-system-x86_64 "${qemu_args[@]}" \
        </dev/null >"$WORK/qemu.log" 2>&1 &
    STARTED_PID=$!

    # Wait for QEMU's -pidfile and the monitor sockets; trust -pidfile only.
    local ready=0 pid=""
    for _ in $(seq 1 50); do
        if [ -s "$WORK/qemu.pid" ]; then
            pid="$(cat "$WORK/qemu.pid" 2>/dev/null || true)"
            if [ -n "$pid" ] && pid_is_qemu "$pid" "$WORK"; then
                if [ -S "$QMP_SOCK" ] && [ -S "$HMP_SOCK" ]; then
                    ready=1
                    break
                fi
            elif [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
                break
            fi
        fi
        sleep 0.2
    done
    if [ "$ready" -ne 1 ]; then
        cleanup_started_vm
        STARTED_PID=""
        trap - INT TERM
        echo "--- qemu.log ---" >&2
        cat "$WORK/qemu.log" >&2 || true
        die "QEMU failed to become ready (pidfile/monitor sockets did not appear)"
    fi
    if ! chmod 700 "$QMP_SOCK" "$HMP_SOCK" 2>/dev/null; then
        cleanup_started_vm
        STARTED_PID=""
        trap - INT TERM
        die "could not restrict QMP/HMP monitor socket permissions to 0700"
    fi
    STARTED_PID=""
    trap - INT TERM

    if mkdir -p "$SCRATCH" 2>/dev/null && printf '%s\n' "$WORK" > "$SCRATCH/mint-vm-current" 2>/dev/null; then
        info "active VM recorded: $SCRATCH/mint-vm-current"
    else
        info "WARNING: could not record active VM at $SCRATCH/mint-vm-current"
    fi
    info "VM started: pid $pid"
    info "  work dir: $WORK"
    info "  QMP:      $QMP_SOCK"
    info "  HMP:      $HMP_SOCK"
    info "  serial:   $WORK/serial.log"
    local drive_list=""
    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        drive_list="$ISO (cdrom), $WORK/mint_data.img (MINT_DATA, USB mass storage)"
    fi
    for ((i = 1; i <= TARGETS; i++)); do
        [ -n "$drive_list" ] && drive_list+=", "
        drive_list+="$WORK/target${i}.qcow2"
    done
    info "  drives:   $drive_list"
}

action_stop() {
    local pid
    if ! pid="$(vm_pid)"; then
        info "no VM running in $WORK"
        rm -f "$WORK/qemu.pid"
        clear_active_marker
        return 0
    fi
    info "Stopping VM pid $pid"
    if [ -S "$HMP_SOCK" ]; then
        hmp_send "quit" >/dev/null 2>&1 || true
    fi
    for _ in $(seq 1 20); do
        pid_is_qemu "$pid" "$WORK" || break
        sleep 0.25
    done
    if pid_is_qemu "$pid" "$WORK"; then
        kill "$pid" 2>/dev/null || true
        sleep 0.5
    fi
    if pid_is_qemu "$pid" "$WORK"; then
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$WORK/qemu.pid"
    clear_active_marker
    info "VM stopped"
}

action_status() {
    local pid iso="${ISO:-unknown}"
    if [ -f "$WORK/run.env" ]; then
        local saved_iso=""
        if saved_iso="$(runenv_get "$WORK/run.env" ISO)"; then
            if [ -n "$saved_iso" ]; then iso="$saved_iso"; fi
        fi
    fi
    if pid="$(vm_pid)"; then
        echo "running pid=$pid work=$WORK iso=$iso"
        [ -f "$WORK/qemu.cmd" ] && echo "cmd: $(cat "$WORK/qemu.cmd")"
    else
        echo "not running work=$WORK"
        return 1
    fi
}

action_screenshot() {
    vm_pid >/dev/null || die "VM is not running in $WORK"
    local out="${POSITIONAL[0]:-}"
    if [ -z "$out" ]; then
        out="$WORK/screenshot-$(date +%Y%m%d-%H%M%S).png"
    fi
    case "$out" in
        /*) ;;
        *) out="$PWD/$out" ;;
    esac
    case "$out" in
        *[[:space:]]*) die "screenshot path must not contain whitespace: $out" ;;
    esac
    local out_dir out_base ppm_base ppm want_ppm=0
    out_dir="$(dirname "$out")"
    out_base="$(basename "$out")"
    mkdir -p "$out_dir"
    case "$out_base" in
        *.ppm|*.PPM)
            want_ppm=1
            ppm_base="$out_base"
            ;;
        *.*)
            ppm_base="${out_base%.*}.ppm"
            ;;
        *)
            ppm_base="$out_base.ppm"
            ;;
    esac
    ppm="$out_dir/$ppm_base"
    if [ "$want_ppm" -eq 0 ]; then
        command -v convert >/dev/null 2>&1 \
            || die "cannot produce PNG screenshot: ImageMagick 'convert' not found (install imagemagick or pass a .ppm output path)"
    fi
    rm -f "$ppm"
    hmp_send "screendump $ppm" >/dev/null || true
    for _ in $(seq 1 30); do
        [ -s "$ppm" ] && break
        sleep 0.1
    done
    [ -s "$ppm" ] || die "screendump did not produce $ppm"
    if [ "$want_ppm" -eq 1 ]; then
        if [ "$ppm" != "$out" ]; then
            mv "$ppm" "$out"
        fi
    else
        convert "$ppm" "$out" \
            || die "ImageMagick 'convert' failed converting $ppm to $out (PPM left at $ppm)"
        rm -f "$ppm"
    fi
    echo "$out"
}

action_key() {
    vm_pid >/dev/null || die "VM is not running in $WORK"
    [ "${#POSITIONAL[@]}" -ge 1 ] || die "key requires at least one combo (e.g. down, ret, ctrl-alt-f2)"
    local combo out flat
    for combo in "${POSITIONAL[@]}"; do
        if ! out="$(hmp_send "sendkey $combo $HOLD_MS" 2>&1)"; then
            echo "test-vm: ERROR: failed to send key combo '$combo' over HMP" >&2
            return 1
        fi
        if grep -qiE '(^|[^a-z])error|invalid|unknown command' <<<"$out"; then
            flat="$(tr '\n' ' ' <<<"$out")"
            echo "test-vm: ERROR: HMP rejected key combo '$combo': $flat" >&2
            return 1
        fi
        sleep 0.25
    done
}

action_type() {
    vm_pid >/dev/null || die "VM is not running in $WORK"
    local text="${POSITIONAL[0]:-}"
    [ -n "$text" ] || die "type requires text"
    python3 - "$HMP_SOCK" "$text" "$HOLD_MS" <<'PY'
import socket, sys, time
sock_path, text, hold = sys.argv[1], sys.argv[2], sys.argv[3]
keymap = {
    " ": "spc", "-": "minus", "=": "equal", ".": "dot", ",": "comma",
    "/": "slash", "_": "shift-minus", ":": "shift-semicolon", "@": "shift-2",
    "!": "shift-1", "?": "shift-slash", "*": "shift-8", "+": "shift-equal",
    ";": "semicolon", "'": "apostrophe", "\"": "shift-apostrophe",
    "(": "shift-9", ")": "shift-0", "[": "bracket_left", "]": "bracket_right",
    "{": "shift-bracket_left", "}": "shift-bracket_right", "<": "shift-comma",
    ">": "shift-dot", "|": "shift-backslash", "\\": "backslash",
    "$": "shift-4", "&": "shift-7", "#": "shift-3", "%": "shift-5",
    "^": "shift-6", "~": "shift-grave_accent", "`": "grave_accent",
}
def combo(ch):
    if ch in keymap:
        return keymap[ch]
    if "a" <= ch <= "z" or "0" <= ch <= "9":
        return ch
    if "A" <= ch <= "Z":
        return "shift-" + ch.lower()
    raise SystemExit(f"test-vm: ERROR: unsupported character: {ch!r}")
for ch in text:
    k = combo(ch)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(1.0)
    s.connect(sock_path)
    s.sendall(f"sendkey {k} {hold}\n".encode())
    time.sleep(0.12)
    s.close()
    time.sleep(0.05)
PY
}

action_hmp() {
    vm_pid >/dev/null || die "VM is not running in $WORK"
    [ "${#POSITIONAL[@]}" -ge 1 ] || die "hmp requires a command"
    local cmd="${POSITIONAL[*]}"
    hmp_send "$cmd"
}

action_qmp() {
    vm_pid >/dev/null || die "VM is not running in $WORK"
    [ "${#POSITIONAL[@]}" -ge 1 ] || die "qmp requires a JSON command or execute name"
    local payload="${POSITIONAL[*]}"
    qmp_send "$payload"
}

action_clean() {
    local work_real scratch_real safe=0
    work_real="$(realpath -m -- "$WORK" 2>/dev/null || printf '%s\n' "$WORK")"
    scratch_real="$(realpath -m -- "$SCRATCH" 2>/dev/null || printf '%s\n' "$SCRATCH")"
    if [ "$work_real" != "$scratch_real" ]; then
        case "$work_real" in
            "$scratch_real"/*) safe=1 ;;
        esac
    fi
    if [ "$safe" -ne 1 ]; then
        die "refusing to clean $WORK: not under scratch root $SCRATCH"
    fi
    if [ ! -d "$WORK" ]; then
        info "Nothing to clean ($WORK does not exist)"
        clear_active_marker
        return 0
    fi
    info "clean will delete: $WORK"
    local entry
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        info "  $entry"
    done < <(find "$WORK" -mindepth 1 -maxdepth 1 2>/dev/null | sort)
    confirm "Delete $WORK and stop its VM?" || die "aborted"
    action_stop >/dev/null 2>&1 || true
    rm -rf "$WORK" || die "failed to remove work directory: $WORK"
    clear_active_marker
    info "Removed $WORK"
}

action_boot_installed() {
    BOOT_INSTALLED=1
    action_start
}

action_check_installed() {
    require_tools guestfish
    local disk="${POSITIONAL[0]:-}"
    [ -n "$disk" ] || die "check-installed requires a qcow2 disk path"
    [ -f "$disk" ] || die "disk not found: $disk"
    info "Inspecting $disk read-only with guestfish"
    if ! guestfish --ro -a "$disk" -i sh '
        echo "=== /etc/os-release ==="
        cat /etc/os-release 2>/dev/null || true
        echo "=== users ==="
        ls /home 2>/dev/null || true
        echo "=== key binaries ==="
        for b in inkscape libreoffice freecad calibre mc klavaro dict thunderbird; do
            if command -v "$b" >/dev/null 2>&1; then echo "$b: present"; else echo "$b: absent"; fi
        done
        echo "=== /usr/local/bin ==="
        ls -la /usr/local/bin 2>/dev/null || true
        echo "=== log tail ==="
        tail -n 20 /var/log/mint-autoinstall.log 2>/dev/null || true
    '; then
        die "guestfish could not start its appliance (on this host supermin cannot read /boot/vmlinuz*); use 'boot-installed' to boot target1.qcow2 visually instead"
    fi
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
case "$ACTION" in
    start)             action_start ;;
    stop)              action_stop ;;
    status)            action_status ;;
    screenshot|shot)   action_screenshot ;;
    key|sendkey)       action_key ;;
    type)              action_type ;;
    hmp)               action_hmp ;;
    qmp)               action_qmp ;;
    clean)             action_clean ;;
    check-installed)   action_check_installed ;;
    boot-installed)    action_boot_installed ;;
    help)              usage ;;
    *)                 die_usage "unknown action: $ACTION (try --help)" ;;
esac
