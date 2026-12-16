#!/bin/bash
#
# Linux Mint 22.3 unattended installer - offline post-install provisioning
#
# Invoked by Ubiquity as ubiquity/success_command from /cdrom/preseed/mint.seed
# after the OS has been copied to /target.  Runs in the live environment as root
# and works entirely offline from the FAT32 MINT_DATA partition:
#   debs/ (local APT repo), apps/verdad, apps/freecad, apps/prusaslicer,
#   apps/calibre, files/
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
PKGS=(inkscape libreoffice libreoffice-gtk3 libreoffice-gnome gimp network-manager-openvpn network-manager-openvpn-gnome klavaro mc dict dict-gcide dictd goldendict-ng goldendict-wordnet recoll)

LOG="/tmp/mint-autoinstall-fallback.log"
DATA_MOUNTED_BY_US=0
TMP_DIR=""
FAIL_REASON=""
TARGET_USER=""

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
            mv -f "$f" "$target" >>"$LOG" 2>&1 || { shopt -u nullglob dotglob; return 1; }
        else
            rm -f "$f" 2>/dev/null || true
        fi
    done
    shopt -u nullglob dotglob
    rmdir "$SRC_BACKUP" 2>/dev/null || true
    return 0
}

cleanup_env() {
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
        mkdir -p "$TARGET/$d" || return 1
        if ! mountpoint -q "$TARGET/$d" 2>/dev/null; then
            mount --bind "/$d" "$TARGET/$d" >>"$LOG" 2>&1 || return 1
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
        mkdir -p "$DATA_MNT" || return 1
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
    mkdir -p "$home" || return 1
    if [ -d "$DATA_MNT/files" ]; then
        log "Copying $DATA_MNT/files/ into /home/$TARGET_USER"
        run_cmd cp -a "$DATA_MNT/files/." "$home/" || { fail "Failed to copy files/ into /home/$TARGET_USER"; return 1; }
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
    mkdir -p "$SRC_BACKUP" || return 1
    rm -f "$LOCAL_LIST" 2>/dev/null || true

    if [ -e "$TARGET/etc/apt/sources.list" ]; then
        if [ -e "$SRC_BACKUP/sources.list" ]; then
            rm -f "$TARGET/etc/apt/sources.list" 2>/dev/null || true
        else
            mv -f "$TARGET/etc/apt/sources.list" "$SRC_BACKUP/sources.list" >>"$LOG" 2>&1 || return 1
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
            mv -f "$f" "$backup_target" >>"$LOG" 2>&1 || { shopt -u nullglob; return 1; }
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

    mkdir -p "$PAYLOAD_MNT" || return 1
    if ! mountpoint -q "$PAYLOAD_MNT" 2>/dev/null; then
        mount --bind "$DATA_MNT" "$PAYLOAD_MNT" >>"$LOG" 2>&1 || { fail "Failed to bind-mount payload at $PAYLOAD_MNT"; return 1; }
    fi
    mkdir -p "$TARGET/etc/apt/sources.list.d" || return 1
    printf 'deb [trusted=yes] file:/opt/mint-autoinstall/debs ./' > "$LOCAL_LIST" || { fail "Could not write local APT source"; return 1; }
    printf '\n' >> "$LOCAL_LIST"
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
            extra_pkg="${extra_pkg%%[[:space:]]*}"
            [ -n "$extra_pkg" ] || continue
            case "$extra_pkg" in \#*) continue ;; esac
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

    # Remove temporary local source and lists; restore the target's network sources.
    rm -f "$LOCAL_LIST" 2>/dev/null || true
    restore_network_sources || { fail "Failed to restore network APT sources"; return 1; }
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
    local unit=""
    if [ ! -x "$TARGET/usr/bin/systemctl" ] && [ ! -x "$TARGET/bin/systemctl" ]; then
        fail "systemctl not found in target; cannot enable dictd"
        return 1
    fi

    if run_cmd chroot "$TARGET" systemctl enable dictd; then
        :
    else
        log "WARNING: systemctl enable dictd failed in chroot; falling back to a wants symlink"
    fi

    if [ -L "$TARGET/etc/systemd/system/multi-user.target.wants/dictd.service" ] || [ -e "$TARGET/etc/systemd/system/multi-user.target.wants/dictd.service" ]; then
        log "dictd service enabled (multi-user.target.wants)"
        return 0
    fi

    for unit in /etc/systemd/system/dictd.service /lib/systemd/system/dictd.service /usr/lib/systemd/system/dictd.service; do
        if [ -e "$TARGET$unit" ]; then
            mkdir -p "$TARGET/etc/systemd/system/multi-user.target.wants" || return 1
            ln -sfn "$unit" "$TARGET/etc/systemd/system/multi-user.target.wants/dictd.service" || { fail "Could not create dictd enable symlink"; return 1; }
            log "dictd service enabled via symlink -> $unit"
            return 0
        fi
    done

    fail "dictd systemd unit not found; cannot enable dictd"
    return 1
}

