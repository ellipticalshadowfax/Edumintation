#!/bin/bash
#
# Linux Mint 22.3 unattended installer - offline post-install provisioning
#
# Invoked by Ubiquity as ubiquity/success_command from /cdrom/preseed/mint.seed
# after the OS has been copied to /target.  Runs in the live environment as root
# and works entirely offline from the FAT32 MINT_DATA partition:
#   debs/ (local APT repo), extra-packages.txt (drop-in .debs),
#   apps/verdad, apps/freecad, apps/prusaslicer, apps/calibre, apps/openrocket,
#   apps/comaps, files/, shared/
#
# Customization cheat-sheet:
#   PKGS                  packages installed from the offline repo (below);
#                         keep in sync with config/packages.list
#   Site settings         /cdrom/preseed/mint.seed lines marked "EDIT ME"
#                         (locale, keyboard layout, timezone)
#   Admin reserve         RESERVED_FOR_ADMIN_KB (below; also mirrored as a
#                         literal inside the single-quoted mint-user-limit-apply
#                         heredoc -- keep both in sync)
#   Hidden launchers      hide_launchers() items array (admin-only tools hidden
#                         from the restricted learner)
#   Restricted policy     FORBIDDEN_GROUPS / ALLOWED_RESTRICTED_GROUPS (below)
#
# Idempotent and re-runnable against an existing /target.  On failure it shows
# a zenity error and does not return to Ubiquity (so the system cannot reboot)
# until provisioning succeeds or the operator stops in the live session.
#
# Uses bash, zenity, lsblk/util-linux, debconf, apt-get and chroot.
#
set -u
# Propagate ERR trap into functions so early failures can record context.
set -E

# Match preinstall.sh: force a UTF-8 locale so zenity dialogs never fail on
# non-ASCII arguments regardless of the inherited live-session locale.
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

TARGET="/target"
DATA_LABEL="MINT_DATA"
DATA_MNT="/mnt/mint-data"
PAYLOAD_MNT="$TARGET/opt/mint-autoinstall"
LOCAL_LIST="$TARGET/etc/apt/sources.list.d/mint-autoinstall-local.list"
SRC_BACKUP="$TARGET/etc/apt/mint-autoinstall-sources-backup"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PKGS=(
    # General desktop / productivity (mirrors config/packages.list)
    inkscape
    libreoffice
    libreoffice-gtk3
    libreoffice-gnome
    klavaro
    mc
    dict
    dictd
    dict-gcide
    dict-wn
    dict-freedict-eng-spa
    dict-freedict-spa-eng
    goldendict-ng
    goldendict-wordnet
    wordnet
    gimp
    solidcraft
    poppler-utils
    libpoppler-cpp0t64
    network-manager-openvpn
    network-manager-openvpn-gnome
    recoll
    testdisk
    # Restricted-learner / parental controls / educational software
    quota
    timekpr-next
    gcompris-qt
    tuxmath
    qalculate-gtk
    gnuplot
    stellarium
    krita
    kalzium
    step
    solfege
    kbruch
    kgeography
    dia
    # CoMaps Qt6 runtime dependencies
    libqt6core6t64
    libqt6gui6t64
    libqt6widgets6t64
    libqt6network6t64
    libqt6dbus6t64
    libqt6xml6t64
    libqt6printsupport6t64
    libqt6opengl6t64
    libqt6openglwidgets6t64
    libqt6svg6
    libqt6positioning6
    libqt6positioning6-plugins
    qt6-qpa-plugins
    qt6-image-formats-plugins
    geoclue-2.0
)

LOG="/tmp/mint-autoinstall-fallback.log"
DATA_MOUNTED_BY_US=0
TMP_DIR=""
FAIL_REASON=""
TARGET_USER=""
TARGET_UID=""
TARGET_GID=""
RESTRICTED_USER=""
RESTRICTED_UID=""
RESTRICTED_GID=""
PROVISIONING_MAIN_ACTIVE=0
OUTCOME_UI_REACHED=0
EARLY_ERROR_NOTICE_SHOWN=0
EARLY_ERR_CONTEXT=""

# Phase/progress dialog state (best effort: logs only when zenity is absent
# or there is no graphical display).
PROGRESS_PID=""
PROGRESS_FIFO=""
PROGRESS_FD=""
PROGRESS_DISABLED=0
PROGRESS_INIT_DONE=0

SECOND_USER_FILE="/run/mint-autoinstall/second-user"

# Restricted-learner policy: groups the restricted learner must never have,
# and the only supplementary groups it is allowed.
FORBIDDEN_GROUPS="sudo adm lpadmin sambashare dialout cdrom"
FORBIDDEN_GROUPS_ALT="${FORBIDDEN_GROUPS// /|}"
ALLOWED_RESTRICTED_GROUPS="shared,audio,video,plugdev"

# Admin reserve (1 GiB) kept free for the admin account when sizing the
# restricted learner's quota. Also duplicated as RESERVED_FOR_ADMIN_KB inside
# the single-quoted mint-user-limit-apply heredoc in install_user_limit_tool()
# (search for "RESERVED_FOR_ADMIN_KB=1048576"); the heredoc is quoted so it
# cannot expand this variable. Keep both values in sync.
RESERVED_FOR_ADMIN_KB=1048576

log() {
    printf '%s [provision] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG" 2>/dev/null || true
}

escape_pango() {
    local s="$1"
    # Backslash-escape & so bash 5.2 patsub_replacement does not substitute
    # the matched text for it (otherwise '<' becomes '<lt;').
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

fail() {
    FAIL_REASON="$*"
    log "ERROR: $*"
    return 1
}

run_cmd() {
    log "RUN: $*"
    "$@" >>"$LOG" 2>&1
}

# ---------------------------------------------------------------------------
# Phase progress dialog
# ---------------------------------------------------------------------------
# progress_phase never fails the install: if zenity/DISPLAY is unavailable or
# the dialog dies, phase changes are still logged. Closing/killing the dialog
# must never block failure/headless paths.
progress_phase() {
    local phase="$1"
    log "PHASE: $phase"
    if [ "${PROGRESS_DISABLED:-0}" = "1" ] || [ -z "${PROGRESS_FD:-}" ]; then
        return 0
    fi
    printf '# <b>Keep the USB stick inserted.</b>  Phase: %s\n' "$(escape_pango "$phase")" >&"$PROGRESS_FD" 2>/dev/null || true
    return 0
}

progress_init() {
    local fifo=""
    PROGRESS_DISABLED=0
    PROGRESS_PID=""
    PROGRESS_FIFO=""
    PROGRESS_FD=""
    if [ "${PROGRESS_INIT_DONE:-0}" = "1" ]; then
        return 0
    fi
    PROGRESS_INIT_DONE=1
    if ! command -v zenity >/dev/null 2>&1; then
        PROGRESS_DISABLED=1
        log "Progress dialog disabled: zenity not found (phase updates logged only)"
        return 0
    fi
    if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
        PROGRESS_DISABLED=1
        log "Progress dialog disabled: no graphical display (phase updates logged only)"
        return 0
    fi
    fifo="$(mktemp -u /tmp/mint-progress.XXXXXX 2>/dev/null || true)"
    if [ -z "$fifo" ] || ! mkfifo "$fifo" 2>/dev/null; then
        PROGRESS_DISABLED=1
        log "WARNING: could not create progress FIFO; phase updates logged only"
        return 0
    fi
    chmod 0600 "$fifo" 2>/dev/null || true
    if ! exec {PROGRESS_FD}<>"$fifo" 2>/dev/null; then
        PROGRESS_DISABLED=1
        rm -f "$fifo" 2>/dev/null || true
        log "WARNING: could not open progress FIFO; phase updates logged only"
        return 0
    fi
    PROGRESS_FIFO="$fifo"
    zenity --progress --pulsate --no-cancel --title "Installing Edumintation" --width 620 \
        --text "<b>Provisioning is running. Keep the USB stick inserted.</b>\n\nDo not remove the stick or power off until setup finishes.\n\nCurrent phase: Preparing target" \
        < "$fifo" >>"$LOG" 2>&1 &
    PROGRESS_PID=$!
    # If zenity exits immediately (broken display), fail open and keep logging.
    sleep 0.2
    if ! kill -0 "$PROGRESS_PID" 2>/dev/null; then
        log "WARNING: zenity progress dialog exited immediately; phase updates logged only"
        PROGRESS_DISABLED=1
        progress_close
    fi
    return 0
}

progress_close() {
    local pid="${PROGRESS_PID:-}" fd="${PROGRESS_FD:-}" fifo="${PROGRESS_FIFO:-}" i
    PROGRESS_PID=""
    PROGRESS_FD=""
    PROGRESS_FIFO=""
    PROGRESS_INIT_DONE=0
    if [ -n "$fd" ]; then
        eval "exec ${fd}>&-" 2>/dev/null || true
    fi
    if [ -n "$pid" ]; then
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            for i in 1 2 3 4 5; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.1
            done
            if kill -0 "$pid" 2>/dev/null; then
                kill -9 "$pid" 2>/dev/null || true
            fi
        fi
        wait "$pid" 2>/dev/null || true
    fi
    if [ -n "$fifo" ]; then
        rm -f "$fifo" 2>/dev/null || true
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Logging / cleanup
# ---------------------------------------------------------------------------
init_log() {
    if mountpoint -q "$TARGET" 2>/dev/null; then
        mkdir -p "$TARGET/var/log" 2>/dev/null || true
        if touch "$TARGET/var/log/mint-autoinstall.log" 2>/dev/null; then
            LOG="$TARGET/var/log/mint-autoinstall.log"
        fi
    fi
}

restore_network_sources() {
    local f base target
    [ -d "$SRC_BACKUP" ] || return 0
    shopt -s nullglob dotglob
    for f in "$SRC_BACKUP"/*; do
        [ -e "$f" ] || continue
        base="${f##*/}"
        if [ "$base" = "sources.list" ]; then
            target="$TARGET/etc/apt/sources.list"
        else
            target="$TARGET/etc/apt/sources.list.d/$base"
        fi
        mkdir -p "$(dirname "$target")" 2>/dev/null || true
        if [ ! -e "$target" ]; then
            if ! mv -f "$f" "$target" >>"$LOG" 2>&1; then
                log "ERROR: Could not restore APT source $f to $target"
                shopt -u nullglob dotglob
                return 1
            fi
        else
            rm -f "$f" 2>/dev/null || true
        fi
    done
    shopt -u nullglob dotglob
    rmdir "$SRC_BACKUP" 2>/dev/null || true
    return 0
}

cleanup_env() {
    # Keep $SECOND_USER_FILE across failed attempts and operator stop so Retry
    # and a fresh /cdrom/preseed/provision.sh run from a console can still read
    # the restricted-learner credentials. main() deletes it only on success.
    progress_close 2>/dev/null || true
    rm -f "$LOCAL_LIST" 2>/dev/null || true
    restore_network_sources || true

    if mountpoint -q "$PAYLOAD_MNT" 2>/dev/null; then
        umount "$PAYLOAD_MNT" >>"$LOG" 2>&1 || true
    fi
    rmdir "$PAYLOAD_MNT" 2>/dev/null || true

    local m
    for m in run proc sys dev/pts dev; do
        if mountpoint -q "$TARGET/$m" 2>/dev/null; then
            umount "$TARGET/$m" >>"$LOG" 2>&1 || true
        fi
    done

    if [ "$DATA_MOUNTED_BY_US" = "1" ] && mountpoint -q "$DATA_MNT" 2>/dev/null; then
        umount "$DATA_MNT" >>"$LOG" 2>&1 || true
        DATA_MOUNTED_BY_US=0
    fi

    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR" 2>/dev/null || true
        TMP_DIR=""
    fi
    rm -rf "$TARGET/tmp/verdad-install" "$TARGET"/tmp/mint-calibre.* "$TARGET"/tmp/mint-freecad-icon.* "$TARGET"/tmp/mint-prusaslicer-icon.* "$TARGET"/tmp/mint-verdad-icon.* 2>/dev/null || true
    # Idempotent and safe under set -e / repeated EXIT+SIGNAL cleanup.
    return 0
}

# ---------------------------------------------------------------------------
# Mounts / target user
# ---------------------------------------------------------------------------
ensure_target_binds() {
    local d
    for d in dev dev/pts sys proc run; do
        mkdir -p "$TARGET/$d" || { fail "Could not create bind-mount point $TARGET/$d"; return 1; }
        if ! mountpoint -q "$TARGET/$d" 2>/dev/null; then
            mount --bind "/$d" "$TARGET/$d" >>"$LOG" 2>&1 \
                || { fail "Could not bind-mount /$d onto $TARGET/$d"; return 1; }
            log "Bind-mounted /$d -> $TARGET/$d"
        fi
    done
    return 0
}

mount_mint_data() {
    local dev="" mp="" i=0

    for i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -e /dev/disk/by-label/MINT_DATA ]; then
            break
        fi
        sleep 1
    done

    if [ -e /dev/disk/by-label/MINT_DATA ]; then
        dev="$(readlink -f /dev/disk/by-label/MINT_DATA 2>/dev/null || true)"
    fi
    if [ -z "$dev" ]; then
        dev="$(blkid -L "$DATA_LABEL" 2>/dev/null || true)"
    fi
    if [ -z "$dev" ]; then
        fail "MINT_DATA partition not found (label $DATA_LABEL)"
        return 1
    fi
    log "MINT_DATA device: $dev"

    mp="$(findmnt -nro TARGET -S "$dev" 2>/dev/null | head -n 1 || true)"
    if [ -n "$mp" ] && [ -d "$mp" ]; then
        DATA_MNT="$mp"
        DATA_MOUNTED_BY_US=0
        log "Using existing MINT_DATA mount at $DATA_MNT"
    else
        mkdir -p "$DATA_MNT" || { fail "Could not create MINT_DATA mount point $DATA_MNT"; return 1; }
        if ! mountpoint -q "$DATA_MNT" 2>/dev/null; then
            if ! mount -t vfat -o ro,uid=0,gid=0,utf8=1 "$dev" "$DATA_MNT" >>"$LOG" 2>&1; then
                fail "Could not mount $dev at $DATA_MNT"
                return 1
            fi
            DATA_MOUNTED_BY_US=1
            log "Mounted $dev read-only at $DATA_MNT"
        fi
    fi

    if [ ! -d "$DATA_MNT/debs" ]; then
        fail "MINT_DATA ($DATA_MNT) has no debs/ directory"
        return 1
    fi
    return 0
}

is_normal_login_uid() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1000 ] || return 1
    [ "$1" -ne 65534 ] || return 1
    return 0
}

find_target_user() {
    local reply="" candidate="" uid="" marker_user="" sudo_members=""
    local sudo_count=0 sudo_name="" other_count=0 other_name=""
    local pw_name pw_pass pw_uid pw_gid pw_gecos pw_home pw_shell

    if command -v debconf-communicate >/dev/null 2>&1; then
        reply="$(printf 'GET passwd/username\n' | debconf-communicate ubiquity 2>/dev/null || true)"
        case "$reply" in
            0\ *) candidate="${reply#0 }" ;;
        esac
    fi

    # Prefer the debconf username when it resolves to a normal target account.
    if [ -n "$candidate" ] && [ -r "$TARGET/etc/passwd" ]; then
        uid="$(awk -F: -v u="$candidate" '$1 == u { print $3; exit }' "$TARGET/etc/passwd" 2>/dev/null || true)"
        if is_normal_login_uid "${uid:-}"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi

    # Otherwise infer the installer-created admin from the target passwd:
    # any normal login uid >= 1000 (not only 1000), skipping nobody and any
    # marked/profile-matching restricted learner. Prefer a sudo member.
    if [ -r "$TARGET/etc/passwd" ]; then
        marker_user="$(cat "$TARGET/etc/mint-restricted-user" 2>/dev/null || true)"
        sudo_members="$(awk -F: '$1 == "sudo" { print "," $4 ","; exit }' "$TARGET/etc/group" 2>/dev/null || true)"
        while IFS=: read -r pw_name pw_pass pw_uid pw_gid pw_gecos pw_home pw_shell; do
            [ -n "${pw_name:-}" ] || continue
            is_normal_login_uid "${pw_uid:-}" || continue
            [ "$pw_name" != "$marker_user" ] || continue
            [ "${pw_gecos:-}" != "Restricted Learner" ] || continue
            case "${pw_shell:-}" in
                ""|*/nologin|*/false|*/sync|*/shutdown|*/halt) continue ;;
            esac
            case "$sudo_members" in
                *",$pw_name,"*)
                    sudo_count=$((sudo_count + 1))
                    sudo_name="$pw_name"
                    ;;
                *)
                    other_count=$((other_count + 1))
                    other_name="$pw_name"
                    ;;
            esac
        done < "$TARGET/etc/passwd"
        if [ "$sudo_count" -eq 1 ]; then
            printf '%s\n' "$sudo_name"
            return 0
        fi
        if [ "$sudo_count" -eq 0 ] && [ "$other_count" -eq 1 ]; then
            printf '%s\n' "$other_name"
            return 0
        fi
    fi

    # Fall back to the debconf username when passwd lookup cannot infer one.
    if [ -n "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    return 1
}

resolve_target_user_ids() {
    local uid="" gid=""
    if [ -z "${TARGET_USER:-}" ]; then
        fail "Target user not determined before resolving uid/gid"
        return 1
    fi
    uid="$(chroot "$TARGET" id -u "$TARGET_USER" 2>/dev/null || true)"
    case "${uid:-}" in
        ''|*[!0-9]*)
            uid="$(awk -F: -v u="$TARGET_USER" '$1 == u { print $3; exit }' "$TARGET/etc/passwd" 2>/dev/null || true)"
            ;;
    esac
    gid="$(chroot "$TARGET" id -g "$TARGET_USER" 2>/dev/null || true)"
    case "${gid:-}" in
        ''|*[!0-9]*)
            gid="$(awk -F: -v u="$TARGET_USER" '$1 == u { print $4; exit }' "$TARGET/etc/passwd" 2>/dev/null || true)"
            ;;
    esac
    case "${uid:-}" in
        ''|*[!0-9]*)
            fail "Could not resolve uid for target user '$TARGET_USER'"
            return 1
            ;;
    esac
    case "${gid:-}" in
        ''|*[!0-9]*)
            fail "Could not resolve gid for target user '$TARGET_USER'"
            return 1
            ;;
    esac
    if ! is_normal_login_uid "$uid" || [ "$gid" -eq 0 ]; then
        fail "Refusing to use non-login/root uid/gid ($uid:$gid) for target user '$TARGET_USER' (normal login uid >= 1000 required)"
        return 1
    fi
    TARGET_UID="$uid"
    TARGET_GID="$gid"
    log "Target user $TARGET_USER ids: uid=$TARGET_UID gid=$TARGET_GID"
    return 0
}

copy_user_files() {
    local home="$TARGET/home/$TARGET_USER" skip_sword=0 entry rc
    mkdir -p "$home" || { fail "Could not create admin home directory $home"; return 1; }
    if [ -d "$DATA_MNT/files" ]; then
        log "Copying $DATA_MNT/files/ into /home/$TARGET_USER"
        # On Retry, setup_shared_dir() has already replaced ~/.sword with a
        # symlink into /srv/shared.  cp -a cannot overwrite a symlink-to-dir
        # with the payload's real .sword directory, so skip that one entry
        # while the link is valid.  A dangling link is removed and restored
        # from the payload instead.
        if [ -L "$home/.sword" ]; then
            if [ -d "$home/.sword" ] && [ -e "$DATA_MNT/files/.sword" ]; then
                skip_sword=1
                log "Keeping existing ~/.sword symlink at $home/.sword"
            elif [ ! -e "$home/.sword" ]; then
                rm -f -- "$home/.sword" || { fail "Could not remove dangling $home/.sword symlink"; return 1; }
                log "Removed dangling $home/.sword symlink before copying files/"
            fi
        fi
        if [ "$skip_sword" -eq 1 ]; then
            (
                shopt -s dotglob nullglob
                rc=0
                for entry in "$DATA_MNT/files"/*; do
                    [ "$(basename -- "$entry")" = ".sword" ] && continue
                    run_cmd cp -a -- "$entry" "$home/" || rc=1
                done
                exit "$rc"
            ) || { fail "Failed to copy files/ into /home/$TARGET_USER"; return 1; }
        else
            run_cmd cp -a "$DATA_MNT/files/." "$home/" || { fail "Failed to copy files/ into /home/$TARGET_USER"; return 1; }
        fi
        # FAT32 has no meaningful permission bits (cp -a leaves every file
        # executable); normalize the copied tree. Only scripts and desktop
        # entries stay executable.
        run_cmd find "$home" -type d -exec chmod 0755 {} + \
            || { fail "Failed to normalize directory permissions in /home/$TARGET_USER"; return 1; }
        run_cmd find "$home" -type f -exec chmod 0644 {} + \
            || { fail "Failed to normalize file permissions in /home/$TARGET_USER"; return 1; }
        run_cmd find "$home" -type f \( -name '*.sh' -o -name '*.py' -o -name '*.desktop' \) -exec chmod 0755 {} + \
            || { fail "Failed to set executable bits in /home/$TARGET_USER"; return 1; }
        run_cmd chown -R "$TARGET_UID:$TARGET_GID" "$home" || { fail "Failed to chown /home/$TARGET_USER to $TARGET_UID:$TARGET_GID"; return 1; }
        if [ -d "$home/.sword" ]; then
            log "Verdad SWORD user data present at /home/$TARGET_USER/.sword"
        else
            log "WARNING: files/.sword not present on MINT_DATA; new user has no SWORD data yet"
        fi
    else
        log "WARNING: MINT_DATA/files/ not present; skipping user file copy"
        chown "$TARGET_UID:$TARGET_GID" "$home" >>"$LOG" 2>&1 || true
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Offline APT repository install
# ---------------------------------------------------------------------------
disable_network_sources() {
    local f base backup_target
    mkdir -p "$SRC_BACKUP" || { fail "Could not create APT sources backup directory $SRC_BACKUP"; return 1; }
    rm -f "$LOCAL_LIST" 2>/dev/null || true

    if [ -e "$TARGET/etc/apt/sources.list" ]; then
        if [ -e "$SRC_BACKUP/sources.list" ]; then
            rm -f "$TARGET/etc/apt/sources.list" 2>/dev/null || true
        else
            mv -f "$TARGET/etc/apt/sources.list" "$SRC_BACKUP/sources.list" >>"$LOG" 2>&1 \
                || { fail "Could not back up $TARGET/etc/apt/sources.list to $SRC_BACKUP/sources.list"; return 1; }
        fi
    fi

    shopt -s nullglob
    for f in "$TARGET"/etc/apt/sources.list.d/*.list "$TARGET"/etc/apt/sources.list.d/*.sources; do
        [ -e "$f" ] || continue
        base="${f##*/}"
        [ "$base" = "mint-autoinstall-local.list" ] && continue
        backup_target="$SRC_BACKUP/$base"
        if [ -e "$backup_target" ]; then
            rm -f "$f" 2>/dev/null || true
        else
            if ! mv -f "$f" "$backup_target" >>"$LOG" 2>&1; then
                shopt -u nullglob
                fail "Could not back up APT source $f to $backup_target"
                return 1
            fi
        fi
    done
    shopt -u nullglob
    log "Network APT sources temporarily disabled (backed up in $SRC_BACKUP)"
    return 0
}

