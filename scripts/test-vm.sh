#!/usr/bin/env bash
# QEMU/KVM test harness for the Linux Mint 22.3 remastered ISO.
#
# Creates qcow2 target disk(s), a FAT32 MINT_DATA image populated from
# payload/ (or dummy dirs if payload is not ready), boots the ISO with
# -nic none in BIOS or UEFI mode, and provides monitor helpers:
#   start | stop | status | screenshot [file] | key <combo>... | type <text>
#   hmp <cmd> | qmp <json> | check-installed <qcow2> | clean
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRATCH="${SCRATCH:-${XDG_CACHE_HOME:-$HOME/.cache}/mint-autoinstall/scratch}"

ACTION=""
POSITIONAL=()
MODE="${MODE:-bios}"
NAME="${NAME:-}"
WORK="${WORK:-}"
ISO="${ISO:-$PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso}"
PAYLOAD="${PAYLOAD:-$PROJECT_DIR/payload}"
TARGETS="${TARGETS:-1}"
TARGET_SIZE="${TARGET_SIZE:-40G}"
MEM="${MEM:-4096}"
SMP="${SMP:-2}"
DATA_SIZE="${DATA_SIZE:-512M}"
FRESH=0
HOLD_MS="${HOLD_MS:-100}"
BOOT_INSTALLED=0
QMP_SOCK=""
HMP_SOCK=""

die() { echo "test-vm: ERROR: $*" >&2; exit 1; }
info() { echo "test-vm: $*"; }

usage() {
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
  clean                 Stop the VM and delete its work directory
  check-installed DISK  Try to inspect an installed qcow2 via guestfish (may be
                        blocked if host /boot/vmlinuz is unreadable)
  boot-installed        Boot target1.qcow2 directly (no ISO) for visual checks

Options:
  --mode bios|uefi      Firmware mode (default: bios)
  --iso PATH            Remastered ISO (default: $ISO)
  --payload DIR         Payload directory to copy into MINT_DATA (default: $PAYLOAD)
  --work DIR            Work directory (default: $SCRATCH/mint-vm-<mode>)
  --name NAME           Use work dir $SCRATCH/mint-vm-<NAME> (instead of --mode)
  --targets N           Number of qcow2 target disks to create (default: 1)
  --target-size SIZE    Virtual size per target disk (default: 40G)
  --mem MB              RAM in MiB (default: 4096)
  --smp N               vCPUs (default: 2)
  --data-size SIZE      MINT_DATA image size (default: 512M)
  --fresh               Recreate target disks and MINT_DATA image on start
  --hold-ms N           Key hold time for sendkey (default: 100)
  -h, --help            Show this help

Examples:
  $(basename "$0") start --mode bios
  $(basename "$0") screenshot --mode bios /tmp/bios.png
  $(basename "$0") key --mode bios down
  $(basename "$0") key --mode bios ret
  $(basename "$0") stop --mode bios
EOF
}

# ---------------------------------------------------------------------------
# Parse arguments. Options may appear before or after the action.
# ---------------------------------------------------------------------------
while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)        MODE="${2:-}"; shift 2 ;;
        --mode=*)      MODE="${1#*=}"; shift ;;
        --iso)         ISO="${2:-}"; shift 2 ;;
        --iso=*)       ISO="${1#*=}"; shift ;;
        --payload)     PAYLOAD="${2:-}"; shift 2 ;;
        --payload=*)   PAYLOAD="${1#*=}"; shift ;;
        --work)        WORK="${2:-}"; shift 2 ;;
        --work=*)      WORK="${1#*=}"; shift ;;
        --name)        NAME="${2:-}"; shift 2 ;;
        --name=*)      NAME="${1#*=}"; shift ;;
        --targets)     TARGETS="${2:-}"; shift 2 ;;
        --targets=*)   TARGETS="${1#*=}"; shift ;;
        --target-size) TARGET_SIZE="${2:-}"; shift 2 ;;
        --target-size=*) TARGET_SIZE="${1#*=}"; shift ;;
        --mem)         MEM="${2:-}"; shift 2 ;;
        --mem=*)       MEM="${1#*=}"; shift ;;
        --smp)         SMP="${2:-}"; shift 2 ;;
        --smp=*)       SMP="${1#*=}"; shift ;;
        --data-size)   DATA_SIZE="${2:-}"; shift 2 ;;
        --data-size=*) DATA_SIZE="${1#*=}"; shift ;;
        --hold-ms)     HOLD_MS="${2:-}"; shift 2 ;;
        --hold-ms=*)   HOLD_MS="${1#*=}"; shift ;;
        --fresh)       FRESH=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        --)            shift; while [ "$#" -gt 0 ]; do POSITIONAL+=("$1"); shift; done ;;
        -*)            die "unknown option: $1 (try --help)" ;;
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
    *) die "--mode must be bios or uefi (got: $MODE)" ;;
