#!/bin/bash
#
# Linux Mint 22.3 unattended installer - pre-install dialog script
#
# Run by Ubiquity in the live environment from partman/early_command
# (see /cdrom/preseed/mint.seed).  It selects one internal disk (never the
# live USB device), requires an explicit erase confirmation, warns (non-blocking)
# about network adapters without a kernel driver, collects per-machine identity
# details, and writes the answers to debconf.  Cancel aborts the installation
# without modifying any disk.
#
# Uses only bash, zenity, lsblk, lspci and debconf tooling (plus coreutils/util-linux).
#
set -u

# Ubiquity's early_command environment can inherit a non-UTF-8 locale (e.g.
# LANG=en_US from ubiquity-dm's set_locale).  Under such a locale zenity's
# GOption argument parser rejects non-ASCII argv values ("This option is not
# available") and dialogs fail closed.  Force a UTF-8 locale for all dialogs.
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

# Private, symlink-safe diagnostics directory/log: mktemp -d is created 0700
# and the log file is created with O_EXCL (0600) inside it, so a pre-existing
# fixed-path /tmp/preinstall.log symlink or writable file cannot redirect
# root's output.  Error dialogs report the actual $LOG path.  On a clean exit
# the private directory is removed; on a fatal (non-zero) exit the directory
# and log are retained for diagnostics because the error dialogs point at
# $LOG.  Leftover dirs from earlier runs are pruned at startup (only real
# directories matching mint-preinstall.*, owned by this euid, mode 0700, never
# the current one or symlinks).
PREINSTALL_TMP=""
LOG="/dev/null"
if command -v mktemp >/dev/null 2>&1; then
    PREINSTALL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/mint-preinstall.XXXXXX" 2>/dev/null || true)"
fi
if [ -n "$PREINSTALL_TMP" ] && [ -d "$PREINSTALL_TMP" ]; then
    chmod 0700 "$PREINSTALL_TMP" 2>/dev/null || true
    LOG="$(mktemp "${PREINSTALL_TMP}/preinstall.log.XXXXXX" 2>/dev/null || true)"
    if [ -n "$LOG" ] && [ -f "$LOG" ]; then
        chmod 0600 "$LOG" 2>/dev/null || true
    else
        LOG="$PREINSTALL_TMP/preinstall.log"
        (umask 077; : > "$LOG") 2>/dev/null || LOG="/dev/null"
        if [ "$LOG" != "/dev/null" ]; then
            chmod 0600 "$LOG" 2>/dev/null || true
        fi
    fi
fi

# Remove abandoned private dirs from earlier runs.  Conservative: only real
# directories named mint-preinstall.* directly under TMPDIR or /tmp, owned by
# this euid, mode 0700, and never the current PREINSTALL_TMP (or a symlink).
prune_stale_preinstall_dirs() {
    local base d uid
    uid="$(id -u 2>/dev/null || echo 0)"
    for base in "${TMPDIR:-/tmp}" /tmp; do
        [ -d "$base" ] || continue
        for d in "$base"/mint-preinstall.*; do
            [ -d "$d" ] && [ ! -L "$d" ] || continue
            [ -n "${PREINSTALL_TMP:-}" ] && [ "$d" = "$PREINSTALL_TMP" ] && continue
            [ "$(stat -c %u -- "$d" 2>/dev/null || echo x)" = "$uid" ] || continue
            [ "$(stat -c %a -- "$d" 2>/dev/null || echo x)" = "700" ] || continue
            rm -rf -- "$d" 2>/dev/null || true
        done
    done
}

# On success remove the private temp dir/log; on failure keep them so the
# $LOG path shown in error dialogs still resolves.  trap - EXIT makes this
# idempotent and does not disturb any other handler.  set -e safe: all
# cleanup commands tolerate failure.
preinstall_cleanup() {
    local rc=$?
    trap - EXIT
    if [ -n "${PREINSTALL_TMP:-}" ] && [ -d "$PREINSTALL_TMP" ] && [ ! -L "$PREINSTALL_TMP" ]; then
        if [ "$rc" -eq 0 ]; then
            rm -rf -- "$PREINSTALL_TMP" 2>/dev/null || true
        else
            printf '%s [preinstall] Log retained for diagnostics: %s\n' \
                "$(date '+%Y-%m-%d %H:%M:%S')" "${LOG:-unknown}" 2>/dev/null || true
        fi
    fi
}

prune_stale_preinstall_dirs
trap preinstall_cleanup EXIT
exec >>"$LOG" 2>&1

export DEBIAN_FRONTEND=noninteractive

log() {
    printf '%s [preinstall] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

escape_pango() {
    local s="$1"
    s="${s//&/\&amp;}"
    s="${s//</\&lt;}"
    s="${s//>/\&gt;}"
    printf '%s' "$s"
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ---------------------------------------------------------------------------
# debconf helpers
# ---------------------------------------------------------------------------
# early_command runs under the partman debconf frontend: the debconf protocol
# channel is inherited as fd 3 (write) + stdin (reply), with DEBIAN_HAS_FRONTEND
# and DEBCONF_REDIR exported.  The d-i helper /bin/debconf-set sources confmodule
# and uses that live channel.  Do NOT use debconf-communicate /
# debconf-set-selections for writes here: they try to open the debconf database
# directly and fail while Ubiquity holds it locked.
#
# Do NOT use /bin/debconf-get for reads either: its #!/bin/sh script ends with
# `echo "$RET"`, and dash's echo interprets backslashes and leading -n,
# corrupting values containing literal `\n`, `\t`, or `-n`.  get_debconf reads
# RET with printf over the live channel (or parses debconf-communicate's
# escaped reply) instead.
DEBCONF_SET=""
locate_debconf_helpers() {
    local p
    for p in /bin/debconf-set /usr/bin/debconf-set /usr/lib/ubiquity/bin/debconf-set; do
        if [ -x "$p" ]; then
            DEBCONF_SET="$p"
            return 0
        fi
    done
    return 1
}

# Escape a value for the debconf protocol with the "escape" capability
# negotiated: backslash-escape whitespace and backslashes, and encode newline
# as \n.  Without this the protocol split(' ') collapses runs of whitespace
# in passwords/full names and strips leading/trailing spaces.
debconf_escape_value() {
    local s="${1-}" out="" i c
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            '\') out+='\\' ;;
            $'\n') out+='\n' ;;
            ' '|$'\t'|$'\r'|$'\v'|$'\f') out+='\'"$c" ;;
            *)
                case "$c" in
                    [[:space:]]) out+='\'"$c" ;;
                    *) out+="$c" ;;
                esac
                ;;
        esac
    done
    printf '%s' "$out"
}

# Set one value over the inherited d-i debconf channel (confmodule).  The
# value is fed to the child over fd 5 so it never appears in any child's argv
# (world-readable /proc/<pid>/cmdline), while the child's stdin stays free
# for debconf's reply channel; fd 3 is already the request channel because
# DEBCONF_REDIR is inherited set.  Negotiate the escape capability so embedded
# whitespace is preserved instead of being split/rejoined by the protocol.
set_debconf_channel() {
    local key="$1" value="$2" escaped
    escaped="$(debconf_escape_value "$value")"
    sh -c '
        . /usr/share/debconf/confmodule
        db_capb escape
        _v=$(cat <&5)
        db_set "$1" "$_v"
    ' sh "$key" 5< <(printf '%s' "$escaped") >>"$LOG" 2>&1
}

set_debconf_pipe() {
    local key="$1" value="$2" type="${3:-string}" reply code escaped last_line
    if [ -n "${DEBIAN_HAS_FRONTEND:-}" ] && [ -n "${DEBCONF_REDIR:-}" ]; then
        if set_debconf_channel "$key" "$value"; then
            sh -c '. /usr/share/debconf/confmodule; db_fset "$1" seen true' sh "$key" >>"$LOG" 2>&1 || true
            return 0
        fi
        log "ERROR: failed to set debconf key $key over the installer channel"
        return 1
    fi
    # No frontend in the environment (manual run): talk to the database
    # directly; this only works while no Ubiquity process holds the lock.
    escaped="$(debconf_escape_value "$value")"
    reply="$(printf 'CAPB escape\nSET %s %s\n' "$key" "$escaped" | debconf-communicate ubiquity 2>>"$LOG")"
    last_line="$(printf '%s\n' "$reply" | tail -n 1)"
    code="${last_line%% *}"
    if [ "${code:-}" != "0" ]; then
        if ! printf 'ubiquity %s %s %s\n' "$key" "$type" "$value" | debconf-set-selections 2>>"$LOG"; then
            log "ERROR: failed to set debconf key $key"
            return 1
        fi
    fi
    printf 'FSET %s seen true\n' "$key" | debconf-communicate ubiquity >>"$LOG" 2>&1 || true
    return 0
}