apt_local_stage() {
    local pkg

    if [ ! -f "$DATA_MNT/debs/Packages.gz" ]; then
        fail "MINT_DATA/debs/Packages.gz is missing (local APT repo not indexed)"
        return 1
    fi

    disable_network_sources || { fail "Failed to disable network APT sources"; return 1; }

    mkdir -p "$PAYLOAD_MNT" || { fail "Could not create payload mount point $PAYLOAD_MNT"; return 1; }
    if ! mountpoint -q "$PAYLOAD_MNT" 2>/dev/null; then
        mount --bind "$DATA_MNT" "$PAYLOAD_MNT" >>"$LOG" 2>&1 || { fail "Failed to bind-mount payload at $PAYLOAD_MNT"; return 1; }
    fi
    mkdir -p "$TARGET/etc/apt/sources.list.d" || { fail "Could not create $TARGET/etc/apt/sources.list.d"; return 1; }
    printf 'deb [trusted=yes] file:/opt/mint-autoinstall/debs ./' > "$LOCAL_LIST" || { fail "Could not write local APT source $LOCAL_LIST"; return 1; }
    printf '\n' >> "$LOCAL_LIST" || { fail "Could not append newline to local APT source $LOCAL_LIST"; return 1; }
    log "Local APT source written: $LOCAL_LIST"

    # Repair any half-configured dpkg state from a previous interrupted attempt.
    DEBIAN_FRONTEND=noninteractive chroot "$TARGET" dpkg --configure -a >>"$LOG" 2>&1 || log "WARNING: dpkg --configure -a returned nonzero (continuing)"

    run_cmd chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
        apt-get -o Acquire::Retries=0 -o Acquire::http::Timeout=5 -o Acquire::https::Timeout=5 update \
        || { fail "apt-get update failed with offline local repo"; return 1; }

    # Purge Thunderbird and all installed thunderbird-locale-* packages.
    local -a tb_pkgs=()
    if chroot "$TARGET" dpkg-query -W -f='${Status}\n' thunderbird 2>/dev/null | grep -q 'install ok installed'; then
        tb_pkgs+=(thunderbird)
    fi
    while IFS= read -r pkg; do
        [ -n "$pkg" ] && tb_pkgs+=("$pkg")
    done < <(chroot "$TARGET" dpkg-query -W -f='${Package}\n' 'thunderbird-locale-*' 2>/dev/null || true)

    if [ "${#tb_pkgs[@]}" -gt 0 ]; then
        log "Purging Thunderbird packages: ${tb_pkgs[*]}"
        if ! run_cmd chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive apt-get purge -y "${tb_pkgs[@]}"; then
            log "apt-get purge failed; retrying with dpkg --purge"
            run_cmd chroot "$TARGET" dpkg --purge "${tb_pkgs[@]}" || { fail "Failed to purge Thunderbird packages"; return 1; }
        fi
    else
        log "Thunderbird is not installed; nothing to purge"
    fi

    log "Installing packages from local repo: ${PKGS[*]}"
    local -a install_pkgs=("${PKGS[@]}")
    # Drop-in .deb packages registered by scripts/refresh-payload.sh --deb.
    if [ -f "$DATA_MNT/extra-packages.txt" ]; then
        while IFS= read -r extra_pkg || [ -n "${extra_pkg:-}" ]; do
            extra_pkg="${extra_pkg#"${extra_pkg%%[![:space:]]*}"}"
            [ -n "$extra_pkg" ] || continue
            case "$extra_pkg" in \#*) continue ;; esac
            extra_pkg="${extra_pkg%%[[:space:]]*}"
            [ -n "$extra_pkg" ] || continue
            if printf '%s\n' "$extra_pkg" | grep -Eq '^[a-z0-9][a-z0-9+.-]+$'; then
                install_pkgs+=("$extra_pkg")
            else
                log "WARNING: ignoring invalid extra package name: $extra_pkg"
            fi
        done < "$DATA_MNT/extra-packages.txt"
        log "Extra drop-in packages: ${install_pkgs[*]:${#PKGS[@]}}"
    fi
    log "RUN: chroot $TARGET apt-get -y --no-install-recommends --no-remove install ${install_pkgs[*]}"
    local apt_out="" apt_rc=0 removed_pkg=""
    apt_out="$(chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
        apt-get -y --no-install-recommends --no-remove \
            -o Dpkg::Options::=--force-confdef \
            -o Dpkg::Options::=--force-confold \
            -o Acquire::Retries=0 \
            install "${install_pkgs[@]}" 2>&1)"
    apt_rc=$?
    [ -n "$apt_out" ] && printf '%s\n' "$apt_out" >>"$LOG" 2>/dev/null || true
    removed_pkg="$(printf '%s\n' "$apt_out" | awk '
        /^Remv / { print $2; exit }
        /following packages will be REMOVED/ { inrem=1; next }
        inrem && /^[[:space:]]+[^[:space:]]/ { print $1; exit }
        inrem && !/^[[:space:]]/ { exit }
    ')"
    if [ -n "$removed_pkg" ] || printf '%s\n' "$apt_out" | grep -q 'will be REMOVED'; then
        fail "Offline apt-get install would remove package ${removed_pkg:-<unnamed>}; aborting (apt-get --no-remove)"
        return 1
    fi
    if [ "$apt_rc" -ne 0 ]; then
        fail "Offline apt-get install failed for: ${install_pkgs[*]}"
        return 1
    fi

    for pkg in "${install_pkgs[@]}"; do
        if ! chroot "$TARGET" dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
            fail "Package $pkg is not installed after apt-get"
            return 1
        fi
    done
    log "All requested packages installed: ${install_pkgs[*]}"

    # Apply build-time base package upgrades recorded in base-updates.tsv
    # (refresh-payload.sh --update-base). Explicit install of exactly the listed
    # names from the local offline repo; never apt-get upgrade/dist-upgrade.
    if [ -f "$DATA_MNT/base-updates.tsv" ]; then
        local -a base_names=() base_versions=()
        local base_tsv="$DATA_MNT/base-updates.tsv"
        local name ver rest i expected got apt_out apt_rc removed_pkg

        while IFS=$'\t' read -r name ver rest || [ -n "${name:-}" ]; do
            name="${name%$'\r'}"
            ver="${ver%$'\r'}"
            [ -n "$name" ] || continue
            case "$name" in \#*) continue ;; esac
            if ! printf '%s\n' "$name" | grep -Eq '^[a-z0-9][a-z0-9+.-]+$'; then
                fail "Invalid package name in base-updates.tsv: $name"
                return 1
            fi
            if [ -z "$ver" ]; then
                fail "Missing version for package $name in base-updates.tsv"
                return 1
            fi
            base_names+=("$name")
            base_versions+=("$ver")
        done < "$base_tsv"

        if [ "${#base_names[@]}" -gt 0 ]; then
            log "Applying base package updates from base-updates.tsv: ${base_names[*]}"
            log "RUN: chroot $TARGET apt-get install (base-updates.tsv): ${base_names[*]}"
            apt_out="$(chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
                apt-get -y --no-install-recommends --no-remove \
                    -o Dpkg::Options::=--force-confdef \
                    -o Dpkg::Options::=--force-confold \
                    -o Acquire::Retries=0 \
                    install "${base_names[@]}" 2>&1)"
            apt_rc=$?
            [ -n "$apt_out" ] && printf '%s\n' "$apt_out" >>"$LOG" 2>/dev/null || true

            removed_pkg="$(printf '%s\n' "$apt_out" | awk '
                /^Remv / { print $2; exit }
                /following packages will be REMOVED/ { inrem=1; next }
                inrem && /^[[:space:]]+[^[:space:]]/ { print $1; exit }
                inrem && !/^[[:space:]]/ { exit }
            ')"
            if [ -n "$removed_pkg" ] || printf '%s\n' "$apt_out" | grep -q 'will be REMOVED'; then
                fail "base-updates.tsv install would remove package ${removed_pkg:-<unnamed>}; aborting (apt-get --no-remove)"
                return 1
            fi
            if [ "$apt_rc" -ne 0 ]; then
                local -a unmet=()
                for i in "${!base_names[@]}"; do
                    name="${base_names[$i]}"
                    expected="${base_versions[$i]}"
                    got="$(chroot "$TARGET" dpkg-query -W -f='${Version}' "$name" 2>/dev/null || true)"
                    if [ "$got" != "$expected" ]; then
                        unmet+=("$name (installed '${got:-none}', expected '$expected')")
                    fi
                done
                if [ "${#unmet[@]}" -gt 0 ]; then
                    fail "Offline apt-get install failed for base-updates.tsv; package(s) not at recorded version: ${unmet[*]}"
                else
                    fail "Offline apt-get install failed for base-updates.tsv packages: ${base_names[*]}"
                fi
                return 1
            fi

            for i in "${!base_names[@]}"; do
                name="${base_names[$i]}"
                expected="${base_versions[$i]}"
                got="$(chroot "$TARGET" dpkg-query -W -f='${Version}' "$name" 2>/dev/null || true)"
                if [ "$got" != "$expected" ]; then
                    fail "Base package $name is installed at version '${got:-<not installed>}', expected '$expected' from base-updates.tsv"
                    return 1
                fi
            done
            log "All base-updates.tsv packages installed at recorded versions: ${base_names[*]}"
        else
            log "base-updates.tsv present but contains no package entries"
        fi
    else
        log "MINT_DATA/base-updates.tsv not present; no base package upgrades to apply"
    fi

    # Remove temporary local source and lists; restore the target's network sources.
    rm -f "$LOCAL_LIST" 2>/dev/null || true
    restore_network_sources || { fail "Failed to restore network APT sources from $SRC_BACKUP"; return 1; }
    rm -rf "$TARGET/var/lib/apt/lists"/* 2>/dev/null || true
    rm -f "$TARGET"/var/cache/apt/archives/*.deb 2>/dev/null || true
    chroot "$TARGET" apt-get clean >>"$LOG" 2>&1 || true

    if mountpoint -q "$PAYLOAD_MNT" 2>/dev/null; then
        umount "$PAYLOAD_MNT" >>"$LOG" 2>&1 || true
    fi
    rmdir "$PAYLOAD_MNT" 2>/dev/null || true
    return 0
}

# Point TiMidity++ at the soundfont actually installed on the target.
# The timidity package ships /etc/timidity/timidity.cfg with an unconditional
# "source /etc/timidity/fluidr3_gm.cfg" line, but fluid-soundfont-gm is only a
# Recommends and --no-install-recommends does not install it.  The installed
# timgm6mb-soundfont (pulled in by libfluidsynth3) provides the alternatives
# symlink /usr/share/sounds/sf2/default-GM.sf2, which TiMidity can use directly.
configure_timidity_soundfont() {
    local cfg="$TARGET/etc/timidity/timidity.cfg"
    local sf="soundfont /usr/share/sounds/sf2/default-GM.sf2"
    local tmp

    if [ ! -f "$cfg" ]; then
        log "timidity config $cfg not present; skipping soundfont configuration"
        return 0
    fi

    if grep -qxF "$sf" "$cfg" \
        && ! grep -Eq '^[[:space:]]*source[[:space:]]+/etc/timidity/fluidr3_gm\.cfg([[:space:]]|$)' "$cfg"; then
        log "TiMidity already configured with $sf"
    else
        tmp="$(mktemp "${cfg}.tmp.XXXXXX")" || { fail "Could not create temporary timidity config"; return 1; }
        if ! awk -v sf="$sf" '
            /^[[:space:]]*source[[:space:]]+\/etc\/timidity\/fluidr3_gm\.cfg([[:space:]]|$)/ {
                if (!replaced) { print sf; replaced = 1 }
                next
            }
            $0 == sf { seen = 1 }
            { print }
            END { if (!replaced && !seen) print sf }
        ' "$cfg" > "$tmp"; then
            rm -f "$tmp"
            fail "Could not rewrite $cfg for TiMidity soundfont"
            return 1
        fi
        chmod --reference="$cfg" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
        chown --reference="$cfg" "$tmp" 2>/dev/null || chown root:root "$tmp" || true
        mv -f "$tmp" "$cfg" || { rm -f "$tmp"; fail "Could not replace $cfg"; return 1; }
        log "Configured $cfg with: $sf"
    fi

    if ! grep -qxF "$sf" "$cfg"; then
        fail "$cfg does not contain expected TiMidity soundfont line: $sf"
        return 1
    fi
    if chroot "$TARGET" test -e /usr/share/sounds/sf2/default-GM.sf2; then
        log "PASS: TiMidity soundfont target /usr/share/sounds/sf2/default-GM.sf2 exists"
    else
        log "WARNING: /usr/share/sounds/sf2/default-GM.sf2 is missing in target; TiMidity playback may stay silent"
    fi
    return 0
}

enable_dictd_service() {
    local unit="" sysv="$TARGET/etc/init.d/dictd" wants="$TARGET/etc/systemd/system/multi-user.target.wants"

    # The dictd Debian package ships only a SysV init script, but accept a
    # systemd unit if one is present (e.g. from a different packaging).
    for unit in /etc/systemd/system/dictd.service /lib/systemd/system/dictd.service /usr/lib/systemd/system/dictd.service; do
        if [ -e "$TARGET$unit" ]; then
            break
        fi
        unit=""
    done

    if [ -n "$unit" ]; then
        if [ ! -x "$TARGET/usr/bin/systemctl" ] && [ ! -x "$TARGET/bin/systemctl" ]; then
            log "systemctl not found in target; enabling dictd via a wants symlink"
        elif run_cmd chroot "$TARGET" systemctl enable dictd; then
            :
        else
            log "WARNING: systemctl enable dictd failed in chroot; falling back to a wants symlink"
        fi

        if [ -L "$wants/dictd.service" ] || [ -e "$wants/dictd.service" ]; then
            log "dictd service enabled (multi-user.target.wants)"
            return 0
        fi

        mkdir -p "$wants" || { fail "Could not create systemd wants directory for dictd"; return 1; }
        ln -sfn "$unit" "$wants/dictd.service" || { fail "Could not create dictd enable symlink"; return 1; }
        log "dictd service enabled via symlink -> $unit"
        return 0
    fi

    if [ -e "$sysv" ]; then
        if run_cmd chroot "$TARGET" update-rc.d dictd defaults; then
            log "dictd SysV service enabled via update-rc.d"
            return 0
        fi
        fail "Could not enable dictd SysV service with update-rc.d"
        return 1
    fi

    fail "dictd systemd unit and /etc/init.d/dictd init script not found; cannot enable dictd"
    return 1
}

enable_timekpr_service() {
    local unit="" svc="" name="" wants="$TARGET/etc/systemd/system/multi-user.target.wants"

    if [ ! -x "$TARGET/usr/bin/systemctl" ] && [ ! -x "$TARGET/bin/systemctl" ]; then
        fail "systemctl not found in target; cannot enable timekpr"
        return 1
    fi

    # timekpr-next ships timekpr.service (timekprd is only the binary); accept
    # timekprd.service too, preferring timekpr.service.
    for name in timekpr.service timekprd.service; do
        for unit in "/etc/systemd/system/$name" "/lib/systemd/system/$name" "/usr/lib/systemd/system/$name"; do
            if [ -e "$TARGET$unit" ]; then
                svc="$name"
                break 2
            fi
        done
    done
    if [ -z "$svc" ]; then
        fail "timekpr systemd unit (timekpr.service or timekprd.service) not found; cannot enable timekpr (is timekpr-next installed?)"
        return 1
    fi

    if run_cmd chroot "$TARGET" systemctl enable "$svc"; then
        :
    else
        log "WARNING: systemctl enable $svc failed in chroot; falling back to a wants symlink"
    fi

    if [ -L "$wants/$svc" ] || [ -e "$wants/$svc" ]; then
        log "$svc service enabled (multi-user.target.wants)"
        return 0
    fi

    mkdir -p "$wants" || { fail "Could not create systemd wants directory for $svc"; return 1; }
    ln -sfn "$unit" "$wants/$svc" || { fail "Could not create $svc enable symlink"; return 1; }
    log "$svc service enabled via symlink -> $unit"
    return 0
}

# ---------------------------------------------------------------------------
# Second (restricted) user, admin home hardening, shared folder
# ---------------------------------------------------------------------------
restricted_account_is_installer_profile() {
    local user="$1" line="" pw_name="" pw_pass="" pw_uid="" pw_gid=""
    local pw_gecos="" pw_home="" pw_shell="" users_gid="" group_name="" group_members=""

    [ -n "$user" ] || return 1
    [ "$user" != "root" ] || return 1
    line="$(awk -F: -v u="$user" '$1 == u { print $0; exit }' "$TARGET/etc/passwd" 2>/dev/null || true)"
    [ -n "$line" ] || return 1
    IFS=: read -r pw_name pw_pass pw_uid pw_gid pw_gecos pw_home pw_shell <<<"$line"
    is_normal_login_uid "${pw_uid:-}" || return 1
    if [ -n "${TARGET_UID:-}" ] && [ "$pw_uid" -eq "$TARGET_UID" ]; then
        return 1
    fi
    users_gid="$(awk -F: '$1 == "users" { print $3; exit }' "$TARGET/etc/group" 2>/dev/null || true)"
    [ -n "$users_gid" ] || return 1
    [ "${pw_gid:-}" = "$users_gid" ] || return 1
    [ "${pw_gecos:-}" = "Restricted Learner" ] || return 1
    [ "${pw_home:-}" = "/home/$user" ] || return 1
    [ "${pw_shell:-}" = "/bin/bash" ] || return 1
    [ -r "$TARGET/etc/group" ] || return 1
    while IFS=: read -r group_name _ _ group_members; do
        case ",${group_members:-}," in
            *",$user,"*)
                case ",users,${ALLOWED_RESTRICTED_GROUPS}," in
                    *",$group_name,"*) ;;
                    *) return 1 ;;
                esac
                ;;
        esac
    done < "$TARGET/etc/group"
    return 0
}

write_restricted_marker() {
    local user="$1" marker="$TARGET/etc/mint-restricted-user" tmp=""
    mkdir -p "$TARGET/etc" || { fail "Could not create $TARGET/etc for restricted marker"; return 1; }
    tmp="$(mktemp "${marker}.XXXXXX" 2>/dev/null)" \
        || { fail "Could not create temporary restricted-learner marker for $marker"; return 1; }
    if ! printf '%s\n' "$user" > "$tmp" 2>>"$LOG"; then
        rm -f "$tmp" 2>/dev/null || true
        fail "Could not write temporary restricted-learner marker $tmp"
        return 1
    fi
    chmod 0644 "$tmp" 2>/dev/null || true
    if ! mv -f "$tmp" "$marker" >>"$LOG" 2>&1; then
        rm -f "$tmp" 2>/dev/null || true
        fail "Could not install restricted-learner marker $marker"
        return 1
    fi
    return 0
}

read_second_user() {
    local line1="" line2="" existing_uid="" marker_user=""

    if [ ! -r "$SECOND_USER_FILE" ]; then
        if [ -n "${RESTRICTED_USER:-}" ] && [ -n "${RESTRICTED_SECRET:-}" ]; then
            log "Reusing restricted learner credentials already loaded in memory"
            return 0
        fi
        fail "Restricted learner credentials file $SECOND_USER_FILE is missing or unreadable (preinstall must collect the restricted learner)"
        return 1
    fi
    {
        IFS= read -r line1 || true
        IFS= read -r line2 || true
    } < "$SECOND_USER_FILE"

    if [ -z "$line1" ]; then
        fail "Restricted learner credentials file $SECOND_USER_FILE has an empty username"
        return 1
    fi
    if [ -z "$line2" ]; then
        fail "Restricted learner credentials file $SECOND_USER_FILE has an empty password"
        return 1
    fi

    if [ "${#line1}" -lt 1 ] || [ "${#line1}" -gt 32 ] || ! [[ "$line1" =~ ^[a-z][-a-z0-9_]*$ ]]; then
        fail "Restricted learner username '$line1' is invalid (lowercase letters, digits, hyphens, underscores; must start with a letter; max 32 chars)"
        return 1
    fi
    case "$line1" in
        root|daemon|bin|sys|sync|games|man|lp|mail|news|uucp|proxy|www-data|backup|list|irc|gnats|nobody|systemd-network|systemd-timesync|systemd-resolve|systemd-coredump|messagebus|sshd|_apt)
            fail "Restricted learner username '$line1' is a reserved system name"
            return 1
            ;;
    esac
    if [ "$line1" = "$TARGET_USER" ]; then
        fail "Restricted learner username '$line1' must differ from the admin username"
        return 1
    fi
    if [ "$line1" = "root" ]; then
        fail "Restricted learner username must not be root"
        return 1
    fi

    if chroot "$TARGET" id -u "$line1" >/dev/null 2>&1; then
        existing_uid="$(chroot "$TARGET" id -u "$line1" 2>/dev/null || true)"
        marker_user="$(cat "$TARGET/etc/mint-restricted-user" 2>/dev/null || true)"
        case "${existing_uid:-}" in
            ''|*[!0-9]*)
                fail "Could not determine uid for existing account '$line1'"
                return 1
                ;;
        esac
        if ! is_normal_login_uid "$existing_uid"; then
            fail "Refusing restricted learner username '$line1': existing account has reserved/non-login uid $existing_uid (must be a normal login uid >= 1000)"
            return 1
        fi
        if [ -n "${TARGET_UID:-}" ] && [ "$existing_uid" -eq "$TARGET_UID" ]; then
            fail "Refusing restricted learner username '$line1': existing account uid $existing_uid collides with admin account '$TARGET_USER'"
            return 1
        fi
        if [ "$marker_user" = "$line1" ]; then
            if ! restricted_account_is_installer_profile "$line1"; then
                log "WARNING: restricted learner '$line1' has the installer marker but a nonstandard profile; it will be repaired on retry"
            fi
        elif restricted_account_is_installer_profile "$line1"; then
            log "Restricted learner '$line1' matches the installer-created profile but its marker is missing/mismatched; the marker will be finished on retry"
        else
            fail "Refusing restricted learner username '$line1': existing account does not match the installer-created restricted learner profile (and has no matching marker)"
            return 1
        fi
    fi

    RESTRICTED_USER="$line1"
    RESTRICTED_SECRET="$line2"
    log "Read restricted learner '$RESTRICTED_USER' from $SECOND_USER_FILE"
    return 0
}

create_restricted_user() {
    local home="" uid="" gid="" groups="" g="" for_bad="$FORBIDDEN_GROUPS"
    local marker="$TARGET/etc/mint-restricted-user" marker_user="" existing_uid=""

    if [ -z "${RESTRICTED_USER:-}" ] || [ -z "${RESTRICTED_SECRET:-}" ]; then
        fail "Restricted learner credentials not loaded"
        return 1
    fi

    run_cmd chroot "$TARGET" groupadd -f shared || { fail "Could not create/verify shared group in target"; return 1; }

    if chroot "$TARGET" id -u "$RESTRICTED_USER" >/dev/null 2>&1; then
        existing_uid="$(chroot "$TARGET" id -u "$RESTRICTED_USER" 2>/dev/null || true)"
        marker_user="$(cat "$marker" 2>/dev/null || true)"
        case "${existing_uid:-}" in
            ''|*[!0-9]*)
                fail "Could not determine uid for existing restricted learner $RESTRICTED_USER"
                return 1
                ;;
        esac
        if ! is_normal_login_uid "$existing_uid"; then
            fail "Refusing to modify existing account '$RESTRICTED_USER' with reserved/non-login uid $existing_uid (must be a normal login uid >= 1000)"
            return 1
        fi
        if [ -n "${TARGET_UID:-}" ] && [ "$existing_uid" -eq "$TARGET_UID" ]; then
            fail "Refusing to modify existing account '$RESTRICTED_USER': uid $existing_uid collides with admin account '$TARGET_USER'"
            return 1
        fi
        if [ "$marker_user" = "$RESTRICTED_USER" ]; then
            if ! restricted_account_is_installer_profile "$RESTRICTED_USER"; then
                log "WARNING: existing restricted learner $RESTRICTED_USER has the installer marker but a nonstandard profile; repairing it"
            fi
        elif restricted_account_is_installer_profile "$RESTRICTED_USER"; then
            write_restricted_marker "$RESTRICTED_USER" || return 1
            log "Reconciled restricted-learner marker $marker for existing installer-created account $RESTRICTED_USER"
        else
            fail "Account '$RESTRICTED_USER' already exists but does not match the installer-created restricted learner profile (refusing foreign account)"
            return 1
        fi
        log "Restricted learner $RESTRICTED_USER already exists; re-applying groups and credentials (idempotent retry)"
        # Replace supplementary groups exactly (no -a) so forbidden groups
        # cannot linger from a previous/foreign account configuration.
        # Also repair GECOS/home/shell and primary group for a retry after a
        # partially completed useradd.
        run_cmd chroot "$TARGET" usermod -c 'Restricted Learner' -d "/home/$RESTRICTED_USER" -s /bin/bash -g users -G "$ALLOWED_RESTRICTED_GROUPS" "$RESTRICTED_USER" \
            || { fail "Could not update groups for existing restricted learner $RESTRICTED_USER"; return 1; }
    else
        # Write the marker BEFORE creating the account so an interruption
        # between useradd and marker finalization can never leave an
        # unrecoverable half-created restricted learner.  A retry also
        # verifies the passwd profile before accepting/marking an existing
        # account, so a genuinely foreign account is still refused.
        write_restricted_marker "$RESTRICTED_USER" || return 1
        log "Wrote restricted-learner marker before creating account $RESTRICTED_USER"
        run_cmd chroot "$TARGET" useradd -m -s /bin/bash -c 'Restricted Learner' -g users -G "$ALLOWED_RESTRICTED_GROUPS" "$RESTRICTED_USER" \
            || { fail "Could not create restricted learner $RESTRICTED_USER"; return 1; }
        if [ "$(cat "$marker" 2>/dev/null || true)" != "$RESTRICTED_USER" ]; then
            write_restricted_marker "$RESTRICTED_USER" || return 1
        fi
    fi

    if ! printf '%s:%s\n' "$RESTRICTED_USER" "$RESTRICTED_SECRET" | chroot "$TARGET" chpasswd >>"$LOG" 2>&1; then
        fail "Could not set password for restricted learner $RESTRICTED_USER"
        return 1
    fi

    uid="$(chroot "$TARGET" id -u "$RESTRICTED_USER" 2>/dev/null || true)"
    gid="$(chroot "$TARGET" id -g "$RESTRICTED_USER" 2>/dev/null || true)"
    if [ -z "$uid" ] || [ -z "$gid" ]; then
        fail "Could not resolve uid/gid for restricted learner $RESTRICTED_USER"
        return 1
    fi
    if [ "$RESTRICTED_USER" = "root" ] || ! is_normal_login_uid "$uid"; then
        fail "Restricted learner '$RESTRICTED_USER' must have a normal login uid >= 1000 and not be root/nobody (got uid $uid)"
        return 1
    fi
    if [ -n "${TARGET_UID:-}" ] && [ "$uid" -eq "$TARGET_UID" ]; then
        fail "Restricted learner '$RESTRICTED_USER' uid $uid collides with admin account '$TARGET_USER' (uid $TARGET_UID)"
        return 1
    fi
    RESTRICTED_UID="$uid"
    RESTRICTED_GID="$gid"

    groups="$(chroot "$TARGET" id -nG "$RESTRICTED_USER" 2>/dev/null || true)"
    for g in $for_bad; do
        if printf ' %s ' "$groups" | grep -q " $g "; then
            log "Removing forbidden supplementary group $g from $RESTRICTED_USER"
            run_cmd chroot "$TARGET" gpasswd -d "$RESTRICTED_USER" "$g" || true
        fi
    done
    groups="$(chroot "$TARGET" id -nG "$RESTRICTED_USER" 2>/dev/null || true)"
    if printf ' %s ' "$groups" | grep -Eq " ($FORBIDDEN_GROUPS_ALT) "; then
        fail "Restricted learner $RESTRICTED_USER is still in a forbidden group: $groups"
        return 1
    fi

    home="$TARGET/home/$RESTRICTED_USER"
    mkdir -p "$home" || { fail "Could not create $home"; return 1; }
    run_cmd chown -R "$uid:$gid" "$home" || { fail "Could not chown $home to $uid:$gid"; return 1; }
    chmod 0700 "$home" || { fail "Could not chmod 0700 $home"; return 1; }

    log "Restricted learner ready: $RESTRICTED_USER (uid=$uid gid=$gid groups=$groups, home mode 0700)"
    return 0
}

setup_shared_dir() {
    local srv="$TARGET/srv/shared"
    local shared_gid="" home_admin="$TARGET/home/$TARGET_USER"
    local home_res="$TARGET/home/$RESTRICTED_USER"
    local bm_dir bm_file

    shared_gid="$(chroot "$TARGET" getent group shared 2>/dev/null | awk -F: '{print $3}')"
    if [ -z "$shared_gid" ]; then
        fail "Group 'shared' not found in target"
        return 1
    fi

    if [ -L "$srv" ] || { [ -e "$srv" ] && [ ! -d "$srv" ]; }; then
        rm -f "$srv" || { fail "Could not remove non-directory $srv"; return 1; }
    fi
    mkdir -p "$srv" || { fail "Could not create $srv"; return 1; }

    if [ -d "$DATA_MNT/shared" ]; then
        log "Copying $DATA_MNT/shared/ into /srv/shared"
        run_cmd cp -a "$DATA_MNT/shared/." "$srv/" || { fail "Could not copy shared/ payload into /srv/shared"; return 1; }
    else
        log "MINT_DATA/shared/ not present; /srv/shared will be an empty shared folder"
    fi

    run_cmd chown -R "$TARGET_UID:$shared_gid" "$srv" || { fail "Could not chown /srv/shared to $TARGET_UID:shared"; return 1; }
    find "$srv" -type d -exec chmod 2750 {} + || { fail "Could not chmod directories in /srv/shared"; return 1; }
    chmod 2750 "$srv" || { fail "Could not set setgid mode 2750 on /srv/shared"; return 1; }
    find "$srv" -type f -exec chmod 0640 {} + || { fail "Could not chmod files in /srv/shared"; return 1; }
    # Re-apply executable bit for likely executable scripts/desktop files (FAT32
    # source modes are not meaningful, so decide by suffix).
    find "$srv" -type f \( -name '*.sh' -o -name '*.py' -o -name '*.desktop' \) -exec chmod 0750 {} + \
        || { fail "Could not set executable bits in /srv/shared"; return 1; }

    ln -sfn /srv/shared "$home_admin/Shared" || { fail "Could not create admin Shared symlink"; return 1; }
    run_cmd chown -h "$TARGET_UID:$TARGET_GID" "$home_admin/Shared" || true
    ln -sfn /srv/shared "$home_res/Shared" || { fail "Could not create restricted Shared symlink"; return 1; }
    run_cmd chown -h "$RESTRICTED_UID:$RESTRICTED_GID" "$home_res/Shared" || true

    bm_dir="$home_res/.config/gtk-3.0"
    bm_file="$bm_dir/bookmarks"
    mkdir -p "$bm_dir" || { fail "Could not create $bm_dir"; return 1; }
    touch "$bm_file" || { fail "Could not create Nemo bookmarks file"; return 1; }
    if ! grep -qxF 'file:///srv/shared Shared' "$bm_file" 2>/dev/null; then
        printf 'file:///srv/shared Shared\n' >> "$bm_file" || { fail "Could not write Nemo bookmarks file"; return 1; }
    fi
    run_cmd chown -R "$RESTRICTED_UID:$RESTRICTED_GID" "$home_res/.config" || true

    # SWORD modules (Verdad): keep one copy under /srv/shared/.sword, readable
    # by both accounts, and symlink each user's ~/.sword to it. files/.sword
    # arrives in the admin home via copy_user_files(); shared/.sword (if
    # supplied) is already in /srv/shared.
    local sword_srv="$srv/.sword"
    if [ -d "$home_admin/.sword" ] && [ ! -L "$home_admin/.sword" ]; then
        if [ -d "$sword_srv" ]; then
            run_cmd cp -a "$home_admin/.sword/." "$sword_srv/" \
                || { fail "Could not merge admin .sword into /srv/shared/.sword"; return 1; }
            run_cmd rm -rf "$home_admin/.sword" \
                || { fail "Could not remove admin .sword after merging"; return 1; }
        else
            run_cmd mv "$home_admin/.sword" "$sword_srv" \
                || { fail "Could not move admin .sword to /srv/shared/.sword"; return 1; }
        fi
    fi
    if [ -d "$sword_srv" ]; then
        run_cmd chown -R "$TARGET_UID:$shared_gid" "$sword_srv" \
            || { fail "Could not chown /srv/shared/.sword to $TARGET_UID:shared"; return 1; }
        find "$sword_srv" -type d -exec chmod 2750 {} + \
            || { fail "Could not chmod directories in /srv/shared/.sword"; return 1; }
        find "$sword_srv" -type f -exec chmod 0640 {} + \
            || { fail "Could not chmod files in /srv/shared/.sword"; return 1; }
        ln -sfn /srv/shared/.sword "$home_admin/.sword" \
            || { fail "Could not create admin ~/.sword symlink"; return 1; }
        run_cmd chown -h "$TARGET_UID:$TARGET_GID" "$home_admin/.sword" || true
        ln -sfn /srv/shared/.sword "$home_res/.sword" \
            || { fail "Could not create restricted ~/.sword symlink"; return 1; }
        run_cmd chown -h "$RESTRICTED_UID:$RESTRICTED_GID" "$home_res/.sword" || true
        log "SWORD modules shared at /srv/shared/.sword for $TARGET_USER and $RESTRICTED_USER (~/.sword symlinks)"
    fi

    if [ "$(stat -c '%u:%g %a' "$srv" 2>/dev/null)" != "$TARGET_UID:$shared_gid 2750" ]; then
        fail "/srv/shared ownership/mode is not $TARGET_UID:shared 2750 (got: $(stat -c '%u:%g %a' "$srv" 2>/dev/null))"
        return 1
    fi
    log "Shared folder ready: /srv/shared ($TARGET_UID:shared 2750), Shared symlinks in both homes, Nemo bookmark for $RESTRICTED_USER"
    return 0
}

# ---------------------------------------------------------------------------
# ext4 user quota + mint-user-limit tool
# ---------------------------------------------------------------------------
setup_user_quota() {
    local fstab="$TARGET/etc/fstab"
    local tmp="" avail_kb="" limit_kb="" inode_limit="" limit_gb="" hard=""

    if [ -z "${RESTRICTED_USER:-}" ] || [ -z "${RESTRICTED_UID:-}" ]; then
        fail "Restricted learner not created before quota setup"
        return 1
    fi
    if [ ! -f "$fstab" ]; then
        fail "$fstab not found; cannot configure usrquota"
        return 1
    fi
    if ! awk '/^[[:space:]]*[^#[:space:]]/ && $2 == "/" { found=1 } END { exit found ? 0 : 1 }' "$fstab"; then
        fail "No / entry found in $fstab"
        return 1
    fi

    if awk '/^[[:space:]]*[^#[:space:]]/ && $2 == "/" { n=split($4,a,","); for(i=1;i<=n;i++) if(a[i]=="usrquota") found=1 } END { exit found ? 0 : 1 }' "$fstab"; then
        log "usrquota already present on / in $fstab"
    else
        tmp="$(mktemp "${fstab}.XXXXXX")" || { fail "mktemp failed for fstab edit"; return 1; }
        awk 'BEGIN { OFS=" " }
             /^[[:space:]]*#/ || NF < 4 { print; next }
             $2 == "/" {
                 n=split($4,a,",")
                 has=0
                 for (i=1;i<=n;i++) if (a[i]=="usrquota") has=1
                 if (!has) $4 = $4 ",usrquota"
                 print; next
             }
             { print }' "$fstab" > "$tmp" || { rm -f "$tmp"; fail "Failed to rewrite $fstab for usrquota"; return 1; }
        chmod --reference="$fstab" "$tmp" 2>/dev/null || chmod 0644 "$tmp" \
            || { rm -f "$tmp"; fail "Failed to preserve mode on $fstab replacement"; return 1; }
        mv -f "$tmp" "$fstab" || { rm -f "$tmp"; fail "Failed to replace $fstab"; return 1; }
        log "Added usrquota to / in $fstab"
    fi
    if ! awk '/^[[:space:]]*[^#[:space:]]/ && $2 == "/" { if ($4 ~ /(^|,)usrquota(,|$)/) found=1 } END { exit found ? 0 : 1 }' "$fstab"; then
        fail "usrquota was not applied to the / entry in $fstab"
        return 1
    fi

    # NOTE: the exact quota-enable sequence on a live-mounted /target must be
    # validated in the QEMU VM. We remount the live /target with usrquota, then
    # run quotacheck/quotaon/setquota inside the target chroot (quota-tools
    # binaries come from the 'quota' package installed by apt_local_stage).
    if ! mount | grep -E '^[^ ]+ on /target type ' | grep -q 'usrquota'; then
        if ! run_cmd mount -o remount,usrquota "$TARGET"; then
            if ! run_cmd chroot "$TARGET" mount -o remount,usrquota /; then
                fail "Could not remount /target with usrquota (live remount and chroot remount both failed)"
                return 1
            fi
        fi
        log "Remounted $TARGET with usrquota"
    else
        log "$TARGET already mounted with usrquota"
    fi

    # Quota-enable sequence (idempotent across retries):
    #   1. Detect current state on / inside target: user quota on/off, group
    #      quota on/off, and whether a user quota file (aquota.user/quota.user)
    #      exists. quotaon -p prints state but exits non-zero when quotas are
    #      ON, so test its output instead of its exit code.
    #   2. If user quota is already ON and its quota file exists, skip both
    #      quotacheck and quotaon: running quotacheck (-m/-f) while quotas are
    #      active can corrupt/desync accounting while provisioning writes.
    #   3. If the user quota file is missing (initial install), run quotacheck
    #      -cumf / ONLY with all quota types OFF. A quota type already on in a
    #      partial state is temporarily quotaoff'd and restored after setup.
    #   4. If the user quota file exists but user quota is off (e.g. a prior
    #      attempt stopped after quotacheck), skip quotacheck and only enable
    #      user quota with quotaon.
    #   5. Enable user quota if still off (treating quotaon's EBUSY-style
    #      non-zero exit as success when quotaon -p now reports it on), restore
    #      any temporarily disabled group quota, then continue with setquota.
    quota_type_is_on() {
        chroot "$TARGET" env LC_ALL=C quotaon -p "$1" / 2>>"$LOG" | grep -q ' is on'
    }
    quota_user_file_present() {
        [ -f "$TARGET/aquota.user" ] || [ -f "$TARGET/quota.user" ]
    }
    local user_quota_on=0 group_quota_on=0 user_quota_files=0 turned_off_group=0
    quota_type_is_on -u && user_quota_on=1
    quota_type_is_on -g && group_quota_on=1
    quota_user_file_present && user_quota_files=1
    log "Quota state before setup on $TARGET/: user=$([ "$user_quota_on" -eq 1 ] && printf on || printf off), group=$([ "$group_quota_on" -eq 1 ] && printf on || printf off), user_quota_file=$([ "$user_quota_files" -eq 1 ] && printf present || printf missing)"

    if [ "$user_quota_on" -eq 1 ] && [ "$user_quota_files" -eq 1 ]; then
        log "User quotas already enabled on / in target with quota files present; skipping quotacheck and quotaon"
    else
        if [ "$user_quota_files" -eq 0 ]; then
            if [ "$user_quota_on" -eq 1 ]; then
                log "User quota is on but its quota file is missing; temporarily disabling user quota before quotacheck"
                run_cmd chroot "$TARGET" quotaoff -u / || { fail "quotaoff -u / failed before quotacheck"; return 1; }
            fi
            if [ "$group_quota_on" -eq 1 ]; then
                log "Group quota is on while user quota files are missing; temporarily disabling group quota for quotacheck"
                run_cmd chroot "$TARGET" quotaoff -g / || { fail "quotaoff -g / failed before quotacheck"; return 1; }
                turned_off_group=1
            fi
            if quota_type_is_on -u || quota_type_is_on -g; then
                fail "Refusing to run quotacheck: quotas are still enabled on / in target"
                return 1
            fi
            run_cmd chroot "$TARGET" quotacheck -cumf / || { fail "quotacheck -cumf / failed in target"; return 1; }
            log "quotacheck -cumf / completed in target with quotas off"
        else
            log "User quota files present on / in target; skipping quotacheck"
        fi

        if quota_type_is_on -u; then
            log "User quotas already enabled on / in target; skipping quotaon"
        else
            if ! run_cmd chroot "$TARGET" env LC_ALL=C quotaon -u /; then
                if quota_type_is_on -u; then
                    log "quotaon -u / returned non-zero but user quotas are enabled on / (treating as success)"
                else
                    fail "quotaon -u / failed in target"
                    return 1
                fi
            else
                log "User quotas enabled on / in target"
            fi
        fi

        if [ "$turned_off_group" -eq 1 ]; then
            if ! run_cmd chroot "$TARGET" env LC_ALL=C quotaon -g /; then
                if quota_type_is_on -g; then
                    log "quotaon -g / returned non-zero but group quotas are enabled on / (treating as success)"
                else
                    fail "Could not re-enable group quota on / after quotacheck"
                    return 1
                fi
            else
                log "Group quotas re-enabled on / in target"
            fi
        fi
    fi

    avail_kb="$(df -Pk "$TARGET" | awk 'NR==2 {print $4}')"
    case "$avail_kb" in ''|*[!0-9]*) fail "Could not determine free space on $TARGET (got '$avail_kb')"; return 1 ;; esac

    limit_kb=$((avail_kb - RESERVED_FOR_ADMIN_KB))
    if [ "$limit_kb" -le 0 ]; then
        fail "Not enough disk space to reserve 1 GiB for admin (available ${avail_kb} KB on $TARGET)"
        return 1
    fi
    inode_limit=$((limit_kb / 4))
    [ "$inode_limit" -ge 1 ] || inode_limit=1
    limit_gb=$(( (limit_kb + 1048575) / 1048576 ))
    [ "$limit_gb" -ge 1 ] || limit_gb=1

    printf 'USER=%s\nLIMIT_GB=%s\n' "$RESTRICTED_USER" "$limit_gb" > "$TARGET/etc/mint-user-limit.conf" \
        || { fail "Could not write /etc/mint-user-limit.conf"; return 1; }
    chmod 0644 "$TARGET/etc/mint-user-limit.conf" 2>/dev/null || true

    run_cmd chroot "$TARGET" setquota -u "$RESTRICTED_USER" "$limit_kb" "$limit_kb" "$inode_limit" "$inode_limit" / \
        || { fail "setquota failed for $RESTRICTED_USER on /"; return 1; }

    hard="$(chroot "$TARGET" env LC_ALL=C repquota -u -v / 2>>"$LOG" | awk -v u="$RESTRICTED_USER" '$1==u {print $5; exit}' || true)"
    if [ -z "$hard" ] || ! [[ "$hard" =~ ^[0-9]+$ ]] || [ "$hard" -le 0 ]; then
        fail "Quota verification failed: no active hard block limit reported for $RESTRICTED_USER (got '$hard')"
        return 1
    fi
    log "User quota active for $RESTRICTED_USER: hard=$limit_kb KB inode_hard=$inode_limit (config LIMIT_GB=$limit_gb, avail=${avail_kb} KB)"
    return 0
}

install_user_limit_tool() {
    local bindir="$TARGET/usr/local/bin"
    local appdir="$TARGET/usr/share/applications"
    local polkitdir="$TARGET/etc/polkit-1/rules.d"

    mkdir -p "$bindir" "$appdir" "$polkitdir" || { fail "Could not create tool directories"; return 1; }

    cat > "$bindir/mint-user-limit-apply" <<'MINT_LIMIT_APPLY' || { fail "Could not write $bindir/mint-user-limit-apply"; return 1; }
#!/bin/bash
# Root helper: change the restricted learner's ext4 quota limit.
set -u
CONF=/etc/mint-user-limit.conf
# Keep in sync with RESERVED_FOR_ADMIN_KB at the top of provision.sh (this
# heredoc is single-quoted, so the outer value cannot be expanded here).
RESERVED_FOR_ADMIN_KB=1048576
APPLY_USAGE="usage: mint-user-limit-apply [--set <GB>] [--usage]"

if [ "$(id -u)" -ne 0 ]; then
    echo "mint-user-limit-apply: must be run as root" >&2
    exit 1
fi
if [ ! -r "$CONF" ]; then
    echo "mint-user-limit-apply: $CONF is missing or unreadable" >&2
    exit 1
fi

USER_NAME="$(sed -n 's/^USER=//p' "$CONF" | head -n 1)"
CUR_GB="$(sed -n 's/^LIMIT_GB=//p' "$CONF" | head -n 1)"
NEW_GB="${CUR_GB:-}"
MODE=set

if [ "$#" -gt 0 ]; then
    case "$1" in
        --set)
            if [ "$#" -lt 2 ]; then
                echo "$APPLY_USAGE" >&2
                exit 2
            fi
            NEW_GB="$2"
            ;;
        --usage)
            if [ "$#" -ne 1 ]; then
                echo "$APPLY_USAGE" >&2
                exit 2
            fi
            MODE=usage
            ;;
        *)
            echo "$APPLY_USAGE" >&2
            exit 2
            ;;
    esac
fi

case "${USER_NAME:-}" in
    ''|*[!a-z0-9_-]*)
        echo "mint-user-limit-apply: invalid USER value '$USER_NAME' in $CONF" >&2
        exit 1
        ;;
esac
if ! id -u "$USER_NAME" >/dev/null 2>&1; then
    echo "mint-user-limit-apply: configured user '$USER_NAME' does not exist" >&2
    exit 1
fi
if id -nG "$USER_NAME" 2>/dev/null | tr ' ' '\n' | grep -qx 'sudo'; then
    echo "mint-user-limit-apply: refusing to quota user '$USER_NAME' (member of sudo group)" >&2
    exit 1
fi

quota_used_kb() {
    local used=""
    if command -v quota >/dev/null 2>&1; then
        # quota-tools 4.06: -w prevents line wrapping, --hide-device removes
        # the device column, --show-mntpoint makes the mount point field $1,
        # and -v keeps a row for a zero-usage user.  The resulting row is:
        #   /   <used>[*] <soft> <hard> <grace> ...
        # so $2 is used blocks (optionally suffixed with '*').
        used="$(LC_ALL=C quota -w -v --hide-device --show-mntpoint -u "$USER_NAME" 2>/dev/null \
            | awk '$1=="/" { v=$2; gsub(/[^0-9]/, "", v); if (v != "") { print v; exit } }')"
    fi
    if [ -z "$used" ] && command -v repquota >/dev/null 2>&1; then
        # repquota -v includes users with zero usage. Columns:
        # $1 user, $2 status, $3 used, $4 soft, $5 hard, $6 grace, ...
        used="$(LC_ALL=C repquota -u -v / 2>/dev/null \
            | awk -v u="$USER_NAME" '$1==u { v=$3; gsub(/[^0-9]/, "", v); if (v != "") { print v; exit } }')"
    fi
    case "${used:-}" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$used"
}

if [ "$MODE" = "usage" ]; then
    USED_KB="$(quota_used_kb)" || {
        echo "mint-user-limit-apply: could not read quota usage for '$USER_NAME'" >&2
        exit 1
    }
    echo "$USED_KB"
    exit 0
fi

case "${NEW_GB:-}" in
    ''|*[!0-9]*)
        echo "mint-user-limit-apply: limit must be a positive integer number of GB (got '$NEW_GB')" >&2
        exit 1
        ;;
esac
if [ "${#NEW_GB}" -gt 9 ]; then
    echo "mint-user-limit-apply: limit '$NEW_GB' is too large" >&2
    exit 1
fi
NEW_GB=$((10#$NEW_GB))
if [ "$NEW_GB" -lt 1 ]; then
    echo "mint-user-limit-apply: limit must be at least 1 GB" >&2
    exit 1
fi

USED_KB="$(quota_used_kb)" || {
    echo "mint-user-limit-apply: could not read current quota usage for '$USER_NAME'; refusing to set a limit without usage data" >&2
    exit 1
}
AVAIL_KB="$(df -Pk / | awk 'NR==2 {print $4}')"
case "${AVAIL_KB:-}" in
    ''|*[!0-9]*)
        echo "mint-user-limit-apply: could not determine free space on /" >&2
        exit 1
        ;;
esac
if [ "$AVAIL_KB" -le "$RESERVED_FOR_ADMIN_KB" ]; then
    echo "mint-user-limit-apply: not enough free space on / to reserve 1 GiB for admin (${AVAIL_KB} KB free)" >&2
    exit 1
fi
# Safe cap: whatever the user already uses plus today's free space, minus
# the 1 GiB admin reserve.  Using total filesystem capacity here would let
# the learner fill space already occupied by the OS/admin and starve admin.
MAX_KB=$((USED_KB + AVAIL_KB - RESERVED_FOR_ADMIN_KB))
KB_LIMIT=$((NEW_GB * 1048576))
if [ "$KB_LIMIT" -gt "$MAX_KB" ]; then
    MAX_GB=$((MAX_KB / 1048576))
    echo "mint-user-limit-apply: limit ${NEW_GB} GB exceeds safe maximum (${MAX_GB} GB: current usage ${USED_KB} KB + free ${AVAIL_KB} KB - 1 GiB admin reserve)" >&2
    exit 1
fi
INODE_LIMIT=$((KB_LIMIT / 4))
if [ "$INODE_LIMIT" -lt 1 ]; then
    INODE_LIMIT=1
fi

OLD_CONF="$(mktemp "${CONF}.old.XXXXXX")" || exit 1
TMP_CONF="$(mktemp "${CONF}.new.XXXXXX")" || { rm -f "$OLD_CONF"; exit 1; }
cp -p "$CONF" "$OLD_CONF" 2>/dev/null || { rm -f "$OLD_CONF" "$TMP_CONF"; echo "mint-user-limit-apply: cannot back up $CONF" >&2; exit 1; }

printf 'USER=%s\nLIMIT_GB=%s\n' "$USER_NAME" "$NEW_GB" > "$TMP_CONF" || {
    rm -f "$OLD_CONF" "$TMP_CONF"
    echo "mint-user-limit-apply: could not write temporary config" >&2
    exit 1
}
chmod 0644 "$TMP_CONF" || true
mv -f "$TMP_CONF" "$CONF" || {
    rm -f "$OLD_CONF" "$TMP_CONF"
    echo "mint-user-limit-apply: could not replace $CONF" >&2
    exit 1
}

if ! setquota -u "$USER_NAME" "$KB_LIMIT" "$KB_LIMIT" "$INODE_LIMIT" "$INODE_LIMIT" /; then
    if [ -f "$OLD_CONF" ]; then
        mv -f "$OLD_CONF" "$CONF" 2>/dev/null || true
    fi
    echo "mint-user-limit-apply: setquota failed for '$USER_NAME' on /" >&2
    exit 1
fi
rm -f "$OLD_CONF" 2>/dev/null || true
echo "Limit for $USER_NAME set to ${NEW_GB} GB (${KB_LIMIT} KB, ${INODE_LIMIT} inodes)"
MINT_LIMIT_APPLY
    chmod 0755 "$bindir/mint-user-limit-apply" || { fail "Could not chmod mint-user-limit-apply"; return 1; }

    cat > "$bindir/mint-user-limit" <<'MINT_LIMIT_GUI' || { fail "Could not write $bindir/mint-user-limit"; return 1; }
#!/bin/bash
# Show/change the restricted learner's storage limit (zenity GUI or --set N CLI).
# The desktop entry launches the GUI as the logged-in admin user so zenity can
# reach DISPLAY/XAUTHORITY; applying a change goes through pkexec to the root
# helper (directly when already root). The --set N CLI path likewise uses the
# apply helper directly when root, otherwise through pkexec.
set -u
CONF=/etc/mint-user-limit.conf
APPLY=/usr/local/bin/mint-user-limit-apply
TITLE="Set User Storage Limit"

if [ "${1:-}" = "--set" ]; then
    if [ "$#" -lt 2 ]; then
        echo "usage: mint-user-limit --set <GB>" >&2
        exit 2
    fi
    if [ "$(id -u)" -eq 0 ]; then
        exec "$APPLY" --set "$2"
    fi
    if command -v pkexec >/dev/null 2>&1; then
        exec pkexec "$APPLY" --set "$2"
    fi
    exec "$APPLY" --set "$2"
fi

if [ ! -r "$CONF" ]; then
    if command -v zenity >/dev/null 2>&1; then
        zenity --error --title "$TITLE" --width 460 --text "Configuration file $CONF was not found." >/dev/null 2>&1 || true
    else
        echo "mint-user-limit: $CONF was not found" >&2
    fi
    exit 1
fi

USER_NAME="$(sed -n 's/^USER=//p' "$CONF" | head -n 1)"
CUR_GB="$(sed -n 's/^LIMIT_GB=//p' "$CONF" | head -n 1)"

USED_KB=""
if [ "$(id -u)" -eq 0 ]; then
    if command -v quota >/dev/null 2>&1; then
        # quota-tools 4.06: -w --hide-device --show-mntpoint -v gives a
        # single row with mount point $1 and used blocks $2 (used may carry
        # a '*' over-quota marker); -v keeps zero-usage entries.
        USED_KB="$(LC_ALL=C quota -w -v --hide-device --show-mntpoint -u "$USER_NAME" 2>/dev/null \
            | awk '$1=="/" { v=$2; gsub(/[^0-9]/, "", v); if (v != "") { print v; exit } }')"
    fi
    if [ -z "$USED_KB" ] && command -v repquota >/dev/null 2>&1; then
        # repquota -v includes users with zero usage; $1 user, $2 status,
        # $3 used blocks.
        USED_KB="$(LC_ALL=C repquota -u -v / 2>/dev/null \
            | awk -v u="$USER_NAME" '$1==u { v=$3; gsub(/[^0-9]/, "", v); if (v != "") { print v; exit } }')"
    fi
elif command -v pkexec >/dev/null 2>&1; then
    # quota(1) only lets root query another user's usage; ask the setuid-style
    # root helper via the existing polkit rule so the admin sees real numbers.
    USED_KB="$(pkexec "$APPLY" --usage 2>/dev/null || true)"
fi
case "${USED_KB:-}" in ''|*[!0-9]*) USED_KB="" ;; esac

if [ -n "$USED_KB" ]; then
    USED_HUMAN="$((USED_KB / 1024)) MB"
    if [ "$USED_KB" -ge 1048576 ]; then
        USED_HUMAN="$(awk -v kb="$USED_KB" 'BEGIN { printf "%.2f GB", kb / 1048576 }')"
    fi
    USED_LINE="Current usage for $USER_NAME: $USED_HUMAN ($USED_KB KB)"
else
    USED_LINE="Current usage for $USER_NAME: unknown (quota usage unavailable)"
fi

PROMPT_TEXT="Account: $USER_NAME
Current limit: ${CUR_GB:-unknown} GB
$USED_LINE

Enter the new maximum storage limit in GB:"

if command -v zenity >/dev/null 2>&1; then
    NEW_GB="$(zenity --entry --title "$TITLE" --width 460 --text "$PROMPT_TEXT" 2>/dev/null)" || exit 0
else
    printf '%s\n' "$PROMPT_TEXT"
    read -r NEW_GB || exit 1
fi

case "${NEW_GB:-}" in
    ''|*[!0-9]*)
        if command -v zenity >/dev/null 2>&1; then
            zenity --error --title "$TITLE" --width 460 --text "Please enter a positive whole number of GB." >/dev/null 2>&1 || true
        else
            echo "mint-user-limit: limit must be a positive whole number of GB" >&2
        fi
        exit 1
        ;;
esac
if [ "${#NEW_GB}" -gt 9 ]; then
    if command -v zenity >/dev/null 2>&1; then
        zenity --error --title "$TITLE" --width 460 --text "The limit is too large." >/dev/null 2>&1 || true
    else
        echo "mint-user-limit: limit is too large" >&2
    fi
    exit 1
fi
NEW_GB=$((10#$NEW_GB))
if [ "$NEW_GB" -lt 1 ]; then
    if command -v zenity >/dev/null 2>&1; then
        zenity --error --title "$TITLE" --width 460 --text "The limit must be at least 1 GB." >/dev/null 2>&1 || true
    else
        echo "mint-user-limit: limit must be at least 1 GB" >&2
    fi
    exit 1
fi

if [ -n "$USED_KB" ]; then
    NEW_KB=$((NEW_GB * 1048576))
    if [ "$NEW_KB" -lt "$USED_KB" ]; then
        if command -v zenity >/dev/null 2>&1; then
            if ! zenity --question --title "$TITLE" --width 460 \
                --text "The new limit (${NEW_GB} GB) is below the current usage (${USED_HUMAN}).\nExisting files will remain, but no new data can be written until usage drops below the limit.\n\nContinue?" ; then
                exit 0
            fi
        else
            printf 'New limit (%s GB) is below current usage; continue? [y/N] ' "$NEW_GB"
            read -r answer || exit 1
            case "$answer" in y|Y|yes|YES) ;; *) exit 0 ;; esac
        fi
    fi
fi

if [ "$(id -u)" -eq 0 ]; then
    OUTPUT="$("$APPLY" --set "$NEW_GB" 2>&1)"
    STATUS=$?
else
    OUTPUT="$(pkexec "$APPLY" --set "$NEW_GB" 2>&1)"
    STATUS=$?
fi
if [ "$STATUS" -ne 0 ]; then
    if command -v zenity >/dev/null 2>&1; then
        zenity --error --title "$TITLE" --width 520 --text "Failed to apply the new limit:\n\n$OUTPUT" >/dev/null 2>&1 || true
    else
        printf 'mint-user-limit: %s\n' "$OUTPUT" >&2
    fi
    exit 1
fi

if command -v zenity >/dev/null 2>&1; then
    zenity --info --title "$TITLE" --width 460 --text "Storage limit updated.\n\n$OUTPUT" >/dev/null 2>&1 || true
else
    printf '%s\n' "$OUTPUT"
fi
exit 0
MINT_LIMIT_GUI
    chmod 0755 "$bindir/mint-user-limit" || { fail "Could not chmod mint-user-limit"; return 1; }

    cat > "$appdir/mint-user-limit.desktop" <<'MINT_LIMIT_DESKTOP' || { fail "Could not write $appdir/mint-user-limit.desktop"; return 1; }
[Desktop Entry]
Version=1.0
Type=Application
Name=Set User Storage Limit
Comment=Change the restricted learner's storage quota
Exec=/usr/local/bin/mint-user-limit
Icon=drive-harddisk
Terminal=false
Categories=System;Settings;
StartupNotify=true
MINT_LIMIT_DESKTOP
    chmod 0644 "$appdir/mint-user-limit.desktop" 2>/dev/null || true

    cat > "$polkitdir/60-mint-user-limit.rules" <<'MINT_LIMIT_POLKIT' || { fail "Could not write $polkitdir/60-mint-user-limit.rules"; return 1; }
// Allow only members of the sudo group to change the restricted learner's quota.
polkit.addRule(function(action, subject) {
    if (action.id == "org.freedesktop.policykit.exec") {
        var prog = action.lookup("program");
        if (prog == "/usr/local/bin/mint-user-limit-apply" ||
            prog == "/usr/local/bin/mint-user-limit") {
            if (subject.isInGroup("sudo")) {
                return polkit.Result.AUTH_ADMIN_KEEP;
            }
            return polkit.Result.NOT_AUTHORIZED;
        }
    }
});
MINT_LIMIT_POLKIT
    chmod 0644 "$polkitdir/60-mint-user-limit.rules" 2>/dev/null || true

    [ -x "$bindir/mint-user-limit" ] && [ -x "$bindir/mint-user-limit-apply" ] \
        && [ -f "$appdir/mint-user-limit.desktop" ] && [ -f "$polkitdir/60-mint-user-limit.rules" ] \
        || { fail "mint-user-limit tool installation verification failed"; return 1; }
    log "Installed mint-user-limit GUI, root apply helper, desktop entry and polkit rule"
    return 0
}

# ---------------------------------------------------------------------------
# Restricted-user launcher hiding
# ---------------------------------------------------------------------------
hide_launchers() {
    local dir="$TARGET/home/$RESTRICTED_USER/.local/share/applications"
    local item base label src dest parent tf tb found_timekpr=0
    local -a items=(
        "mintinstall.desktop:Software Manager"
        "mintupdate.desktop:Update Manager"
        "gnome-disks.desktop:Disks"
        "gparted.desktop:GParted"
        "users-admin.desktop:Users and Groups"
        "mint-user-limit.desktop:Set User Storage Limit"
    )

    if [ -z "${RESTRICTED_USER:-}" ] || [ -z "${RESTRICTED_UID:-}" ]; then
        fail "Restricted learner not created before hiding launchers"
        return 1
    fi
    mkdir -p "$dir" || { fail "Could not create $dir"; return 1; }

    for item in "${items[@]}"; do
        base="${item%%:*}"
        label="${item#*:}"
        src=""
        for parent in "$TARGET/usr/share/applications" "$TARGET/usr/local/share/applications" "$TARGET/var/lib/snapd/desktop/applications"; do
            if [ -f "$parent/$base" ]; then
                src="$parent/$base"
                break
            fi
        done
        dest="$dir/$base"
        if [ -n "$src" ]; then
            awk 'BEGIN { inmain=0; done=0 }
                 /^\[Desktop Entry\]$/ { print; inmain=1; if (!done) { print "Hidden=true"; done=1 }; next }
                 /^\[/ { inmain=0 }
                 inmain && /^Hidden=/ { next }
                 { print }' "$src" > "$dest" || { fail "Could not write launcher override $dest"; return 1; }
            if ! grep -q '^Hidden=true$' "$dest"; then
                printf 'Hidden=true\n' >> "$dest" \
                    || { fail "Could not append Hidden=true to $dest"; return 1; }
            fi
            log "Hid launcher $base ($label) for $RESTRICTED_USER (copied from ${src#$TARGET})"
        else
            printf '[Desktop Entry]\nType=Application\nName=%s\nHidden=true\nExec=false\n' "$label" > "$dest" \
                || { fail "Could not write launcher stub $dest"; return 1; }
            log "Hid launcher $base ($label) for $RESTRICTED_USER (source desktop file missing; wrote Hidden=true stub)"
        fi
    done

    # Discover the timekpr admin (SU) entry; skip client/indicator entries.
    while IFS= read -r tf; do
        [ -n "$tf" ] || continue
        tb="${tf##*/}"
        case "$tb" in
            *client*|*indicator*) continue ;;
        esac
        # Hide timekpr admin launchers by filename (timekpr-admin.desktop
        # does not mention admin/su in its Name/Exec) or by content
        # (timekpr-admin-su.desktop has "(SU)"/"superuser").
        if [[ "$tb" == timekpr-admin*.desktop ]] \
           || grep -qiE '(^|[^a-z])(su|superuser|admin)([^a-z]|$)' "$tf" 2>/dev/null; then
            dest="$dir/$tb"
            awk 'BEGIN { inmain=0; done=0 }
                 /^\[Desktop Entry\]$/ { print; inmain=1; if (!done) { print "Hidden=true"; done=1 }; next }
                 /^\[/ { inmain=0 }
                 inmain && /^Hidden=/ { next }
                 { print }' "$tf" > "$dest" || { fail "Could not write timekpr launcher override $dest"; return 1; }
            if ! grep -q '^Hidden=true$' "$dest"; then
                printf 'Hidden=true\n' >> "$dest" \
                    || { fail "Could not append Hidden=true to $dest"; return 1; }
            fi
            found_timekpr=1
            log "Hid timekpr SU launcher $tb for $RESTRICTED_USER"
        fi
    done < <(find "$TARGET/usr/share/applications" -maxdepth 1 -type f -name '*timekpr*.desktop' 2>/dev/null | sort)

    if [ "$found_timekpr" -eq 0 ]; then
        dest="$dir/timekpr-next-superuser.desktop"
        printf '[Desktop Entry]\nType=Application\nName=(SU) Timekpr-nExT Control Panel\nHidden=true\nExec=false\n' > "$dest" \
            || { fail "Could not write timekpr launcher stub $dest"; return 1; }
        log "Hid timekpr SU launcher timekpr-next-superuser.desktop for $RESTRICTED_USER (no SU desktop file found; wrote Hidden=true stub)"
    fi

    # Verify every timekpr admin desktop entry installed in the target has a
    # Hidden=true override for the restricted learner (both
    # timekpr-admin.desktop and timekpr-admin-su.desktop when present).
    for tf in "$TARGET/usr/share/applications"/timekpr-admin*.desktop; do
        [ -e "$tf" ] || continue
        tb="${tf##*/}"
        dest="$dir/$tb"
        if [ ! -f "$dest" ] || ! grep -q '^Hidden=true$' "$dest" 2>/dev/null; then
            fail "timekpr admin launcher $tb was not hidden for $RESTRICTED_USER"
            return 1
        fi
        log "Verified timekpr admin launcher hidden: $tb"
    done

    run_cmd chown -R "$RESTRICTED_UID:$RESTRICTED_GID" "$TARGET/home/$RESTRICTED_USER/.local" \
        || { fail "Could not chown $dir to $RESTRICTED_UID:$RESTRICTED_GID"; return 1; }
    log "Launcher hiding complete in $dir"
    return 0
}

