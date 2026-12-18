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

LOG="/tmp/preinstall.log"
: > "$LOG" 2>/dev/null || true
chmod 600 "$LOG" 2>/dev/null || true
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
# and DEBCONF_REDIR exported.  The d-i helpers /bin/debconf-set and
# /bin/debconf-get source confmodule and use that live channel.  Do NOT use
# debconf-communicate / debconf-set-selections here: they try to open the
# debconf database directly and fail while Ubiquity holds it locked.
DEBCONF_SET=""
DEBCONF_GET=""
locate_debconf_helpers() {
    local p
    for p in /bin/debconf-set /usr/bin/debconf-set /usr/lib/ubiquity/bin/debconf-set; do
        if [ -x "$p" ]; then
            DEBCONF_SET="$p"
            DEBCONF_GET="${p%set}get"
            [ -x "$DEBCONF_GET" ] || DEBCONF_GET=""
            return 0
        fi
    done
    return 1
}

# Set one value over the inherited d-i debconf channel (confmodule).  The
# value is fed to the child over fd 5 so it never appears in any child's argv
# (world-readable /proc/<pid>/cmdline), while the child's stdin stays free
# for debconf's reply channel; fd 3 is already the request channel because
# DEBCONF_REDIR is inherited set.
set_debconf_channel() {
    local key="$1" value="$2"
    sh -c '
        . /usr/share/debconf/confmodule
        _v=$(cat <&5)
        db_set "$1" "$_v"
    ' sh "$key" 5< <(printf '%s' "$value") >>"$LOG" 2>&1
}

set_debconf_pipe() {
    local key="$1" value="$2" type="${3:-string}" reply code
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
    reply="$(printf 'SET %s %s\n' "$key" "$value" | debconf-communicate ubiquity 2>>"$LOG")"
    code="${reply%% *}"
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
    # Secret values must not appear in an argv (debconf-set runs as a child
    # process and /proc/<pid>/cmdline is world-readable in the live session);
    # mode "secret" feeds them to debconf-communicate over stdin instead.
    if [ "$mode" = "secret" ]; then
        set_debconf_pipe "$key" "$value" "$type"
        return $?
    fi
    if [ -n "$DEBCONF_SET" ]; then
        if "$DEBCONF_SET" "$key" "$value" >>"$LOG" 2>&1; then
            if [ -n "${DEBIAN_HAS_FRONTEND:-}" ] && [ -n "${DEBCONF_REDIR:-}" ]; then
                sh -c '. /usr/share/debconf/confmodule; db_fset "$1" seen true' sh "$key" >>"$LOG" 2>&1 || true
            fi
            return 0
        fi
        log "debconf-set helper failed for $key"
    fi
    set_debconf_pipe "$key" "$value" "$type"
}

get_debconf() {
    local key="$1" reply val
    if [ -n "$DEBCONF_GET" ]; then
        if val="$("$DEBCONF_GET" "$key" 2>>"$LOG")"; then
            printf '%s\n' "$val"
            return 0
        fi
        return 1
    fi
    reply="$(printf 'GET %s\n' "$key" | debconf-communicate ubiquity 2>/dev/null)"
    case "$reply" in
        0\ *) printf '%s\n' "${reply#0 }"; return 0 ;;
        *) return 1 ;;
    esac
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