set_debconf() {
    local key="$1" value="$2" type="${3:-string}" mode="${4:-}"
    # With a live d-i/Ubiquity debconf channel, always use the escaping channel:
    # it keeps secrets out of argv and preserves whitespace for all values.
    if [ -n "${DEBIAN_HAS_FRONTEND:-}" ] && [ -n "${DEBCONF_REDIR:-}" ]; then
        if set_debconf_channel "$key" "$value"; then
            sh -c '. /usr/share/debconf/confmodule; db_fset "$1" seen true' sh "$key" >>"$LOG" 2>&1 || true
            return 0
        fi
        log "ERROR: failed to set debconf key $key over the installer channel"
        return 1
    fi
    # No frontend in the environment: manual-run fallback.
    if [ "$mode" = "secret" ]; then
        set_debconf_pipe "$key" "$value" "$type"
        return $?
    fi
    if [ -n "$DEBCONF_SET" ]; then
        if "$DEBCONF_SET" "$key" "$value" >>"$LOG" 2>&1; then
            return 0
        fi
        log "debconf-set helper failed for $key"
    fi
    set_debconf_pipe "$key" "$value" "$type"
}

# Read a debconf value over the inherited live frontend channel.  The child
# sources confmodule, negotiates escape (decoded by confmodule itself), and
# writes $RET with printf (never shell echo), so literal backslashes and
# leading '-' survive.
get_debconf_channel() {
    local key="$1"
    sh -c '
        . /usr/share/debconf/confmodule
        db_capb escape >/dev/null 2>&1 || exit 1
        db_get "$1" || exit 1
        printf "%s" "$RET"
    ' sh "$key" 2>>"$LOG"
}

# Fallback when no live frontend channel is inherited: query debconf-communicate
# directly, negotiate escape, and decode either raw (code 0) or escaped
# (code 1: backslash/newline escaping, debconf-escape -u) responses.  The value
# is never passed through shell echo.
get_debconf_communicate() {
    local key="$1" reply last_line code value
    command -v debconf-communicate >/dev/null 2>&1 || return 1
    reply="$(printf 'CAPB escape\nGET %s\n' "$key" | debconf-communicate ubiquity 2>>"$LOG" || true)"
    last_line="$(printf '%s\n' "$reply" | tail -n 1)"
    code="${last_line%% *}"
    value="${last_line#* }"
    case "$code" in
        0)
            printf '%s' "$value"
            return 0
            ;;
        1)
            if command -v debconf-escape >/dev/null 2>&1; then
                printf '%s' "$value" | debconf-escape -u
                return 0
            fi
            log "ERROR: debconf-escape unavailable to decode escaped debconf reply for $key"
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

get_debconf() {
    local key="$1" val
    if [ -n "${DEBIAN_HAS_FRONTEND:-}" ] && [ -n "${DEBCONF_REDIR:-}" ]; then
        if val="$(get_debconf_channel "$key")"; then
            printf '%s\n' "$val"
            return 0
        fi
        log "WARNING: live debconf GET failed for $key; trying debconf-communicate fallback"
    fi
    if val="$(get_debconf_communicate "$key")"; then
        printf '%s\n' "$val"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Abort handling
# ---------------------------------------------------------------------------
abort_install() {
    local reason="$1"
    log "ABORT: $reason"

    # Clear the disk selections so a surviving partman cannot auto-partition.
    set_debconf partman-auto/disk "" string >/dev/null 2>&1 || true
    set_debconf grub-installer/bootdev "" string >/dev/null 2>&1 || true
    set_debconf ubiquity/reboot false boolean >/dev/null 2>&1 || true

    # Stop Ubiquity and its partman child so partitioning can never continue.
    pkill -TERM -f '/usr/lib/ubiquity/bin/ubiquity( |$)' 2>/dev/null || true
    pkill -TERM -f '(^|/)usr/bin/ubiquity( |$)' 2>/dev/null || true
    pkill -TERM -f '(^|/)bin/partman( |$)' 2>/dev/null || true
    pkill -TERM -f 'activate-dmraid' 2>/dev/null || true
    (
        sleep 2
        pkill -KILL -f '/usr/lib/ubiquity/bin/ubiquity( |$)' 2>/dev/null || true
        pkill -KILL -f '(^|/)usr/bin/ubiquity( |$)' 2>/dev/null || true
        pkill -KILL -f '(^|/)bin/partman( |$)' 2>/dev/null || true
    ) >/dev/null 2>&1 &
    sleep 1
    exit 1
}

cancel_install() {
    local reason="$1"
    log "CANCELLED: $reason"
    zenity --info --title "Installation Cancelled" --width 460 --timeout 3 \
        --text "Installation cancelled. No disks were modified." >/dev/null 2>&1 || true
    abort_install "$reason"
}

# ---------------------------------------------------------------------------
# Disk discovery
# ---------------------------------------------------------------------------
find_boot_disk() {
    local name mps parent
    while read -r name mps; do
        [ -n "$name" ] || continue
        [ -b "$name" ] || continue
        case " $mps " in
            *" /cdrom "*|*" /run/live/medium "*|*" /lib/live/mount/medium "*|*" /var/lib/live/medium "*|*" /run/live/rootfs "*)
                parent="$(lsblk -ndo PKNAME "$name" 2>/dev/null | head -n 1)"
                if [ -n "$parent" ]; then
                    printf '/dev/%s\n' "$parent"
                else
                    printf '%s\n' "$name"
                fi
                return 0
                ;;
        esac
    done < <(lsblk -nrpo NAME,MOUNTPOINTS 2>/dev/null)
    return 1
}

disk_contents_state() {
    # Sets DISK_STATE ("EMPTY"/"DIRTY") and DISK_STATE_DETAIL for device $1.
    local dev="$1" line name fs label first=1 whole sigs detail="" siglist=""
    local -a partdesc=()
    DISK_STATE="EMPTY"
    DISK_STATE_DETAIL="empty"

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        if [ "$first" -eq 1 ]; then
            first=0
            continue
        fi
        read -r name fs label <<< "$line"
        [ -n "$name" ] || continue
        if [ -n "$fs" ]; then
            partdesc+=("${name##*/}:${fs}")
        else
            partdesc+=("${name##*/}:unknown")
        fi
        if [ -n "${label:-}" ]; then
            partdesc+=("${name##*/}[${label}]")
        fi
    done < <(lsblk -nrpo NAME,FSTYPE,LABEL "$dev" 2>/dev/null)

    whole="$(lsblk -dnro FSTYPE "$dev" 2>/dev/null | head -n 1)"
    if [ -n "$whole" ]; then
        partdesc+=("whole:${whole}")
    fi
    # Drop wipefs' "TYPE" header row and de-duplicate repeated signature types.
    sigs="$(wipefs -n -O TYPE "$dev" 2>/dev/null | grep -v '^TYPE$' | sort -u || true)"
    if [ -n "$sigs" ]; then
        siglist="$(printf '%s' "$sigs" | tr '\n' ',' | sed 's/,$//')"
    fi

    if [ "${#partdesc[@]}" -gt 0 ] || [ -n "$siglist" ]; then
        DISK_STATE="DIRTY"
        detail="$(IFS=,; printf '%s' "${partdesc[*]}")"
        if [ -n "$siglist" ]; then
            detail="${detail:+${detail}; }signatures:${siglist}"
        fi
        DISK_STATE_DETAIL="$detail"
    fi
}

DISK_DEVS=()
DISK_SIZES=()
DISK_BUSES=()
DISK_MODELS=()
DISK_STATES=()
DISK_DETAILS=()
DISK_SERIALS=()
DISK_BYTES=()

# Disk-size policy for Edumintation.  The installed Linux Mint base filesystem
# alone is 8,354,459,648 bytes (~7.78 GiB; see /casper/filesystem.size on the
# ISO), so 8 GiB is a hard floor: smaller disks cannot hold even the base OS.
# 16 GiB+ is recommended because offline provisioning also needs the ~1.7 GB
# payload and retains the ISO + deployment payload (~4.8 GB) under
# /var/lib/edumintation for cloning.  8-16 GiB is warned and permitted only
# with explicit confirmation.
MIN_DISK_BYTES=$((8 * 1024 * 1024 * 1024))
RECOMMENDED_DISK_BYTES=$((16 * 1024 * 1024 * 1024))