# ---------------------------------------------------------------------------
# Verification of restricted-user setup
# ---------------------------------------------------------------------------
verify_restricted_setup() {
    local uid="" groups="" mode="" sample="" sample_rel="" hard=""
    local admin_home="$TARGET/home/$TARGET_USER"
    local res_home="$TARGET/home/$RESTRICTED_USER"

    if [ ! -x "$TARGET/usr/sbin/runuser" ] && [ ! -x "$TARGET/bin/runuser" ] && [ ! -x "$TARGET/usr/bin/runuser" ]; then
        fail "runuser not found in target; cannot run restricted-user verification"
        return 1
    fi

    uid="$(chroot "$TARGET" id -u "$RESTRICTED_USER" 2>/dev/null || true)"
    if [ -z "$uid" ]; then
        fail "Restricted learner $RESTRICTED_USER does not exist in target"
        return 1
    fi
    if [ "$RESTRICTED_USER" = "root" ] || ! is_normal_login_uid "$uid"; then
        fail "Restricted learner $RESTRICTED_USER has forbidden/non-login uid $uid (must be a normal login uid >= 1000, not root/nobody)"
        return 1
    fi
    if [ -n "${TARGET_UID:-}" ] && [ "$uid" -eq "$TARGET_UID" ]; then
        fail "Restricted learner $RESTRICTED_USER uid $uid collides with admin account $TARGET_USER (uid $TARGET_UID)"
        return 1
    fi
    if [ -n "${RESTRICTED_UID:-}" ] && [ "$uid" != "$RESTRICTED_UID" ]; then
        fail "Restricted learner $RESTRICTED_USER uid changed from $RESTRICTED_UID to $uid during provisioning"
        return 1
    fi
    log "PASS: restricted learner $RESTRICTED_USER exists with uid $uid (normal login uid >= 1000, distinct from admin $TARGET_USER uid ${TARGET_UID:-unknown} and root)"

    groups="$(chroot "$TARGET" id -nG "$RESTRICTED_USER" 2>/dev/null || true)"
    if printf ' %s ' "$groups" | grep -Eq " ($FORBIDDEN_GROUPS_ALT) "; then
        fail "Restricted learner $RESTRICTED_USER is in forbidden groups: $groups"
        return 1
    fi
    log "PASS: restricted learner groups ($groups) exclude $(printf '%s' "$FORBIDDEN_GROUPS" | tr ' ' '/')"

    mode="$(stat -c '%a' "$admin_home" 2>/dev/null || true)"
    if [ "$mode" != "700" ]; then
        fail "Admin home $admin_home mode is '$mode' (expected 700)"
        return 1
    fi
    log "PASS: admin home $admin_home mode is 700"

    mode="$(stat -c '%a' "$res_home" 2>/dev/null || true)"
    if [ "$mode" != "700" ]; then
        fail "Restricted home $res_home mode is '$mode' (expected 700)"
        return 1
    fi
    log "PASS: restricted home $res_home mode is 700"

    if chroot "$TARGET" runuser -u "$RESTRICTED_USER" -- touch /srv/shared/.ro-test >>"$LOG" 2>&1; then
        rm -f "$TARGET/srv/shared/.ro-test" 2>/dev/null || true
        fail "Restricted learner $RESTRICTED_USER could write to /srv/shared"
        return 1
    fi
    if [ -e "$TARGET/srv/shared/.ro-test" ]; then
        rm -f "$TARGET/srv/shared/.ro-test" 2>/dev/null || true
        fail "A write test file appeared in /srv/shared despite restricted learner"
        return 1
    fi
    log "PASS: restricted learner cannot create files in /srv/shared"

    sample="$(find "$TARGET/srv/shared" -type f 2>/dev/null | sort | head -n 1)"
    if [ -n "$sample" ]; then
        sample_rel="${sample#$TARGET}"
        if ! chroot "$TARGET" runuser -u "$RESTRICTED_USER" -- test -r "$sample_rel" >>"$LOG" 2>&1; then
            fail "Restricted learner cannot read shared sample file $sample_rel"
            return 1
        fi
        log "PASS: restricted learner can read shared sample file $sample_rel"
    else
        log "PASS: no sample file in /srv/shared to test readability (skipped)"
    fi

    if ! chroot "$TARGET" runuser -u "$TARGET_USER" -- sh -c 'touch /srv/shared/.admin-test && rm -f /srv/shared/.admin-test' >>"$LOG" 2>&1; then
        rm -f "$TARGET/srv/shared/.admin-test" 2>/dev/null || true
        fail "Admin user $TARGET_USER cannot write to /srv/shared"
        return 1
    fi
    log "PASS: admin user $TARGET_USER can create/remove files in /srv/shared"

    if [ -d "$TARGET/srv/shared/.sword" ]; then
        local sword_user sword_link sword_conf sword_rel
        for sword_user in "$TARGET_USER" "$RESTRICTED_USER"; do
            sword_link="$TARGET/home/$sword_user/.sword"
            if [ ! -L "$sword_link" ] || [ "$(readlink "$sword_link" 2>/dev/null || true)" != "/srv/shared/.sword" ]; then
                fail "$sword_user is missing ~/.sword symlink to /srv/shared/.sword"
                return 1
            fi
        done
        log "PASS: both accounts have ~/.sword -> /srv/shared/.sword"
        sword_conf="$(find "$TARGET/srv/shared/.sword/mods.d" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | sort | head -n 1)"
        if [ -n "$sword_conf" ]; then
            sword_rel="${sword_conf#$TARGET}"
            if ! chroot "$TARGET" runuser -u "$RESTRICTED_USER" -- test -r "$sword_rel" >>"$LOG" 2>&1; then
                fail "Restricted learner cannot read shared SWORD file $sword_rel"
                return 1
            fi
            log "PASS: restricted learner can read shared SWORD file $sword_rel"
        fi
    fi

    if [ -d "$TARGET/srv/shared/.comaps" ]; then
        local comaps_user comaps_uid comaps_dest comaps_ver_dir comaps_ver comaps_map comaps_map_name
        local comaps_link comaps_target comaps_sample comaps_rel
        for comaps_user in "$TARGET_USER" "$RESTRICTED_USER"; do
            comaps_uid="$(chroot "$TARGET" id -u "$comaps_user" 2>/dev/null || true)"
            if [ -z "$comaps_uid" ]; then
                fail "Could not resolve uid for $comaps_user while verifying CoMaps setup"
                return 1
            fi
            comaps_dest="$TARGET/home/$comaps_user/.local/share/CoMaps"
            if [ ! -d "$comaps_dest" ] || [ -L "$comaps_dest" ]; then
                fail "$comaps_user CoMaps data directory is missing or not a real directory: $comaps_dest"
                return 1
            fi
            if [ "$(stat -c '%u' "$comaps_dest" 2>/dev/null || true)" != "$comaps_uid" ]; then
                fail "$comaps_user CoMaps data directory $comaps_dest is not owned by uid $comaps_uid"
                return 1
            fi
            if ! chroot "$TARGET" runuser -u "$comaps_user" -- test -w "/home/$comaps_user/.local/share/CoMaps" >>"$LOG" 2>&1; then
                fail "$comaps_user cannot write its CoMaps data directory ~/.local/share/CoMaps"
                return 1
            fi
            for comaps_ver_dir in "$TARGET/srv/shared/.comaps"/*/; do
                [ -d "$comaps_ver_dir" ] || continue
                comaps_ver_dir="${comaps_ver_dir%/}"
                comaps_ver="${comaps_ver_dir##*/}"
                if [ ! -d "$comaps_dest/$comaps_ver" ] || [ -L "$comaps_dest/$comaps_ver" ]; then
                    fail "$comaps_user CoMaps map version $comaps_ver is not a real per-user directory (missing or symlink: $comaps_dest/$comaps_ver)"
                    return 1
                fi
                if ! chroot "$TARGET" runuser -u "$comaps_user" -- test -w "/home/$comaps_user/.local/share/CoMaps/$comaps_ver" >>"$LOG" 2>&1; then
                    fail "$comaps_user cannot write its CoMaps map version directory ~/.local/share/CoMaps/$comaps_ver"
                    return 1
                fi
                for comaps_map in "$comaps_ver_dir"/*; do
                    [ -f "$comaps_map" ] || continue
                    comaps_map_name="${comaps_map##*/}"
                    comaps_link="$comaps_dest/$comaps_ver/$comaps_map_name"
                    if [ ! -e "$comaps_link" ] && [ ! -L "$comaps_link" ]; then
                        fail "$comaps_user is missing CoMaps map entry ~/.local/share/CoMaps/$comaps_ver/$comaps_map_name"
                        return 1
                    fi
                    if [ -L "$comaps_link" ]; then
                        comaps_target="$(readlink "$comaps_link" 2>/dev/null || true)"
                        case "$comaps_target" in
                            "/srv/shared/.comaps/$comaps_ver/$comaps_map_name") ;;
                            *)
                                fail "$comaps_user CoMaps map link $comaps_link points to unexpected target: ${comaps_target:-<empty>}"
                                return 1
                                ;;
                        esac
                    fi
                done
            done
            if [ -f "$TARGET/srv/shared/.comaps/countries.txt" ]; then
                if [ ! -f "$comaps_dest/countries.txt" ] || [ -L "$comaps_dest/countries.txt" ]; then
                    fail "$comaps_user countries.txt is missing or still a symlink (must be a per-user writable copy): $comaps_dest/countries.txt"
                    return 1
                fi
                if ! chroot "$TARGET" runuser -u "$comaps_user" -- test -w "/home/$comaps_user/.local/share/CoMaps/countries.txt" >>"$LOG" 2>&1; then
                    fail "$comaps_user cannot write its CoMaps copy of countries.txt"
                    return 1
                fi
            fi
            comaps_link="$(find "$comaps_dest" -mindepth 1 -type l 2>/dev/null | sort | head -n 1)"
            if [ -z "$comaps_link" ]; then
                fail "$comaps_user has no CoMaps map symlinks under ~/.local/share/CoMaps"
                return 1
            fi
            comaps_target="$(readlink "$comaps_link" 2>/dev/null || true)"
            case "$comaps_target" in
                /srv/shared/.comaps/*) ;;
                *)
                    fail "$comaps_user CoMaps link $comaps_link does not point into /srv/shared/.comaps"
                    return 1
                    ;;
            esac
        done
        log "PASS: both accounts have writable CoMaps data/version dirs, per-user countries.txt and per-map symlinks into /srv/shared/.comaps"
        comaps_sample="$(find "$TARGET/srv/shared/.comaps" -type f -name '*.mwm' 2>/dev/null | sort | head -n 1)"
        if [ -n "$comaps_sample" ]; then
            comaps_rel="${comaps_sample#$TARGET}"
            if ! chroot "$TARGET" runuser -u "$RESTRICTED_USER" -- test -r "$comaps_rel" >>"$LOG" 2>&1; then
                fail "Restricted learner cannot read shared CoMaps map $comaps_rel"
                return 1
            fi
            log "PASS: restricted learner can read shared CoMaps map $comaps_rel"
        fi
    fi

    hard="$(chroot "$TARGET" env LC_ALL=C repquota -u -v / 2>>"$LOG" | awk -v u="$RESTRICTED_USER" '$1==u {print $5; exit}' || true)"
    if [ -z "$hard" ] || ! [[ "$hard" =~ ^[0-9]+$ ]] || [ "$hard" -le 0 ]; then
        fail "Quota is not active for $RESTRICTED_USER (repquota hard limit '$hard')"
        return 1
    fi
    log "PASS: quota active for $RESTRICTED_USER (hard block limit ${hard} KB)"

    if [ ! -x "$TARGET/usr/local/bin/mint-user-limit" ] || [ ! -x "$TARGET/usr/local/bin/mint-user-limit-apply" ] \
       || [ ! -f "$TARGET/etc/mint-user-limit.conf" ] || [ ! -f "$TARGET/usr/share/applications/mint-user-limit.desktop" ] \
       || [ ! -f "$TARGET/etc/polkit-1/rules.d/60-mint-user-limit.rules" ]; then
        fail "mint-user-limit tool files/config are incomplete in target"
        return 1
    fi
    log "PASS: mint-user-limit tool, helper, config, desktop entry and polkit rule present"

    if [ -L "$TARGET/etc/systemd/system/multi-user.target.wants/timekpr.service" ] \
       || [ -e "$TARGET/etc/systemd/system/multi-user.target.wants/timekpr.service" ] \
       || chroot "$TARGET" systemctl is-enabled timekpr 2>/dev/null | grep -qx 'enabled' \
       || [ -L "$TARGET/etc/systemd/system/multi-user.target.wants/timekprd.service" ] \
       || [ -e "$TARGET/etc/systemd/system/multi-user.target.wants/timekprd.service" ] \
       || chroot "$TARGET" systemctl is-enabled timekprd 2>/dev/null | grep -qx 'enabled'; then
        log "PASS: timekpr service enabled"
    else
        fail "timekpr service (timekpr.service/timekprd.service) is not enabled in target"
        return 1
    fi

    return 0
}

# ---------------------------------------------------------------------------
# First-boot guides, learner welcome note and setup report
# ---------------------------------------------------------------------------
install_first_boot_guides() {
    local admin_home="$TARGET/home/$TARGET_USER"
    local res_home="$TARGET/home/$RESTRICTED_USER"
    local res_uid="${RESTRICTED_UID:-}"
    local res_gid="${RESTRICTED_GID:-}"
    local helper="$TARGET/usr/local/bin/mint-first-steps"
    local guide="$admin_home/README-first-boot.txt"
    local launcher="$admin_home/Desktop/First Steps.desktop"
    local learner_note="$res_home/README-welcome.txt"
    local lightdm_hint="$TARGET/etc/lightdm/lightdm.conf.d/90-edumintation-greeter-hint.conf"

    if [ -z "${TARGET_USER:-}" ] || [ -z "${TARGET_UID:-}" ] || [ -z "${TARGET_GID:-}" ] \
       || [ -z "${RESTRICTED_USER:-}" ] || [ -z "$res_uid" ] || [ -z "$res_gid" ]; then
        fail "Accounts not ready before creating first-boot guides"
        return 1
    fi
    mkdir -p "$admin_home/Desktop" "$res_home" "$TARGET/usr/local/bin" "$TARGET/etc/lightdm/lightdm.conf.d" \
        || { fail "Could not create directories for first-boot guides"; return 1; }

    cat > "$helper" <<'MINT_FIRST_STEPS' || { fail "Could not write /usr/local/bin/mint-first-steps"; return 1; }
#!/bin/sh
# Open the Edumintation first-boot checklist (zenity text viewer, else default editor).
set -u
file="${1:-$HOME/README-first-boot.txt}"
if command -v zenity >/dev/null 2>&1; then
    exec zenity --text-info --title="First Steps" --width=760 --height=620 --filename="$file"
fi
if command -v xdg-open >/dev/null 2>&1; then
    exec xdg-open "$file"
fi
exec less "$file"
MINT_FIRST_STEPS
    chmod 0755 "$helper" || { fail "Could not chmod /usr/local/bin/mint-first-steps"; return 1; }
    chown root:root "$helper" 2>/dev/null || true

    cat > "$guide" <<EOF || { fail "Could not write first-boot admin guide $guide"; return 1; }
Edumintation - First Boot Checklist (admin account: $TARGET_USER)
================================================================

1. Set Timekpr-nExT daily time and PlayTime limits
   Open "(SU) Timekpr-nExT Control Panel" from the menu and configure
   limits for the restricted learner account ($RESTRICTED_USER).

2. Review or adjust the learner's storage limit
   Open "Set User Storage Limit" from the menu. It asks for your admin
   password, shows current usage, and applies the new limit immediately.

3. Add course material to the Shared folder
   Copy files into /srv/shared (also reachable as ~/Shared and as
   "Shared" in the file manager). The learner can read them but cannot
   edit, rename or delete them.

4. Confirm the restricted learner can log in
   Log out and sign in as "$RESTRICTED_USER" (shown in the greeter as
   "Restricted Learner"). Check that educational apps launch and that
   Shared is readable. The learner cannot install software or use sudo.

5. If networking is missing after install
   Open a terminal and run:
     sudo /usr/local/bin/mint-driver-check.sh --install
   (Use --report to only list missing network/GPU drivers and firmware.)

Setup report and warnings: ~/edumintation-setup-report.txt,
                            ~/first-boot-warnings.txt
Provisioning log:           /var/log/mint-autoinstall.log
EOF
    chmod 0644 "$guide" || { fail "Could not chmod first-boot admin guide"; return 1; }
    chown "$TARGET_UID:$TARGET_GID" "$guide" || { fail "Could not chown first-boot admin guide"; return 1; }

    cat > "$launcher" <<EOF || { fail "Could not write First Steps desktop launcher"; return 1; }
[Desktop Entry]
Version=1.0
Type=Application
Name=First Steps
Comment=Edumintation admin first-boot checklist
Exec=/usr/local/bin/mint-first-steps /home/$TARGET_USER/README-first-boot.txt
Icon=help-browser
Terminal=false
Categories=Utility;
StartupNotify=true
EOF
    chmod 0755 "$launcher" || { fail "Could not chmod First Steps desktop launcher"; return 1; }
    chown "$TARGET_UID:$TARGET_GID" "$launcher" || { fail "Could not chown First Steps desktop launcher"; return 1; }
    timeout 5 chroot "$TARGET" runuser -u "$TARGET_USER" -- \
        gio set "/home/$TARGET_USER/Desktop/First Steps.desktop" metadata::trusted true >>"$LOG" 2>&1 \
        || log "NOTE: could not mark First Steps.desktop trusted via gio (executable bit is set)"

    cat > "$learner_note" <<EOF || { fail "Could not write learner welcome note $learner_note"; return 1; }
Welcome to your learning computer!
==================================

Your account has no administrator rights, so you cannot install or
remove software (Software Manager and Update Manager are hidden).
Ask the admin for help when you need something new.

Applications to explore (menu -> Education / Graphics / Office):
  - Early learning and maths: GCompris, TuxMath, KBruch, Qalculate!
  - Science and geography: Stellarium, Kalzium, Step, KGeography
  - Art, design and music: Krita, GIMP, Inkscape, Dia, Solfege
  - Typing and dictionaries: Klavaro, GoldenDict-ng, dict
  - Office and study: LibreOffice, Verdad (Bible study), Calibre
  - Engineering: FreeCAD, PrusaSlicer
  - Offline maps: CoMaps (when included in this deployment)

Shared folder:
  Open the "Shared" link in your home folder or the file manager
  bookmark to read course files at /srv/shared. You can read and copy
  them, but you cannot change or delete files there.

Your own files go in your home folder (Documents, Downloads, Desktop).
Your storage space is limited; ask the admin if you run out of space.

Have fun learning!
EOF
    chmod 0644 "$learner_note" || { fail "Could not chmod learner welcome note"; return 1; }
    chown "$res_uid:$res_gid" "$learner_note" || { fail "Could not chown learner welcome note"; return 1; }

    # Comment-only LightDM drop-in: valid, safe and changes no login behavior.
    cat > "$lightdm_hint" <<EOF || { fail "Could not write LightDM greeter hint snippet"; return 1; }
# Edumintation greeter hint: Log in as ADMIN ($TARGET_USER) for setup help.
# See ~/README-first-boot.txt and ~/edumintation-setup-report.txt after login.
# Comment-only drop-in: auto-login stays disabled and login behavior is unchanged.
EOF
    chmod 0644 "$lightdm_hint" 2>/dev/null || true

    log "Created admin first-boot guide, desktop launcher, learner welcome note and greeter hint"
    return 0
}

write_setup_report() {
    local admin_home="$TARGET/home/$TARGET_USER"
    local report="$admin_home/edumintation-setup-report.txt"
    local warnings_file="$admin_home/first-boot-warnings.txt"
    local pass_lines="" warn_lines="" generated hostname=""

    if [ -z "${TARGET_USER:-}" ] || [ -z "${TARGET_UID:-}" ] || [ -z "${TARGET_GID:-}" ] || [ -z "${RESTRICTED_USER:-}" ]; then
        fail "Accounts not ready before writing setup report"
        return 1
    fi
    generated="$(date -u '+%Y-%m-%d %H:%M:%SZ')"
    hostname="$(cat "$TARGET/etc/hostname" 2>/dev/null | tr -d '\r\n' || true)"
    pass_lines="$(grep -F 'PASS:' "$LOG" 2>/dev/null | sed 's/^.*\[provision\] //' | awk '!seen[$0]++' || true)"
    warn_lines="$(grep -F 'WARNING:' "$LOG" 2>/dev/null | sed 's/^.*\[provision\] //' | awk '!seen[$0]++' || true)"

    mkdir -p "$admin_home" || { fail "Could not create admin home for setup report"; return 1; }

    {
        printf 'Edumintation setup report\n'
        printf '==========================\n\n'
        printf 'Generated: %s\n' "$generated"
        printf 'Admin account: %s\n' "$TARGET_USER"
        printf 'Restricted learner account: %s (display name: Restricted Learner)\n' "$RESTRICTED_USER"
        if [ -n "$hostname" ]; then
            printf 'Hostname: %s\n' "$hostname"
        fi
        printf 'Log file: /var/log/mint-autoinstall.log\n'
        printf '(Live-install fallback log: /tmp/mint-autoinstall-fallback.log)\n\n'
        printf 'Verified items:\n'
        if [ -n "$pass_lines" ]; then
            printf '%s\n' "$pass_lines" | sed 's/^/  - /'
        else
            printf '  - (no PASS lines recorded)\n'
        fi
        printf '\nWarnings during provisioning:\n'
        if [ -n "$warn_lines" ]; then
            printf '%s\n' "$warn_lines" | sed 's/^/  - /'
        else
            printf '  - None\n'
        fi
        printf '\nFirst steps (see Desktop/First Steps.desktop and README-first-boot.txt):\n'
        printf '  - Set limits in "(SU) Timekpr-nExT Control Panel".\n'
        printf '  - Review the learner storage limit with "Set User Storage Limit".\n'
        printf '  - Add course files to /srv/shared.\n'
        printf '  - Confirm the restricted learner can log in.\n'
        printf '  - If network is missing: sudo /usr/local/bin/mint-driver-check.sh --install\n'
    } > "$report" || { fail "Could not write setup report $report"; return 1; }
    chmod 0644 "$report" || { fail "Could not chmod setup report"; return 1; }
    chown "$TARGET_UID:$TARGET_GID" "$report" || { fail "Could not chown setup report"; return 1; }

    {
        printf 'First-boot warnings\n'
        printf '===================\n'
        printf 'Generated: %s\n\n' "$generated"
        if [ -n "$warn_lines" ]; then
            printf '%s\n' "$warn_lines"
        else
            printf 'No warnings during provisioning.\n'
        fi
        printf '\nFull report: /home/%s/edumintation-setup-report.txt\n' "$TARGET_USER"
        printf 'Log: /var/log/mint-autoinstall.log\n'
    } > "$warnings_file" || { fail "Could not write first-boot warnings file $warnings_file"; return 1; }
    chmod 0644 "$warnings_file" || { fail "Could not chmod first-boot warnings file"; return 1; }
    chown "$TARGET_UID:$TARGET_GID" "$warnings_file" || { fail "Could not chown first-boot warnings file"; return 1; }

    log "Wrote setup report and first-boot warnings summary for $TARGET_USER"
    return 0
}

verify_setup_report() {
    local admin_home="$TARGET/home/$TARGET_USER"
    local report="$admin_home/edumintation-setup-report.txt"
    local warnings_file="$admin_home/first-boot-warnings.txt"
    local guide="$admin_home/README-first-boot.txt"
    local launcher="$admin_home/Desktop/First Steps.desktop"
    local helper="$TARGET/usr/local/bin/mint-first-steps"
    local learner_note="$TARGET/home/$RESTRICTED_USER/README-welcome.txt"
    local res_uid="${RESTRICTED_UID:-}" res_gid="${RESTRICTED_GID:-}"
    local mode=""

    if [ -z "${TARGET_UID:-}" ] || [ -z "${TARGET_GID:-}" ]; then
        fail "Admin uid/gid not resolved before verifying setup report"
        return 1
    fi
    if [ ! -f "$report" ]; then
        fail "Setup report missing at $report"
        return 1
    fi
    mode="$(stat -c '%u:%g %a' "$report" 2>/dev/null || true)"
    if [ "$mode" != "$TARGET_UID:$TARGET_GID 644" ]; then
        fail "Setup report $report ownership/mode is not $TARGET_UID:$TARGET_GID 644 (got: ${mode:-unknown})"
        return 1
    fi
    if ! grep -q '/var/log/mint-autoinstall.log' "$report" 2>/dev/null; then
        fail "Setup report $report does not mention /var/log/mint-autoinstall.log"
        return 1
    fi
    log "PASS: setup report present at /home/$TARGET_USER/edumintation-setup-report.txt ($TARGET_UID:$TARGET_GID 0644)"

    if [ ! -f "$warnings_file" ] || [ "$(stat -c '%a' "$warnings_file" 2>/dev/null || true)" != "644" ] \
       || [ "$(stat -c '%u:%g' "$warnings_file" 2>/dev/null || true)" != "$TARGET_UID:$TARGET_GID" ]; then
        fail "First-boot warnings summary missing or wrong mode/owner: $warnings_file"
        return 1
    fi
    log "PASS: first-boot warnings summary present at /home/$TARGET_USER/first-boot-warnings.txt ($TARGET_UID:$TARGET_GID 0644)"

    if [ ! -f "$guide" ] || [ ! -f "$launcher" ] || [ ! -x "$helper" ]; then
        fail "First-boot admin guide, launcher or helper is missing ($guide / $launcher / $helper)"
        return 1
    fi
    mode="$(stat -c '%u:%g %a' "$launcher" 2>/dev/null || true)"
    if [ "$mode" != "$TARGET_UID:$TARGET_GID 755" ]; then
        fail "First Steps desktop launcher ownership/mode is not $TARGET_UID:$TARGET_GID 755 (got: ${mode:-unknown})"
        return 1
    fi
    if ! grep -q 'Timekpr-nExT Control Panel' "$guide" 2>/dev/null \
       || ! grep -q 'Set User Storage Limit' "$guide" 2>/dev/null \
       || ! grep -q '/srv/shared' "$guide" 2>/dev/null \
       || ! grep -q 'mint-driver-check.sh --install' "$guide" 2>/dev/null; then
        fail "First-boot admin guide is missing required first-step instructions"
        return 1
    fi
    log "PASS: first-boot admin guide, clickable desktop launcher and helper present"

    if [ ! -f "$learner_note" ] || [ -z "$res_uid" ] || [ -z "$res_gid" ]; then
        fail "Restricted learner welcome note missing at $learner_note"
        return 1
    fi
    mode="$(stat -c '%u:%g %a' "$learner_note" 2>/dev/null || true)"
    if [ "$mode" != "$res_uid:$res_gid 644" ]; then
        fail "Learner welcome note ownership/mode is not $res_uid:$res_gid 644 (got: ${mode:-unknown})"
        return 1
    fi
    log "PASS: learner welcome note present at /home/$RESTRICTED_USER/README-welcome.txt ($res_uid:$res_gid 0644)"
    return 0
}

# ---------------------------------------------------------------------------
# CoMaps (prebuilt payload, optional)
# ---------------------------------------------------------------------------
install_comaps() {
    local src="$DATA_MNT/apps/comaps"
    local mapdir="" rel_maps="" icon_src="" icon_ext="" icon_dir="" icon_dest=""
    local app_installed=0

    # Locate the map directory before copying the app so the maps are not
    # copied into /opt/comaps as well as /srv/shared/.comaps (once only).
    mapdir="$src/maps"
    if [ ! -d "$mapdir" ]; then
        mapdir="$(find "$src" -maxdepth 5 -type f -name '*.mwm' -printf '%h\n' 2>/dev/null | sort | head -n 1 || true)"
    fi
    case "$mapdir" in
        "$src"/*) rel_maps="${mapdir#"$src"/}" ;;
    esac

    if [ -f "$src/CoMaps" ]; then
    log "Installing CoMaps from $src"

    mkdir -p "$TARGET/opt/comaps" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" \
        || { fail "Could not create CoMaps install directories"; return 1; }
    if [ -n "$rel_maps" ] && command -v tar >/dev/null 2>&1; then
        log "Copying CoMaps app payload to /opt/comaps without $rel_maps (maps staged once under /srv/shared)"
        if ! ( set -o pipefail; cd "$src" && tar --exclude="./$rel_maps" --exclude="./$rel_maps/*" -cf - . | tar -C "$TARGET/opt/comaps" -xf - ) >>"$LOG" 2>&1; then
            fail "Could not copy CoMaps payload to /opt/comaps"
            return 1
        fi
    else
        run_cmd cp -a "$src/." "$TARGET/opt/comaps/" || { fail "Could not copy CoMaps payload to /opt/comaps"; return 1; }
        if [ -n "$rel_maps" ]; then
            run_cmd rm -rf -- "$TARGET/opt/comaps/$rel_maps" \
                || { fail "Could not remove duplicate CoMaps maps from /opt/comaps/$rel_maps"; return 1; }
        fi
    fi
    chmod 0755 "$TARGET/opt/comaps/CoMaps" || { fail "Could not chmod /opt/comaps/CoMaps"; return 1; }

    cat > "$TARGET/usr/local/bin/comaps" <<'COMAPS_WRAPPER' || { fail "Could not write /usr/local/bin/comaps wrapper"; return 1; }
#!/bin/sh
exec /opt/comaps/CoMaps "$@"
COMAPS_WRAPPER
    chmod 0755 "$TARGET/usr/local/bin/comaps" || { fail "Could not chmod comaps wrapper"; return 1; }

    cat > "$TARGET/usr/share/applications/comaps.desktop" <<'COMAPS_DESKTOP' || { fail "Could not write /usr/share/applications/comaps.desktop"; return 1; }
[Desktop Entry]
Version=1.0
Type=Application
Name=CoMaps
Comment=Offline maps and navigation
Exec=/usr/local/bin/comaps %U
Icon=comaps
Terminal=false
Categories=Education;Science;Geology;Geography;
StartupNotify=true
COMAPS_DESKTOP
    chmod 0644 "$TARGET/usr/share/applications/comaps.desktop" 2>/dev/null || true

    icon_src="$(find "$src" -maxdepth 3 -type f \( -iname 'comaps*.png' -o -iname 'comaps*.svg' -o -iname 'icon.png' -o -iname 'icon.svg' \) 2>/dev/null | sort | head -n 1)"
    if [ -n "$icon_src" ]; then
        icon_ext="$(printf '%s' "${icon_src##*.}" | tr 'A-Z' 'a-z')"
        if [ "$icon_ext" = "svg" ]; then
            icon_dir="$TARGET/usr/share/icons/hicolor/scalable/apps"
            icon_dest="$icon_dir/comaps.svg"
        else
            icon_dir="$TARGET/usr/share/icons/hicolor/128x128/apps"
            icon_dest="$icon_dir/comaps.png"
        fi
        mkdir -p "$icon_dir" 2>/dev/null || true
        cp -f "$icon_src" "$icon_dest" >>"$LOG" 2>&1 || true
        log "Installed CoMaps desktop icon from ${icon_src#$DATA_MNT}"
    else
        log "No CoMaps icon found in payload; desktop entry keeps the generic comaps icon"
    fi
    app_installed=1
    else
        log "WARNING: CoMaps executable not present at $src/CoMaps; skipping CoMaps app install (maps preload still runs)"
    fi

    if [ -z "$mapdir" ] || [ ! -d "$mapdir" ] \
       || [ -z "$(find "$mapdir" -type f -name '*.mwm' -print -quit 2>/dev/null || true)" ]; then
        log "WARNING: no CoMaps maps found under $src; skipping map preload"
    else
        local shared_comaps="$TARGET/srv/shared/.comaps"
        local shared_gid=""
        shared_gid="$(chroot "$TARGET" getent group shared 2>/dev/null | awk -F: '{print $3}')"
        if [ -z "$shared_gid" ]; then
            fail "Group 'shared' not found in target; cannot share CoMaps maps"
            return 1
        fi
        log "Installing CoMaps maps once at /srv/shared/.comaps (per-user writable dirs, per-map symlinks)"
        mkdir -p "$shared_comaps" || { fail "Could not create $shared_comaps"; return 1; }
        cp -a "$mapdir/." "$shared_comaps/" >>"$LOG" 2>&1 \
            || { fail "Could not copy maps from $mapdir to $shared_comaps"; return 1; }
        chown -R "$TARGET_UID:$shared_gid" "$shared_comaps" >>"$LOG" 2>&1 \
            || { fail "Could not chown $shared_comaps to $TARGET_UID:shared"; return 1; }
        find "$shared_comaps" -type d -exec chmod 2750 {} + \
            || { fail "Could not chmod directories in $shared_comaps"; return 1; }
        find "$shared_comaps" -type f -exec chmod 0640 {} + \
            || { fail "Could not chmod files in $shared_comaps"; return 1; }
        if [ -z "$(find "$shared_comaps" -type f -name '*.mwm' -print -quit 2>/dev/null || true)" ]; then
            fail "No .mwm map files present in $shared_comaps after staging"
            return 1
        fi
        link_comaps_maps() {
            local user="$1" uid="$2" gid="$3" home dest entry name child cname target
            local linked=0 copied=0
            home="$TARGET/home/$user"
            dest="$home/.local/share/CoMaps"
            install -d -o "$uid" -g "$gid" -m 0755 \
                "$home/.local" "$home/.local/share" "$dest" \
                || { fail "Could not create $dest"; return 1; }
            for entry in "$shared_comaps"/*; do
                [ -e "$entry" ] || continue
                name="$(basename "$entry")"
                if [ -d "$entry" ]; then
                    # Per-user writable version directory. CoMaps downloads new
                    # and updated maps into it, so the preloaded shared maps
                    # are symlinked file-by-file and never written through.
                    if [ -L "$dest/$name" ] || { [ -e "$dest/$name" ] && [ ! -d "$dest/$name" ]; }; then
                        rm -rf -- "$dest/$name" >>"$LOG" 2>&1 \
                            || { fail "Could not replace non-directory $dest/$name"; return 1; }
                    fi
                    install -d -o "$uid" -g "$gid" -m 0755 "$dest/$name" \
                        || { fail "Could not create per-user CoMaps directory $dest/$name"; return 1; }
                    chown "$uid:$gid" "$dest/$name" >>"$LOG" 2>&1 || true
                    for child in "$entry"/*; do
                        [ -e "$child" ] || continue
                        [ -d "$child" ] && continue
                        cname="$(basename "$child")"
                        target="$dest/$name/$cname"
                        if [ -e "$target" ] || [ -L "$target" ]; then
                            continue
                        fi
                        ln -s "/srv/shared/.comaps/$name/$cname" "$target" \
                            || { fail "Could not symlink $target"; return 1; }
                        chown -h "$uid:$gid" "$target" >>"$LOG" 2>&1 || true
                        linked=$((linked + 1))
                    done
                else
                    # Per-user writable copy (e.g. countries.txt). CoMaps
                    # rewrites this file in WritableDir, so a symlink into the
                    # read-only shared tree would fail or be replaced.
                    rm -f -- "$dest/$name" >>"$LOG" 2>&1 \
                        || { fail "Could not replace $dest/$name"; return 1; }
                    cp -f -- "$entry" "$dest/$name" >>"$LOG" 2>&1 \
                        || { fail "Could not copy $name into $dest"; return 1; }
                    chown "$uid:$gid" "$dest/$name" >>"$LOG" 2>&1 \
                        || { fail "Could not chown $dest/$name"; return 1; }
                    chmod 0644 "$dest/$name" \
                        || { fail "Could not chmod $dest/$name"; return 1; }
                    copied=$((copied + 1))
                fi
            done
            log "Prepared CoMaps data for $user at $dest: $linked map symlink(s), $copied writable copy/copies"
            return 0
        }
        link_comaps_maps "$TARGET_USER" "$TARGET_UID" "$TARGET_GID" || return 1
        if [ -n "${RESTRICTED_USER:-}" ] && [ -n "${RESTRICTED_UID:-}" ] && [ -n "${RESTRICTED_GID:-}" ]; then
            link_comaps_maps "$RESTRICTED_USER" "$RESTRICTED_UID" "$RESTRICTED_GID" || return 1
        fi
    fi

    if [ "$app_installed" -eq 1 ]; then
        if [ ! -x "$TARGET/usr/local/bin/comaps" ] || [ ! -f "$TARGET/opt/comaps/CoMaps" ] \
           || [ ! -f "$TARGET/usr/share/applications/comaps.desktop" ]; then
            fail "CoMaps installation verification failed under /opt/comaps"
            return 1
        fi
        log "CoMaps installed at /opt/comaps with launcher and desktop entry"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Recoll defaults
# ---------------------------------------------------------------------------
configure_recoll_defaults() {
    local home="$TARGET/home/$TARGET_USER"
    local confdir="$home/.recoll"
    local conffile="$confdir/recoll.conf"

    mkdir -p "$home/Documents" "$home/Downloads" "$home/Desktop" "$confdir" || { fail "Could not create Recoll configuration directories"; return 1; }
    if [ ! -e "$conffile" ]; then
        cat > "$conffile" <<'RECOLL_CONF' || { fail "Could not write Recoll config $conffile"; return 1; }
# Created by Linux Mint auto-install.
# Space-separated list of directories indexed by Recoll.
# Run "recollindex" (or open Recoll) to build the index on first use.
topdirs = ~/Documents ~/Downloads ~/Desktop
RECOLL_CONF
        log "Created default Recoll config at /home/$TARGET_USER/.recoll/recoll.conf (index builds on first recollindex run)"
    else
        log "Keeping existing Recoll config at /home/$TARGET_USER/.recoll/recoll.conf"
    fi
    chmod 0700 "$confdir" 2>/dev/null || true
    chmod 0644 "$conffile" 2>/dev/null || true
    run_cmd chown -R "$TARGET_UID:$TARGET_GID" "$home/Documents" "$home/Downloads" "$home/Desktop" "$confdir" || { fail "Could not chown Recoll/home folders to $TARGET_UID:$TARGET_GID"; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# Verdad AppImage
# ---------------------------------------------------------------------------
install_verdad() {
    local appimg icon_src icon_ext icon_dir icon_dest icon_extract

    appimg="$(find "$DATA_MNT/apps/verdad" -maxdepth 2 -type f -iname '*.AppImage' 2>/dev/null | sort | head -n 1)"
    if [ -z "$appimg" ]; then
        fail "Verdad AppImage not found in MINT_DATA/apps/verdad"
        return 1
    fi
    log "Verdad AppImage: $appimg"

    mkdir -p "$TARGET/opt/verdad" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" \
        || { fail "Could not create Verdad install directories"; return 1; }
    run_cmd install -m 0755 "$appimg" "$TARGET/opt/verdad/verdad.AppImage" || { fail "Could not install Verdad AppImage"; return 1; }

    cat > "$TARGET/usr/local/bin/verdad" <<'VERDAD_WRAPPER' || { fail "Could not write /usr/local/bin/verdad wrapper"; return 1; }
#!/bin/sh
APP=/opt/verdad/verdad.AppImage
if [ ! -x "$APP" ]; then
    echo "Verdad AppImage not found at $APP" >&2
    exit 1
fi
if [ -e /dev/fuse ] && command -v fusermount >/dev/null 2>&1; then
    exec "$APP" "$@"
fi
APPIMAGE_EXTRACT_AND_RUN=1
export APPIMAGE_EXTRACT_AND_RUN
exec "$APP" "$@"
VERDAD_WRAPPER
    chmod 0755 "$TARGET/usr/local/bin/verdad" || { fail "Could not chmod verdad wrapper"; return 1; }

    cat > "$TARGET/usr/share/applications/verdad.desktop" <<'VERDAD_DESKTOP' || { fail "Could not write /usr/share/applications/verdad.desktop"; return 1; }
[Desktop Entry]
Version=1.0
Type=Application
Name=Verdad
GenericName=Bible Study
Comment=Study the Bible with CrossWire SWORD modules
Exec=/usr/local/bin/verdad %U
TryExec=/usr/local/bin/verdad
Icon=verdad
Terminal=false
Categories=Education;
Keywords=Bible;Study;SWORD;Commentary;Dictionary;
StartupNotify=true
VERDAD_DESKTOP
    chmod 0644 "$TARGET/usr/share/applications/verdad.desktop" 2>/dev/null || true

    # Best-effort icon: use one from the payload if present, else extract from
    # the AppImage (never required for installation to succeed).
    icon_src="$(find "$DATA_MNT/apps/verdad" -maxdepth 2 -type f \( -iname 'verdad.png' -o -iname '*.svg' \) 2>/dev/null | sort | head -n 1)"
    if [ -n "$icon_src" ]; then
        icon_ext="${icon_src##*.}"
        if [ "$icon_ext" = "svg" ]; then
            icon_dir="$TARGET/usr/share/icons/hicolor/scalable/apps"
            icon_dest="$icon_dir/verdad.svg"
        else
            icon_dir="$TARGET/usr/share/icons/hicolor/128x128/apps"
            icon_dest="$icon_dir/verdad.png"
        fi
        mkdir -p "$icon_dir" 2>/dev/null || true
        cp -f "$icon_src" "$icon_dest" >>"$LOG" 2>&1 || true
    else
        mkdir -p "$TARGET/tmp" 2>/dev/null || true
        icon_extract="$(mktemp -d "$TARGET/tmp/mint-verdad-icon.XXXXXX" 2>/dev/null || true)"
        if [ -n "$icon_extract" ]; then
            if ( cd "$icon_extract" && timeout 60 "$TARGET/opt/verdad/verdad.AppImage" --appimage-extract 'usr/share/icons/hicolor/128x128/apps/verdad.png' >/dev/null 2>&1 ); then
                icon_src="$(find "$icon_extract/squashfs-root" -type f -name 'verdad.png' 2>/dev/null | head -n 1)"
                if [ -n "$icon_src" ]; then
                    mkdir -p "$TARGET/usr/share/icons/hicolor/128x128/apps" 2>/dev/null || true
                    cp -f "$icon_src" "$TARGET/usr/share/icons/hicolor/128x128/apps/verdad.png" >>"$LOG" 2>&1 || true
                fi
            fi
            rm -rf "$icon_extract" 2>/dev/null || true
        fi
    fi

    if [ ! -x "$TARGET/usr/local/bin/verdad" ] || [ ! -x "$TARGET/opt/verdad/verdad.AppImage" ] || \
       [ ! -f "$TARGET/usr/share/applications/verdad.desktop" ]; then
        fail "Verdad AppImage installation verification failed under /opt/verdad"
        return 1
    fi
    log "Verdad AppImage installed at /opt/verdad with launcher and desktop entry"
    return 0
}

# ---------------------------------------------------------------------------
# FreeCAD AppImage
# ---------------------------------------------------------------------------
install_freecad() {
    local appimg icon_src icon_ext icon_dir icon_dest icon_extract

    appimg="$(find "$DATA_MNT/apps/freecad" -maxdepth 2 -type f -iname '*.AppImage' 2>/dev/null | sort | head -n 1)"
    if [ -z "$appimg" ]; then
        fail "FreeCAD AppImage not found in MINT_DATA/apps/freecad"
        return 1
    fi
    log "FreeCAD AppImage: $appimg"

    mkdir -p "$TARGET/opt/freecad" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" \
        || { fail "Could not create FreeCAD install directories"; return 1; }
    run_cmd install -m 0755 "$appimg" "$TARGET/opt/freecad/FreeCAD.AppImage" || { fail "Could not install FreeCAD AppImage"; return 1; }

    cat > "$TARGET/usr/local/bin/freecad" <<'FREECAD_WRAPPER' || { fail "Could not write /usr/local/bin/freecad wrapper"; return 1; }
#!/bin/sh
APP=/opt/freecad/FreeCAD.AppImage
if [ ! -x "$APP" ]; then
    echo "FreeCAD AppImage not found at $APP" >&2
    exit 1
fi
if [ -e /dev/fuse ] && command -v fusermount >/dev/null 2>&1; then
    exec "$APP" "$@"
fi
APPIMAGE_EXTRACT_AND_RUN=1
export APPIMAGE_EXTRACT_AND_RUN
exec "$APP" "$@"
FREECAD_WRAPPER
    chmod 0755 "$TARGET/usr/local/bin/freecad" || { fail "Could not chmod freecad wrapper"; return 1; }

    cat > "$TARGET/usr/share/applications/freecad.desktop" <<'FREECAD_DESKTOP' || { fail "Could not write /usr/share/applications/freecad.desktop"; return 1; }
[Desktop Entry]
Version=1.0
Type=Application
Name=FreeCAD
Comment=3D CAD application
Exec=/usr/local/bin/freecad %F
Icon=freecad
Terminal=false
Categories=Graphics;Science;Engineering;
MimeType=application/x-freecad;
StartupNotify=true
FREECAD_DESKTOP
    chmod 0644 "$TARGET/usr/share/applications/freecad.desktop" 2>/dev/null || true

    # Best-effort icon: use one from the payload if present, else extract a
    # small icon from the AppImage (never required for installation to succeed).
    icon_src="$(find "$DATA_MNT/apps/freecad" -maxdepth 2 -type f \( -iname '*.png' -o -iname '*.svg' \) 2>/dev/null | sort | head -n 1)"
    if [ -n "$icon_src" ]; then
        icon_ext="${icon_src##*.}"
        if [ "$icon_ext" = "svg" ]; then
            icon_dir="$TARGET/usr/share/icons/hicolor/scalable/apps"
            icon_dest="$icon_dir/freecad.svg"
        else
            icon_dir="$TARGET/usr/share/icons/hicolor/128x128/apps"
            icon_dest="$icon_dir/freecad.png"
        fi
        mkdir -p "$icon_dir" 2>/dev/null || true
        cp -f "$icon_src" "$icon_dest" >>"$LOG" 2>&1 || true
    else
        mkdir -p "$TARGET/tmp" 2>/dev/null || true
        icon_extract="$(mktemp -d "$TARGET/tmp/mint-freecad-icon.XXXXXX" 2>/dev/null || true)"
        if [ -n "$icon_extract" ]; then
            if ( cd "$icon_extract" && timeout 60 "$appimg" --appimage-extract 'usr/share/icons/hicolor/*/apps/*freecad*.png' >/dev/null 2>&1 ); then
                icon_src="$(find "$icon_extract/squashfs-root" -type f -iname '*freecad*.png' 2>/dev/null | head -n 1)"
                if [ -n "$icon_src" ]; then
                    mkdir -p "$TARGET/usr/share/icons/hicolor/128x128/apps" 2>/dev/null || true
                    cp -f "$icon_src" "$TARGET/usr/share/icons/hicolor/128x128/apps/freecad.png" >>"$LOG" 2>&1 || true
                fi
            fi
            rm -rf "$icon_extract" 2>/dev/null || true
        fi
    fi
    log "FreeCAD installed at /opt/freecad with launcher and desktop entry"
    return 0
}

# ---------------------------------------------------------------------------
# PrusaSlicer AppImage
# ---------------------------------------------------------------------------
install_prusaslicer() {
    local appimg icon_src icon_ext icon_dir icon_dest icon_extract

    appimg="$(find "$DATA_MNT/apps/prusaslicer" -maxdepth 2 -type f -iname '*.AppImage' 2>/dev/null | sort | head -n 1)"
    if [ -z "$appimg" ]; then
        fail "PrusaSlicer AppImage not found in MINT_DATA/apps/prusaslicer"
        return 1
    fi
    log "PrusaSlicer AppImage: $appimg"

    mkdir -p "$TARGET/opt/prusaslicer" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" \
        || { fail "Could not create PrusaSlicer install directories"; return 1; }
    run_cmd install -m 0755 "$appimg" "$TARGET/opt/prusaslicer/PrusaSlicer.AppImage" || { fail "Could not install PrusaSlicer AppImage"; return 1; }

    cat > "$TARGET/usr/local/bin/prusa-slicer" <<'PRUSA_WRAPPER' || { fail "Could not write /usr/local/bin/prusa-slicer wrapper"; return 1; }
#!/bin/sh
APP=/opt/prusaslicer/PrusaSlicer.AppImage
if [ ! -x "$APP" ]; then
    echo "PrusaSlicer AppImage not found at $APP" >&2
    exit 1
fi
if [ -e /dev/fuse ] && command -v fusermount >/dev/null 2>&1; then
    exec "$APP" "$@"
fi
APPIMAGE_EXTRACT_AND_RUN=1
export APPIMAGE_EXTRACT_AND_RUN
exec "$APP" "$@"
PRUSA_WRAPPER
    chmod 0755 "$TARGET/usr/local/bin/prusa-slicer" || { fail "Could not chmod prusa-slicer wrapper"; return 1; }

    cat > "$TARGET/usr/share/applications/prusaslicer.desktop" <<'PRUSA_DESKTOP' || { fail "Could not write /usr/share/applications/prusaslicer.desktop"; return 1; }
[Desktop Entry]
Version=1.0
Type=Application
Name=PrusaSlicer
Comment=3D printing slicer
Exec=/usr/local/bin/prusa-slicer %F
Icon=prusaslicer
Terminal=false
Categories=Graphics;3DGraphics;Engineering;
MimeType=model/stl;application/sla;application/vnd.ms-3mfdocument;application/prs.wavefront-obj;application/x-amf;
StartupNotify=true
PRUSA_DESKTOP
    chmod 0644 "$TARGET/usr/share/applications/prusaslicer.desktop" 2>/dev/null || true

    # Best-effort icon: use one from the payload if present, else extract a
    # small icon from the AppImage (never required for installation to succeed).
    icon_src="$(find "$DATA_MNT/apps/prusaslicer" -maxdepth 2 -type f \( -iname '*.png' -o -iname '*.svg' \) 2>/dev/null | sort | head -n 1)"
    if [ -n "$icon_src" ]; then
        icon_ext="${icon_src##*.}"
        if [ "$icon_ext" = "svg" ]; then
            icon_dir="$TARGET/usr/share/icons/hicolor/scalable/apps"
            icon_dest="$icon_dir/prusaslicer.svg"
        else
            icon_dir="$TARGET/usr/share/icons/hicolor/128x128/apps"
            icon_dest="$icon_dir/prusaslicer.png"
        fi
        mkdir -p "$icon_dir" 2>/dev/null || true
        cp -f "$icon_src" "$icon_dest" >>"$LOG" 2>&1 || true
    else
        mkdir -p "$TARGET/tmp" 2>/dev/null || true
        icon_extract="$(mktemp -d "$TARGET/tmp/mint-prusaslicer-icon.XXXXXX" 2>/dev/null || true)"
        if [ -n "$icon_extract" ]; then
            if ( cd "$icon_extract" && timeout 60 "$appimg" --appimage-extract 'usr/share/icons/hicolor/*/apps/*rusa*.png' >/dev/null 2>&1 ); then
                icon_src="$(find "$icon_extract/squashfs-root" -type f -iname '*prusa*.png' 2>/dev/null | head -n 1)"
                if [ -n "$icon_src" ]; then
                    mkdir -p "$TARGET/usr/share/icons/hicolor/128x128/apps" 2>/dev/null || true
                    cp -f "$icon_src" "$TARGET/usr/share/icons/hicolor/128x128/apps/prusaslicer.png" >>"$LOG" 2>&1 || true
                fi
            fi
            rm -rf "$icon_extract" 2>/dev/null || true
        fi
    fi
    log "PrusaSlicer installed at /opt/prusaslicer with launcher and desktop entry"
    return 0
}

# ---------------------------------------------------------------------------
# Calibre offline tarball
# ---------------------------------------------------------------------------
install_calibre() {
    local archive ctmp post src bin

    archive="$(find "$DATA_MNT/apps/calibre" -maxdepth 2 -type f \( -name '*.txz' -o -name '*.tar.xz' -o -name '*.tar.gz' -o -name '*.tgz' -o -name '*.tar.bz2' -o -name '*.tar' \) 2>/dev/null | sort | head -n 1)"
    if [ -z "$archive" ]; then
        fail "Calibre tarball not found in MINT_DATA/apps/calibre"
        return 1
    fi
    log "Calibre archive: $archive"

    mkdir -p "$TARGET/tmp" 2>/dev/null || true
    ctmp="$(mktemp -d "$TARGET/tmp/mint-calibre.XXXXXX")" || { fail "mktemp failed"; return 1; }
    run_cmd tar -xf "$archive" -C "$ctmp" || { rm -rf "$ctmp"; fail "Could not extract Calibre tarball"; return 1; }

    # The official tarball has calibre_postinstall at the tree root but also
    # ships a nested bin/calibre_postinstall; pick the root-level file first so
    # the whole tree (not only bin/) is copied to /opt/calibre.
    post="$(find "$ctmp" -maxdepth 1 -type f -name 'calibre_postinstall' 2>/dev/null | head -n 1)"
    if [ -z "$post" ]; then
        post="$(find "$ctmp" -mindepth 2 -maxdepth 4 -type f -name 'calibre_postinstall' 2>/dev/null | sort | head -n 1)"
    fi
    if [ -z "$post" ]; then
        rm -rf "$ctmp"
        fail "calibre_postinstall not found in Calibre archive"
        return 1
    fi
    src="${post%/*}"
    # Walk up to the directory containing the calibre binary so src is the
    # full source tree root rather than a nested bin/ subdirectory.
    while [ "$src" != "$ctmp" ]; do
        if [ "${src##*/}" = "bin" ] || [ ! -e "$src/calibre" ]; then
            src="${src%/*}"
        else
            break
        fi
    done
    log "Calibre source tree: $src"

    mkdir -p "$TARGET/opt/calibre" || { rm -rf "$ctmp"; fail "Could not create /opt/calibre"; return 1; }
    run_cmd cp -a "$src/." "$TARGET/opt/calibre/" || { rm -rf "$ctmp"; fail "Could not copy Calibre to /opt/calibre"; return 1; }
    rm -rf "$ctmp" 2>/dev/null || true

    if [ ! -e "$TARGET/opt/calibre/calibre" ]; then
        fail "Calibre binary missing under /opt/calibre"
        return 1
    fi

    log "Running /opt/calibre/calibre_postinstall in chroot"
    run_cmd chroot "$TARGET" env HOME=/root DEBIAN_FRONTEND=noninteractive /opt/calibre/calibre_postinstall \
        || { fail "calibre_postinstall failed"; return 1; }

    for bin in calibre calibre-debug ebook-convert ebook-viewer ebook-edit calibredb calibre-server; do
        if [ -e "$TARGET/opt/calibre/$bin" ]; then
            ln -sfn "/opt/calibre/$bin" "$TARGET/usr/local/bin/$bin" || { fail "Could not link /usr/local/bin/$bin"; return 1; }
        fi
    done
    log "Calibre installed at /opt/calibre"
    return 0
}

