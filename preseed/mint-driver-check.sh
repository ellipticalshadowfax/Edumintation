#!/bin/bash
#
# mint-driver-check.sh - report NIC/GPU driver status on an installed Linux Mint system
#
# Usage:
#   mint-driver-check.sh [--report]      only report (default when non-interactive)
#   mint-driver-check.sh --install       offer/install drivers + firmware if network is available
#   mint-driver-check.sh --yes           assume yes for prompts (use with --install)
#
# Reports kernel drivers bound to Ethernet/Wi-Fi and GPU PCI devices, kernel
# firmware load errors, and installed/available firmware packages.  With network
# access it can run Ubuntu's ubuntu-drivers tool and install linux-firmware.
#
set -u

ASSUME_YES=0
FORCE_INSTALL=0
REPORT_ONLY=0

usage() {
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --report|--check) REPORT_ONLY=1 ;;
        --install) FORCE_INSTALL=1 ;;
        --yes|-y) ASSUME_YES=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

if [ ! -t 1 ]; then
    : # keep plain output; no colors needed
fi

echo "Linux Mint driver check - $(date '+%Y-%m-%d %H:%M:%S')"
echo "Kernel: $(uname -r)   System: $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")"
echo

# lspci -nnk block helper.  Prints blocks whose class matches the regex $1;
# the second argument (optional) "missing" prints only blocks without a bound driver.
pci_blocks() {
    local class_re="$1" only_missing="${2:-}" output
    command -v lspci >/dev/null 2>&1 || { echo "  (lspci not available; install pciutils)"; return 0; }
    output="$(lspci -nnk 2>/dev/null | awk -v re="$class_re" -v only_one="$only_missing" '
        function flush() {
            if (block != "" && isclass) {
                if (only == 0) print block
                else if (!hasdrv) print header
            }
            block = ""; header = ""; isclass = 0; hasdrv = 0
        }
        BEGIN { only = (only_one == "missing") ? 1 : 0 }
        /^[^ \t]/ {
            flush()
            header = $0
            block = $0
            isclass = ($0 ~ re)
            next
        }
        {
            block = block "\n" $0
            if ($0 ~ /Kernel driver in use:/) hasdrv = 1
        }
        END { flush() }
    ')"
    if [ -n "$output" ]; then
        printf '%s\n' "$output" | sed 's/^/  /'
    fi
}

NET_RE='Ethernet controller|Network controller'
GPU_RE='VGA compatible controller|3D controller|Display controller'

echo "== Network devices (Ethernet / Wi-Fi) =="
pci_blocks "$NET_RE"
if ! command -v lspci >/dev/null 2>&1 || ! lspci -nn 2>/dev/null | grep -Eq "$NET_RE"; then
    echo "  (no PCI Ethernet/Wi-Fi devices detected; USB/other adapters not checked)"
fi
echo

echo "== GPU / display devices =="
pci_blocks "$GPU_RE"
if ! command -v lspci >/dev/null 2>&1 || ! lspci -nn 2>/dev/null | grep -Eq "$GPU_RE"; then
    echo "  (no PCI GPU/display device detected)"
fi
echo

missing_net="$(pci_blocks "$NET_RE" missing)"
missing_gpu="$(pci_blocks "$GPU_RE" missing)"
missing_any=0
if [ -n "$missing_net" ] || [ -n "$missing_gpu" ]; then
    missing_any=1
    echo "!! Devices without a kernel driver bound:"
    [ -n "$missing_net" ] && printf '%s\n' "$missing_net" | grep -v '^$' | sed 's/^/  NET: /'
    [ -n "$missing_gpu" ] && printf '%s\n' "$missing_gpu" | grep -v '^$' | sed 's/^/  GPU: /'
    echo
else
    echo "OK: every detected Ethernet/Wi-Fi and GPU PCI device has a kernel driver bound."
    echo
fi

echo "== Firmware packages =="
for pkg in linux-firmware intel-microcode amd64-microcode; do
    status="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"
    version="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
    if [ "$status" = "install ok installed" ]; then
        echo "  $pkg: installed ($version)"
    else
        echo "  $pkg: NOT installed"
    fi
done
echo

echo "== APT firmware candidates =="
if command -v apt-cache >/dev/null 2>&1; then
    apt-cache policy linux-firmware intel-microcode amd64-microcode 2>/dev/null | awk '
        /^[a-zA-Z0-9_-]+:/ { pkg=$0 }
        /Installed:/ { inst=$0 }
        /Candidate:/ { print "  " pkg " " inst " " $0 }
    ' | sed 's/  *$//'
else
    echo "  (apt-cache not available)"
fi
echo