collect_disks() {
    local boot_disk="$1"
    local _ dev size tran rm type rota model name serial bytes
    DISK_DEVS=()
    DISK_SIZES=()
    DISK_BUSES=()
    DISK_MODELS=()
    DISK_STATES=()
    DISK_DETAILS=()
    DISK_SERIALS=()
    DISK_BYTES=()

    # Parse lsblk key="value" output by splitting on double quotes.
    while IFS='"' read -r _ dev _ size _ tran _ rm _ type _ rota _ model _; do
        [ -n "${dev:-}" ] || continue
        [ "$type" = "disk" ] || continue
        [ "$rm" = "0" ] || continue
        [ -b "$dev" ] || continue
        [ -n "$size" ] && [ "$size" != "0B" ] || continue

        # Exclude the live boot device, all USB/removable media and pseudo disks.
        if [ -n "$boot_disk" ] && [ "$dev" = "$boot_disk" ]; then
            log "Excluding boot device: $dev"
            continue
        fi
        name="${dev##*/}"
        case "$tran" in
            usb)
                log "Excluding USB disk (lsblk transport): $dev ($size)"
                continue
                ;;
        esac
        # lsblk's RM/TRAN fields can be missing for USB bridges; also check
        # the sysfs topology and the kernel removable flag so the live USB is
        # never offered as an internal install target.
        local sysreal="" sysrem=""
        if [ -e "/sys/block/$name" ]; then
            sysreal="$(readlink -f "/sys/block/$name" 2>/dev/null || true)"
            case "$sysreal" in
                */usb[0-9]*/*)
                    log "Excluding USB disk (sysfs path): $dev ($size)"
                    continue
                    ;;
            esac
            if [ -r "/sys/block/$name/removable" ]; then
                sysrem="$(cat "/sys/block/$name/removable" 2>/dev/null || true)"
                if [ "$sysrem" = "1" ]; then
                    log "Excluding removable disk (sysfs): $dev ($size)"
                    continue
                fi
            fi
        fi
        if [ "$tran" != "usb" ] && command -v udevadm >/dev/null 2>&1; then
            local ubus=""
            ubus="$(udevadm info --query=property --name="$dev" 2>/dev/null | sed -n 's/^ID_BUS=//p' | head -n 1 || true)"
            if [ "$ubus" = "usb" ]; then
                log "Excluding USB disk (udevadm): $dev ($size)"
                continue
            fi
        fi
        case "$dev" in
            /dev/loop*|/dev/ram*|/dev/zram*|/dev/md*|/dev/dm-*|/dev/mapper/*)
                continue
                ;;
        esac

        model="${model%\"}"
        model="$(trim "${model//_/ }")"
        [ -n "$model" ] || model="Unknown model"
        disk_contents_state "$dev"

        # Serial/WWN helps tell identical disk models apart (when provided).
        serial="$(lsblk -dno SERIAL "$dev" 2>/dev/null | head -n 1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
        if [ -z "$serial" ]; then
            serial="$(lsblk -dno WWN "$dev" 2>/dev/null | head -n 1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
        fi
        bytes="$(lsblk -dnbo SIZE "$dev" 2>/dev/null | head -n 1 | tr -dc '0-9' || true)"
        if [ -z "$bytes" ]; then
            bytes="$(blockdev --getsize64 "$dev" 2>/dev/null || true)"
        fi
        case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
        DISK_SERIALS+=("$serial")
        DISK_BYTES+=("$bytes")

        DISK_DEVS+=("$dev")
        DISK_SIZES+=("$size")
        DISK_BUSES+=("${tran:-internal}")
        DISK_MODELS+=("$model")
        DISK_STATES+=("$DISK_STATE")
        DISK_DETAILS+=("$DISK_STATE_DETAIL")
        log "Candidate disk: $dev size=$size bytes=$bytes bus=${tran:-internal} model=$model serial=${serial:-none} state=$DISK_STATE ($DISK_STATE_DETAIL)"
    done < <(lsblk -dPpo NAME,SIZE,TRAN,RM,TYPE,ROTA,MODEL 2>/dev/null)
}

disk_state_label() {
    # Operator-facing label for internal DISK_STATE values.
    case "$1" in
        EMPTY) printf 'Empty' ;;
        DIRTY) printf 'Has data' ;;
        *) printf '%s' "$1" ;;
    esac
}

disk_index() {
    local want="$1" i
    for i in "${!DISK_DEVS[@]}"; do
        if [ "${DISK_DEVS[$i]}" = "$want" ]; then
            printf '%s\n' "$i"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# MINT_DATA payload preflight (read-only; before any erase confirmation)
# ---------------------------------------------------------------------------
# scripts/write-usb.sh adds a FAT32 partition labelled MINT_DATA on the same
# USB stick (usually partition 3, the first free MBR/GPT slot) and copies
# payload/, the ISO file copy under ISO/ and tools/ onto it.  provision.sh
# fails later unless MINT_DATA/debs/Packages.gz and the required app payloads
# and ISO copy are present, so verify those before the installer offers to
# erase a target disk.  The partition is only inspected read-only; every mount
# created here is unmounted and its private mount point removed on all paths.
PREFLIGHT_ERROR=""
PREFLIGHT_MNT=""
PREFLIGHT_OWN_MNT=""
PREFLIGHT_MOUNTED_BY_US=0

preflight_cleanup() {
    if [ "${PREFLIGHT_MOUNTED_BY_US:-0}" = "1" ] && [ -n "${PREFLIGHT_OWN_MNT:-}" ]; then
        umount "$PREFLIGHT_OWN_MNT" >>"$LOG" 2>&1 || true
        PREFLIGHT_MOUNTED_BY_US=0
    fi
    if [ -n "${PREFLIGHT_OWN_MNT:-}" ] && [ -d "$PREFLIGHT_OWN_MNT" ]; then
        rmdir "$PREFLIGHT_OWN_MNT" 2>/dev/null || true
    fi
    PREFLIGHT_OWN_MNT=""
    PREFLIGHT_MNT=""
}

preflight_fail() {
    PREFLIGHT_ERROR="$*"
    log "MINT_DATA preflight FAILED: $*"
    preflight_cleanup
    return 1
}

# Succeed and print the first non-empty regular file under $dir matching one of
# the depth<=2 glob patterns.  Uses bash globbing (no find dependency).
payload_has_file() {
    local dir="$1" pat f old_nullglob old_nocaseglob rc=1
    shift
    [ -d "$dir" ] || return 1
    old_nullglob="$(shopt -p nullglob 2>/dev/null || true)"
    old_nocaseglob="$(shopt -p nocaseglob 2>/dev/null || true)"
    shopt -s nullglob nocaseglob
    for pat in "$@"; do
        for f in "$dir"/$pat; do
            if [ -f "$f" ] && [ -s "$f" ]; then
                printf '%s\n' "$f"
                rc=0
                break 2
            fi
        done
    done
    eval "$old_nullglob" 2>/dev/null || true
    eval "$old_nocaseglob" 2>/dev/null || true
    return "$rc"
}

preflight_mint_data() {
    local dev="" wait_i existing="" own_mnt="" mnt="" app appfile calibre_file iso_file
    PREFLIGHT_ERROR=""
    PREFLIGHT_MNT=""
    PREFLIGHT_OWN_MNT=""
    PREFLIGHT_MOUNTED_BY_US=0

    # Locate by label the same way provision.sh does, waiting briefly for udev
    # in case the USB stick's partitions are still being probed at boot.
    for wait_i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -e /dev/disk/by-label/MINT_DATA ]; then
            dev="$(readlink -f /dev/disk/by-label/MINT_DATA 2>/dev/null || true)"
        fi
        if [ -z "$dev" ] && command -v blkid >/dev/null 2>&1; then
            dev="$(blkid -L MINT_DATA 2>/dev/null || true)"
        fi
        if [ -z "$dev" ] && command -v lsblk >/dev/null 2>&1; then
            dev="$(lsblk -nrpo NAME,LABEL 2>/dev/null | awk '$2 == "MINT_DATA" { print $1; exit }' || true)"
        fi
        if [ -n "$dev" ] && [ -b "$dev" ]; then
            break
        fi
        dev=""
        sleep 0.5 2>/dev/null || sleep 1 2>/dev/null || true
    done
    if [ -z "$dev" ] || [ ! -b "$dev" ]; then
        preflight_fail "MINT_DATA partition (label MINT_DATA) was not found on any block device. The stick may not have been built with scripts/write-usb.sh, its MINT_DATA partition may be missing, or the stick is not connected."
        return 1
    fi
    log "MINT_DATA preflight device: $dev"

    # Reuse an existing mount if one is present; otherwise mount read-only at a
    # private mktemp directory.
    if command -v findmnt >/dev/null 2>&1; then
        existing="$(findmnt -nro TARGET -S "$dev" 2>/dev/null | head -n 1 || true)"
    else
        existing="$(awk -v d="$dev" '$1 == d { print $2; exit }' /proc/mounts 2>/dev/null || true)"
    fi
    if [ -n "$existing" ] && [ -d "$existing" ]; then
        mnt="$existing"
        log "MINT_DATA preflight using existing mount at $mnt"
    else
        if ! command -v mktemp >/dev/null 2>&1; then
            preflight_fail "mktemp is unavailable; cannot create a private mount point to check MINT_DATA."
            return 1
        fi
        own_mnt="$(mktemp -d "${TMPDIR:-/tmp}/mint-preflight.XXXXXX" 2>/dev/null || true)"
        if [ -z "$own_mnt" ] || [ ! -d "$own_mnt" ]; then
            preflight_fail "Could not create a temporary mount point to check MINT_DATA."
            return 1
        fi
        chmod 0700 "$own_mnt" 2>/dev/null || true
        PREFLIGHT_OWN_MNT="$own_mnt"
        mnt="$own_mnt"
        if ! mount -t vfat -o ro,uid=0,gid=0,utf8=1 "$dev" "$mnt" >>"$LOG" 2>&1; then
            log "MINT_DATA preflight: mount -t vfat -o ro,uid=0,gid=0,utf8=1 failed; retrying with mount -t vfat -o ro"
            if ! mount -t vfat -o ro "$dev" "$mnt" >>"$LOG" 2>&1; then
                log "MINT_DATA preflight: mount -t vfat -o ro failed; retrying with mount -o ro"
                if ! mount -o ro "$dev" "$mnt" >>"$LOG" 2>&1; then
                    preflight_fail "Could not mount the MINT_DATA partition $dev read-only: the filesystem may be damaged or unsupported."
                    return 1
                fi
            fi
        fi
        PREFLIGHT_MOUNTED_BY_US=1
        log "MINT_DATA preflight mounted $dev read-only at $mnt"
    fi
    PREFLIGHT_MNT="$mnt"

    if [ ! -d "$mnt" ] || [ ! -r "$mnt" ] || [ ! -x "$mnt" ]; then
        preflight_fail "MINT_DATA mount point $mnt is not readable."
        return 1
    fi

    if [ ! -d "$mnt/debs" ]; then
        preflight_fail "MINT_DATA ($mnt) has no debs/ directory: the offline APT repository payload is missing."
        return 1
    fi
    if [ ! -f "$mnt/debs/Packages.gz" ] || [ ! -r "$mnt/debs/Packages.gz" ] || [ ! -s "$mnt/debs/Packages.gz" ]; then
        preflight_fail "MINT_DATA/debs/Packages.gz is missing, unreadable, or empty: the local APT repository index is not present."
        return 1
    fi
    if command -v gzip >/dev/null 2>&1; then
        if ! gzip -t "$mnt/debs/Packages.gz" >>"$LOG" 2>&1; then
            preflight_fail "MINT_DATA/debs/Packages.gz is corrupt (gzip integrity test failed)."
            return 1
        fi
    else
        log "WARNING: gzip not available; skipping gzip -t integrity check on MINT_DATA/debs/Packages.gz"
    fi
    log "MINT_DATA preflight: debs/Packages.gz present and readable"

    for app in verdad freecad prusaslicer; do
        if ! appfile="$(payload_has_file "$mnt/apps/$app" '*.AppImage' '*/*.AppImage' || true)" || [ -z "$appfile" ]; then
            preflight_fail "Required application payload missing: no non-empty *.AppImage found under MINT_DATA/apps/$app/ (run scripts/refresh-payload.sh and rewrite the stick with scripts/write-usb.sh)."
            return 1
        fi
        log "MINT_DATA preflight: apps/$app present ($appfile)"
    done
    if ! calibre_file="$(payload_has_file "$mnt/apps/calibre" \
            '*.txz' '*/*.txz' '*.tar.xz' '*/*.tar.xz' '*.tar.gz' '*/*.tar.gz' \
            '*.tgz' '*/*.tgz' '*.tar.bz2' '*/*.tar.bz2' '*.tar' '*/*.tar' || true)" || [ -z "$calibre_file" ]; then
        preflight_fail "Required application payload missing: no non-empty Calibre tarball (*.txz, *.tar.xz, *.tar.gz, *.tgz, *.tar.bz2, *.tar) found under MINT_DATA/apps/calibre/."
        return 1
    fi
    log "MINT_DATA preflight: apps/calibre present ($calibre_file)"
    if ! openrocket_file="$(payload_has_file "$mnt/apps/openrocket" \
            '*.tar.gz' '*/*.tar.gz' '*.tgz' '*/*.tgz' || true)" || [ -z "$openrocket_file" ]; then
        preflight_fail "Required application payload missing: no non-empty OpenRocket tarball (*.tar.gz, *.tgz) found under MINT_DATA/apps/openrocket/."
        return 1
    fi
    log "MINT_DATA preflight: apps/openrocket present ($openrocket_file)"

    if ! iso_file="$(payload_has_file "$mnt/ISO" '*.iso' || true)" || [ -z "$iso_file" ]; then
        preflight_fail "MINT_DATA/ISO/ contains no non-empty *.iso file: offline provisioning cannot retain the installer ISO for cloning (rewrite the stick with scripts/write-usb.sh)."
        return 1
    fi
    log "MINT_DATA preflight: ISO copy present ($iso_file)"

    if [ -e "$mnt/.edumintation-payload" ]; then
        log "MINT_DATA preflight: payload marker .edumintation-payload present"
    fi
    if [ ! -d "$mnt/tools" ]; then
        log "WARNING: MINT_DATA/tools/ is missing; provisioning will retain an empty tools/ directory for cloning"
    else
        log "MINT_DATA preflight: tools/ present"
    fi
    if [ ! -d "$mnt/files" ]; then
        log "WARNING: MINT_DATA/files/ is missing; no extra user files will be copied"
    fi
    if [ ! -d "$mnt/shared" ]; then
        log "WARNING: MINT_DATA/shared/ is missing; /srv/shared will be empty"
    fi

    preflight_cleanup
    return 0
}