# ---------------------------------------------------------------------------
# OpenRocket (official Linux installer payload unpacked at build time)
# ---------------------------------------------------------------------------
install_openrocket() {
    local archive icon_src

    archive="$(find "$DATA_MNT/apps/openrocket" -maxdepth 2 -type f \( -name '*.tar.gz' -o -name '*.tgz' \) 2>/dev/null | sort | head -n 1)"
    if [ -z "$archive" ]; then
        fail "OpenRocket tarball not found in MINT_DATA/apps/openrocket"
        return 1
    fi
    log "OpenRocket archive: $archive"

    mkdir -p "$TARGET/opt/openrocket" "$TARGET/usr/local/bin" \
        "$TARGET/usr/share/applications" "$TARGET/usr/share/icons/hicolor/256x256/apps" \
        || { fail "Could not create OpenRocket install directories"; return 1; }
    run_cmd tar -xzf "$archive" -C "$TARGET/opt/openrocket" \
        || { fail "Could not extract OpenRocket tarball"; return 1; }

    if [ ! -f "$TARGET/opt/openrocket/OpenRocket" ] \
        || [ ! -f "$TARGET/opt/openrocket/jre/bin/java" ] \
        || [ -z "$(find "$TARGET/opt/openrocket/jar" -maxdepth 1 -type f -name 'OpenRocket-*.jar' -print -quit 2>/dev/null)" ]; then
        fail "OpenRocket tarball is incomplete under /opt/openrocket"
        return 1
    fi
    chmod 0755 "$TARGET/opt/openrocket/OpenRocket" \
        || { fail "Could not chmod OpenRocket launcher"; return 1; }
    if ! run_cmd chown -R root:root "$TARGET/opt/openrocket"; then
        fail "Could not chown /opt/openrocket to root:root"
        return 1
    fi

    cat > "$TARGET/usr/local/bin/openrocket" <<'OPENROCKET_WRAPPER' || { fail "Could not write /usr/local/bin/openrocket wrapper"; return 1; }
#!/bin/sh
APP=/opt/openrocket/OpenRocket
if [ ! -x "$APP" ]; then
    echo "OpenRocket not found at $APP" >&2
    exit 1
fi
exec "$APP" "$@"
OPENROCKET_WRAPPER
    chmod 0755 "$TARGET/usr/local/bin/openrocket" || { fail "Could not chmod openrocket wrapper"; return 1; }
    chown root:root "$TARGET/usr/local/bin/openrocket" 2>/dev/null || true

    cat > "$TARGET/usr/share/applications/openrocket.desktop" <<'OPENROCKET_DESKTOP' || { fail "Could not write openrocket.desktop"; return 1; }
[Desktop Entry]
Version=1.0
Type=Application
Name=OpenRocket
GenericName=Model Rocket Simulator
Comment=Design and simulate model rockets
Exec=/usr/local/bin/openrocket %F
TryExec=/usr/local/bin/openrocket
Icon=openrocket
Terminal=false
Categories=Education;Science;Engineering;
MimeType=application/x-openrocket;
StartupNotify=true
OPENROCKET_DESKTOP
    chmod 0644 "$TARGET/usr/share/applications/openrocket.desktop" 2>/dev/null || true

    icon_src="$TARGET/opt/openrocket/.install4j/OpenRocket.png"
    if [ -f "$icon_src" ]; then
        cp -f "$icon_src" "$TARGET/usr/share/icons/hicolor/256x256/apps/openrocket.png" >>"$LOG" 2>&1 \
            || { fail "Could not install OpenRocket icon"; return 1; }
        chmod 0644 "$TARGET/usr/share/icons/hicolor/256x256/apps/openrocket.png" 2>/dev/null || true
    else
        log "WARNING: OpenRocket icon .install4j/OpenRocket.png missing from payload"
    fi

    if [ ! -x "$TARGET/usr/local/bin/openrocket" ] \
        || [ ! -x "$TARGET/opt/openrocket/OpenRocket" ] \
        || [ ! -x "$TARGET/opt/openrocket/jre/bin/java" ] \
        || [ ! -f "$TARGET/usr/share/applications/openrocket.desktop" ]; then
        fail "OpenRocket installation verification failed under /opt/openrocket"
        return 1
    fi
    log "OpenRocket installed at /opt/openrocket with launcher, bundled JRE and desktop entry"
    return 0
}