collect_disks() {
    local boot_disk="$1"
    local _ dev size tran rm type rota model name
    DISK_DEVS=()
    DISK_SIZES=()
    DISK_BUSES=()
    DISK_MODELS=()
    DISK_STATES=()
    DISK_DETAILS=()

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
        case "$tran" in
            usb)
                log "Excluding USB disk: $dev ($size)"
                continue
                ;;
        esac
        case "$dev" in
            /dev/loop*|/dev/ram*|/dev/zram*|/dev/md*|/dev/dm-*|/dev/mapper/*)
                continue
                ;;
        esac

        name="${dev##*/}"
        model="${model%\"}"
        model="$(trim "${model//_/ }")"
        [ -n "$model" ] || model="Unknown model"
        disk_contents_state "$dev"

        DISK_DEVS+=("$dev")
        DISK_SIZES+=("$size")
        DISK_BUSES+=("${tran:-internal}")
        DISK_MODELS+=("$model")
        DISK_STATES+=("$DISK_STATE")
        DISK_DETAILS+=("$DISK_STATE_DETAIL")
        log "Candidate disk: $dev size=$size bus=${tran:-internal} model=$model state=$DISK_STATE ($DISK_STATE_DETAIL)"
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

choose_disk() {
    local selected idx rc
    local -a rows=()
    for i in "${!DISK_DEVS[@]}"; do
        rows+=("${DISK_DEVS[$i]}" "${DISK_SIZES[$i]}" "${DISK_BUSES[$i]}" "${DISK_MODELS[$i]}" "$(disk_state_label "${DISK_STATES[$i]}")")
    done

    while :; do
        selected="$(zenity --list \
            --title "Select Installation Disk" \
            --width 760 --height 360 \
            --text "<big><b>Select the internal disk to <u>COMPLETELY ERASE</u> and install Linux Mint onto.</b></big>\n\nAll other disks will be left untouched. Disks marked 'Has data' are not empty -- all data and partitions on the selected disk will be destroyed." \
            --column "Device" --column "Size" --column "Bus" --column "Model" --column "Contents" \
            --print-column 1 \
            "${rows[@]}")"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            cancel_install "Disk selection cancelled"
        fi
        selected="$(trim "$selected")"
        if [ -z "$selected" ]; then
            zenity --error --title "No Disk Selected" --width 420 \
                --text "Please select exactly one disk, or press Cancel to abort the installation.\n\nDetails: /tmp/preinstall.log (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
            continue
        fi
        if idx="$(disk_index "$selected")"; then
            TARGET_DISK="$selected"
            TARGET_DISK_SIZE="${DISK_SIZES[$idx]}"
            TARGET_DISK_MODEL="${DISK_MODELS[$idx]}"
            TARGET_DISK_STATE="${DISK_STATES[$idx]}"
            TARGET_DISK_DETAIL="${DISK_DETAILS[$idx]}"
            log "Selected disk: $TARGET_DISK size=$TARGET_DISK_SIZE model=$TARGET_DISK_MODEL state=$TARGET_DISK_STATE ($TARGET_DISK_DETAIL)"
            return 0
        fi
        log "Unexpected disk selection string: '$selected'"
        zenity --error --title "Invalid Disk Selection" --width 420 \
            --text "The selected disk was not in the list of internal disks. Please select again.\n\nDetails: /tmp/preinstall.log (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
    done
}

confirm_erase() {
    local extra msg
    if [ "$TARGET_DISK_STATE" = "DIRTY" ]; then
        extra="\n\n<b>WARNING: This disk is NOT EMPTY.</b>\nDetected contents: $(escape_pango "$TARGET_DISK_DETAIL")\nAll partitions, filesystems and data on this disk will be destroyed."
    else
        extra="\n\nThe disk appears to be empty."
    fi
    msg="<big><b>Are you sure you want to <u>COMPLETELY ERASE</u> this disk and install Linux Mint on it?</b></big>\n\nDevice: <b>$(escape_pango "$TARGET_DISK")</b>\nSize: $(escape_pango "$TARGET_DISK_SIZE")\nModel: $(escape_pango "$TARGET_DISK_MODEL")\nState: $(escape_pango "$(disk_state_label "$TARGET_DISK_STATE")")${extra}\n\nThis cannot be undone."
    if ! zenity --question --title "Confirm Disk Erase" --width 640 --default-cancel \
        --ok-label "Erase Disk and Install" --cancel-label "Cancel" --text "$msg"; then
        cancel_install "Erase confirmation declined"
    fi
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
        --text "<b>No kernel driver is bound to the following network device(s):</b>\n\n<tt>$escaped</tt>\n\nEthernet/Wi-Fi may not work after installation until a driver is available. You can continue the install; once the machine has network access, run <b>sudo /usr/local/bin/mint-driver-check.sh --install</b> to check for and install drivers/firmware." >/dev/null 2>&1 || true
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

valid_username() {
    local u="$1"
    [ "${#u}" -ge 1 ] && [ "${#u}" -le 32 ] || return 1
    [[ "$u" =~ ^[a-z][-a-z0-9_]*$ ]] || return 1
    case "$u" in
        root|daemon|bin|sys|sync|games|man|lp|mail|news|uucp|proxy|www-data|backup|list|irc|gnats|nobody|systemd-network|systemd-timesync|systemd-resolve|systemd-coredump|messagebus|sshd|_apt)
            return 1
            ;;
    esac
    if command -v getent >/dev/null 2>&1 && getent passwd "$u" >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

collect_identity() {
    local sep=$'\x1f' out rc
    local hostname="" fullname="" username="" pw1="" pw2=""
    local second_username="" second_pw1="" second_pw2=""
    local -a errors=()

    while :; do
        out="$(zenity --forms --title "Machine Details" --width 540 --separator="$sep" \
            --text "Enter this machine's details. Auto-login stays disabled.\nAdmin user: lowercase first, then a-z 0-9 - _ (max 32).\nHostname: letters, digits, dots, hyphens (1-63 chars).\nRestricted learner: separate login, no admin rights,\nread-only shared folder; username differs from admin,\nsame rules as admin username." \
            --add-entry="Hostname" \
            --add-entry="Full name" \
            --add-entry="Admin username" \
            --add-password="Admin password" \
            --add-password="Confirm admin password" \
            --add-entry="Restricted learner username" \
            --add-password="Restricted learner password" \
            --add-password="Confirm restricted learner password")"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            cancel_install "Machine details form cancelled (rc=$rc)"
        fi
        IFS="$sep" read -r hostname fullname username pw1 pw2 second_username second_pw1 second_pw2 <<< "$out"
        hostname="$(trim "${hostname:-}")"
        fullname="$(trim "${fullname:-}")"
        username="$(trim "${username:-}")"
        pw1="${pw1:-}"
        pw2="${pw2:-}"
        second_username="$(trim "${second_username:-}")"
        second_pw1="${second_pw1:-}"
        second_pw2="${second_pw2:-}"

        errors=()
        if ! valid_hostname "$hostname"; then
            errors+=("Hostname invalid. Use 1-63 letters, digits, dots or\nhyphens; no leading/trailing '-' or '.', no '..'.")
        fi
        if [ -z "$fullname" ]; then
            errors+=("Full name must not be empty.")
        elif [[ "$fullname" =~ [[:cntrl:]] ]]; then
            errors+=("Full name must not contain control characters.")
        fi
        if ! valid_username "$username"; then
            errors+=("Admin username invalid. Start with a lowercase letter;\nthen a-z, 0-9, '-' or '_'; max 32; not a system name.")
        fi
        if [ -z "$pw1" ]; then
            errors+=("Admin password must not be empty.")
        elif [[ "$pw1" == *$'\n'* ]] || [[ "$pw1" == *$'\r'* ]]; then
            errors+=("Admin password must not contain line breaks.")
        elif [ "$pw1" != "$pw2" ]; then
            errors+=("The two admin password entries do not match.")
        fi
        if ! valid_username "$second_username"; then
            errors+=("Restricted learner username invalid. Start with a\nlowercase letter; then a-z, 0-9, '-' or '_'; max 32;\nnot a system name.")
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
        log "Identity form validation failed (${#errors[@]} error(s)); re-prompting"
        {
            printf '<b>Please correct the following:</b>\n\n'
            for e in "${errors[@]}"; do
                printf -- '- %s\n' "$(escape_pango "$e")"
            done
            printf '\nNothing has been written to disk yet.\n'
            printf 'Details: /tmp/preinstall.log (console: Ctrl+Alt+F2).\n'
        } > /tmp/preinstall-form-errors.txt
        zenity --error --title "Invalid Machine Details" --width 620 \
            --text "$(cat /tmp/preinstall-form-errors.txt)" >/dev/null 2>&1 || true
    done

    rm -f /tmp/preinstall-form-errors.txt
    TARGET_HOSTNAME="$hostname"
    TARGET_FULLNAME="$fullname"
    TARGET_USERNAME="$username"
    TARGET_SECRET1="$pw1"
    TARGET_SECRET2="$pw2"
    TARGET_SECOND_USERNAME="$second_username"
    TARGET_SECOND_SECRET1="$second_pw1"
    TARGET_SECOND_SECRET2="$second_pw2"
    log "Identity collected: hostname=$TARGET_HOSTNAME username=$TARGET_USERNAME"
    log "Restricted learner identity collected: username=$TARGET_SECOND_USERNAME"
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
    local failed=0 got_disk got_boot got_user got_host
    local got_sec1 got_sec2 sec_key
    set_debconf partman-auto/disk "$TARGET_DISK" string || failed=1
    set_debconf grub-installer/bootdev "$TARGET_DISK" string || failed=1
    set_debconf passwd/user-fullname "$TARGET_FULLNAME" string || failed=1
    set_debconf passwd/username "$TARGET_USERNAME" string || failed=1
    set_debconf passwd/user-password "$TARGET_SECRET1" string secret || failed=1
    set_debconf passwd/user-password-again "$TARGET_SECRET2" string secret || failed=1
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
    if [ "$got_disk" != "$TARGET_DISK" ] || [ "$got_boot" != "$TARGET_DISK" ] || \
       [ "$got_user" != "$TARGET_USERNAME" ] || [ "$got_host" != "$TARGET_HOSTNAME" ]; then
        log "debconf verification failed: disk='$got_disk' bootdev='$got_boot' user='$got_user' host='$got_host'"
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
            --text "No internal disks were found for installation.\n\nMake sure the disk controller is set to AHCI (not RAID) in the firmware setup, then reboot and try again.\n\nDetails: /tmp/preinstall.log (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
        abort_install "No internal disks detected"
    fi

    choose_disk
    confirm_erase
    warn_missing_nic_drivers
    collect_identity

    if ! write_second_user_file; then
        zenity --error --title "Failed to Save Restricted Learner" --width 520 \
            --text "The restricted learner's login could not be saved. Setup stopped before any disk was modified.\n\nDetails: could not write /run/mint-autoinstall/second-user; see /tmp/preinstall.log (console: Ctrl+Alt+F2)." >/dev/null 2>&1 || true
        abort_install "Failed to write second user credentials"
    fi

    if ! write_debconf_values; then
        zenity --error --title "Failed to Save Install Answers" --width 520 \
            --text "The installation answers could not be saved, so setup stopped before any disk was modified.\n\nDetails: debconf write/verification failed; see /tmp/preinstall.log for the exact error." >/dev/null 2>&1 || true
        abort_install "Failed to write debconf answers"
    fi

    log "Pre-install complete: target disk=$TARGET_DISK hostname=$TARGET_HOSTNAME username=$TARGET_USERNAME"
    exit 0
}

main "$@"