# ---------------------------------------------------------------------------
# zenity exit-status helpers
#   zenity returns 0 on OK, 1 on Cancel/close and other codes on dialog
#   failures.  Operator cancel and a broken dialog must not be conflated.
# ---------------------------------------------------------------------------
zenity_failure_abort() {
    local rc="$1" what="$2"
    log "ERROR: zenity failed during $what (rc=$rc)"
    zenity --error --title "Dialog Error" --width 540 \
        --text "The \"$what\" dialog could not be displayed (zenity exit code $rc).\n\nSetup stopped before any disk was modified.\nDetails: $LOG (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
    abort_install "zenity failed during $what (rc=$rc)"
}

show_validation_errors() {
    local title="$1" e rc msg
    shift
    msg="$({
        printf '<b>Please correct the following:</b>\n\n'
        for e in "$@"; do
            printf -- '- %s\n' "$(escape_pango "$e")"
        done
        printf '\nNothing has been written to disk yet.\n'
        printf 'Details: %s (console: Ctrl+Alt+F2).\n' "$LOG"
    })"
    zenity --error --title "$title" --width 620 \
        --text "$msg" >/dev/null 2>&1
    rc=$?
    if [ "$rc" -gt 1 ]; then
        log "ERROR: zenity validation error dialog failed (rc=$rc)"
    fi
}

PROMPT_VALUE=""
PROMPT_RC=0
FORM_OUT=""
FORM_RC=0
FORM_SEP=$'\x1f'
# While editing from the review screen (Go back), Cancel returns to the
# review screen instead of aborting the whole installer.
EDIT_CANCEL_OK=0
EDIT_CANCELLED=0

# Prompt a non-secret text field with the previous value prefilled.
prompt_text_field() {
    local title="$1" text="$2" prev="$3" out
    out="$(zenity --entry --title "$title" --width 560 --text "$text" --entry-text "$prev")"
    PROMPT_RC=$?
    if [ "$PROMPT_RC" -eq 0 ]; then
        PROMPT_VALUE="$out"
        return 0
    fi
    if [ "$PROMPT_RC" -eq 1 ]; then
        return 1
    fi
    log "ERROR: zenity --entry failed (rc=$PROMPT_RC) for '$title'"
    return 2
}

# Prompt a secret field.  The value never appears in argv or the log.
prompt_secret_field() {
    local title="$1" text="$2" out
    out="$(zenity --entry --hide-text --title "$title" --width 560 --text "$text")"
    PROMPT_RC=$?
    if [ "$PROMPT_RC" -eq 0 ]; then
        PROMPT_VALUE="$out"
        return 0
    fi
    if [ "$PROMPT_RC" -eq 1 ]; then
        return 1
    fi
    log "ERROR: zenity secret entry failed (rc=$PROMPT_RC) for '$title'"
    return 2
}