# ---------------------------------------------------------------------------
# Driver check helper + PPA configuration
# ---------------------------------------------------------------------------
install_driver_check() {
    local src="$SCRIPT_DIR/mint-driver-check.sh"
    if [ ! -f "$src" ]; then
        fail "mint-driver-check.sh not found next to provision.sh ($src)"
        return 1
    fi
    mkdir -p "$TARGET/usr/local/bin" || { fail "Could not create /usr/local/bin in target"; return 1; }
    run_cmd install -m 0755 "$src" "$TARGET/usr/local/bin/mint-driver-check.sh" || { fail "Could not install mint-driver-check.sh"; return 1; }
    log "Installed /usr/local/bin/mint-driver-check.sh"
    return 0
}

install_man_pages() {
    local src_dir="$SCRIPT_DIR/man"
    local page dir dest tmp src
    local pages=(mint-driver-check.1 mint-user-limit.1 mint-first-steps.1 mint-autoinstall.7 verdad.1 freecad.1 prusa-slicer.1 calibre.1 openrocket.1 comaps.1)

    if [ ! -d "$src_dir" ]; then
        log "WARNING: $src_dir not present in ISO; skipping helper man page installation"
        return 0
    fi
    mkdir -p "$TARGET/usr/share/man/man1" "$TARGET/usr/share/man/man7" \
        || { fail "Could not create target man page directories"; return 1; }
    for page in "${pages[@]}"; do
        src="$src_dir/$page"
        if [ ! -f "$src" ]; then
            fail "Helper man page missing from ISO: $src"
            return 1
        fi
        case "$page" in
            *.1) dir="$TARGET/usr/share/man/man1" ;;
            *.7) dir="$TARGET/usr/share/man/man7" ;;
            *) fail "Unsupported man page section for $page"; return 1 ;;
        esac
        dest="$dir/$page.gz"
        tmp="$dest.tmp.$$"
        if ! gzip -9nc "$src" > "$tmp"; then
            rm -f "$tmp"
            fail "Could not compress helper man page $page"
            return 1
        fi
        chmod 0644 "$tmp" || true
        chown root:root "$tmp" 2>/dev/null || true
        mv -f "$tmp" "$dest" || { rm -f "$tmp"; fail "Could not install helper man page $dest"; return 1; }
    done
    for page in "${pages[@]}"; do
        case "$page" in
            *.1) dest="$TARGET/usr/share/man/man1/$page.gz" ;;
            *.7) dest="$TARGET/usr/share/man/man7/$page.gz" ;;
        esac
        if [ ! -s "$dest" ] || ! gzip -t "$dest" 2>/dev/null; then
            fail "Helper man page verification failed: $dest"
            return 1
        fi
    done
    log "Installed target man pages under /usr/share/man (helpers and application launchers)"
    return 0
}

