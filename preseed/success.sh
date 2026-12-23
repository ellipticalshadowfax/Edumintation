#!/bin/bash
# Ubiquity success_command wrapper for the Edumintation autoinstaller.
#
# Runs the offline provisioning script and, if it exits non-zero, records a
# failure marker, logs to the console/journal, shows an error dialog when a
# display is available, and stays live in a sleep loop so Ubiquity cannot
# present success or reboot.
#
# This logic lives in a file on the ISO rather than inline in mint.seed:
# Ubiquity reads ubiquity/success_command from debconf and passes it to
# `sh -c`; a long value with shell quotes and backslash escapes gets truncated
# by the debconf seed parser, which yields `sh: Syntax error: Unterminated
# quoted string` and silently skips provisioning.
set -u

rc=0
/cdrom/preseed/provision.sh || rc=$?
if [ "$rc" -ne 0 ]; then
    mkdir -p -m 0700 /run/mint-autoinstall 2>/dev/null || true
    printf 'provisioning failed (exit=%s) at %s\n' "$rc" "$(date 2>/dev/null || true)" \
        > /run/mint-autoinstall/provision-failed 2>/dev/null || true
    chmod 0600 /run/mint-autoinstall/provision-failed 2>/dev/null || true
    printf 'Edumintation: provisioning failed (exit %s); logs: /target/var/log/mint-autoinstall.log /tmp/mint-autoinstall-fallback.log. Staying live; do not reboot.\n' "$rc" > /dev/console 2>/dev/null || true
    logger -t mint-autoinstall "provisioning failed (exit $rc); staying live, not rebooting" 2>/dev/null || true
    if command -v zenity >/dev/null 2>&1 && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
        zenity --error --title "Provisioning Failed" --width 720 --text "Offline provisioning did not complete (provision.sh exit code $rc).

The installed system on the target disk is incomplete. Do NOT reboot or remove the USB stick before inspecting the logs.

Press Ctrl+Alt+F2 for a console, or re-run: sudo /cdrom/preseed/provision.sh

Logs:
/target/var/log/mint-autoinstall.log
/tmp/mint-autoinstall-fallback.log" >/dev/null 2>&1 || true
    fi
    while :; do sleep 3600 2>/dev/null || sleep 60 2>/dev/null || sleep 1; done
fi
exit 0