# Wrappers that retry real zenity failures (rc > 1) before aborting with a
# specific message; operator Cancel (rc = 1) still aborts as a cancellation.
require_text_field() {
    local label="$1" prev="$2" title="$3" text="$4" attempt
    for attempt in 1 2 3; do
        [ "${EDIT_CANCELLED:-0}" -eq 1 ] && return 1
        if prompt_text_field "$title" "$text" "$prev"; then
            return 0
        fi
        if [ "$PROMPT_RC" -eq 1 ]; then
            if [ "$EDIT_CANCEL_OK" -eq 1 ]; then
                EDIT_CANCELLED=1
                return 1
            fi
            cancel_install "Machine details cancelled at $label"
        fi
        log "Retrying text field dialog for $label after zenity failure (rc=$PROMPT_RC, attempt $attempt)"
    done
    zenity_failure_abort "$PROMPT_RC" "$label"
}

require_secret_field() {
    local label="$1" title="$2" text="$3" attempt
    for attempt in 1 2 3; do
        [ "${EDIT_CANCELLED:-0}" -eq 1 ] && return 1
        if prompt_secret_field "$title" "$text"; then
            return 0
        fi
        if [ "$PROMPT_RC" -eq 1 ]; then
            if [ "$EDIT_CANCEL_OK" -eq 1 ]; then
                EDIT_CANCELLED=1
                return 1
            fi
            cancel_install "Machine details cancelled at $label"
        fi
        log "Retrying secret entry dialog for $label after zenity failure (rc=$PROMPT_RC, attempt $attempt)"
    done
    zenity_failure_abort "$PROMPT_RC" "$label"
}

run_identity_form() {
    local title="$1" text="$2" attempt out
    shift 2
    for attempt in 1 2 3; do
        out="$(zenity --forms --title "$title" --width 560 --separator="$FORM_SEP" --text "$text" "$@")"
        FORM_RC=$?
        if [ "$FORM_RC" -eq 0 ]; then
            FORM_OUT="$out"
            return 0
        fi
        if [ "$FORM_RC" -eq 1 ]; then
            cancel_install "Machine details form cancelled"
        fi
        log "ERROR: zenity --forms failed (rc=$FORM_RC) for '$title' (attempt $attempt)"
    done
    zenity_failure_abort "$FORM_RC" "$title"
}

# Decide whether disk index $1 is usable: refuse an unknown size or < 8 GiB,
# warn (with confirmation) for 8-16 GiB.  Returns 0 to accept, 1 to return to
# the disk chooser.
check_disk_capacity() {
    local idx="$1" bytes=0 size="" dev=""
    local rc=0 attempt=0
    bytes="${DISK_BYTES[$idx]:-0}"
    size="${DISK_SIZES[$idx]:-}"
    dev="${DISK_DEVS[$idx]:-}"

    case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
    if [ "$bytes" -le 0 ]; then
        log "Refusing disk $dev: could not determine its size"
        zenity --error --title "Unknown Disk Size" --width 560 \
            --text "<b>This disk's size could not be determined.</b>\\n\\nDevice: $(escape_pango "$dev")\\nReported size: $(escape_pango "${size:-unknown}")\\n\\nEdumintation will not erase a disk whose capacity it cannot verify. Please choose a different disk.\\n\\nDetails: $LOG (console: Ctrl+Alt+F2)." >/dev/null 2>&1
        rc=$?
        if [ "$rc" -gt 1 ]; then
            log "WARNING: zenity unknown-size dialog failed (rc=$rc)"
        fi
        return 1
    fi
    if [ "$bytes" -lt "$MIN_DISK_BYTES" ]; then
        log "Refusing too-small disk $dev ($size, $bytes bytes < 8 GiB hard floor: base filesystem is ~7.78 GiB)"
        zenity --error --title "Disk Too Small" --width 620 \
            --text "<b>This disk is too small to hold even the base system.</b>\n\nDevice: $(escape_pango "$dev")\nSize: $(escape_pango "$size")\n\nEdumintation requires at least 8 GiB: the installed Linux Mint base filesystem alone is about 7.78 GiB (8,354,459,648 bytes), before the offline payload (~1.7 GB) or the retained deployment copy for cloning (~4.8 GB). 16 GB or larger is recommended.\n\nPlease choose a different disk." >/dev/null 2>&1
        rc=$?
        if [ "$rc" -gt 1 ]; then
            log "WARNING: zenity too-small dialog failed (rc=$rc)"
        fi
        return 1
    fi

    if [ "$bytes" -gt 0 ] && [ "$bytes" -lt "$RECOMMENDED_DISK_BYTES" ]; then
        log "Warning: disk $dev is $size ($bytes bytes, under 16 GiB recommended); base OS allowed with confirmation, provisioning/cloning may not fit"
        while :; do
            zenity --question --title "Disk Smaller Than Recommended" --width 640 --default-cancel \
                --ok-label "Use This Disk Anyway" --cancel-label "Choose Another Disk" \
                --text "<b>This disk is smaller than recommended.</b>\n\nDevice: $(escape_pango "$dev")\nSize: $(escape_pango "$size")\n\nThe base Linux Mint OS install may proceed on this disk, but Edumintation's offline payload/provisioning and cloning require more space: the offline payload is ~1.7 GB and the retained ISO + deployment copy is ~4.8 GB, so 16 GB or larger is recommended. Provisioning may fail or leave little free space.\n\nContinue with this disk anyway?"
            rc=$?
            if [ "$rc" -eq 0 ]; then
                log "Operator accepted undersized disk $dev ($size) with explicit confirmation"
                return 0
            fi
            if [ "$rc" -eq 1 ]; then
                log "Operator chose another disk after size warning"
                return 1
            fi
            attempt=$((attempt + 1))
            log "ERROR: zenity disk-size warning failed (rc=$rc, attempt $attempt)"
            if [ "$attempt" -ge 3 ]; then
                zenity_failure_abort "$rc" "disk size warning"
            fi
        done
    fi
    return 0
}

choose_disk() {
    local selected idx rc attempt=0 serial_display
    local -a rows=()
    for i in "${!DISK_DEVS[@]}"; do
        serial_display="${DISK_SERIALS[$i]:--}"
        rows+=("${DISK_DEVS[$i]}" "${DISK_SIZES[$i]}" "${DISK_BUSES[$i]}" "${DISK_MODELS[$i]}" "$serial_display" "$(disk_state_label "${DISK_STATES[$i]}")")
    done

    while :; do
        selected="$(zenity --list \
            --title "Select Installation Disk" \
            --width 940 --height 380 \
            --text "<big><b>Select the internal disk to <u>COMPLETELY ERASE</u> and install Linux Mint onto.</b></big>\n\nAll other disks will be left untouched. Disks marked 'Has data' are not empty -- all data and partitions on the selected disk will be destroyed." \
            --column "Device" --column "Size" --column "Bus" --column "Model" --column "Serial/WWN" --column "Contents" \
            --print-column 1 \
            "${rows[@]}")"
        rc=$?
        if [ "$rc" -eq 1 ]; then
            cancel_install "Disk selection cancelled"
        fi
        if [ "$rc" -ne 0 ]; then
            attempt=$((attempt + 1))
            log "ERROR: disk selection zenity failed (rc=$rc, attempt $attempt)"
            if [ "$attempt" -ge 3 ]; then
                zenity_failure_abort "$rc" "disk selection"
            fi
            continue
        fi
        attempt=0
        selected="$(trim "$selected")"
        if [ -z "$selected" ]; then
            zenity --error --title "No Disk Selected" --width 420 \
                --text "Please select exactly one disk, or press Cancel to abort the installation.\n\nDetails: $LOG (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
            continue
        fi
        if idx="$(disk_index "$selected")"; then
            if ! check_disk_capacity "$idx"; then
                continue
            fi
            TARGET_DISK="$selected"
            TARGET_DISK_SIZE="${DISK_SIZES[$idx]}"
            TARGET_DISK_MODEL="${DISK_MODELS[$idx]}"
            TARGET_DISK_SERIAL="${DISK_SERIALS[$idx]}"
            TARGET_DISK_STATE="${DISK_STATES[$idx]}"
            TARGET_DISK_DETAIL="${DISK_DETAILS[$idx]}"
            log "Selected disk: $TARGET_DISK size=$TARGET_DISK_SIZE model=$TARGET_DISK_MODEL serial=${TARGET_DISK_SERIAL:-none} state=$TARGET_DISK_STATE ($TARGET_DISK_DETAIL)"
            return 0
        fi
        log "Unexpected disk selection string: '$selected'"
        zenity --error --title "Invalid Disk Selection" --width 420 \
            --text "The selected disk was not in the list of internal disks. Please select again.\n\nDetails: $LOG (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
    done
}