install_ppa_config() {
    local keydir="$TARGET/etc/apt/keyrings"
    local listdir="$TARGET/etc/apt/sources.list.d"

    mkdir -p "$keydir" "$listdir" || { fail "Could not create PPA keyring/list directories in target"; return 1; }

    if ! base64 -d > "$keydir/inkscape-dev-stable.gpg" <<'INKSCAPE_KEY_B64'
xsFNBGY0ViQBEACsQsdIRXzyEkk38x2oDt1yQ/Kt3dsiDKJFNLbs/xiDHrgIW6cU1wZB0pfb3lCy
G3/ZH5uvR0arCSHJvCvkdCFTqqkZndSA+/pXreCSLeP8CNawf/RM3cNbdJlE8jXzaX2qzSEC9FDN
qu4cQHIHR7xMAbSCPW8rxKvRCWmkZccfndDuQyN2vg3b2x9DWKS3DBRffivglF3yT49OuLemG5qJ
HujKOmNJZ32JoRniIivsuk1CCS1UNDK6xWkr13aNe056QhVAh2iPF6MRE85zail+mQxt4LAgl/aL
R0JSDSpWkbQH7kbu5cJVan8nYF9HelVJ3QuMwdz3VQn4YVO2Wc8s0YfnNdQttYaUx3lz35Fct6Ca
OqjPpgsZ4467lmB9ut74G+wDCQXmT232hsBkTz4D0DyVPB/ziBgGWUKti0AWNT/3kFww2VM/80XA
DaDz0Sc/Hzi/cr9ZrbW3drMwoVvKtfMtOT7FMbeuPRWZKYZnDbvNm62eToKVudE0ijfsksxbcHKm
GdvWntCxlinp0i39Jfz6y54pppjmbHRQgasmqm2EQLfARUNW/zB7gX80KTUCGjcLOTPajBIN5Zfj
VITetryAFjv7fnK0qpf2OpqwF832W4V/S3GZtErupPktYG77Z9jOUxcJeEGYjWbVlbit8mTKDRdQ
UXOeOO6TzB4RcwARAQABzSVMYXVuY2hwYWQgUFBBIGZvciBJbmtzY2FwZSBEZXZlbG9wZXJzwsGO
BBMBCgA4FiEEVr3/0vHJaz0VdeO4XJoLhs0vyzgFAmY0ViQCGwMFCwkIBwIGFQoJCAsCBBYCAwEC
HgECF4AACgkQXJoLhs0vyzh3RBAAo7Hee8i2I4n03/iq58lqml/OVJH9ZEleamk3e0wsiVS0QdT/
zB8/AMVDB1obazBfrHKJP9Ck+JKH0uxaGRxYBohTbO3Y3sBOqRHz5VLcFzuyk7AA53AZkNx8Zbv6
D0O4JTCPDJn9Gwbd/PpnvJm9Ri+zEiVPhXNuoSBryGM09un2Yvi0DA+ulouSKTy9dkbI1R7flPZ2
M/mKT8Lk0n1pJu5FvgPC4E6RPT0Njw9+k/iHtP76U4SqHJZZx2I/TGlXMD1memyTK4adWZeGLaAi
FadsoeJsDoDEMkHFxFkr9n0E4wJhRGgL0OxDWugJemkUvHbzXFNUaeX5Spw/aO7r1CtTh8lyqiom
4ebAkURjESRFOFzcsM7nyQnmt2OgQkEShSL3NrDMkj1+3+FgQtd8sbeVpmpGBq87J3iq0YMsUysW
q8DJSz4RnBTfeGlJWJkl3XxB9VbG3BqqbN9fRp+ccgZ51g5/DEA/q8jYS7Ur5bAlSoeA4M3SvKSl
QM8+aT35dteFzejvo1N+2n0E0KoymuRsDBdzby0zlJDKe244L5D6UPJo9YTmtE4kG/fGNZ5/JdRA
+pbe7f/z84HVcJ3ziGdF/Nio/D8kuFjZP2M/mxC7j+WnmKAruqmY+5vkAEqUPTobsloDjT3B+z0r
zWk8FG/G5KFccsBO2ekz6IVTXVA=
INKSCAPE_KEY_B64
    then
        fail "Could not write Inkscape PPA keyring"
        return 1
    fi
    chmod 0644 "$keydir/inkscape-dev-stable.gpg" 2>/dev/null || true

    if ! base64 -d > "$keydir/libreoffice-ppa.gpg" <<'LIBREOFFICE_KEY_B64'
xsFNBGYzoycBEADSZMNYbd84yYTk/RgnOeh8ytu1ZEtFd6QfBszEujJdd3wrDyE0TXXat6Sm67GJ
wAI7gU3u9qQLmHuceqQthfxkzCSEpaFmnT5Cv/W5WsKiQaHfqA85S+lD9NxFPNv6I+0RKMP0jIXv
AvypNW7e3Wv4B+WE6x/BdPeu5kDyVcjkx6ts1viUfnaTZAIoQMGUwRfIvBppmZ27wZhO+xQwZZjm
R3sCUEPZfeQBw3a4uo0eVw0Y3x2H4JXEAEYIZ4ia4Ircxtzoluw5wWnDthqtDyLITain1ECoGQw0
rZg5nAhNScVEWWNDXBwHy8sIm2577l8c1y5og6p5SBf7MwH79uP+rpTPOJ5KEu0tzSEC7lpEVQFo
bVWtmQpMT/9B4jn/XxIUz6H4+mFbZ4oN0WSTJDb96OUFLDKgsAeCr6uTX4k/oQNFR8A8RCSqH0i/
DdkVyBeXqGfZuyfw4hXyfQUZ507aMPJx0Ne5/RxEzJK/yBPpqXzQMMA7pSN+S5q4XNxZX6K+vHQ5
giHjtWo/KJI78V6htTQL1Gifjy7FiL70/laxR5QbUP0uW6AAJeHbdCijVkgk4BZFsgmhlGzvO09C
bkvdHjBVAgnriQWMznrtg+w4BoghmCrvVc54PGQjMAc7ihT2eI2iReKEffYTQgeq/J5gY+0idl3a
hKsdeMwGoo6/JQARAQABzSdMYXVuY2hwYWQgUFBBIGZvciBMaWJyZU9mZmljZSBQYWNrYWdpbmfC
wY4EEwEKADgWIQTN3kO6TePwnXznAWZzrukgrVX1oAUCZjOjJwIbAwULCQgHAgYVCgkICwIEFgID
AQIeAQIXgAAKCRBzrukgrVX1oBw5EADNb7rUC6Gg0evcnJxg9tO8B5+/eMnh5SY561IvVgeqONJI
9HXigIhizN825Vn70Rize8KRBd6WwmLr5W+ck9S59iF7n3lHIkAFk9OoJoCvXXxpJP0g2viItzBn
I9F7TjlPWJ1hNAMt8CUKoaKzKq+AyyVI9hij/sunzF4dnT+VfIv3dYdSlYXzaQiODrn+5cPCCky4
b1XrNYFwn4z8Au0Dq6kO1Oy4icAkvAEu8oGjmhqDf8FeQ1azi0XH8L20UuLL/iduopz0RF/QGiOr
qnNx65t6hkxJgWZzquX8zJke2Lnz41cXSFyi+hjyb3lBWApoq1yNMcz+kR1X49rSiRCj5IonvtSG
PNRs9z9T3+JiP8GB9Id6xUEzQnz4sCmbHkjifBT5ylbZKoXGVMOxnY+i4Ix2bMSqJsnQlELX2wBG
dy4gufMqEhTYlt3kzB/Gx8dbt+hA3raEJ7KoaGFXi+6UjAWcF8EfEtWEi9lsMw2dnwi+6m6IPODB
KA/6EXAl2U0ARUX4PJBvoubhAxLZJLI7uTJTgYBhY1BGaGZAOQLGrvu97priDwZKkQTL35Opn6nI
aoQ+OOOc1WeEKDuIRO4SVff5z/S+MP9Dlaa/kw44+A+s9ZkNZQ0EfScwNMzlgSrDJQOa4vHVs6cS
fQD2RF/PiILaQQJ5S3Z0EoPk2LsaPw==
LIBREOFFICE_KEY_B64
    then
        fail "Could not write LibreOffice PPA keyring"
        return 1
    fi
    chmod 0644 "$keydir/libreoffice-ppa.gpg" 2>/dev/null || true

    cat > "$listdir/inkscape-dev-stable.list" <<'INKSCAPE_LIST' || { fail "Could not write $listdir/inkscape-dev-stable.list"; return 1; }
# Inkscape stable PPA (kept configured for updates once the machine has network)
deb [signed-by=/etc/apt/keyrings/inkscape-dev-stable.gpg arch=amd64] https://ppa.launchpadcontent.net/inkscape.dev/stable/ubuntu noble main
INKSCAPE_LIST
    cat > "$listdir/libreoffice-ppa.list" <<'LIBREOFFICE_LIST' || { fail "Could not write $listdir/libreoffice-ppa.list"; return 1; }
# LibreOffice Fresh PPA (kept configured for updates once the machine has network)
deb [signed-by=/etc/apt/keyrings/libreoffice-ppa.gpg arch=amd64] https://ppa.launchpadcontent.net/libreoffice/ppa/ubuntu noble main
LIBREOFFICE_LIST
    chmod 0644 "$listdir/inkscape-dev-stable.list" "$listdir/libreoffice-ppa.list" 2>/dev/null || true

    [ -s "$keydir/inkscape-dev-stable.gpg" ] && [ -s "$keydir/libreoffice-ppa.gpg" ] || { fail "PPA keyring file is empty"; return 1; }
    log "Inkscape and LibreOffice PPA keyrings + sources installed in target"
    return 0
}

