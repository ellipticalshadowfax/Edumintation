#!/bin/bash
#
# mint-driver-check.sh - report NIC/GPU driver status on an installed Linux Mint system
#
# Usage:
#   mint-driver-check.sh                 report, then if issues are found (and network
#                                        + root) offer to install drivers/firmware
#   mint-driver-check.sh --report|--check  report only; never prompt or install
#   mint-driver-check.sh --install       install drivers/firmware immediately
#                                        (requires root + network; skips confirmation)
#   mint-driver-check.sh --yes|-y        skip the confirmation prompt in the default
#                                        offer flow (no-op with --install/--report)
#
# Reports kernel drivers bound to Ethernet/Wi-Fi and GPU PCI devices, kernel
# firmware load errors, and installed/available firmware packages.  With root
# and network access it can run Ubuntu's ubuntu-drivers tool and install
# linux-firmware/microcode.
#
# NOTE: help text is defined in usage() below (not sliced from these header
# lines by a line range like the old sed -n '2,13p'), so editing this header
# can never truncate or corrupt the --help output.
#
set -u

ASSUME_YES=0
FORCE_INSTALL=0
REPORT_ONLY=0

usage() {
    cat <<'USAGE_EOF'
mint-driver-check.sh - report NIC/GPU driver status on an installed Linux Mint system

Usage:
  mint-driver-check.sh                   report, then offer to install if issues + network + root
  mint-driver-check.sh --report|--check  report only; never prompt or install
  mint-driver-check.sh --install         install drivers/firmware immediately (requires root)
  mint-driver-check.sh --yes|-y          skip confirmation in the default offer flow
  mint-driver-check.sh --help|-h         show this help

Notes:
  No flags: reports first; if missing drivers/firmware are found, a network is
  available and you are root, it offers to run ubuntu-drivers and install firmware.
  --install skips confirmation, so --yes is a no-op with --install.
  --yes does not affect --report/--check (which never prompt or install).
USAGE_EOF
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

echo "Linux Mint driver check - $(date '+%Y-%m-%d %H:%M:%S')"
echo "Kernel: $(uname -r)   System: $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")"
echo

