#!/bin/bash
#
# Linux Mint 22.3 unattended installer - offline post-install provisioning
#
# Invoked by Ubiquity as ubiquity/success_command from /cdrom/preseed/mint.seed
# after the OS has been copied to /target.  Runs in the live environment as root
# and works entirely offline from the FAT32 MINT_DATA partition:
#   debs/ (local APT repo), extra-packages.txt (drop-in .debs),
#   apps/verdad, apps/freecad, apps/prusaslicer, apps/calibre, apps/comaps,
#   files/, shared/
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
    goldendict-ng
    goldendict-wordnet
    wordnet
    gimp
    network-manager-openvpn
    network-manager-openvpn-gnome
    recoll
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
RESTRICTED_USER=""
RESTRICTED_UID=""
RESTRICTED_GID=""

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
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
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

find_target_user() {
    local u="" reply
    if [ -r "$TARGET/etc/passwd" ]; then
        u="$(awk -F: '$3 == 1000 { print $1; exit }' "$TARGET/etc/passwd" 2>/dev/null || true)"
    fi
    if [ -z "$u" ] && command -v debconf-communicate >/dev/null 2>&1; then
        reply="$(printf 'GET passwd/username\n' | debconf-communicate ubiquity 2>/dev/null || true)"
        case "$reply" in
            0\ *) u="${reply#0 }" ;;
        esac
    fi
    [ -n "$u" ] || return 1
    printf '%s\n' "$u"
}