# ---------------------------------------------------------------------------
# Retained deployed artifact (/var/lib/edumintation)
# ---------------------------------------------------------------------------
retain_deployed_artifact() {
    local dest="$TARGET/var/lib/edumintation"
    local iso_dir="$DATA_MNT/ISO"
    local f base item sz bytes
    local -a iso_files=()
    local -a payload_items=(debs apps files shared extra-packages.txt base-updates.tsv)
    local iso_bytes=0 payload_bytes=0 free_bytes=0 required_bytes=0
    local dest_reclaim_bytes=0 effective_free_bytes=0
    local margin_bytes=536870912
    local dpkg_out=""
    local -a fp_paths=()

    if [ ! -d "$iso_dir" ]; then
        fail "MINT_DATA/ISO/ is missing: the stick was not built with write-usb.sh (spec D3 requires MINT_DATA/ISO/<name>.iso)"
        return 1
    fi
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        iso_files+=("$f")
    done < <(find "$iso_dir" -maxdepth 1 -type f -name '*.iso' 2>/dev/null | LC_ALL=C sort)
    if [ "${#iso_files[@]}" -eq 0 ]; then
        fail "No *.iso file found in $iso_dir: the stick was not built with write-usb.sh (spec D3)"
        return 1
    fi

    # Disk-space preflight: free bytes >= ISO + payload (excluding ISO) + 512 MiB.
    for f in "${iso_files[@]}"; do
        sz="$(stat -c '%s' "$f" 2>/dev/null || echo 0)"
        case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
        iso_bytes=$((iso_bytes + sz))
    done
    for item in "${payload_items[@]}"; do
        if [ -e "$DATA_MNT/$item" ]; then
            bytes="$(du -sb "$DATA_MNT/$item" 2>/dev/null | awk 'NR==1 {print $1}')"
            case "$bytes" in
                ''|*[!0-9]*)
                    fail "Could not determine size of $DATA_MNT/$item for retained artifact disk check"
                    return 1
                    ;;
            esac
            payload_bytes=$((payload_bytes + bytes))
        fi
    done
    free_bytes="$(df -PB1 "$TARGET" 2>/dev/null | awk 'NR==2 {print $4}')"
    case "$free_bytes" in
        ''|*[!0-9]*)
            fail "Could not determine free space on $TARGET filesystem for retained artifact"
            return 1
            ;;
    esac
    required_bytes=$((iso_bytes + payload_bytes + margin_bytes))
    # The previous retained copy is removed before the new copy is written, so
    # its allocated blocks count as reclaimable on a Retry.  Without this the
    # check demands space for a second full copy while the old one still
    # occupies the disk.
    if [ -d "$dest" ]; then
        dest_reclaim_bytes="$(du -sB1 -- "$dest" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
        case "$dest_reclaim_bytes" in ''|*[!0-9]*) dest_reclaim_bytes=0 ;; esac
    fi
    effective_free_bytes=$((free_bytes + dest_reclaim_bytes))
    if [ "$effective_free_bytes" -lt "$required_bytes" ]; then
        fail "Insufficient disk space on $TARGET for retained artifact: need ${required_bytes} bytes (ISO ${iso_bytes} + payload ${payload_bytes} + 512 MiB margin), only ${free_bytes} bytes free (${dest_reclaim_bytes} bytes reclaimable from existing $dest)"
        return 1
    fi
    log "Retained artifact disk check OK: need ${required_bytes} bytes, ${free_bytes} free on $TARGET ($dest_reclaim_bytes reclaimable from previous copy)"

    # Idempotent on provisioning retry: the retained copy is a root-owned cache.
    log "Retaining deployed artifact in $dest (rebuilding any previous copy)"
    rm -rf "$dest" || { fail "Could not remove previous retained artifact at $dest"; return 1; }
    mkdir -p "$dest/iso" "$dest/payload" "$dest/tools" || { fail "Could not create $dest directories"; return 1; }

    for f in "${iso_files[@]}"; do
        base="${f##*/}"
        run_cmd cp -a "$f" "$dest/iso/$base" || { fail "Could not copy ISO $f to $dest/iso/"; return 1; }
    done
    log "Copied installer ISO(s) to $dest/iso/: ${iso_files[*]}"

    for item in "${payload_items[@]}"; do
        if [ -e "$DATA_MNT/$item" ]; then
            run_cmd cp -a "$DATA_MNT/$item" "$dest/payload/" \
                || { fail "Could not copy payload item $item into $dest/payload/"; return 1; }
        else
            log "Payload item $item not present in $DATA_MNT; skipping"
        fi
    done
    if [ ! -f "$dest/payload/debs/Packages.gz" ]; then
        fail "Retained payload is missing debs/Packages.gz after copy"
        return 1
    fi

    if [ -d "$DATA_MNT/tools" ]; then
        run_cmd cp -a "$DATA_MNT/tools/." "$dest/tools/" \
            || { fail "Could not copy MINT_DATA/tools/ into $dest/tools/"; return 1; }
    else
        log "WARNING: MINT_DATA/tools/ not present; retained artifact has empty tools/"
    fi

    # Final installed package state of the target (status ii only), TSV.
    if ! dpkg_out="$(chroot "$TARGET" dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\t${Version}\n' 2>>"$LOG")"; then
        fail "Could not query target dpkg state for baseline-packages.tsv"
        return 1
    fi
    if [ -z "$dpkg_out" ]; then
        fail "dpkg-query returned no package state for baseline-packages.tsv"
        return 1
    fi
    {
        printf '# baseline-packages.tsv - installed package state of target after provisioning\n'
        printf '# source: chroot %s dpkg-query -W (status ii only); generated: %s\n' \
            "$TARGET" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf '%s\n' "$dpkg_out" | awk -F'\t' '$1 ~ /^ii/ { print $2 "\t" $3 }' | LC_ALL=C sort
    } > "$dest/baseline-packages.tsv" || { fail "Could not write $dest/baseline-packages.tsv"; return 1; }
    if ! grep -q '^[^#]' "$dest/baseline-packages.tsv"; then
        fail "baseline-packages.tsv contains no installed packages"
        return 1
    fi

    # Inventory of regular files under payload/ (relative paths, excluding itself).
    (
        cd "$dest/payload" || exit 1
        find . -type f ! -path './inventory.txt' -printf '%P\n' | LC_ALL=C sort
    ) > "$dest/payload/inventory.txt" || { fail "Could not write $dest/payload/inventory.txt"; return 1; }

    # Fingerprint of the retained golden artifact (paths relative to its root).
    fp_paths=()
    for f in "${iso_files[@]}"; do
        base="${f##*/}"
        fp_paths+=("iso/$base")
    done
    fp_paths+=(payload/debs/Packages.gz)
    if [ -f "$dest/payload/extra-packages.txt" ]; then
        fp_paths+=(payload/extra-packages.txt)
    fi
    if [ -f "$dest/payload/base-updates.tsv" ]; then
        fp_paths+=(payload/base-updates.tsv)
    fi
    fp_paths+=(payload/inventory.txt baseline-packages.tsv)
    (
        cd "$dest" || exit 1
        sha256sum "${fp_paths[@]}"
    ) > "$dest/fingerprint.sha256" || { fail "Could not write $dest/fingerprint.sha256"; return 1; }

    run_cmd chown -R root:root "$dest" || { fail "Could not chown $dest to root:root"; return 1; }
    run_cmd chmod -R go-rwx "$dest" || { fail "Could not restrict permissions on $dest"; return 1; }
    # FAT32 carries no POSIX execute bit; make the retained replicator scripts
    # runnable regardless of the mode copied from MINT_DATA/tools/.
    find "$dest/tools" -type f -name '*.sh' -exec chmod u+x {} + 2>/dev/null || true
    log "Retained deployed artifact ready at $dest (root:root, go-rwx, fingerprint.sha256 written)"
    return 0
}