esac

if [ -z "$WORK" ]; then
    if [ -n "$NAME" ]; then
        WORK="$SCRATCH/mint-vm-$NAME"
    else
        WORK="$SCRATCH/mint-vm-$MODE"
    fi
fi
QMP_SOCK="$WORK/qmp.sock"
HMP_SOCK="$WORK/hmp.sock"

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
require_tools() {
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
    done
}

vm_pid() {
    local pidf="$WORK/qemu.pid"
    if [ -f "$pidf" ]; then
        local pid
        pid="$(cat "$pidf" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi
    return 1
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
            raise SystemExit("QMP connection closed")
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
build_data_image() {
    local img="$WORK/mint_data.img"
    local size="$DATA_SIZE"
    local payload_size_kb=0

    require_tools mkfs.vfat mcopy mmd mdir

    if [ -d "$PAYLOAD" ]; then
        payload_size_kb="$(du -sk "$PAYLOAD" | awk '{print $1}')"
        local needed_kb=$(( payload_size_kb * 3 / 2 + 128 * 1024 ))
        local size_kb
        case "$size" in
            *G|*g) size_kb=$(( ${size%[Gg]} * 1024 * 1024 )) ;;
            *M|*m) size_kb=$(( ${size%[Mm]} * 1024 )) ;;
            *K|*k) size_kb=$(( ${size%[Kk]} )) ;;
            *)     size_kb=$(( size / 1024 )) ;;
        esac
        if [ "$needed_kb" -gt "$size_kb" ]; then
            local new_mb=$(( (needed_kb + 1023) / 1024 ))
            size="${new_mb}M"
            info "Payload is ${payload_size_kb} KiB; enlarging MINT_DATA to $size"
        fi
    fi

    rm -f "$img"
    truncate -s "$size" "$img"
    mkfs.vfat -F32 -n MINT_DATA "$img" >/dev/null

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
        mcopy -i "$img" -s "$entry" ::/
    done
    shopt -u dotglob nullglob

    # Ensure the expected top-level directories exist.
    local d
    for d in debs apps files; do
        mmd -i "$img" "::/$d" 2>/dev/null || true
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

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
action_start() {
    require_tools qemu-system-x86_64 qemu-img python3
    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        [ -f "$ISO" ] || die "ISO not found: $ISO (run scripts/build-iso.sh first)"
    fi
    [ "$TARGETS" -ge 1 ] 2>/dev/null || die "--targets must be a positive integer"

    local existing_pid
    if existing_pid="$(vm_pid)"; then
        die "a VM is already running in $WORK (pid $existing_pid); run 'stop' or 'clean' first"
    fi

    mkdir -p "$WORK"
    if [ "$FRESH" -eq 1 ]; then
        info "--fresh: removing old disks/images from $WORK"
        rm -f "$WORK"/target*.qcow2 "$WORK/mint_data.img" "$WORK/OVMF_VARS.fd"
    fi

    # Target disks (qcow2, sparse).
    local i
    for i in $(seq 1 "$TARGETS"); do
        local disk="$WORK/target${i}.qcow2"
        if [ ! -f "$disk" ]; then
            info "Creating target disk $disk ($TARGET_SIZE)"
            qemu-img create -f qcow2 "$disk" "$TARGET_SIZE" >/dev/null
        fi
    done

    # MINT_DATA FAT32 image (not needed when booting an installed disk).
    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        build_data_image
    else
        [ -f "$WORK/target1.qcow2" ] || die "target1.qcow2 not found in $WORK"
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
            -drive "file=$WORK/mint_data.img,format=raw,if=virtio"
        )
    fi
    for i in $(seq 1 "$TARGETS"); do
        qemu_args+=(-drive "file=$WORK/target${i}.qcow2,format=qcow2,if=virtio")
    done

    if [ "$MODE" = "uefi" ]; then
        find_ovmf || die "OVMF firmware not found on host (checked /usr/share/OVMF and /usr/share/ovmf); UEFI mode unavailable"
        if [ -n "$OVMF_VARS" ]; then
            cp "$OVMF_VARS" "$WORK/OVMF_VARS.fd"
            chmod u+w "$WORK/OVMF_VARS.fd"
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
    printf 'ACTION=%q\nMODE=%q\nISO=%q\nWORK=%q\n' start "$MODE" "$ISO" "$WORK" > "$WORK/run.env"

    info "Starting QEMU ($MODE, accel=$accel, RAM=${MEM}M, cpus=$SMP)"
    local launcher=(setsid)
    command -v setsid >/dev/null 2>&1 || launcher=()
    nohup "${launcher[@]}" qemu-system-x86_64 "${qemu_args[@]}" \
        </dev/null >"$WORK/qemu.log" 2>&1 &
    echo $! > "$WORK/qemu.pid"

    # Wait for QMP/HMP sockets and a live process.
    local ready=0
    for _ in $(seq 1 50); do
        if ! kill -0 "$(cat "$WORK/qemu.pid" 2>/dev/null)" 2>/dev/null; then
            echo "--- qemu.log ---" >&2
            cat "$WORK/qemu.log" >&2 || true
            die "QEMU exited during startup"
        fi
        if [ -S "$QMP_SOCK" ] && [ -S "$HMP_SOCK" ]; then
            ready=1
            break
        fi
        sleep 0.2
    done
    if [ "$ready" -ne 1 ]; then
        echo "--- qemu.log ---" >&2
        cat "$WORK/qemu.log" >&2 || true
        die "QEMU monitor sockets did not appear"
    fi

    info "VM started: pid $(cat "$WORK/qemu.pid")"
    info "  work dir: $WORK"
    info "  QMP:      $QMP_SOCK"
    info "  HMP:      $HMP_SOCK"
    info "  serial:   $WORK/serial.log"
    local drive_list=""
    if [ "$BOOT_INSTALLED" -eq 0 ]; then
        drive_list="$ISO (cdrom), $WORK/mint_data.img (MINT_DATA)"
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
        return 0
    fi
    info "Stopping VM pid $pid"
    if [ -S "$HMP_SOCK" ]; then
        hmp_send "quit" >/dev/null 2>&1 || true
    fi
    for _ in $(seq 1 20); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.25
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        sleep 0.5
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$WORK/qemu.pid"
    info "VM stopped"
}