configure_recoll_defaults() {
    local home="$TARGET/home/$TARGET_USER"
    local confdir="$home/.recoll"
    local conffile="$confdir/recoll.conf"

    mkdir -p "$home/Documents" "$home/Downloads" "$home/Desktop" "$confdir" || { fail "Could not create Recoll configuration directories"; return 1; }
    if [ ! -e "$conffile" ]; then
        cat > "$conffile" <<'RECOLL_CONF'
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

    mkdir -p "$TARGET/opt/verdad" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" || return 1
    run_cmd install -m 0755 "$appimg" "$TARGET/opt/verdad/verdad.AppImage" || { fail "Could not install Verdad AppImage"; return 1; }

    cat > "$TARGET/usr/local/bin/verdad" <<'VERDAD_WRAPPER'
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

    cat > "$TARGET/usr/share/applications/verdad.desktop" <<'VERDAD_DESKTOP'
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
        icon_extract="$(mktemp -d /tmp/mint-verdad-icon.XXXXXX 2>/dev/null || true)"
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

    mkdir -p "$TARGET/opt/freecad" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" || return 1
    run_cmd install -m 0755 "$appimg" "$TARGET/opt/freecad/FreeCAD.AppImage" || { fail "Could not install FreeCAD AppImage"; return 1; }

    cat > "$TARGET/usr/local/bin/freecad" <<'FREECAD_WRAPPER'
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

    cat > "$TARGET/usr/share/applications/freecad.desktop" <<'FREECAD_DESKTOP'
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

    mkdir -p "$TARGET/opt/prusaslicer" "$TARGET/usr/local/bin" "$TARGET/usr/share/applications" || return 1
    run_cmd install -m 0755 "$appimg" "$TARGET/opt/prusaslicer/PrusaSlicer.AppImage" || { fail "Could not install PrusaSlicer AppImage"; return 1; }

    cat > "$TARGET/usr/local/bin/prusa-slicer" <<'PRUSA_WRAPPER'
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

    cat > "$TARGET/usr/share/applications/prusaslicer.desktop" <<'PRUSA_DESKTOP'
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

    post="$(find "$ctmp" -maxdepth 4 -type f -name 'calibre_postinstall' 2>/dev/null | head -n 1)"
    if [ -z "$post" ]; then
        rm -rf "$ctmp"
        fail "calibre_postinstall not found in Calibre archive"
        return 1
    fi
    src="${post%/*}"
    log "Calibre source tree: $src"

    mkdir -p "$TARGET/opt/calibre" || { rm -rf "$ctmp"; return 1; }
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
    mkdir -p "$TARGET/usr/local/bin" || return 1
    run_cmd install -m 0755 "$src" "$TARGET/usr/local/bin/mint-driver-check.sh" || { fail "Could not install mint-driver-check.sh"; return 1; }
    log "Installed /usr/local/bin/mint-driver-check.sh"
    return 0
}

install_ppa_config() {
    local keydir="$TARGET/etc/apt/keyrings"
    local listdir="$TARGET/etc/apt/sources.list.d"

    mkdir -p "$keydir" "$listdir" || return 1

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

    cat > "$listdir/inkscape-dev-stable.list" <<'INKSCAPE_LIST'
# Inkscape stable PPA (kept configured for updates once the machine has network)
deb [signed-by=/etc/apt/keyrings/inkscape-dev-stable.gpg arch=amd64] https://ppa.launchpadcontent.net/inkscape.dev/stable/ubuntu noble main
INKSCAPE_LIST
    cat > "$listdir/libreoffice-ppa.list" <<'LIBREOFFICE_LIST'
# LibreOffice Fresh PPA (kept configured for updates once the machine has network)
deb [signed-by=/etc/apt/keyrings/libreoffice-ppa.gpg arch=amd64] https://ppa.launchpadcontent.net/libreoffice/ppa/ubuntu noble main
LIBREOFFICE_LIST
    chmod 0644 "$listdir/inkscape-dev-stable.list" "$listdir/libreoffice-ppa.list" 2>/dev/null || true

    [ -s "$keydir/inkscape-dev-stable.gpg" ] && [ -s "$keydir/libreoffice-ppa.gpg" ] || { fail "PPA keyring file is empty"; return 1; }
    log "Inkscape and LibreOffice PPA keyrings + sources installed in target"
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

    ensure_target_binds || { fail "Failed to bind-mount /dev /sys /proc /run into /target"; return 1; }
    mount_mint_data || return 1

    if ! TARGET_USER="$(find_target_user)"; then
        fail "Could not determine target user (uid 1000)"
        return 1
    fi
    log "Target user: $TARGET_USER"
    if [ ! -d "$TARGET/home/$TARGET_USER" ]; then
        mkdir -p "$TARGET/home/$TARGET_USER" || { fail "Could not create /home/$TARGET_USER"; return 1; }
        chown 1000:1000 "$TARGET/home/$TARGET_USER" >>"$LOG" 2>&1 || true
    fi

    copy_user_files || return 1

    apt_local_stage || return 1
    enable_dictd_service || return 1
    configure_recoll_defaults || return 1
    install_verdad || return 1
    install_freecad || return 1
    install_prusaslicer || return 1
    install_calibre || return 1
    install_driver_check || return 1
    install_ppa_config || return 1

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
            --text "<b>Offline provisioning failed.</b>\n\n<tt>$escaped</tt>\n\nFull log: <tt>/target/var/log/mint-autoinstall.log</tt>\n\nThe installer will not reboot. You can switch to a console with Ctrl+Alt+F2 to inspect/fix the cause, then choose Retry." >/dev/null 2>&1 || true

        if zenity --question --title "Retry Provisioning?" --width 620 \
            --ok-label "Retry provisioning" --cancel-label "Stop here (stay live)" \
            --text "Retry offline provisioning against /target?\n\nChoose Retry after fixing the cause. Choosing Stop here leaves the installer paused and the system will NOT reboot; you can re-run /cdrom/preseed/provision.sh from a console." ; then
            return 0
        fi

        log "Operator chose to stop; holding in live session (no reboot, no return to Ubiquity)"
        sleep 5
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
            return 0
        fi
        [ -n "$FAIL_REASON" ] || FAIL_REASON="Unknown error during provisioning"
        log "Provisioning attempt failed: $FAIL_REASON"
        cleanup_env
        show_failure_loop "$FAIL_REASON"
        # Operator chose Retry; loop and try again (idempotent against /target).
        log "Operator chose Retry; restarting provisioning"
        init_log
    done
}

main "$@"