fw_errors="$(dmesg 2>/dev/null | grep -iE 'failed to load firmware|Direct firmware load.*failed|firmware: failed|firmware.*load failed' | tail -n 15 || true)"
if [ -n "$fw_errors" ]; then
    echo "!! Kernel firmware load errors/warnings:"
    printf '%s\n' "$fw_errors" | sed 's/^/  /'
    echo
    firmware_issue=1
else
    firmware_issue=0
    echo "OK: no kernel firmware load failures found in dmesg."
    echo
fi

if command -v ubuntu-drivers >/dev/null 2>&1; then
    echo "== ubuntu-drivers devices (summary) =="
    ubuntu-drivers devices 2>/dev/null | sed 's/^/  /' || echo "  (ubuntu-drivers devices failed)"
    echo
else
    echo "Note: ubuntu-drivers is not installed (package ubuntu-drivers-common)."
    echo
fi

has_network() {
    if command -v ip >/dev/null 2>&1 && ip -4 route show default 2>/dev/null | grep -q .; then
        return 0
    fi
    if command -v nmcli >/dev/null 2>&1 && nmcli -t -f STATE general 2>/dev/null | grep -q '^connected'; then
        return 0
    fi
    if getent hosts archive.ubuntu.com >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

confirm() {
    local prompt="$1" reply
    if [ "$ASSUME_YES" = "1" ]; then
        return 0
    fi
    if [ -n "${DISPLAY:-}" ] && command -v zenity >/dev/null 2>&1; then
        zenity --question --title "Install Drivers?" --width 560 --text "$prompt"
        return $?
    fi
    if [ ! -t 0 ]; then
        return 1
    fi
    read -r -p "$prompt [y/N] " reply
    case "$reply" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

install_drivers() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Installing drivers/firmware requires root: run 'sudo $0 --install'" >&2
        return 1
    fi
    if ! has_network; then
        echo "No network connection detected. Connect Ethernet/Wi-Fi, then run: sudo $0 --install" >&2
        return 1
    fi

    export DEBIAN_FRONTEND=noninteractive
    echo
    echo "== Updating package lists =="
    apt-get update || echo "WARNING: apt-get update returned nonzero" >&2

    local changed=0
    if command -v ubuntu-drivers >/dev/null 2>&1; then
        echo
        echo "== Running ubuntu-drivers devices =="
        ubuntu-drivers devices || true
        echo
        echo "== Running ubuntu-drivers install =="
        if ubuntu-drivers install; then
            changed=1
        else
            echo "WARNING: ubuntu-drivers install returned nonzero" >&2
        fi
    else
        echo "ubuntu-drivers is not installed; installing ubuntu-drivers-common."
        if apt-get install -y --no-install-recommends ubuntu-drivers-common; then
            changed=1
            ubuntu-drivers install || echo "WARNING: ubuntu-drivers install returned nonzero" >&2
        fi
    fi

    local candidates
    candidates="$(apt-cache policy linux-firmware 2>/dev/null | awk '/Candidate:/ {print $2}')"
    if [ -n "$candidates" ] && [ "$candidates" != "(none)" ]; then
        if ! dpkg-query -W -f='${Status}\n' linux-firmware 2>/dev/null | grep -q 'install ok installed' || [ "$firmware_issue" = "1" ]; then
            echo
            echo "== Installing/upgrading linux-firmware =="
            if apt-get install -y --no-install-recommends linux-firmware; then
                changed=1
            else
                echo "WARNING: installing linux-firmware failed" >&2
            fi
        fi
    else
        echo "No linux-firmware candidate available from APT (check your sources/network)."
    fi

    for pkg in intel-microcode amd64-microcode; do
        if ! dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
            if [ "$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}')" != "(none)" ]; then
                echo
                echo "== Installing $pkg =="
                apt-get install -y --no-install-recommends "$pkg" || echo "WARNING: installing $pkg failed" >&2
                changed=1
            fi
        fi
    done

    if [ "$changed" = "1" ]; then
        echo
        echo "Driver/firmware changes applied. A reboot is recommended if kernel modules or microcode changed."
    else
        echo
        echo "No changes were made."
    fi
    return 0
}

if [ "$FORCE_INSTALL" = "1" ]; then
    install_drivers
    exit $?
fi

if [ "$REPORT_ONLY" = "1" ]; then
    exit 0
fi

if [ "$missing_any" = "0" ] && [ "$firmware_issue" = "0" ]; then
    echo "No missing drivers or firmware issues detected. Nothing to install."
    exit 0
fi

if ! has_network; then
    echo "No network connection detected. Connect Ethernet/Wi-Fi and run 'sudo $0 --install' to install drivers/firmware."
    exit 0
fi

if confirm "Missing drivers or firmware issues were detected, and a network connection is available. Run ubuntu-drivers and install missing firmware now?"; then
    install_drivers
    exit $?
else
    echo "No changes made. Run 'sudo $0 --install' when ready."
    exit 0
fi