action_status() {
    local pid
    if pid="$(vm_pid)"; then
        echo "running pid=$pid work=$WORK iso=${ISO:-unknown}"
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
    mkdir -p "$(dirname "$out")"
    local want_ppm=0
    case "$out" in
        *.ppm|*.PPM) want_ppm=1 ;;
    esac
    local ppm="${out%.*}.ppm"
    rm -f "$ppm"
    hmp_send "screendump $ppm" >/dev/null || true
    for _ in $(seq 1 30); do
        [ -s "$ppm" ] && break
        sleep 0.1
    done
    [ -s "$ppm" ] || die "screendump did not produce $ppm"
    if [ "$want_ppm" -eq 1 ]; then
        mv "$ppm" "$out"
    elif command -v convert >/dev/null 2>&1; then
        convert "$ppm" "$out"
        rm -f "$ppm"
    else
        out="$ppm"
    fi
    echo "$out"
}

action_key() {
    vm_pid >/dev/null || die "VM is not running in $WORK"
    [ "${#POSITIONAL[@]}" -ge 1 ] || die "key requires at least one combo (e.g. down, ret, ctrl-alt-f2)"
    local combo
    for combo in "${POSITIONAL[@]}"; do
        hmp_send "sendkey $combo $HOLD_MS" >/dev/null || true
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
    raise SystemExit(f"unsupported character: {ch!r}")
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
    action_stop >/dev/null 2>&1 || true
    if [ -d "$WORK" ]; then
        rm -rf "$WORK"
        info "Removed $WORK"
    else
        info "Nothing to clean ($WORK does not exist)"
    fi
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
    *)                 usage >&2; die "unknown action: $ACTION" ;;
esac