confirm_erase() {
    local extra msg rc attempt=0 serial_line=""
    if [ "${TARGET_DISK_STATE}" = "DIRTY" ]; then
        extra="\n\n<b>WARNING: This disk is NOT EMPTY.</b>\nDetected contents: $(escape_pango "$TARGET_DISK_DETAIL")\nAll partitions, filesystems and data on this disk will be destroyed."
    else
        extra="\n\nThe disk appears to be empty."
    fi
    if [ -n "${TARGET_DISK_SERIAL:-}" ]; then
        serial_line="\nSerial/WWN: $(escape_pango "$TARGET_DISK_SERIAL")"
    fi
    msg="<big><b>Are you sure you want to <u>COMPLETELY ERASE</u> this disk and install Linux Mint on it?</b></big>\n\nDevice: <b>$(escape_pango "$TARGET_DISK")</b>\nSize: $(escape_pango "$TARGET_DISK_SIZE")\nModel: $(escape_pango "$TARGET_DISK_MODEL")${serial_line}\nState: $(escape_pango "$(disk_state_label "$TARGET_DISK_STATE")")${extra}\n\nThis cannot be undone."
    while :; do
        zenity --question --title "Confirm Disk Erase" --width 640 --default-cancel \
            --ok-label "Erase Disk and Install" --cancel-label "Cancel" --text "$msg"
        rc=$?
        if [ "$rc" -eq 0 ]; then
            break
        fi
        if [ "$rc" -eq 1 ]; then
            cancel_install "Erase confirmation declined"
        fi
        attempt=$((attempt + 1))
        log "ERROR: zenity erase confirmation failed (rc=$rc, attempt $attempt)"
        if [ "$attempt" -ge 3 ]; then
            zenity_failure_abort "$rc" "erase confirmation"
        fi
    done
    log "Erase confirmed for $TARGET_DISK"
}

# ---------------------------------------------------------------------------
# Non-blocking NIC driver warning
# ---------------------------------------------------------------------------
warn_missing_nic_drivers() {
    local missing="" escaped lspci_out
    if ! command -v lspci >/dev/null 2>&1; then
        log "lspci not available; skipping NIC driver check"
        return 0
    fi
    if ! lspci_out="$(lspci -nnk 2>/dev/null)"; then
        log "NIC check: could not check PCI devices (lspci failed); skipping NIC driver check"
        return 0
    fi
    missing="$(printf '%s\n' "$lspci_out" | awk '
        function flush() {
            if (dev != "" && isnet && !hasdrv) print dev;
            dev = ""; isnet = 0; hasdrv = 0
        }
        /^[^ \t]/ {
            flush()
            dev = $0
            isnet = ($0 ~ /Ethernet controller|Network controller/)
            next
        }
        /Kernel driver in use:/ { hasdrv = 1 }
        END { flush() }
    ')"
    if [ -z "$missing" ]; then
        log "NIC check: all Ethernet/Wi-Fi PCI devices have a kernel driver bound"
        return 0
    fi
    log "NIC check: devices without kernel driver bound:"
    while IFS= read -r line; do
        [ -n "$line" ] && log "  $line"
    done <<< "$missing"
    escaped="$(escape_pango "$missing")"
    zenity --warning --title "Network Hardware Warning" --width 680 --ok-label "Continue" \
        --text "<b>No kernel driver is bound to the following network device(s):</b>\n\n<tt>$escaped</tt>\n\nEthernet/Wi-Fi may not work after installation until a driver is available. You can continue the install; once the machine has network access, run <b>sudo /usr/local/bin/mint-driver-check.sh --install</b> to check for and install drivers/firmware." >/dev/null 2>&1
    local nic_rc=$?
    if [ "$nic_rc" -gt 1 ]; then
        log "WARNING: zenity NIC driver warning failed (rc=$nic_rc); continuing"
    fi
}

# ---------------------------------------------------------------------------
# Per-machine identity
# ---------------------------------------------------------------------------
valid_hostname() {
    local h="$1" label
    [ "${#h}" -ge 1 ] && [ "${#h}" -le 63 ] || return 1
    [[ "$h" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
    case "$h" in
        .*|*.|*..*) return 1 ;;
    esac
    local IFS='.'
    for label in $h; do
        [ -n "$label" ] && [ "${#label}" -le 63 ] || return 1
        case "$label" in
            -*|*-) return 1 ;;
        esac
        [[ "$label" =~ ^[A-Za-z0-9-]+$ ]] || return 1
    done
    return 0
}

# Names rejected by Mint's user-setup reserved-usernames list, plus the
# extra systemd/live-session accounts that can appear on a live ISO.  Keep in
# sync with /usr/lib/user-setup/reserved-usernames on the target (Ubuntu
# user-setup package); otherwise Mint's user-setup page re-prompts after
# this form accepts the name.
is_reserved_username() {
    case "$1" in
        # base-passwd static users
        root|daemon|bin|sys|sync|games|man|lp|mail|news|uucp|proxy|www-data|backup|list|irc|gnats|nobody)
            return 0 ;;
        # base-passwd static groups (also reserved as usernames)
        adm|tty|disk|kmem|dialout|fax|voice|cdrom|floppy|tape|sudo|audio|dip|operator|src|shadow|utmp|video|sasl|plugdev|staff|users|nogroup)
            return 0 ;;
        # base-passwd README reserved names + Ubuntu admin group
        netplan|ftn|mysql|tac-plus|alias|qmail|qmaild|qmails|qmailr|qmailq|qmaill|qmailp|asterisk|vpopmail|vchkpw|slurm|hacluster|haclient|grsec-tpe|grsec-sock-all|grsec-sock-clt|grsec-sock-srv|grsec-proc|ceph|opensrf|libvirt-qemu|admin)
            return 0 ;;
        # miscellaneous system users/groups created by common packages
        Debian-exim|bind|crontab|cupsys|dcc|dhcp|dictd|dnsmasq|dovecot|fetchmail|firebird|ftp|fuse|gdm|haldaemon|hplilp|identd|input|jwhois|klog|kvm|lpadmin|maas|messagebus|mythtv|netdev|powerdev|radvd|render|saned|sbuild|scanner|sgx|slocate|ssh|sshd|ssl-cert|sslwrap|statd|syslog|telnetd|tftpd)
            return 0 ;;
        # systemd/live-session accounts present on the installer ISO
        systemd-network|systemd-timesync|systemd-resolve|systemd-coredump|_apt)
            return 0 ;;
    esac
    return 1
}