copy_user_files() {
    local home="$TARGET/home/$TARGET_USER"
    mkdir -p "$home" || { fail "Could not create admin home directory $home"; return 1; }
    if [ -d "$DATA_MNT/files" ]; then
        log "Copying $DATA_MNT/files/ into /home/$TARGET_USER"
        run_cmd cp -a "$DATA_MNT/files/." "$home/" || { fail "Failed to copy files/ into /home/$TARGET_USER"; return 1; }
        # FAT32 has no meaningful permission bits (cp -a leaves every file
        # executable); normalize the copied tree. Only scripts and desktop
        # entries stay executable.
        run_cmd find "$home" -type d -exec chmod 0755 {} + \
            || { fail "Failed to normalize directory permissions in /home/$TARGET_USER"; return 1; }
        run_cmd find "$home" -type f -exec chmod 0644 {} + \
            || { fail "Failed to normalize file permissions in /home/$TARGET_USER"; return 1; }
        run_cmd find "$home" -type f \( -name '*.sh' -o -name '*.py' -o -name '*.desktop' \) -exec chmod 0755 {} + \
            || { fail "Failed to set executable bits in /home/$TARGET_USER"; return 1; }
        run_cmd chown -R 1000:1000 "$home" || { fail "Failed to chown /home/$TARGET_USER to 1000:1000"; return 1; }
        if [ -d "$home/.sword" ]; then
            log "Verdad SWORD user data present at /home/$TARGET_USER/.sword"
        else
            log "WARNING: files/.sword not present on MINT_DATA; new user has no SWORD data yet"
        fi
    else
        log "WARNING: MINT_DATA/files/ not present; skipping user file copy"
        chown 1000:1000 "$home" >>"$LOG" 2>&1 || true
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
        while IFS= read -r extra_pkg; do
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
    run_cmd chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
        apt-get -y --no-install-recommends \
            -o Dpkg::Options::=--force-confdef \
            -o Dpkg::Options::=--force-confold \
            -o Acquire::Retries=0 \
            install "${install_pkgs[@]}" \
        || { fail "Offline apt-get install failed for: ${install_pkgs[*]}"; return 1; }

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
        if [ "$existing_uid" -le 1000 ]; then
            fail "Refusing restricted learner username '$line1': existing account has reserved uid $existing_uid (must be > 1000)"
            return 1
        fi
        if [ "$marker_user" != "$line1" ]; then
            fail "Refusing restricted learner username '$line1': account already exists but was not created by this installer (marker /etc/mint-restricted-user missing or does not match)"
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
        if [ "$existing_uid" -le 1000 ]; then
            fail "Refusing to modify existing account '$RESTRICTED_USER' with reserved uid $existing_uid (must be > 1000)"
            return 1
        fi
        if [ "$marker_user" != "$RESTRICTED_USER" ]; then
            fail "Account '$RESTRICTED_USER' already exists but was not created by this installer (marker $marker missing or does not match)"
            return 1
        fi
        log "Restricted learner $RESTRICTED_USER already exists; re-applying groups and credentials (idempotent retry)"
        # Replace supplementary groups exactly (no -a) so forbidden groups
        # cannot linger from a previous/foreign account configuration.
        run_cmd chroot "$TARGET" usermod -g users -G "$ALLOWED_RESTRICTED_GROUPS" "$RESTRICTED_USER" \
            || { fail "Could not update groups for existing restricted learner $RESTRICTED_USER"; return 1; }
    else
        run_cmd chroot "$TARGET" useradd -m -s /bin/bash -g users -G "$ALLOWED_RESTRICTED_GROUPS" "$RESTRICTED_USER" \
            || { fail "Could not create restricted learner $RESTRICTED_USER"; return 1; }
        printf '%s\n' "$RESTRICTED_USER" > "$marker" \
            || { fail "Could not write restricted-learner marker $marker"; return 1; }
        chmod 0644 "$marker" 2>/dev/null || true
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
    if [ "$RESTRICTED_USER" = "root" ] || [ "$uid" = "0" ] || [ "$uid" -le 1000 ]; then
        fail "Restricted learner '$RESTRICTED_USER' must not be uid <= 1000 or root (got uid $uid)"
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

    run_cmd chown -R "1000:$shared_gid" "$srv" || { fail "Could not chown /srv/shared to 1000:shared"; return 1; }
    find "$srv" -type d -exec chmod 2750 {} + || { fail "Could not chmod directories in /srv/shared"; return 1; }
    chmod 2750 "$srv" || { fail "Could not set setgid mode 2750 on /srv/shared"; return 1; }
    find "$srv" -type f -exec chmod 0640 {} + || { fail "Could not chmod files in /srv/shared"; return 1; }
    # Re-apply executable bit for likely executable scripts/desktop files (FAT32
    # source modes are not meaningful, so decide by suffix).
    find "$srv" -type f \( -name '*.sh' -o -name '*.py' -o -name '*.desktop' \) -exec chmod 0750 {} + \
        || { fail "Could not set executable bits in /srv/shared"; return 1; }

    ln -sfn /srv/shared "$home_admin/Shared" || { fail "Could not create admin Shared symlink"; return 1; }
    run_cmd chown -h 1000:1000 "$home_admin/Shared" || true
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

    if [ "$(stat -c '%u:%g %a' "$srv" 2>/dev/null)" != "1000:$shared_gid 2750" ]; then
        fail "/srv/shared ownership/mode is not 1000:shared 2750 (got: $(stat -c '%u:%g %a' "$srv" 2>/dev/null))"
        return 1
    fi
    log "Shared folder ready: /srv/shared (1000:shared 2750), Shared symlinks in both homes, Nemo bookmark for $RESTRICTED_USER"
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

    run_cmd chroot "$TARGET" quotacheck -cumf / || { fail "quotacheck -cumf / failed in target"; return 1; }
    run_cmd chroot "$TARGET" quotaon -u / || { fail "quotaon -u / failed in target"; return 1; }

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

    hard="$(chroot "$TARGET" repquota -u / 2>>"$LOG" | awk -v u="$RESTRICTED_USER" '$1==u {print $5; exit}' || true)"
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

if [ "$MODE" = "usage" ]; then
    USED_KB="$(quota --show-mntpoint -u "$USER_NAME" 2>/dev/null | awk '$1=="/" {print $2; exit}')"
    if [ -z "$USED_KB" ] && command -v repquota >/dev/null 2>&1; then
        USED_KB="$(repquota -u / 2>/dev/null | awk -v u="$USER_NAME" '$1==u {print $3; exit}')"
    fi
    case "${USED_KB:-}" in
        ''|*[!0-9]*)
            echo "mint-user-limit-apply: could not read quota usage for '$USER_NAME'" >&2
            exit 1
            ;;
    esac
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

TOTAL_KB="$(df -Pk / | awk 'NR==2 {print $2}')"
case "${TOTAL_KB:-}" in
    ''|*[!0-9]*)
        echo "mint-user-limit-apply: could not determine filesystem capacity on /" >&2
        exit 1
        ;;
esac
if [ "$TOTAL_KB" -le "$RESERVED_FOR_ADMIN_KB" ]; then
    echo "mint-user-limit-apply: filesystem on / is too small to reserve 1 GiB for admin" >&2
    exit 1