# lspci -nnk block helper.  Prints blocks whose class matches the regex $1;
# the second argument (optional) "missing" prints only blocks without a bound driver.
pci_blocks() {
    local class_re="$1" only_missing="${2:-}" output raw
    command -v lspci >/dev/null 2>&1 || return 2
    raw="$(lspci -nnk 2>/dev/null)" || return 3
    output="$(printf '%s\n' "$raw" | awk -v re="$class_re" -v only_one="$only_missing" '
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

LSPCI_STATUS=0
if ! command -v lspci >/dev/null 2>&1; then
    LSPCI_STATUS=1
elif ! lspci -nn >/dev/null 2>&1; then
    LSPCI_STATUS=2
fi

echo "== Network devices (Ethernet / Wi-Fi) =="
if [ "$LSPCI_STATUS" -eq 0 ] && pci_blocks "$NET_RE"; then
    if ! lspci -nn 2>/dev/null | grep -Eq "$NET_RE"; then
        echo "  (no PCI Ethernet/Wi-Fi devices detected; USB/other adapters not checked)"
    fi
elif [ "$LSPCI_STATUS" -eq 1 ]; then
    echo "  (lspci not available; install pciutils to check PCI devices)"
else
    echo "  (lspci failed; cannot check PCI network devices)"
fi
echo

echo "== GPU / display devices =="
if [ "$LSPCI_STATUS" -eq 0 ] && pci_blocks "$GPU_RE"; then
    if ! lspci -nn 2>/dev/null | grep -Eq "$GPU_RE"; then
        echo "  (no PCI GPU/display device detected)"
    fi
elif [ "$LSPCI_STATUS" -eq 1 ]; then
    echo "  (lspci not available; install pciutils to check PCI devices)"
else
    echo "  (lspci failed; cannot check PCI GPU/display devices)"
fi
echo

missing_net=""
missing_gpu=""
missing_any=0
pci_check_failed=0
if [ "$LSPCI_STATUS" -ne 0 ]; then
    pci_check_failed=1
    echo "!! Cannot check PCI devices for missing kernel drivers (lspci unavailable or failed)."
    echo
else
    missing_net="$(pci_blocks "$NET_RE" missing)" || pci_check_failed=1
    missing_gpu="$(pci_blocks "$GPU_RE" missing)" || pci_check_failed=1
    if [ "$pci_check_failed" -ne 0 ]; then
        echo "!! Cannot check PCI devices for missing kernel drivers (lspci failed)."
        echo
    elif [ -n "$missing_net" ] || [ -n "$missing_gpu" ]; then
        missing_any=1
        echo "!! Devices without a kernel driver bound:"
        [ -n "$missing_net" ] && printf '%s\n' "$missing_net" | grep -v '^$' | sed 's/^/  NET: /'
        [ -n "$missing_gpu" ] && printf '%s\n' "$missing_gpu" | grep -v '^$' | sed 's/^/  GPU: /'
        echo
    else
        echo "OK: every detected Ethernet/Wi-Fi and GPU PCI device has a kernel driver bound."
        echo
    fi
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
    if ! apt_out="$(apt-cache policy linux-firmware intel-microcode amd64-microcode 2>&1)"; then
        echo "  (apt-cache policy failed: $apt_out)"
    else
        printf '%s\n' "$apt_out" | awk '
            /^[a-zA-Z0-9_-]+:/ { pkg=$0 }
            /Installed:/ { inst=$0 }
            /Candidate:/ { print "  " pkg " " inst " " $0 }
        ' | sed 's/  *$//'
    fi
else
    echo "  (apt-cache not available)"
fi
echo

if ! dmesg_out="$(dmesg 2>/dev/null)"; then
    firmware_issue=0
    echo "WARNING: could not read kernel log (dmesg failed; dmesg_restrict may be enabled); cannot check for firmware load failures."
    echo
else
    fw_errors="$(printf '%s\n' "$dmesg_out" | grep -iE 'failed to load firmware|Direct firmware load.*failed|firmware: failed|firmware.*load failed' | tail -n 15 || true)"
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
fi

if command -v ubuntu-drivers >/dev/null 2>&1; then
    echo "== ubuntu-drivers devices (summary) =="
    ud_output="$(ubuntu-drivers devices 2>/dev/null)"
    ud_rc=$?
    if [ -n "$ud_output" ]; then
        printf '%s\n' "$ud_output" | sed 's/^/  /'
    fi
    if [ "$ud_rc" -ne 0 ]; then
        echo "  (ubuntu-drivers devices failed, rc=$ud_rc)"
    fi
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
    local changed=0 failed=0 candidates cand cand_out
    echo
    echo "== Updating package lists =="
    if ! apt-get update; then
        echo "WARNING: apt-get update returned nonzero" >&2
        failed=1
    fi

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
            failed=1
        fi
    else
        echo "ubuntu-drivers is not installed; installing ubuntu-drivers-common."
        if apt-get install -y --no-install-recommends ubuntu-drivers-common; then
            changed=1
            if ubuntu-drivers install; then
                changed=1
            else
                echo "WARNING: ubuntu-drivers install returned nonzero" >&2
                failed=1
            fi
        else
            echo "WARNING: installing ubuntu-drivers-common failed" >&2
            failed=1
        fi
    fi

    if ! cand_out="$(apt-cache policy linux-firmware 2>&1)"; then
        echo "WARNING: apt-cache policy linux-firmware failed: $cand_out" >&2
        failed=1
        cand_out=""
    fi
    candidates="$(awk '/Candidate:/ {print $2}' <<< "$cand_out")"
    if [ -n "$candidates" ] && [ "$candidates" != "(none)" ]; then
        if ! dpkg-query -W -f='${Status}\n' linux-firmware 2>/dev/null | grep -q 'install ok installed' || [ "$firmware_issue" = "1" ]; then
            echo
            echo "== Installing/upgrading linux-firmware =="
            if apt-get install -y --no-install-recommends linux-firmware; then
                changed=1
            else
                echo "WARNING: installing linux-firmware failed" >&2
                failed=1
            fi
        fi
    else
        echo "No linux-firmware candidate available from APT (check your sources/network)."
    fi

    for pkg in intel-microcode amd64-microcode; do
        if ! dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
            if ! cand_out="$(apt-cache policy "$pkg" 2>&1)"; then
                echo "WARNING: apt-cache policy $pkg failed: $cand_out" >&2
                failed=1
                cand_out=""
            fi
            cand="$(awk '/Candidate:/ {print $2}' <<< "$cand_out")"
            if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
                echo
                echo "== Installing $pkg =="
                if apt-get install -y --no-install-recommends "$pkg"; then
                    changed=1
                else
                    echo "WARNING: installing $pkg failed" >&2
                    failed=1
                fi
            fi
        fi
    done

    if [ "$changed" = "1" ]; then
        echo
        echo "Driver/firmware changes applied. A reboot is recommended if kernel modules or microcode changed."
    elif [ "$failed" = "0" ]; then
        echo
        echo "No changes were made."
    fi
    if [ "$failed" -ne 0 ]; then
        echo "ERROR: one or more driver/firmware operations failed." >&2
        return 1
    fi
    return 0
}

print_issue_summary() {
    local parts=""
    [ "$missing_any" = "1" ] && parts="${parts:+$parts, }missing kernel drivers"
    [ "$firmware_issue" = "1" ] && parts="${parts:+$parts, }firmware load errors"
    [ "$pci_check_failed" = "1" ] && parts="${parts:+$parts, }incomplete PCI checks (lspci unavailable/failed)"
    [ -n "$parts" ] || parts="unknown issue"
    printf 'Summary: issues found - %s.\n' "$parts"
}

if [ "$FORCE_INSTALL" = "1" ]; then
    install_drivers
    exit $?
fi

if [ "$REPORT_ONLY" = "1" ]; then
    if [ "$missing_any" = "1" ] || [ "$firmware_issue" = "1" ] || [ "$pci_check_failed" = "1" ]; then
        print_issue_summary
    else
        echo "Summary: no missing drivers or firmware issues detected."
    fi
    exit 0
fi

if [ "$missing_any" = "0" ] && [ "$firmware_issue" = "0" ]; then
    if [ "$pci_check_failed" = "0" ]; then
        echo "No missing drivers or firmware issues detected. Nothing to install."
    else
        echo "Some device checks could not be completed; see warnings above."
    fi
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    print_issue_summary
    echo "Installing drivers/firmware requires root: run 'sudo /usr/local/bin/mint-driver-check.sh --install'"
    exit 0
fi

if ! has_network; then
    print_issue_summary
    echo "No network connection detected. Connect Ethernet/Wi-Fi and run 'sudo /usr/local/bin/mint-driver-check.sh --install' to install drivers/firmware."
    exit 0
fi

if confirm "Missing drivers or firmware issues were detected, and a network connection is available. Run ubuntu-drivers and install missing firmware now?"; then
    print_issue_summary
    install_drivers
    exit $?
else
    print_issue_summary
    echo "No changes made. Run 'sudo /usr/local/bin/mint-driver-check.sh --install' when ready."
    exit 0
fi