valid_username() {
    local u="$1"
    [ "${#u}" -ge 1 ] && [ "${#u}" -le 32 ] || return 1
    [[ "$u" =~ ^[a-z][-a-z0-9_]*$ ]] || return 1
    if is_reserved_username "$u"; then
        return 1
    fi
    if command -v getent >/dev/null 2>&1 && getent passwd "$u" >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

collect_identity() {
    local edit_mode="${1:-}"
    local hostname="" fullname="" username="" pw1="" pw2=""
    local second_username="" second_pw1="" second_pw2=""
    local -a errors=()

    EDIT_CANCELLED=0
    if [ "$edit_mode" = "edit" ]; then EDIT_CANCEL_OK=1; else EDIT_CANCEL_OK=0; fi

    # When returned from the review screen, keep the non-secret values and
    # offer them prefilled; passwords always start blank.
    if [ "$edit_mode" = "edit" ]; then
        hostname="${TARGET_HOSTNAME:-}"
        fullname="${TARGET_FULLNAME:-}"
        username="${TARGET_USERNAME:-}"
        second_username="${TARGET_SECOND_USERNAME:-}"
        pw1=""; pw2=""; second_pw1=""; second_pw2=""
    fi

    # --- Stage 1: machine + admin account ---------------------------------
    if [ "$edit_mode" != "edit" ]; then
        run_identity_form "Machine Details - Admin Account" \
            "<b>Machine and admin account</b>\n\nHostname: 1-63 letters, digits, dots, hyphens.\nAdmin user: lowercase first, then a-z 0-9 - _ (max 32).\nThe restricted learner account is entered next. Auto-login stays disabled." \
            --add-entry="Hostname" \
            --add-entry="Full name" \
            --add-entry="Admin username" \
            --add-password="Admin password" \
            --add-password="Confirm admin password"
        IFS="$FORM_SEP" read -r hostname fullname username pw1 pw2 <<< "$FORM_OUT"
        hostname="$(trim "${hostname:-}")"
        fullname="$(trim "${fullname:-}")"
        username="$(trim "${username:-}")"
        pw1="${pw1:-}"
        pw2="${pw2:-}"
    else
        require_text_field "Hostname" "$hostname" "Edit Machine Details - Admin Account" "Hostname (letters, digits, dots, hyphens; 1-63 chars):"
        hostname="$(trim "${PROMPT_VALUE:-}")"
        require_text_field "Full name" "$fullname" "Edit Machine Details - Admin Account" "Admin full name:"
        fullname="$(trim "${PROMPT_VALUE:-}")"
        require_text_field "Admin username" "$username" "Edit Machine Details - Admin Account" "Admin username (lowercase letter first; then a-z 0-9 - _; max 32):"
        username="$(trim "${PROMPT_VALUE:-}")"
        require_secret_field "Admin password" "Edit Machine Details - Admin Account" "Enter admin password:"
        pw1="${PROMPT_VALUE:-}"
        require_secret_field "Confirm admin password" "Edit Machine Details - Admin Account" "Confirm admin password:"
        pw2="${PROMPT_VALUE:-}"
    fi

    while :; do
        if [ "${EDIT_CANCELLED:-0}" -eq 1 ]; then
            EDIT_CANCELLED=0; EDIT_CANCEL_OK=0
            log "Operator cancelled editing; returning to review screen"
            return 0
        fi
        errors=()
        if ! valid_hostname "$hostname"; then
            errors+=("Hostname invalid. Use 1-63 letters, digits, dots or hyphens; no leading/trailing '-' or '.', no '..'.")
        fi
        if [ -z "$fullname" ]; then
            errors+=("Full name must not be empty.")
        elif [[ "$fullname" =~ [[:cntrl:]] ]]; then
            errors+=("Full name must not contain control characters.")
        fi
        if ! valid_username "$username"; then
            errors+=("Admin username invalid. Start with a lowercase letter; then a-z, 0-9, '-' or '_'; max 32; not a system name.")
        fi
        if [ -z "$pw1" ]; then
            errors+=("Admin password must not be empty.")
        elif [[ "$pw1" == *$'\n'* ]] || [[ "$pw1" == *$'\r'* ]]; then
            errors+=("Admin password must not contain line breaks.")
        elif [ "$pw1" != "$pw2" ]; then
            errors+=("The two admin password entries do not match.")
        fi

        if [ "${#errors[@]}" -eq 0 ]; then
            break
        fi
        log "Admin identity validation failed (${#errors[@]} error(s)); re-prompting only invalid fields"
        show_validation_errors "Invalid Machine Details" "${errors[@]}"

        # Re-prompt only fields that failed validation; keep everything else.
        if ! valid_hostname "$hostname"; then
            require_text_field "Hostname" "$hostname" "Edit Hostname" "Hostname is invalid. Edit it (1-63 letters, digits, dots, hyphens; no leading/trailing '-' or '.', no '..'):"
            hostname="$(trim "${PROMPT_VALUE:-}")"
        fi
        if [ -z "$fullname" ] || [[ "$fullname" =~ [[:cntrl:]] ]]; then
            require_text_field "Full name" "$fullname" "Edit Full Name" "Full name is invalid or empty. Edit it:"
            fullname="$(trim "${PROMPT_VALUE:-}")"
        fi
        if ! valid_username "$username"; then
            require_text_field "Admin username" "$username" "Edit Admin Username" "Admin username is invalid. Edit it (lowercase letter first; then a-z 0-9 - _; max 32):"
            username="$(trim "${PROMPT_VALUE:-}")"
        fi
        if [ -z "$pw1" ] || [[ "$pw1" == *$'\n'* ]] || [[ "$pw1" == *$'\r'* ]] || [ "$pw1" != "$pw2" ]; then
            log "Admin password validation failed; clearing only password fields for re-entry"
            require_secret_field "Admin password" "Edit Admin Password" "Admin password was empty, had a line break, or did not match. Enter admin password:"
            pw1="${PROMPT_VALUE:-}"
            require_secret_field "Confirm admin password" "Edit Admin Password" "Confirm admin password:"
            pw2="${PROMPT_VALUE:-}"
        fi
    done

    # --- Stage 2: restricted learner account -------------------------------
    if [ "$edit_mode" != "edit" ]; then
        run_identity_form "Machine Details - Restricted Learner" \
            "<b>Restricted learner account</b>\n\nSeparate login from the admin account '$username': no admin rights, read-only shared folder. Username rules are the same as admin username." \
            --add-entry="Restricted learner username" \
            --add-password="Restricted learner password" \
            --add-password="Confirm restricted learner password"
        IFS="$FORM_SEP" read -r second_username second_pw1 second_pw2 <<< "$FORM_OUT"
        second_username="$(trim "${second_username:-}")"
        second_pw1="${second_pw1:-}"
        second_pw2="${second_pw2:-}"
    else
        require_text_field "Restricted learner username" "$second_username" "Edit Machine Details - Restricted Learner" "Restricted learner username (lowercase letter first; then a-z 0-9 - _; max 32; must differ from admin '$username'):"
        second_username="$(trim "${PROMPT_VALUE:-}")"
        require_secret_field "Restricted learner password" "Edit Machine Details - Restricted Learner" "Enter restricted learner password:"
        second_pw1="${PROMPT_VALUE:-}"
        require_secret_field "Confirm restricted learner password" "Edit Machine Details - Restricted Learner" "Confirm restricted learner password:"
        second_pw2="${PROMPT_VALUE:-}"
    fi

    while :; do
        if [ "${EDIT_CANCELLED:-0}" -eq 1 ]; then
            EDIT_CANCELLED=0; EDIT_CANCEL_OK=0
            log "Operator cancelled editing; returning to review screen"
            return 0
        fi
        errors=()
        if ! valid_username "$second_username"; then
            errors+=("Restricted learner username invalid. Start with a lowercase letter; then a-z, 0-9, '-' or '_'; max 32; not a system name.")
        elif [ "$second_username" = "$username" ]; then
            errors+=("Restricted learner username must differ from the admin username.")
        fi
        if [ -z "$second_pw1" ]; then
            errors+=("Restricted learner password must not be empty.")
        elif [[ "$second_pw1" == *$'\n'* ]] || [[ "$second_pw1" == *$'\r'* ]]; then
            errors+=("Restricted learner password must not contain line breaks.")
        elif [ "$second_pw1" != "$second_pw2" ]; then
            errors+=("The two restricted learner password entries do not match.")
        fi

        if [ "${#errors[@]}" -eq 0 ]; then
            break
        fi
        log "Restricted learner identity validation failed (${#errors[@]} error(s)); re-prompting only invalid fields"
        show_validation_errors "Invalid Restricted Learner Details" "${errors[@]}"

        if ! valid_username "$second_username" || [ "$second_username" = "$username" ]; then
            require_text_field "Restricted learner username" "$second_username" "Edit Restricted Learner Username" "Restricted learner username is invalid or equals the admin username. Edit it (must differ from '$username'):"
            second_username="$(trim "${PROMPT_VALUE:-}")"
        fi
        if [ -z "$second_pw1" ] || [[ "$second_pw1" == *$'\n'* ]] || [[ "$second_pw1" == *$'\r'* ]] || [ "$second_pw1" != "$second_pw2" ]; then
            log "Restricted learner password validation failed; clearing only password fields for re-entry"
            require_secret_field "Restricted learner password" "Edit Restricted Learner Password" "Restricted learner password was empty, had a line break, or did not match. Enter restricted learner password:"
            second_pw1="${PROMPT_VALUE:-}"
            require_secret_field "Confirm restricted learner password" "Edit Restricted Learner Password" "Confirm restricted learner password:"
            second_pw2="${PROMPT_VALUE:-}"
        fi
    done

    EDIT_CANCEL_OK=0
    EDIT_CANCELLED=0
    TARGET_HOSTNAME="$hostname"
    TARGET_FULLNAME="$fullname"
    TARGET_USERNAME="$username"
    TARGET_SECRET1="$pw1"
    TARGET_SECRET2="$pw2"
    TARGET_SECOND_USERNAME="$second_username"
    TARGET_SECOND_SECRET1="$second_pw1"
    TARGET_SECOND_SECRET2="$second_pw2"
    pw1=""; pw2=""; second_pw1=""; second_pw2=""
    log "Identity collected: hostname=$TARGET_HOSTNAME username=$TARGET_USERNAME"
    log "Restricted learner identity collected: username=$TARGET_SECOND_USERNAME"
}

# Final human review before any disk is touched.  Returns 0 to start the
# install, 1 when the operator chose Go back.
review_identity() {
    local msg rc attempt=0 serial_line=""
    if [ -n "${TARGET_DISK_SERIAL:-}" ]; then
        serial_line="\n<b>Disk serial/WWN:</b> $(escape_pango "$TARGET_DISK_SERIAL")"
    fi
    msg="<big><b>Review installation settings</b></big>\n\n<b>Target disk:</b> $(escape_pango "$TARGET_DISK")\n<b>Model:</b> $(escape_pango "$TARGET_DISK_MODEL")\n<b>Size:</b> $(escape_pango "$TARGET_DISK_SIZE")${serial_line}\n\n<b>Hostname:</b> $(escape_pango "$TARGET_HOSTNAME")\n<b>Full name:</b> $(escape_pango "$TARGET_FULLNAME")\n<b>Admin username:</b> $(escape_pango "$TARGET_USERNAME")\n<b>Restricted learner username:</b> $(escape_pango "$TARGET_SECOND_USERNAME")\n\n<b>Nothing has been written to disk yet.</b>\nStart install will erase the selected disk and begin installation.\nGo back lets you edit the details above (passwords must be re-entered)."
    while :; do
        zenity --question --title "Review Installation Settings" --width 680 --default-cancel \
            --ok-label "Start install" --cancel-label "Go back" --text "$msg"
        rc=$?
        if [ "$rc" -eq 0 ]; then
            log "Operator chose Start install from review screen"
            return 0
        fi
        if [ "$rc" -eq 1 ]; then
            log "Operator chose Go back from review screen"
            return 1
        fi
        attempt=$((attempt + 1))
        log "ERROR: zenity review screen failed (rc=$rc, attempt $attempt)"
        if [ "$attempt" -ge 3 ]; then
            zenity_failure_abort "$rc" "review screen"
        fi
    done
}

# Write the restricted learner's username and password (two lines) to a
# root-only file on tmpfs for provision.sh to read from the live environment.
write_second_user_file() {
    local dir=/run/mint-autoinstall old_umask
    mkdir -p "$dir" || { log "ERROR: could not create $dir"; return 1; }
    chmod 0700 "$dir" || { log "ERROR: could not chmod 0700 $dir"; return 1; }
    old_umask="$(umask)"
    umask 077
    if ! printf '%s\n%s\n' "$TARGET_SECOND_USERNAME" "$TARGET_SECOND_SECRET2" > "$dir/second-user"; then
        umask "$old_umask"
        log "ERROR: could not write $dir/second-user"
        return 1
    fi
    umask "$old_umask"
    chmod 0600 "$dir/second-user" || { log "ERROR: could not chmod 0600 $dir/second-user"; return 1; }
    log "Wrote restricted learner credentials to $dir/second-user (username=$TARGET_SECOND_USERNAME)"
    return 0
}

write_debconf_values() {
    local failed=0 got_disk got_boot got_user got_host got_fullname
    local got_sec1 got_sec2 sec_key
    set_debconf partman-auto/disk "$TARGET_DISK" string || failed=1
    set_debconf grub-installer/bootdev "$TARGET_DISK" string || failed=1
    set_debconf passwd/user-fullname "$TARGET_FULLNAME" string || failed=1
    set_debconf passwd/username "$TARGET_USERNAME" string || failed=1
    set_debconf passwd/user-password "$TARGET_SECRET1" password secret || failed=1
    set_debconf passwd/user-password-again "$TARGET_SECRET2" password secret || failed=1
    set_debconf user-setup/allow-password-weak true boolean || failed=1
    set_debconf user-setup/allow-password-empty false boolean || failed=1
    set_debconf passwd/auto-login false boolean || failed=1
    set_debconf netcfg/get_hostname "$TARGET_HOSTNAME" string || failed=1
    set_debconf netcfg/get_domain "" string || failed=1
    [ "$failed" -eq 0 ] || return 1

    got_disk="$(get_debconf partman-auto/disk || true)"
    got_boot="$(get_debconf grub-installer/bootdev || true)"
    got_user="$(get_debconf passwd/username || true)"
    got_host="$(get_debconf netcfg/get_hostname || true)"
    got_fullname="$(get_debconf passwd/user-fullname || true)"
    if [ "$got_disk" != "$TARGET_DISK" ] || [ "$got_boot" != "$TARGET_DISK" ] || \
       [ "$got_user" != "$TARGET_USERNAME" ] || [ "$got_host" != "$TARGET_HOSTNAME" ]; then
        log "debconf verification failed: disk='$got_disk' bootdev='$got_boot' user='$got_user' host='$got_host'"
        return 1
    fi
    if [ "$got_fullname" != "$TARGET_FULLNAME" ]; then
        log "debconf verification failed: passwd/user-fullname value mismatch"
        return 1
    fi

    # Verify the secret answers round-tripped.  NEVER log the values: only the
    # key name and the failure kind.
    sec_key="passwd/user-password"
    got_sec1="$(get_debconf "$sec_key" || true)"
    if [ -z "$got_sec1" ]; then
        log "debconf verification failed: $sec_key empty"
        return 1
    elif [ "$got_sec1" != "$TARGET_SECRET1" ]; then
        log "debconf verification failed: $sec_key value mismatch"
        return 1
    fi
    got_sec2="$(get_debconf "${sec_key}-again" || true)"
    if [ -z "$got_sec2" ]; then
        log "debconf verification failed: ${sec_key}-again empty"
        return 1
    elif [ "$got_sec2" != "$TARGET_SECRET2" ]; then
        log "debconf verification failed: ${sec_key}-again value mismatch"
        return 1
    fi
    unset got_sec1 got_sec2
    return 0
}

main() {
    local boot_disk

    log "Starting Mint unattended pre-install dialog"
    # Clear any stale restricted-account credentials from an earlier run.
    rm -f /run/mint-autoinstall/second-user 2>/dev/null || true
    locate_debconf_helpers || log "WARNING: d-i debconf helpers not found; falling back to debconf-communicate"
    log "debconf channel: helper=${DEBCONF_SET:-none} DEBIAN_HAS_FRONTEND=${DEBIAN_HAS_FRONTEND:-unset} DEBCONF_REDIR=${DEBCONF_REDIR:-unset}"
    if ! command -v zenity >/dev/null 2>&1; then
        log "ERROR: zenity not found"
        exit 1
    fi

    boot_disk="$(find_boot_disk || true)"
    log "Boot/live disk: ${boot_disk:-not detected (USB/removable devices are excluded anyway)}"

    collect_disks "$boot_disk"
    if [ "${#DISK_DEVS[@]}" -eq 0 ]; then
        zenity --error --title "No Internal Disks Detected" --width 520 \
            --text "No internal disks were found for installation.\n\nMake sure the disk controller is set to AHCI (not RAID) in the firmware setup, then reboot and try again.\n\nDetails: $LOG (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
        abort_install "No internal disks detected"
    fi

    if ! preflight_mint_data; then
        zenity --error --title "Install Payload Missing or Unreadable" --width 700 \
            --text "<b>Required offline payload (MINT_DATA) is missing, unreadable, or incomplete.</b>\n\n$(escape_pango "$PREFLIGHT_ERROR")\n\nNothing has been written to any disk; installation stopped before disk selection or erase.\n\nKeep the MINT_DATA USB stick inserted (or rebuild it with scripts/write-usb.sh), then try again.\n\nDetails: $LOG (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
        abort_install "MINT_DATA preflight failed: $PREFLIGHT_ERROR"
    fi

    choose_disk
    confirm_erase
    warn_missing_nic_drivers
    local identity_edited=0
    while :; do
        if [ "$identity_edited" -eq 1 ]; then
            collect_identity edit
        else
            collect_identity
            identity_edited=1
        fi
        if review_identity; then
            break
        fi
        log "Operator returned from review to edit machine details"
    done

    if ! write_second_user_file; then
        zenity --error --title "Failed to Save Restricted Learner" --width 520 \
            --text "The restricted learner's login could not be saved. Setup stopped before any disk was modified.\n\nDetails: could not write /run/mint-autoinstall/second-user; see $LOG (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
        abort_install "Failed to write second user credentials"
    fi

    if ! write_debconf_values; then
        zenity --error --title "Failed to Save Install Answers" --width 520 \
            --text "The installation answers could not be saved, so setup stopped before any disk was modified.\n\nDetails: debconf write/verification failed; see $LOG for the exact error." >/dev/null 2>&1 || true
        abort_install "Failed to write debconf answers"
    fi

    log "Pre-install complete: target disk=$TARGET_DISK hostname=$TARGET_HOSTNAME username=$TARGET_USERNAME"
    exit 0
}

main "$@"