fi
MAX_KB=$((TOTAL_KB - RESERVED_FOR_ADMIN_KB))
CUR_GB_NUM=""
case "${CUR_GB:-}" in
    ''|*[!0-9]*) ;;
    *)
        if [ "${#CUR_GB}" -le 9 ]; then
            CUR_GB_NUM=$((10#$CUR_GB))
        fi
        ;;
esac
KB_LIMIT=$((NEW_GB * 1048576))
if [ "$KB_LIMIT" -gt "$MAX_KB" ] && [ "$NEW_GB" -ne "${CUR_GB_NUM:-0}" ]; then
    MAX_GB=$((MAX_KB / 1048576))
    echo "mint-user-limit-apply: limit ${NEW_GB} GB exceeds filesystem capacity on / (${MAX_GB} GB max after 1 GiB admin reserve)" >&2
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
if command -v quota >/dev/null 2>&1; then
    USED_KB="$(quota --show-mntpoint -u "$USER_NAME" 2>/dev/null | awk '$1=="/" {print $2; exit}')"
fi
if [ -z "$USED_KB" ] && [ "$(id -u)" -eq 0 ] && command -v repquota >/dev/null 2>&1; then
    USED_KB="$(repquota -u / 2>/dev/null | awk -v u="$USER_NAME" '$1==u {print $3; exit}')"
fi
case "${USED_KB:-}" in ''|*[!0-9]*) USED_KB="" ;; esac

if [ -n "$USED_KB" ]; then
    USED_HUMAN="$((USED_KB / 1024)) MB"
    if [ "$USED_KB" -ge 1048576 ]; then
        USED_HUMAN="$(awk -v kb="$USED_KB" 'BEGIN { printf "%.2f GB", kb / 1048576 }')"
    fi
    USED_LINE="Current usage for $USER_NAME: $USED_HUMAN ($USED_KB KB)"
else
    USED_LINE="Current usage for $USER_NAME: unknown (requires root quota query)"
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
        if grep -qiE '(^|[^a-z])(su|superuser|admin)([^a-z]|$)' "$tf" 2>/dev/null; then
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
    if [ "$uid" = "1000" ] || [ "$uid" = "0" ]; then
        fail "Restricted learner $RESTRICTED_USER has forbidden uid $uid"
        return 1
    fi
    log "PASS: restricted learner $RESTRICTED_USER exists with uid $uid (not 1000/root)"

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

    hard="$(chroot "$TARGET" repquota -u / 2>>"$LOG" | awk -v u="$RESTRICTED_USER" '$1==u {print $5; exit}' || true)"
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
# CoMaps (prebuilt payload, optional)
# ---------------------------------------------------------------------------
install_comaps() {
    local src="$DATA_MNT/apps/comaps"
    local mapdir="" f dest_dir icon_src="" icon_ext="" icon_dir="" icon_dest=""

    if [ ! -f "$src/CoMaps" ]; then
        log "WARNING: CoMaps payload not present; skipping CoMaps install"
        return 0
    fi
    log "Installing CoMaps from $src"

    mkdir -p "$TARGET/opt/comaps" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" \
        || { fail "Could not create CoMaps install directories"; return 1; }
    run_cmd cp -a "$src/." "$TARGET/opt/comaps/" || { fail "Could not copy CoMaps payload to /opt/comaps"; return 1; }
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

    mapdir="$src/maps"
    if [ ! -d "$mapdir" ]; then
        mapdir="$(find "$src" -maxdepth 4 -type f -name '*.mwm' 2>/dev/null | sort | head -n 1)"
        [ -n "$mapdir" ] && mapdir="${mapdir%/*}"
    fi
    if [ -z "$mapdir" ] || [ ! -d "$mapdir" ]; then
        log "WARNING: no CoMaps maps directory found in payload; skipping map preload"
    else
        log "Preloading CoMaps maps from $mapdir"
        dest_dir="$TARGET/home/$TARGET_USER/.local/share/CoMaps"
        install -d -o 1000 -g 1000 -m 0755 \
            "$TARGET/home/$TARGET_USER/.local" "$TARGET/home/$TARGET_USER/.local/share" "$dest_dir" \
            || { fail "Could not create $dest_dir"; return 1; }
        local had_nullglob=0
        shopt -q nullglob && had_nullglob=1
        shopt -s nullglob
        for f in "$mapdir"/*.mwm; do
            cp -f "$f" "$dest_dir/" >>"$LOG" 2>&1 || {
                [ "$had_nullglob" -eq 1 ] || shopt -u nullglob
                fail "Could not copy map $f to admin CoMaps dir"
                return 1
            }
        done
        if [ -n "${RESTRICTED_USER:-}" ] && [ -n "${RESTRICTED_UID:-}" ] && [ -n "${RESTRICTED_GID:-}" ]; then
            dest_dir="$TARGET/home/$RESTRICTED_USER/.local/share/CoMaps"
            install -d -o "$RESTRICTED_UID" -g "$RESTRICTED_GID" -m 0755 \
                "$TARGET/home/$RESTRICTED_USER/.local" "$TARGET/home/$RESTRICTED_USER/.local/share" "$dest_dir" \
                || {
                    [ "$had_nullglob" -eq 1 ] || shopt -u nullglob
                    fail "Could not create $dest_dir"
                    return 1
                }
            for f in "$mapdir"/*.mwm; do
                cp -f "$f" "$dest_dir/" >>"$LOG" 2>&1 || {
                    [ "$had_nullglob" -eq 1 ] || shopt -u nullglob
                    fail "Could not copy map $f to restricted CoMaps dir"
                    return 1
                }
            done
        fi
        [ "$had_nullglob" -eq 1 ] || shopt -u nullglob
    fi

    run_cmd chown -R 1000:1000 "$TARGET/home/$TARGET_USER/.local/share/CoMaps" 2>/dev/null || true
    if [ -n "${RESTRICTED_USER:-}" ] && [ -n "${RESTRICTED_UID:-}" ]; then
        run_cmd chown -R "$RESTRICTED_UID:$RESTRICTED_GID" "$TARGET/home/$RESTRICTED_USER/.local/share/CoMaps" 2>/dev/null || true
    fi

    if [ ! -x "$TARGET/usr/local/bin/comaps" ] || [ ! -f "$TARGET/opt/comaps/CoMaps" ] \
       || [ ! -f "$TARGET/usr/share/applications/comaps.desktop" ]; then
        fail "CoMaps installation verification failed under /opt/comaps"
        return 1
    fi
    log "CoMaps installed at /opt/comaps with launcher and desktop entry"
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
    run_cmd chown -R 1000:1000 "$home/Documents" "$home/Downloads" "$home/Desktop" "$confdir" || { fail "Could not chown Recoll/home folders to 1000:1000"; return 1; }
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
    if [ "$free_bytes" -lt "$required_bytes" ]; then
        fail "Insufficient disk space on $TARGET for retained artifact: need ${required_bytes} bytes (ISO ${iso_bytes} + payload ${payload_bytes} + 512 MiB margin), only ${free_bytes} bytes free"
        return 1
    fi
    log "Retained artifact disk check OK: need ${required_bytes} bytes, ${free_bytes} free on $TARGET"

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
    if ! mountpoint -q "$TARGET" 2>/dev/null; then
        fail "/target is not mounted"
        return 1
    fi

    ensure_target_binds || return 1
    mount_mint_data || return 1

    if ! TARGET_USER="$(find_target_user)"; then
        fail "Could not determine target user: no uid 1000 account in $TARGET/etc/passwd and debconf passwd/username unavailable"
        return 1
    fi
    log "Target user: $TARGET_USER"
    if [ ! -d "$TARGET/home/$TARGET_USER" ]; then
        mkdir -p "$TARGET/home/$TARGET_USER" || { fail "Could not create /home/$TARGET_USER"; return 1; }
        chown 1000:1000 "$TARGET/home/$TARGET_USER" >>"$LOG" 2>&1 || true
    fi

    copy_user_files || return 1

    read_second_user || return 1
    create_restricted_user || return 1

    # Harden the admin home after user files are copied/chowned.
    chown 1000:1000 "$TARGET/home/$TARGET_USER" >>"$LOG" 2>&1 || { fail "Could not chown /home/$TARGET_USER to 1000:1000"; return 1; }
    chmod 0700 "$TARGET/home/$TARGET_USER" || { fail "Could not chmod 0700 /home/$TARGET_USER"; return 1; }
    log "Admin home /home/$TARGET_USER set to mode 0700"

    setup_shared_dir || return 1

    apt_local_stage || return 1
    enable_dictd_service || return 1
    configure_recoll_defaults || return 1
    enable_timekpr_service || return 1
    install_verdad || return 1
    install_freecad || return 1
    install_prusaslicer || return 1
    install_calibre || return 1
    install_comaps || return 1
    install_driver_check || return 1
    install_ppa_config || return 1

    # Retain the deployed artifact on the target disk once packages (including
    # base-updates.tsv) are final and shared setup has completed. Runs before
    # quota sizing so the restricted-learner free-space calculation accounts
    # for the ~4.8 GB retained copy.
    retain_deployed_artifact || return 1

    # Quota is sized from free space, so it must run AFTER the app payloads are
    # installed (they consume space under /opt); otherwise the restricted
    # user's limit can over-commit the filesystem.
    setup_user_quota || return 1
    install_user_limit_tool || return 1
    hide_launchers || return 1
    verify_restricted_setup || return 1

    # Refresh desktop/icon caches if the helpers exist (best effort).
    chroot "$TARGET" update-desktop-database -q /usr/share/applications >>"$LOG" 2>&1 || true
    chroot "$TARGET" gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >>"$LOG" 2>&1 || true

    return 0
}

show_failure_loop() {
    local reason="$1" escaped

    reason="$(printf '%s' "$reason" | tr '\n' ' ')"
    escaped="$(escape_pango "$reason")"

    # Safety net: prevent an automatic reboot if we ever return to Ubiquity.
    printf 'ubiquity ubiquity/reboot boolean false\n' | debconf-set-selections >/dev/null 2>&1 || true
    printf 'SET ubiquity/reboot false\n' | debconf-communicate ubiquity >/dev/null 2>&1 || true

    while :; do
        zenity --error --title "Provisioning Failed" --width 700 \
            --text "<b>Offline provisioning failed.</b>\n\nLast error: $escaped\n\nWhat to do: switch to a console with Ctrl+Alt+F2 to inspect/fix the cause, then choose Retry (or Stop here and re-run <tt>/cdrom/preseed/provision.sh</tt> from the console).\n\nLogs: <tt>/target/var/log/mint-autoinstall.log</tt> when /target was writable; fallback: <tt>/tmp/mint-autoinstall-fallback.log</tt>. Current log: <tt>$LOG</tt>." >/dev/null 2>&1 || true

        if zenity --question --title "Retry Provisioning?" --width 620 \
            --ok-label "Retry provisioning" --cancel-label "Stop here (stay live)" \
            --text "Retry offline provisioning against /target?\n\nChoose Retry after fixing the cause. Choosing Stop here leaves the installer paused and the system will NOT reboot; you can re-run /cdrom/preseed/provision.sh from a console." ; then
            return 0
        fi

        log "Operator chose to stop; staying in live session (no reboot, no return to Ubiquity)"
        zenity --info --title "Provisioning Paused" --width 560 \
            --text "Provisioning stopped. The system will NOT reboot. Open a console with Ctrl+Alt+F2, inspect the logs (<tt>/target/var/log/mint-autoinstall.log</tt> and fallback <tt>/tmp/mint-autoinstall-fallback.log</tt>), then re-run <tt>/cdrom/preseed/provision.sh</tt> if needed.\n\nLast error: $escaped" >/dev/null 2>&1 || true
        return 1
    done
}

main() {
    init_log
    log "=== Mint auto-install provisioning started (log: $LOG) ==="

    while :; do
        FAIL_REASON=""
        if attempt; then
            log "=== Provisioning succeeded ==="
            cleanup_env
            # Delete the restricted-learner credentials only after a successful
            # provision; they are kept across failures/operator stop for Retry.
            rm -f "$SECOND_USER_FILE" 2>/dev/null || true
            return 0
        fi
        [ -n "$FAIL_REASON" ] || FAIL_REASON="Unknown error during provisioning"
        log "Provisioning attempt failed: $FAIL_REASON"
        cleanup_env
        if ! show_failure_loop "$FAIL_REASON"; then
            log "Operator chose to stop provisioning; exiting without reboot"
            return 1
        fi
        # Operator chose Retry; loop and try again (idempotent against /target).
        log "Operator chose Retry; restarting provisioning"
        init_log
    done
}

# Restore network APT sources if interrupted while they are backed up.
# restore_network_sources is idempotent and cleanup_env removes the backup on
# the normal path, so the trap is a no-op after a normal cleanup. Re-raise the
# original exit status: a bare `restore_network_sources || true` as the last
# trap command would make a successful run exit 1 when there is nothing to
# restore.
trap 'rc=$?; restore_network_sources || true; exit "$rc"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

main "$@"