# ---------------------------------------------------------------------------
# Main attempt / retry flow
# ---------------------------------------------------------------------------
attempt() {
    progress_phase "Preparing target"
    if ! mountpoint -q "$TARGET" 2>/dev/null; then
        fail "/target is not mounted"
        return 1
    fi

    ensure_target_binds || return 1
    mount_mint_data || return 1

    if ! TARGET_USER="$(find_target_user)"; then
        fail "Could not determine target admin user: no normal login (uid >= 1000) account inferable from $TARGET/etc/passwd and debconf passwd/username unavailable"
        return 1
    fi
    log "Target user: $TARGET_USER"
    resolve_target_user_ids || return 1
    if [ ! -d "$TARGET/home/$TARGET_USER" ]; then
        mkdir -p "$TARGET/home/$TARGET_USER" || { fail "Could not create /home/$TARGET_USER"; return 1; }
        chown "$TARGET_UID:$TARGET_GID" "$TARGET/home/$TARGET_USER" >>"$LOG" 2>&1 || true
    fi

    copy_user_files || return 1

    read_second_user || return 1
    create_restricted_user || return 1

    # Harden the admin home after user files are copied/chowned.
    chown "$TARGET_UID:$TARGET_GID" "$TARGET/home/$TARGET_USER" >>"$LOG" 2>&1 || { fail "Could not chown /home/$TARGET_USER to $TARGET_UID:$TARGET_GID"; return 1; }
    chmod 0700 "$TARGET/home/$TARGET_USER" || { fail "Could not chmod 0700 /home/$TARGET_USER"; return 1; }
    log "Admin home /home/$TARGET_USER set to mode 0700"

    progress_phase "Setting up shared folder"
    setup_shared_dir || return 1

    progress_phase "Installing packages"
    apt_local_stage || return 1
    configure_timidity_soundfont || return 1
    enable_dictd_service || return 1
    configure_recoll_defaults || return 1
    enable_timekpr_service || return 1

    progress_phase "Installing applications"
    install_verdad || return 1
    install_freecad || return 1
    install_prusaslicer || return 1
    install_calibre || return 1
    install_openrocket || return 1
    install_comaps || return 1
    install_driver_check || return 1
    install_man_pages || return 1
    install_ppa_config || return 1

    # Retain the deployed artifact on the target disk once packages (including
    # base-updates.tsv) are final and shared setup has completed. Runs before
    # quota sizing so the restricted-learner free-space calculation accounts
    # for the ~4.8 GB retained copy.
    progress_phase "Retaining deployment"
    retain_deployed_artifact || return 1

    # Quota is sized from free space, so it must run AFTER the app payloads are
    # installed (they consume space under /opt); otherwise the restricted
    # user's limit can over-commit the filesystem.
    progress_phase "Configuring storage quota"
    setup_user_quota || return 1
    install_user_limit_tool || return 1
    hide_launchers || return 1

    progress_phase "Creating first-boot files"
    install_first_boot_guides || return 1

    progress_phase "Verifying setup"
    verify_restricted_setup || return 1
    write_setup_report || return 1
    verify_setup_report || return 1

    # Refresh desktop/icon caches if the helpers exist (best effort).
    chroot "$TARGET" update-desktop-database -q /usr/share/applications >>"$LOG" 2>&1 || true
    chroot "$TARGET" gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >>"$LOG" 2>&1 || true

    return 0
}

disable_ubiquity_reboot() {
    # Safety net: never let Ubiquity auto-reboot into the installer.
    printf 'ubiquity ubiquity/reboot boolean false\n' | debconf-set-selections >/dev/null 2>&1 || true
    printf 'SET ubiquity/reboot false\n' | debconf-communicate ubiquity >/dev/null 2>&1 || true
}

failure_guidance() {
    local reason="$1"
    case "$reason" in
        *Packages.gz*|*"no debs"*|*"local APT"*|*apt-get\ install\ failed*|*apt-get\ update\ failed*|*"is not installed after apt-get"*|*base-updates.tsv*|*"Offline apt-get"*)
            printf '%s' "The offline package repository on the USB stick (MINT_DATA/debs) is missing, incomplete, or could not be installed. Keep the stick inserted and Retry; if it still fails, check the payload or rebuild the stick."
            ;;
        *MINT_DATA*not\ found*|*MINT_DATA*partition*|*MINT_DATA*missing*|*MINT_DATA*ISO*|*MINT_DATA*/debs*|*"Could not mount"*|*"Could not create MINT_DATA"*)
            printf '%s' "The install USB stick (MINT_DATA partition) could not be read. Make sure the stick is firmly inserted in the same port, then Retry. If it still fails, Stop and inspect the stick."
            ;;
        *AppImage*not\ found*|*Calibre*tarball*|*OpenRocket*tarball*|*not\ found\ in\ MINT_DATA/apps*|*Calibre*postinstall*)
            printf '%s' "A required application payload is missing or broken on the USB stick (MINT_DATA/apps). Check that apps/verdad, apps/freecad, apps/prusaslicer, apps/calibre and apps/openrocket are present, or rebuild the payload."
            ;;
        *quota*|*setquota*|*quotacheck*|*quotaon*|*repquota*|*usrquota*)
            printf '%s' "Setting up the restricted learner's storage quota failed. Check that the target disk has free space and supports ext4 quotas. Open a console with Ctrl+Alt+F2 for details, then Retry."
            ;;
        *retained*|*"disk space"*|*baseline-packages*|*fingerprint*|*inventory.txt*|*ISO*)
            printf '%s' "Saving the deployment copy for cloning failed (about 5 GB is needed at /var/lib/edumintation). Check free space on the target disk or Stop and inspect the log."
            ;;
        *timekpr*|*dictd*|*systemctl*|*service*)
            printf '%s' "A required system service (Timekpr-nExT, dictd or restricted-learner setup) could not be enabled or verified. Inspect the log; the installed system may be incomplete."
            ;;
        *"Restricted learner"*|*"restricted learner"*|*"target user"*|*/srv/shared*|*"admin home"*|*0700*)
            printf '%s' "Verification of the two accounts, the shared folder or permissions failed. The target disk may be incomplete; inspect the log before using it."
            ;;
        *)
            printf '%s' "Unexpected provisioning error. Try Retry; if it keeps failing, choose Show log or Stop and inspect the log on a console (Ctrl+Alt+F2)."
            ;;
    esac
}

show_failure_loop() {
    local reason="$1" guidance="" escaped="" escaped_guidance=""
    local rc=0 action="" action_trim="" attempt=0 tailfile="" wtxt="" ans=""

    reason="$(printf '%s' "$reason" | tr '\n' ' ')"
    guidance="$(failure_guidance "$reason")"
    escaped="$(escape_pango "$reason")"
    escaped_guidance="$(escape_pango "$guidance")"

    # Safety net: prevent an automatic reboot on every failure/stop path.
    disable_ubiquity_reboot

    if command -v zenity >/dev/null 2>&1 && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
        while :; do
            action="$(zenity --list --radiolist --title "Provisioning Failed" --width 780 --height 440 \
                --ok-label "Continue" --cancel-label "Stop" \
                --text "<b>Offline provisioning could not finish.</b>\n\n<b>Problem:</b> $escaped\n\n<b>What to try:</b> $escaped_guidance\n\nChoose an action, then click Continue.\nLog: <tt>$(escape_pango "$LOG")</tt>" \
                --column "Choose" --column "Action" --column "What happens" --print-column=2 \
                TRUE "Retry" "Try provisioning again against /target" \
                FALSE "Show log" "View the last 60 lines of the provisioning log" \
                FALSE "Stop" "Stop here and stay in the live session (no reboot)")"
            rc=$?
            if [ "$rc" -eq 1 ]; then
                # Closing the dialog stops safely without rebooting.
                log "Operator closed the failure dialog; staying in live session (no reboot)"
                return 1
            fi
            if [ "$rc" -ne 0 ]; then
                attempt=$((attempt + 1))
                log "ERROR: zenity failure dialog failed (rc=$rc, attempt $attempt)"
                if [ "$attempt" -ge 2 ]; then
                    break
                fi
                continue
            fi
            attempt=0
            action_trim="$(trim "$action")"
            case "$action_trim" in
                Retry)
                    log "Operator chose Retry from failure dialog"
                    return 0
                    ;;
                "Show log")
                    tailfile="$(mktemp /tmp/mint-log-tail.XXXXXX 2>/dev/null || true)"
                    if [ -n "$tailfile" ]; then
                        tail -n 60 "$LOG" > "$tailfile" 2>/dev/null || printf 'Could not read %s\n' "$LOG" > "$tailfile"
                        chmod 0600 "$tailfile" 2>/dev/null || true
                        zenity --text-info --title "Provisioning Log (last 60 lines)" --width 920 --height 580 \
                            --filename="$tailfile" --ok-label "Back" >/dev/null 2>&1
                        rc=$?
                        if [ "$rc" -gt 1 ]; then
                            log "ERROR: zenity log viewer failed (rc=$rc)"
                        fi
                        rm -f "$tailfile" 2>/dev/null || true
                    else
                        log "WARNING: could not create temporary file for log viewer"
                    fi
                    ;;
                Stop|"")
                    log "Operator chose Stop; staying in live session (no reboot)"
                    return 1
                    ;;
                *)
                    log "Unexpected failure dialog action: '$action_trim'"
                    ;;
            esac
        done
        log "Falling back to whiptail/console failure prompt"
    fi

    if command -v whiptail >/dev/null 2>&1 && [ -t 0 ] && [ -t 1 ]; then
        while :; do
            wtxt="$(printf 'Offline provisioning failed.\n\nProblem: %s\n\nWhat to try: %s\n\nLog: %s' "$reason" "$guidance" "$LOG")"
            action="$(whiptail --title "Provisioning Failed" --menu "$wtxt" 24 78 3 \
                "Retry" "Try provisioning again" \
                "Show log" "View the last 60 lines of the log" \
                "Stop" "Stay live (no reboot)" \
                3>&1 1>&2 2>&3)" || {
                    log "Operator closed whiptail failure menu; staying live (no reboot)"
                    return 1
                }
            case "$action" in
                Retry)
                    log "Operator chose Retry (whiptail)"
                    return 0
                    ;;
                "Show log")
                    printf '\n--- Last 60 lines of %s ---\n' "$LOG" >&2
                    tail -n 60 "$LOG" 2>/dev/null >&2 || printf 'Could not read %s\n' "$LOG" >&2
                    printf '%s\n' "--- End of log ---" >&2
                    ;;
                *)
                    log "Operator chose Stop (whiptail); staying live (no reboot)"
                    return 1
                    ;;
            esac
        done
    fi

    if [ -t 0 ] && [ -t 1 ]; then
        while :; do
            {
                printf '\nProvisioning failed.\nProblem: %s\nWhat to try: %s\nLog: %s\n' "$reason" "$guidance" "$LOG"
                printf 'Choose [r]etry, [s]how log, or [q]uit/stay live: '
            } >&2
            if ! IFS= read -r ans; then
                log "No console input available; staying live (no reboot)"
                return 1
            fi
            case "$ans" in
                r|R|retry|Retry)
                    log "Operator chose Retry (console)"
                    return 0
                    ;;
                s|S|show|log)
                    printf '\n--- Last 60 lines of %s ---\n' "$LOG" >&2
                    tail -n 60 "$LOG" 2>/dev/null >&2 || printf 'Could not read %s\n' "$LOG" >&2
                    ;;
                *)
                    log "Operator chose Stop (console); staying live (no reboot)"
                    return 1
                    ;;
            esac
        done
    fi

    log "No interactive UI available for failure prompt; stopping without reboot. Error: $reason"
    log "Guidance: $guidance"
    return 1
}

show_success_and_reboot() {
    local msg="" warn_summary="" rc=0 attempt=0 wtxt="" ans=""
    warn_summary="$(grep -F 'WARNING:' "$LOG" 2>/dev/null | sed 's/^.*\[provision\] //' | awk '!seen[$0]++' | head -n 8 || true)"
    msg="<big><b>Setup complete</b></big>\n\n<b>Remove the USB stick, then reboot.</b>\n\nClicking Reboot now reboots this machine. Clicking Stay live leaves it running without rebooting.\n\nSetup report: /home/$(escape_pango "$TARGET_USER")/edumintation-setup-report.txt\nProvisioning log: /var/log/mint-autoinstall.log"
    if [ -n "$warn_summary" ]; then
        msg="${msg}\n\n<b>Warnings during provisioning:</b>\n$(escape_pango "$warn_summary")"
    else
        msg="${msg}\n\nNo warnings during provisioning."
    fi

    disable_ubiquity_reboot

    if command -v zenity >/dev/null 2>&1 && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
        while :; do
            zenity --question --title "Setup Complete - Remove USB Stick" --width 700 --default-cancel \
                --ok-label "Reboot now" --cancel-label "Stay live" --text "$msg"
            rc=$?
            if [ "$rc" -eq 0 ]; then
                log "Operator confirmed reboot at completion dialog; rebooting explicitly"
                sync
                if command -v reboot >/dev/null 2>&1; then
                    reboot
                else
                    systemctl reboot
                fi
                log "ERROR: explicit reboot command returned; staying live"
                return 0
            fi
            if [ "$rc" -eq 1 ]; then
                log "Operator chose Stay live at completion dialog; not rebooting"
                return 0
            fi
            attempt=$((attempt + 1))
            log "ERROR: zenity completion dialog failed (rc=$rc, attempt $attempt)"
            if [ "$attempt" -ge 3 ]; then
                break
            fi
        done
    fi

    if command -v whiptail >/dev/null 2>&1 && [ -t 0 ] && [ -t 1 ]; then
        wtxt="$(printf 'Setup complete.\n\nRemove the USB stick, then reboot now.\n(Choose Stay live to keep running without rebooting.)\n\nReport: /home/%s/edumintation-setup-report.txt' "$TARGET_USER")"
        if whiptail --title "Setup Complete - Remove USB Stick" --yesno "$wtxt" 18 78 --yes-button "Reboot now" --no-button "Stay live"; then
            log "Operator confirmed reboot (whiptail); rebooting explicitly"
            sync
            if command -v reboot >/dev/null 2>&1; then
                reboot
            else
                systemctl reboot
            fi
            log "ERROR: explicit reboot command returned; staying live"
        else
            log "Operator chose Stay live (whiptail); not rebooting"
        fi
        return 0
    fi

    if [ -t 0 ] && [ -t 1 ]; then
        printf 'Setup complete. Remove the USB stick, then press Enter to reboot (Ctrl+C to stay live): ' >&2
        if IFS= read -r ans; then
            log "Operator confirmed reboot (console); rebooting explicitly"
            sync
            if command -v reboot >/dev/null 2>&1; then
                reboot
            else
                systemctl reboot
            fi
            log "ERROR: explicit reboot command returned; staying live"
        else
            log "Operator did not confirm console reboot; staying live"
        fi
        return 0
    fi

    log "WARNING: no usable completion dialog; not rebooting automatically. Remove the USB stick and reboot the machine manually."
    log "Setup report: /home/$TARGET_USER/edumintation-setup-report.txt"
    return 0
}

main() {
    PROVISIONING_MAIN_ACTIVE=1
    init_log
    disable_ubiquity_reboot
    log "=== Mint auto-install provisioning started (log: $LOG) ==="
    progress_init

    while :; do
        FAIL_REASON=""
        OUTCOME_UI_REACHED=0
        EARLY_ERR_CONTEXT=""
        if attempt; then
            OUTCOME_UI_REACHED=1
            log "=== Provisioning succeeded ==="
            cleanup_env
            # Delete the restricted-learner credentials only after a successful
            # provision; they are kept across failures/operator stop for Retry.
            rm -f "$SECOND_USER_FILE" 2>/dev/null || true
            show_success_and_reboot
            return 0
        fi
        [ -n "$FAIL_REASON" ] || FAIL_REASON="Unknown error during provisioning"
        OUTCOME_UI_REACHED=1
        log "Provisioning attempt failed: $FAIL_REASON"
        cleanup_env
        if ! show_failure_loop "$FAIL_REASON"; then
            log "Operator chose to stop provisioning; exiting without reboot"
            return 1
        fi
        # Operator chose Retry; loop and try again (idempotent against /target).
        log "Operator chose Retry; restarting provisioning"
        init_log
        progress_init
    done
}

# Show a visible error when provisioning exits before reaching its normal
# success/failure UI (Ubiquity ignores success_command's exit status).
show_early_failure_notice() {
    local rc="${1:-1}" detail="${2:-}" msg="" escaped=""

    if [ "${EARLY_ERROR_NOTICE_SHOWN:-0}" = "1" ]; then
        return 0
    fi
    EARLY_ERROR_NOTICE_SHOWN=1
    detail="${detail:-unexpected exit before provisioning finished (rc=$rc)}"
    msg="Offline provisioning stopped unexpectedly before its success/failure screen."
    msg="${msg}"$'\n\n'"${detail}"
    if [ -n "${EARLY_ERR_CONTEXT:-}" ]; then
        msg="${msg}"$'\n\n'"Last error: ${EARLY_ERR_CONTEXT}"
    fi
    msg="${msg}"$'\n\n'"Log: ${LOG}"
    log "EARLY FAILURE NOTICE: $detail (rc=$rc)${EARLY_ERR_CONTEXT:+; $EARLY_ERR_CONTEXT}"
    disable_ubiquity_reboot 2>/dev/null || true

    if command -v zenity >/dev/null 2>&1 && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
        escaped="$(escape_pango "$msg")"
        timeout 60 zenity --error --title "Provisioning Failed" --width 660 \
            --text "$escaped" </dev/null >>"$LOG" 2>&1 || true
    elif command -v whiptail >/dev/null 2>&1 && [ -t 0 ] && [ -t 1 ]; then
        timeout 60 whiptail --title "Provisioning Failed" --msgbox "$msg" 20 78 || true
    elif [ -t 2 ]; then
        printf '\nProvisioning failed unexpectedly: %s\nLog: %s\n' "$detail" "$LOG" >&2
    fi
    return 0
}

cleanup_and_exit() {
    local rc="${1:-1}" reason="${2:-}"
    # Clear handlers first so repeated exit/signal delivery cannot recurse.
    trap - EXIT INT TERM
    cleanup_env 2>/dev/null || true
    restore_network_sources 2>/dev/null || true
    if [ "${PROVISIONING_MAIN_ACTIVE:-0}" = "1" ] && [ "${OUTCOME_UI_REACHED:-0}" != "1" ]; then
        show_early_failure_notice "$rc" "$reason" 2>/dev/null || true
    fi
    exit "$rc"
}

early_err_trap() {
    local rc="${1:-$?}"
    if [ "${OUTCOME_UI_REACHED:-0}" != "1" ] && [ -z "${EARLY_ERR_CONTEXT:-}" ]; then
        EARLY_ERR_CONTEXT="unhandled command failed (rc=$rc)"
    fi
    return 0
}

on_exit_trap() {
    local rc=$?
    cleanup_and_exit "$rc" "${FAIL_REASON:-provisioning exited unexpectedly (rc=$rc)}"
}
on_int_trap() { cleanup_and_exit 130 "provisioning interrupted by SIGINT"; }
on_term_trap() { cleanup_and_exit 143 "provisioning interrupted by SIGTERM"; }

# Restore network APT sources and clean mounts/binds on every exit, including
# INT/TERM and unexpected early exits. cleanup_and_exit preserves the original
# exit status and only shows the early error dialog when the normal failure UI
# was never reached (avoiding duplicate dialogs on handled failures/stops).
trap 'early_err_trap "$?"' ERR
trap 'on_exit_trap' EXIT
trap 'on_int_trap' INT
trap 'on_term_trap' TERM

main "$@"
