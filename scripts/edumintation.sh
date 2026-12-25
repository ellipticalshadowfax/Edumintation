#!/usr/bin/env bash
# Edumintation — unified terminal UI entry point for the Mint 22.3 autoinstaller.
#
# Usage:
#   sudo scripts/edumintation.sh         Interactive TUI (root required; whiptail,
#                                        else dialog, else plain numbered prompts)
#   sudo scripts/edumintation.sh --no-tui Plain numbered-prompt menu (root required)
#   scripts/edumintation.sh status       Plain status dashboard (exit 0)
#   scripts/edumintation.sh doctor       Preflight report [OK]/[WARN]/[FAIL]
#                                        (exit 0 if no failures, else 1)
#   scripts/edumintation.sh --help       Show this help and exit
#
# Run the interactive TUI as root (e.g. sudo scripts/edumintation.sh): Clone
# reads the root-owned /var/lib/edumintation retained artifact and write-usb.sh /
# replicate-usb.sh require root. Non-interactive helpers (status, doctor) also
# work as a normal user. Long actions are tee'd to the log dir (root's
# /root/.cache/edumintation/logs when run as root; ~/.cache/edumintation/logs
# as a normal user) and finish with a summary and a pause.
#
# The script only drives the existing scripts/*.sh tools; it never partitions,
# erases, or starts a VM without an explicit interactive selection and
# confirmation. See README.md and docs/SETUP.md for the underlying workflow.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

DEFAULT_ISO="$PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso"
DEFAULT_PAYLOAD="$PROJECT_DIR/payload"
DEFAULT_STOCK_ISO="$PROJECT_DIR/linuxmint-22.3-cinnamon-64bit.iso"
euid="$(id -u)"

# Default state paths: when running as root, derive the home directory from
# root's passwd entry (/root) instead of inherited HOME, so `sudo -E` or
# env_keep HOME cannot make root create root-owned files in (or follow
# symlinks inside) the invoking user's home. Explicit CONFIG_FILE,
# EDUMINTATION_CONFIG, LOG_DIR, XDG_CACHE_HOME, or SCRATCH env overrides are
# honored as given.
default_home() {
  local home=""
  if [[ "$euid" -eq 0 ]]; then
    home="$(getent passwd 0 2>/dev/null | awk -F: '{print $6; exit}' || true)"
    if [[ -z "$home" ]]; then
      home="$(awk -F: '$3==0 {print $6; exit}' /etc/passwd 2>/dev/null || true)"
    fi
    [[ -n "$home" ]] || home="/root"
  else
    home="${HOME:-}"
    if [[ -z "$home" ]]; then
      home="$(getent passwd "$euid" 2>/dev/null | awk -F: '{print $6; exit}' || true)"
      if [[ -z "$home" ]]; then
        home="$(awk -F: -v u="$euid" '$3==u {print $6; exit}' /etc/passwd 2>/dev/null || true)"
      fi
    fi
  fi
  printf '%s' "$home"
}
DEFAULT_HOME="$(default_home)"
DEFAULT_CACHE="${XDG_CACHE_HOME:-$DEFAULT_HOME/.cache}"
CONFIG_FILE="${CONFIG_FILE:-${EDUMINTATION_CONFIG:-$DEFAULT_HOME/.config/edumintation.conf}}"
LOG_DIR="${LOG_DIR:-$DEFAULT_CACHE/edumintation/logs}"
RETAINED_DIR="/var/lib/edumintation"
SCRATCH="${SCRATCH:-$DEFAULT_CACHE/mint-autoinstall/scratch}"
SIZE_MARGIN=$(( 128 * 1024 * 1024 ))
REQUIRED_APPS=(verdad freecad prusaslicer calibre openrocket)
STATUS_TOOLS=(whiptail dialog xorriso python3 curl dpkg-scanpackages rsync
              sfdisk mkfs.vfat mcopy qemu-system-x86_64 qemu-img convert sudo gzip)

# tool:package pairs for doctor install hints.
REQUIRED_TOOLS=(
  "xorriso:xorriso" "python3:python3" "curl:curl"
  "dpkg-scanpackages:dpkg-dev" "dpkg-deb:dpkg" "dpkg-query:dpkg" "gzip:gzip"
  "rsync:rsync" "sfdisk:util-linux" "lsblk:util-linux" "blockdev:util-linux"
  "findmnt:util-linux" "mkfs.vfat:dosfstools" "mcopy:mtools" "mmd:mtools"
  "qemu-system-x86_64:qemu-system-x86" "qemu-img:qemu-utils" "convert:imagemagick"
  "sudo:sudo" "sha256sum:coreutils" "realpath:coreutils" "stat:coreutils"
)

# ---------------------------------------------------------------------------
# State and globals.
# ---------------------------------------------------------------------------
NO_TUI=0
CMD="interactive"
TUI_AVAILABLE=0
TUI_PICKER=""
TUI_RESULT=""
TUI_H=24
TUI_W=80
LAST_LOG=""

CONFIG_STOCK_ISO=""
CONFIG_OUT_ISO=""
STOCK_PATH=""
STOCK_SOURCE=""
BUILT_ISO_PATH="$DEFAULT_ISO"
BUILT_SOURCE=""
PRESEED_USED="$PROJECT_DIR/preseed"
PAYLOAD_USED="$DEFAULT_PAYLOAD"
STAGING_USED="$PROJECT_DIR/staging"

# Status results (filled by collect_status).
ST_STOCK_OK=0; ST_STOCK_BYTES=0
ST_BUILT_OK=0; ST_BUILT_BYTES=0; ST_BUILT_MTIME=0
ST_PAYLOAD_OK=0
ST_PKGSGZ_PATH=""; ST_GZIP_OK=0; ST_PKGSGZ_BYTES=0; ST_PKGSGZ_MTIME=0
declare -A ST_APP=()
ST_COMAPS=0; ST_SHARED=0
ST_STAGING_OK=0; ST_STAGING_REAL=""
ST_MINT_MOUNT=""
ST_RETAINED=0
ST_CLONE_SCRIPT=""
ST_TOOL_PRESENT=()

# Doctor counters.
DOC_OK=0; DOC_WARN=0; DOC_FAIL=0

# Disk picker state.
declare -a DISK_ALLOWED_PATHS=() DISK_EXCLUDED=()
declare -A DISK_META=() PICKER_DU_CACHE=()
REQUIRED_BYTES=0
REQUIRED_TEXT=""
PICKED_DEVICE=""; PICKED_SIZE="0"; PICKED_MODEL=""; PICKED_SERIAL=""; PICKED_TRAN=""
REVALIDATE_REASON=""

declare -a TMP_FILES=()
NEW_TMP_PATH=""
trap 'cleanup_temp' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cleanup_temp() {
  local rc=$?
  local f
  trap - EXIT
  for f in ${TMP_FILES[@]+"${TMP_FILES[@]}"}; do
    if [[ -n "$f" && ( -e "$f" || -L "$f" ) ]]; then
      rm -f -- "$f" || true
    fi
  done
  exit "$rc"
}

# Create a temp file and register it in the parent shell's TMP_FILES.
# Sets NEW_TMP_PATH; callers must not run this in a command substitution or
# both the registration and the path would be lost with the subshell.
new_tmp() {
  local label="${1:-tmp}" f
  f="$(mktemp "${TMPDIR:-/tmp}/edumintation-${label}.XXXXXX")" || return 1
  TMP_FILES+=("$f")
  NEW_TMP_PATH="$f"
  return 0
}

# ---------------------------------------------------------------------------
# Small helpers.
# ---------------------------------------------------------------------------
info() { printf 'edumintation: %s\n' "$*"; }
warn() { printf 'edumintation: WARNING: %s\n' "$*" >&2; }
err()  { printf 'edumintation: ERROR: %s\n' "$*" >&2; }

trim() {
  local s="${1:-}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

human_size() {
  local b="${1:-0}"
  if [[ ! "$b" =~ ^[0-9]+$ ]]; then b=0; fi
  awk -v b="$b" 'BEGIN {
    if (b >= 1073741824) printf "%.2f GiB", b / 1073741824;
    else if (b >= 1048576) printf "%.1f MiB", b / 1048576;
    else if (b >= 1024) printf "%.1f KiB", b / 1024;
    else printf "%d B", b;
  }'
}

file_size() {
  local out
  out="$(stat -c %s -- "$1" 2>/dev/null || true)"
  if [[ ! "$out" =~ ^[0-9]+$ ]]; then out=0; fi
  printf '%s\n' "$out"
}

dir_size() {
  local out=""
  if [[ -d "$1" ]]; then
    out="$(du -sb -- "$1" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
  fi
  if [[ ! "$out" =~ ^[0-9]+$ ]]; then out=0; fi
  printf '%s\n' "$out"
}

pause_return() {
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then return 0; fi
  if [[ -t 0 ]]; then
    printf '\nPress Enter to return to the menu...' >&2
    IFS= read -r _ || true
  fi
}

# Run a command on the terminal, tee output to a timestamped log, preserve rc.
run_logged() {
  local label="$1"; shift
  local stamp logfile rc=0
  stamp="$(date +%Y%m%d-%H%M%S)"
  mkdir -p -- "$LOG_DIR" 2>/dev/null || true
  logfile="$LOG_DIR/${label}-${stamp}.log"
  if ! : > "$logfile" 2>/dev/null; then
    logfile="/dev/null"
    warn "could not write log under $LOG_DIR; continuing without a log file"
  fi
  LAST_LOG="$logfile"
  printf '\n==> [%s] %s\n' "$label" "$*"
  printf '==> log: %s\n' "$logfile"
  {
    printf '# edumintation %s — %s\n' "$label" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    printf '# command:'; printf ' %q' "$@"; printf '\n\n'
  } >> "$logfile" 2>/dev/null || true
  set +e
  "$@" 2>&1 | tee -a "$logfile"
  rc=${PIPESTATUS[0]}
  set -e
  printf '==> [%s] exit code: %d\n' "$label" "$rc"
  return "$rc"
}

# Run an interactive command on the real terminal (keeps stdin/stdout as a
# TTY so whiptail/dialog choosers and confirmations work).  Output is not
# teed into the log file; only command header/exit status are recorded.
run_tty() {
  local label="$1"; shift
  local stamp logfile rc=0
  stamp="$(date +%Y%m%d-%H%M%S)"
  mkdir -p -- "$LOG_DIR" 2>/dev/null || true
  logfile="$LOG_DIR/${label}-${stamp}.log"
  if ! : > "$logfile" 2>/dev/null; then
    logfile="/dev/null"
    warn "could not write log under $LOG_DIR; continuing without a log file"
  fi
  LAST_LOG="$logfile"
  printf '\n==> [%s] %s (interactive; output shown on terminal)\n' "$label" "$*"
  printf '==> log: %s\n' "$logfile"
  {
    printf '# edumintation %s — %s\n' "$label" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    printf '# command:'; printf ' %q' "$@"; printf '\n\n'
  } >> "$logfile" 2>/dev/null || true
  set +e
  "$@"
  rc=$?
  set -e
  printf '==> [%s] exit code: %d\n' "$label" "$rc"
  return "$rc"
}

# ---------------------------------------------------------------------------
# TUI abstraction: whiptail, else dialog, else plain numbered prompts.
# ---------------------------------------------------------------------------
compute_dims() {
  local rows=24 cols=80 sz
  if [[ -t 1 ]] && command -v tput >/dev/null 2>&1; then
    rows="$(tput lines 2>/dev/null || true)"
    cols="$(tput cols 2>/dev/null || true)"
    if [[ ! "$rows" =~ ^[0-9]+$ ]]; then rows=24; fi
    if [[ ! "$cols" =~ ^[0-9]+$ ]]; then cols=80; fi
  elif command -v stty >/dev/null 2>&1; then
    sz="$(stty size 2>/dev/null || true)"
    if [[ "$sz" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
      rows="${BASH_REMATCH[1]}"; cols="${BASH_REMATCH[2]}"
    fi
  fi
  if (( rows < 12 )); then rows=12; fi
  if (( cols < 60 )); then cols=60; fi
  TUI_H=$(( rows - 2 ))
  if (( TUI_H > 26 )); then TUI_H=26; fi
  TUI_W=$(( cols - 4 ))
  if (( TUI_W > 100 )); then TUI_W=100; fi
}

detect_tui() {
  TUI_AVAILABLE=0
  TUI_PICKER=""
  if [[ "$NO_TUI" -eq 1 ]]; then return 0; fi
  # TUI needs a real terminal on stdin+stdout, a writable /dev/tty, and TERM.
  if [[ ! -t 0 || ! -t 1 || ! -w /dev/tty ]]; then return 0; fi
  if [[ "${TERM:-dumb}" == "dumb" ]]; then return 0; fi
  if command -v whiptail >/dev/null 2>&1; then
    TUI_PICKER="whiptail"; TUI_AVAILABLE=1
  elif command -v dialog >/dev/null 2>&1; then
    TUI_PICKER="dialog"; TUI_AVAILABLE=1
  fi
  return 0
}

msgbox_height() {
  local text="$1" lines h
  lines="$(printf '%s\n' "$text" | wc -l | tr -d '[:space:]')"
  if [[ ! "$lines" =~ ^[0-9]+$ ]]; then lines=1; fi
  h=$(( lines + 7 ))
  if (( h > TUI_H )); then h=$TUI_H; fi
  if (( h < 8 )); then h=8; fi
  printf '%s\n' "$h"
}

ui_msgbox() {
  local title="$1" text="$2"
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then
    compute_dims
    local h; h="$(msgbox_height "$text")"
    "$TUI_PICKER" --title "$title" --msgbox "$text" "$h" "$TUI_W" 1>/dev/tty 2>/dev/tty || true
  else
    printf '\n== %s ==\n%s\n' "$title" "$text"
  fi
}

ui_yesno() {
  local title="$1" text="$2"
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then
    compute_dims
    local h rc=0
    h="$(msgbox_height "$text")"
    "$TUI_PICKER" --title "$title" --yesno "$text" "$h" "$TUI_W" 1>/dev/tty 2>/dev/tty || rc=$?
    if [[ "$rc" -eq 0 ]]; then return 0; fi
    return 1
  fi
  printf '\n== %s ==\n%s\n' "$title" "$text"
  printf 'Continue? [y/N] '
  local ans=""
  if ! IFS= read -r ans; then return 1; fi
  case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

ui_textbox_file() {
  local title="$1" file="$2"
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then
    compute_dims
    "$TUI_PICKER" --title "$title" --textbox "$file" "$TUI_H" "$TUI_W" 1>/dev/tty 2>/dev/tty || true
  else
    printf '\n--- %s ---\n' "$title"
    local line
    while IFS= read -r line || [[ -n "${line:-}" ]]; do printf '%s\n' "$line"; done < "$file"
    printf -- '--- end %s ---\n' "$title"
  fi
}

ui_menu() {
  local title="$1" text="$2"; shift 2
  local count=$(( $# / 2 ))
  TUI_RESULT=""
  if (( count == 0 )); then return 1; fi
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then
    compute_dims
    local listh=$count
    if (( listh > 12 )); then listh=12; fi
    local h=$(( listh + 9 ))
    if (( h > TUI_H )); then h=$TUI_H; fi
    if (( h < 10 )); then h=10; fi
    if (( listh > h - 6 )); then listh=$(( h - 6 )); fi
    if (( listh < 1 )); then listh=1; fi
    local out="" rc=0
    new_tmp menu || return 1
    out="$NEW_TMP_PATH"
    "$TUI_PICKER" --title "$title" --output-fd 3 --menu "$text" "$h" "$TUI_W" "$listh" \
      "$@" 3>"$out" 1>/dev/tty 2>/dev/tty || rc=$?
    if [[ "$rc" -ne 0 ]]; then return 1; fi
    IFS= read -r TUI_RESULT < "$out" || TUI_RESULT=""
    TUI_RESULT="${TUI_RESULT//\"/}"
    TUI_RESULT="$(trim "$TUI_RESULT")"
    if [[ -z "$TUI_RESULT" ]]; then return 1; fi
    return 0
  fi
  local -a tags=() items=()
  while (( $# >= 2 )); do tags+=("$1"); items+=("$2"); shift 2; done
  printf '\n== %s ==\n%s\n\n' "$title" "$text"
  local i
  for (( i=0; i<count; i++ )); do
    printf '  %d) %s\n' "$((i+1))" "${items[$i]}"
  done
  local ans=""
  while true; do
    printf 'Select [1-%d] or tag (q to cancel): ' "$count"
    if ! IFS= read -r ans; then printf '\n'; return 1; fi
    ans="$(trim "$ans")"
    if [[ -z "$ans" || "${ans,,}" == "q" || "${ans,,}" == "quit" ]]; then return 1; fi
    if [[ "$ans" =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= count )); then
      TUI_RESULT="${tags[$((ans-1))]}"; return 0
    fi
    for (( i=0; i<count; i++ )); do
      if [[ "${tags[$i]}" == "$ans" ]]; then TUI_RESULT="$ans"; return 0; fi
    done
    printf 'Invalid selection: %s\n' "$ans"
  done
}

ui_checklist() {
  local title="$1" text="$2"; shift 2
  local count=$(( $# / 3 ))
  TUI_RESULT=""
  if (( count == 0 )); then return 1; fi
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then
    compute_dims
    local listh=$count
    if (( listh > 12 )); then listh=12; fi
    local h=$(( listh + 9 ))
    if (( h > TUI_H )); then h=$TUI_H; fi
    if (( h < 10 )); then h=10; fi
    if (( listh > h - 6 )); then listh=$(( h - 6 )); fi
    if (( listh < 1 )); then listh=1; fi
    local out="" rc=0 line
    new_tmp checklist || return 1
    out="$NEW_TMP_PATH"
    "$TUI_PICKER" --title "$title" --output-fd 3 --separate-output --checklist \
      "$text" "$h" "$TUI_W" "$listh" "$@" 3>"$out" 1>/dev/tty 2>/dev/tty || rc=$?
    if [[ "$rc" -ne 0 ]]; then return 1; fi
    while IFS= read -r line || [[ -n "${line:-}" ]]; do
      line="${line//\"/}"
      line="$(trim "$line")"
      [[ -n "$line" ]] || continue
      if [[ -z "$TUI_RESULT" ]]; then TUI_RESULT="$line"; else TUI_RESULT+=$'\n'"$line"; fi
    done < "$out"
    return 0
  fi
  local -a tags=() items=() states=()
  while (( $# >= 3 )); do tags+=("$1"); items+=("$2"); states+=("$3"); shift 3; done
  printf '\n== %s ==\n%s\n\n' "$title" "$text"
  local i
  for (( i=0; i<count; i++ )); do
    local mark="[ ]"
    if [[ "${states[$i]}" == "on" ]]; then mark="[x]"; fi
    printf '  %d) %s %s — %s\n' "$((i+1))" "$mark" "${tags[$i]}" "${items[$i]}"
  done
  printf 'Toggle items by number/tag (comma-separated), "all", "none", or Enter for defaults: '
  local ans=""
  if ! IFS= read -r ans; then return 1; fi
  ans="$(trim "$ans")"
  local -a chosen=()
  if [[ -z "$ans" ]]; then
    for (( i=0; i<count; i++ )); do
      if [[ "${states[$i]}" == "on" ]]; then chosen+=("${tags[$i]}"); fi
    done
  elif [[ "${ans,,}" == "all" ]]; then
    chosen=("${tags[@]}")
  elif [[ "${ans,,}" == "none" ]]; then
    chosen=()
  else
    local toks="${ans//,/ }"
    local -a arr=()
    local tok j hit
    read -ra arr <<< "$toks" || true
    for tok in ${arr[@]+"${arr[@]}"}; do
      hit=0
      if [[ "$tok" =~ ^[0-9]+$ ]] && (( tok >= 1 && tok <= count )); then
        chosen+=("${tags[$((tok-1))]}"); hit=1
      fi
      if (( hit == 0 )); then
        for (( j=0; j<count; j++ )); do
          if [[ "${tags[$j]}" == "$tok" ]]; then chosen+=("${tags[$j]}"); hit=1; break; fi
        done
      fi
      if (( hit == 0 )); then printf 'Ignoring unknown selection: %s\n' "$tok" >&2; fi
    done
  fi
  local t
  for t in ${chosen[@]+"${chosen[@]}"}; do
    if [[ -z "$TUI_RESULT" ]]; then TUI_RESULT="$t"; else TUI_RESULT+=$'\n'"$t"; fi
  done
  return 0
}

ui_radiolist() {
  local title="$1" text="$2"; shift 2
  local count=$(( $# / 3 ))
  TUI_RESULT=""
  if (( count == 0 )); then return 1; fi
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then
    compute_dims
    local listh=$count
    if (( listh > 12 )); then listh=12; fi
    local h=$(( listh + 9 ))
    if (( h > TUI_H )); then h=$TUI_H; fi
    if (( h < 10 )); then h=10; fi
    if (( listh > h - 6 )); then listh=$(( h - 6 )); fi
    if (( listh < 1 )); then listh=1; fi
    local out="" rc=0
    new_tmp radiolist || return 1
    out="$NEW_TMP_PATH"
    "$TUI_PICKER" --title "$title" --output-fd 3 --radiolist \
      "$text" "$h" "$TUI_W" "$listh" "$@" 3>"$out" 1>/dev/tty 2>/dev/tty || rc=$?
    if [[ "$rc" -ne 0 ]]; then return 1; fi
    IFS= read -r TUI_RESULT < "$out" || TUI_RESULT=""
    TUI_RESULT="${TUI_RESULT//\"/}"
    TUI_RESULT="$(trim "$TUI_RESULT")"
    if [[ -z "$TUI_RESULT" ]]; then return 1; fi
    return 0
  fi
  local -a tags=() items=() states=()
  while (( $# >= 3 )); do tags+=("$1"); items+=("$2"); states+=("$3"); shift 3; done
  printf '\n== %s ==\n%s\n\n' "$title" "$text"
  local i default_idx=1
  for (( i=0; i<count; i++ )); do
    printf '  %d) %s\n' "$((i+1))" "${items[$i]}"
    if [[ "${states[$i]}" == "on" ]]; then default_idx=$((i+1)); fi
  done
  printf 'Select [1-%d] or tag (Enter = %d, q = cancel): ' "$count" "$default_idx"
  local ans=""
  if ! IFS= read -r ans; then return 1; fi
  ans="$(trim "$ans")"
  if [[ -z "$ans" ]]; then TUI_RESULT="${tags[$((default_idx-1))]}"; return 0; fi
  case "$ans" in q|Q|quit) return 1 ;; esac
  if [[ "$ans" =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= count )); then
    TUI_RESULT="${tags[$((ans-1))]}"; return 0
  fi
  for (( i=0; i<count; i++ )); do
    if [[ "${tags[$i]}" == "$ans" ]]; then TUI_RESULT="$ans"; return 0; fi
  done
  return 1
}

ui_inputbox() {
  local title="$1" text="$2" def="${3:-}"
  TUI_RESULT=""
  if [[ "$TUI_AVAILABLE" -eq 1 ]]; then
    compute_dims
    local out="" rc=0 h=12
    new_tmp input || return 1
    out="$NEW_TMP_PATH"
    "$TUI_PICKER" --title "$title" --output-fd 3 --inputbox "$text" "$h" "$TUI_W" \
      "$def" 3>"$out" 1>/dev/tty 2>/dev/tty || rc=$?
    if [[ "$rc" -ne 0 ]]; then return 1; fi
    IFS= read -r TUI_RESULT < "$out" || TUI_RESULT=""
    return 0
  fi
  printf '\n== %s ==\n%s\n' "$title" "$text"
  if [[ -n "$def" ]]; then printf '[%s]: ' "$def"; else printf 'Value: '; fi
  local ans=""
  if ! IFS= read -r ans; then return 1; fi
  if [[ -n "$ans" ]]; then TUI_RESULT="$ans"; else TUI_RESULT="$def"; fi
  return 0
}

# ---------------------------------------------------------------------------
# Config and path resolution.
# ---------------------------------------------------------------------------
load_config() {
  CONFIG_STOCK_ISO=""
  CONFIG_OUT_ISO=""
  if [[ ! -r "$CONFIG_FILE" ]]; then return 0; fi
  local line key val
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    line="${line%$'\r'}"
    case "$line" in \#*|"") continue ;; esac
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      STOCK_ISO) CONFIG_STOCK_ISO="$val" ;;
      OUT_ISO)   CONFIG_OUT_ISO="$val" ;;
    esac
  done < "$CONFIG_FILE"
  return 0
}

save_config() {
  local stock="$1" out="$2" dir tmp
  dir="$(dirname -- "$CONFIG_FILE")"
  if ! mkdir -p -- "$dir" 2>/dev/null; then
    warn "could not create config dir $dir; settings not saved"
    return 1
  fi
  tmp="$(mktemp "$dir/.edumintation.XXXXXX")" || return 1
  TMP_FILES+=("$tmp")
  {
    printf '# Edumintation settings (written by scripts/edumintation.sh)\n'
    if [[ -n "$stock" ]]; then printf 'STOCK_ISO=%s\n' "$stock"; fi
    if [[ -n "$out" ]]; then printf 'OUT_ISO=%s\n' "$out"; fi
  } > "$tmp" || { warn "failed writing config temp file"; return 1; }
  if ! mv -f -- "$tmp" "$CONFIG_FILE"; then
    warn "failed installing config $CONFIG_FILE"
    return 1
  fi
  return 0
}

resolve_paths() {
  load_config
  if [[ -n "${STOCK_ISO:-}" ]]; then
    STOCK_PATH="$STOCK_ISO"; STOCK_SOURCE="env STOCK_ISO"
  elif [[ -n "$CONFIG_STOCK_ISO" ]]; then
    STOCK_PATH="$CONFIG_STOCK_ISO"; STOCK_SOURCE="config $CONFIG_FILE"
  else
    STOCK_PATH="$DEFAULT_STOCK_ISO"; STOCK_SOURCE="repo root"
  fi
  if [[ -n "${OUT_ISO:-}" ]]; then
    BUILT_ISO_PATH="$OUT_ISO"; BUILT_SOURCE="env OUT_ISO"
  elif [[ -n "$CONFIG_OUT_ISO" ]]; then
    BUILT_ISO_PATH="$CONFIG_OUT_ISO"; BUILT_SOURCE="config $CONFIG_FILE"
  else
    BUILT_ISO_PATH="$DEFAULT_ISO"; BUILT_SOURCE="default"
  fi
  PRESEED_USED="${PRESEED_DIR:-$PROJECT_DIR/preseed}"
  PAYLOAD_USED="${PAYLOAD_DIR:-${PAYLOAD:-$DEFAULT_PAYLOAD}}"
  STAGING_USED="${STAGING:-$PROJECT_DIR/staging}"
}

# ---------------------------------------------------------------------------
# Status collection (cheap: stat, gzip -t, command -v, findmnt, pid files).
# ---------------------------------------------------------------------------
find_mint_data_mount() {
  local mp="" cand user_name
  # Only ask findmnt for a label when a device with that label exists:
  # probing LABEL=... without it can block on optical/flaky block devices.
  if [[ -e /dev/disk/by-label/MINT_DATA ]]; then
    mp="$(timeout 2 findmnt -rn -o TARGET LABEL=MINT_DATA 2>/dev/null | head -n 1 || true)"
  fi
  if [[ -z "$mp" ]]; then
    user_name="${USER:-$(id -un)}"
    for cand in "/media/$user_name/MINT_DATA" "/run/media/$user_name/MINT_DATA" "/mnt/MINT_DATA"; do
      if [[ -d "$cand" ]]; then
        local src=""
        src="$(findmnt -rn -o SOURCE --target "$cand" 2>/dev/null | head -n 1 || true)"
        [[ -n "$src" ]] || continue
        [[ -b "$src" ]] || src="$(findmnt -rn -o SOURCE --target "$cand" --evaluate 2>/dev/null | head -n 1 || true)"
        if [[ -n "$src" && ( "$src" == /dev/disk/by-label/MINT_DATA || "$(basename -- "$src")" == *MINT_DATA* || -n "$(lsblk -dno LABEL "$src" 2>/dev/null | grep -x MINT_DATA || true)" ) ]]; then
          mp="$cand"; break
        fi
      fi
    done
  fi
  if [[ -n "$mp" ]]; then printf '%s\n' "$mp"; fi
  return 0
}

vm_pid_for() {
  local mode="$1" pidf pid comm
  pidf="$SCRATCH/mint-vm-$mode/qemu.pid"
  if [[ -s "$pidf" ]]; then
    pid="$(tr -dc '0-9' < "$pidf" 2>/dev/null || true)"
    if [[ -n "$pid" && -d "/proc/$pid" ]]; then
      comm="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
      case "$comm" in
        qemu*) printf '%s\n' "$pid"; return 0 ;;
      esac
    fi
  fi
  return 1
}

clone_script_path() {
  if [[ -f "$RETAINED_DIR/tools/replicate-usb.sh" ]]; then
    printf '%s\n' "$RETAINED_DIR/tools/replicate-usb.sh"
  elif [[ -d "$RETAINED_DIR" && -f "$SCRIPT_DIR/replicate-usb.sh" ]]; then
    # Developer mode: retained artifact present, running from the repo.
    printf '%s\n' "$SCRIPT_DIR/replicate-usb.sh"
  fi
  return 0
}

collect_status() {
  resolve_paths

  ST_STOCK_OK=0; ST_STOCK_BYTES=0
  if [[ -f "$STOCK_PATH" ]]; then
    ST_STOCK_OK=1
    ST_STOCK_BYTES="$(file_size "$STOCK_PATH")"
  fi

  ST_BUILT_OK=0; ST_BUILT_BYTES=0; ST_BUILT_MTIME=0
  if [[ -f "$BUILT_ISO_PATH" ]]; then
    ST_BUILT_OK=1
    ST_BUILT_BYTES="$(file_size "$BUILT_ISO_PATH")"
    ST_BUILT_MTIME="$(stat -c %Y -- "$BUILT_ISO_PATH" 2>/dev/null || echo 0)"
    if [[ ! "$ST_BUILT_MTIME" =~ ^[0-9]+$ ]]; then ST_BUILT_MTIME=0; fi
  fi

  ST_PAYLOAD_OK=0
  if [[ -d "$PAYLOAD_USED" ]]; then ST_PAYLOAD_OK=1; fi
  ST_APP=()
  local app
  for app in "${REQUIRED_APPS[@]}"; do
    if [[ -e "$PAYLOAD_USED/apps/$app" ]]; then ST_APP["$app"]=1; else ST_APP["$app"]=0; fi
  done
  ST_COMAPS=0
  if [[ -e "$PAYLOAD_USED/apps/comaps" ]]; then ST_COMAPS=1; fi
  ST_SHARED=0
  if [[ -d "$PAYLOAD_USED/shared" ]]; then ST_SHARED=1; fi

  ST_PKGSGZ_PATH="$PAYLOAD_USED/debs/Packages.gz"
  ST_GZIP_OK=0; ST_PKGSGZ_BYTES=0; ST_PKGSGZ_MTIME=0
  if [[ -f "$ST_PKGSGZ_PATH" ]]; then
    ST_PKGSGZ_BYTES="$(file_size "$ST_PKGSGZ_PATH")"
    ST_PKGSGZ_MTIME="$(stat -c %Y -- "$ST_PKGSGZ_PATH" 2>/dev/null || echo 0)"
    if [[ ! "$ST_PKGSGZ_MTIME" =~ ^[0-9]+$ ]]; then ST_PKGSGZ_MTIME=0; fi
    if gzip -t -- "$ST_PKGSGZ_PATH" 2>/dev/null; then ST_GZIP_OK=1; fi
  fi

  ST_STAGING_OK=0; ST_STAGING_REAL=""
  if [[ -d "$STAGING_USED" ]]; then
    ST_STAGING_OK=1
    ST_STAGING_REAL="$(realpath -e -- "$STAGING_USED" 2>/dev/null || printf '%s' "$STAGING_USED")"
  fi

  ST_MINT_MOUNT="$(find_mint_data_mount || true)"

  ST_RETAINED=0
  if [[ -d "$RETAINED_DIR" ]]; then ST_RETAINED=1; fi
  ST_CLONE_SCRIPT="$(clone_script_path || true)"

  ST_TOOL_PRESENT=()
  local t
  for t in "${STATUS_TOOLS[@]}"; do
    if command -v "$t" >/dev/null 2>&1; then ST_TOOL_PRESENT+=("$t"); fi
  done
  return 0
}

vm_status_text() {
  local mode="$1" pid="" work
  work="$SCRATCH/mint-vm-$mode"
  if pid="$(vm_pid_for "$mode")"; then
    printf '%s running (pid %s, %s)' "$mode" "$pid" "$work"
  elif [[ -d "$work" ]]; then
    printf '%s stopped (work dir present: %s)' "$mode" "$work"
  else
    printf '%s stopped (no work dir)' "$mode"
  fi
}

# Concise status summary for menu headers and after actions.
print_summary() {
  status_header
}

status_header() {
  collect_status
  local stock built payload apps_count=0 stg mint vm_short
  if (( ST_STOCK_OK )); then stock="OK ($(human_size "$ST_STOCK_BYTES"))"; else stock="MISSING ($STOCK_SOURCE)"; fi
  if (( ST_BUILT_OK )); then built="OK ($(human_size "$ST_BUILT_BYTES"))"; else built="MISSING"; fi
  local app
  for app in "${REQUIRED_APPS[@]}"; do if (( ST_APP[$app] == 1 )); then apps_count=$((apps_count+1)); fi; done
  if (( ST_PAYLOAD_OK )); then payload="OK ($apps_count/${#REQUIRED_APPS[@]} apps)"; else payload="MISSING ($PAYLOAD_USED)"; fi
  if (( ST_STAGING_OK )); then stg="OK"; else stg="MISSING"; fi
  if [[ -n "$ST_MINT_MOUNT" ]]; then mint="mounted at $ST_MINT_MOUNT"; else mint="not mounted"; fi
  local vb="stopped" vu="stopped"
  if vm_pid_for bios >/dev/null 2>&1; then vb="running"; fi
  if vm_pid_for uefi >/dev/null 2>&1; then vu="running"; fi
  vm_short="bios:$vb uefi:$vu"
  printf 'Stock ISO: %s\nBuilt ISO: %s\nPayload:   %s\nStaging: %s | MINT_DATA: %s | VM: %s\n' \
    "$stock" "$built" "$payload" "$stg" "$mint" "$vm_short"
}

print_status() {
  collect_status
  local fmt_mtime=""
  printf 'Edumintation status — %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  printf 'Repository: %s\nConfig:     %s%s\n\n' "$PROJECT_DIR" "$CONFIG_FILE" \
    "$( [[ -r "$CONFIG_FILE" ]] && printf ' (present)' || printf ' (not present)' )"

  if (( ST_STOCK_OK )); then
    printf '[OK]      Stock ISO: %s (%s) [source: %s]\n' "$STOCK_PATH" "$(human_size "$ST_STOCK_BYTES")" "$STOCK_SOURCE"
  else
    printf '[MISSING] Stock ISO: %s [source: %s]\n' "$STOCK_PATH" "$STOCK_SOURCE"
  fi

  if (( ST_BUILT_OK )); then
    printf '[OK]      Built ISO: %s (%s, mtime %s)\n' "$BUILT_ISO_PATH" "$(human_size "$ST_BUILT_BYTES")" \
      "$(date -d "@$ST_BUILT_MTIME" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$ST_BUILT_MTIME")"
  else
    printf '[MISSING] Built ISO: %s (%s)\n' "$BUILT_ISO_PATH" "$BUILT_SOURCE"
  fi

  if (( ST_PAYLOAD_OK )); then
    printf '[OK]      Payload: %s\n' "$PAYLOAD_USED"
  else
    printf '[MISSING] Payload: %s\n' "$PAYLOAD_USED"
  fi
  if [[ -f "$ST_PKGSGZ_PATH" ]]; then
    local sz="$ST_PKGSGZ_PATH" mt="$ST_PKGSGZ_MTIME" state="OK"
    if (( ST_GZIP_OK == 0 )); then state="FAIL"; fi
    printf '[%s]    debs/Packages.gz: %s, mtime %s (gzip -t %s)\n' \
      "$state" "$(human_size "$ST_PKGSGZ_BYTES")" \
      "$(date -d "@$mt" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$mt")" \
      "$( ((ST_GZIP_OK)) && printf 'passed' || printf 'failed' )"
  else
    printf '[MISSING] debs/Packages.gz: %s\n' "$ST_PKGSGZ_PATH"
  fi
  local app apps_line="" app_state
  for app in "${REQUIRED_APPS[@]}"; do
    if (( ST_APP[$app] == 1 )); then app_state="OK"; else app_state="MISSING"; fi
    apps_line+="$app:$app_state "
  done
  if (( ST_COMAPS == 1 )); then apps_line+="comaps:present(optional)"; else apps_line+="comaps:absent(optional)"; fi
  printf '[INFO]    apps/: %s\n' "$(trim "$apps_line")"
  if (( ST_SHARED == 1 )); then
    printf '[INFO]    payload/shared: present\n'
  else
    printf '[INFO]    payload/shared: absent (optional)\n'
  fi

  if (( ST_STAGING_OK )); then
    printf '[OK]      Staging: %s -> %s\n' "$STAGING_USED" "$ST_STAGING_REAL"
  elif [[ -L "$STAGING_USED" ]]; then
    printf '[FAIL]    Staging: %s -> %s (symlink target missing)\n' "$STAGING_USED" "$(readlink -- "$STAGING_USED" 2>/dev/null || true)"
  else
    printf '[MISSING] Staging: %s (create: mkdir -p staging/{files,shared,debs,apps})\n' "$STAGING_USED"
  fi

  if [[ -n "$ST_MINT_MOUNT" ]]; then
    printf '[OK]      MINT_DATA: mounted at %s\n' "$ST_MINT_MOUNT"
  else
    printf '[INFO]    MINT_DATA: not mounted (needed only for Sync changes to stick)\n'
  fi
  if (( ST_RETAINED == 1 )); then
    printf '[INFO]    /var/lib/edumintation: present\n'
  else
    printf '[INFO]    /var/lib/edumintation: absent (normal on build host)\n'
  fi
  if [[ -n "$ST_CLONE_SCRIPT" ]]; then
    printf '[OK]      Clone: available via %s\n' "$ST_CLONE_SCRIPT"
  else
    printf '[INFO]    Clone: unavailable (needs /var/lib/edumintation with tools/replicate-usb.sh)\n'
  fi

  printf '[INFO]    VM: %s\n' "$(vm_status_text bios)"
  printf '[INFO]    VM: %s\n' "$(vm_status_text uefi)"

  local present="" missing="" t p
  for t in "${STATUS_TOOLS[@]}"; do
    local found=0
    for p in ${ST_TOOL_PRESENT[@]+"${ST_TOOL_PRESENT[@]}"}; do
      if [[ "$p" == "$t" ]]; then found=1; break; fi
    done
    if (( found == 1 )); then present+="$t "; else missing+="$t "; fi
  done
  printf '[INFO]    Tools present: %s\n' "$(trim "$present")"
  if [[ -n "$missing" ]]; then
    printf '[WARN]    Tools missing: %s\n' "$(trim "$missing")"
  else
    printf '[OK]      all required tools present\n'
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Doctor / preflight.
# ---------------------------------------------------------------------------
doc_ok()   { printf '[OK] %s\n' "$*"; DOC_OK=$((DOC_OK + 1)); }
doc_warn() { printf '[WARN] %s\n' "$*"; DOC_WARN=$((DOC_WARN + 1)); }
doc_fail() { printf '[FAIL] %s\n' "$*"; DOC_FAIL=$((DOC_FAIL + 1)); }

run_doctor() {
  collect_status
  DOC_OK=0; DOC_WARN=0; DOC_FAIL=0
  printf 'Edumintation doctor / preflight — %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  printf 'Repository: %s\n\n' "$PROJECT_DIR"

  # Stock ISO.
  if (( ST_STOCK_OK )); then
    if (( ST_STOCK_BYTES > 0 )); then
      doc_ok "stock ISO: $STOCK_PATH ($(human_size "$ST_STOCK_BYTES"), source: $STOCK_SOURCE)"
    else
      doc_fail "stock ISO is empty: $STOCK_PATH; fix: replace the file or set STOCK_ISO=..."
    fi
  else
    doc_fail "stock ISO missing: $STOCK_PATH (source: $STOCK_SOURCE); fix: place linuxmint-22.3-cinnamon-64bit.iso in the repo root, set STOCK_ISO=..., or run Build ISO to save $CONFIG_FILE"
  fi

  # Preseed files.
  local pf missing_p=0
  for pf in mint.seed preinstall.sh provision.sh success.sh mint-driver-check.sh; do
    if [[ ! -f "$PRESEED_USED/$pf" ]]; then
      missing_p=$((missing_p + 1))
      doc_fail "preseed file missing: $PRESEED_USED/$pf; fix: restore it from git or set PRESEED_DIR"
    fi
  done
  if (( missing_p == 0 )); then
    doc_ok "preseed files present in $PRESEED_USED (mint.seed, preinstall.sh, provision.sh, success.sh, mint-driver-check.sh)"
  fi

  # Built ISO and preseed freshness.
  if (( ST_BUILT_OK )); then
    doc_ok "built ISO: $BUILT_ISO_PATH ($(human_size "$ST_BUILT_BYTES"), mtime $(date -d "@$ST_BUILT_MTIME" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$ST_BUILT_MTIME"))"
    local newest_sec=""
    newest_sec="$(find "$PRESEED_USED" -maxdepth 1 -type f -printf '%T@\n' 2>/dev/null | sort -nr | head -n 1 | cut -d. -f1 || true)"
    if [[ "$newest_sec" =~ ^[0-9]+$ ]] && (( newest_sec > ST_BUILT_MTIME )); then
      doc_warn "preseed/ is newer than the built ISO ($(date -d "@$newest_sec" '+%Y-%m-%d %H:%M:%S') > $(date -d "@$ST_BUILT_MTIME" '+%Y-%m-%d %H:%M:%S')); rebuild the ISO so preseed changes are baked in (Build ISO or scripts/build-iso.sh)"
    else
      doc_ok "built ISO is newer than preseed/ files (no stale preseed warning)"
    fi
  else
    doc_warn "built ISO missing: $BUILT_ISO_PATH; fix: run Build ISO (STOCK_ISO=... scripts/build-iso.sh)"
  fi

  # Payload.
  if (( ST_PAYLOAD_OK )); then
    doc_ok "payload directory: $PAYLOAD_USED"
  else
    doc_fail "payload directory missing: $PAYLOAD_USED; fix: run Fetch payload (scripts/refresh-payload.sh)"
  fi
  if [[ -f "$ST_PKGSGZ_PATH" ]]; then
    if (( ST_GZIP_OK == 1 )); then
      doc_ok "payload repo index: $ST_PKGSGZ_PATH ($(human_size "$ST_PKGSGZ_BYTES"), gzip -t passed)"
    else
      doc_fail "payload repo index is corrupt: $ST_PKGSGZ_PATH (gzip -t failed); fix: re-run Fetch payload (scripts/refresh-payload.sh)"
    fi
  else
    doc_fail "payload repo index missing: $ST_PKGSGZ_PATH; fix: run Fetch payload (scripts/refresh-payload.sh)"
  fi
  local app missing_apps=()
  for app in "${REQUIRED_APPS[@]}"; do
    if [[ ! -e "$PAYLOAD_USED/apps/$app" ]]; then missing_apps+=("$app"); fi
  done
  if (( ${#missing_apps[@]} == 0 )); then
    doc_ok "required payload apps present: ${REQUIRED_APPS[*]}"
  else
    for app in "${missing_apps[@]}"; do
      doc_warn "payload app missing: apps/$app; provisioning requires it; fix: run Fetch payload (scripts/refresh-payload.sh) after placing the app payload (Verdad AppImage in assets/ or set VERDAD_APPIMAGE=...)"
    done
  fi
  if (( ST_SHARED == 1 )); then
    doc_ok "payload/shared present"
  else
    doc_ok "payload/shared absent (optional; staging/shared is mirrored when present)"
  fi

  # Staging.
  if (( ST_STAGING_OK )); then
    doc_ok "staging resolves: $STAGING_USED -> $ST_STAGING_REAL"
  elif [[ -L "$STAGING_USED" ]]; then
    doc_warn "staging is a symlink but its target is missing: $STAGING_USED -> $(readlink -- "$STAGING_USED" 2>/dev/null || true); fix: mount the target or mkdir -p it"
  else
    doc_warn "staging missing: $STAGING_USED; fix: mkdir -p staging/{files,shared,debs,apps}"
  fi

  # MINT_DATA mount.
  if [[ -n "$ST_MINT_MOUNT" ]]; then
    doc_ok "MINT_DATA mounted at: $ST_MINT_MOUNT"
  else
    doc_warn "MINT_DATA not mounted (only needed for Sync changes to stick); fix: mount the stick by label MINT_DATA"
  fi

  # Retained artifact / cloning.
  if (( ST_RETAINED == 1 )); then
    if [[ -n "$ST_CLONE_SCRIPT" ]]; then
      doc_ok "clone available: /var/lib/edumintation present, replicator $ST_CLONE_SCRIPT"
    else
      doc_warn "/var/lib/edumintation present but no replicator found; fix: restore tools/replicate-usb.sh or keep scripts/replicate-usb.sh in the repo"
    fi
  else
    doc_ok "/var/lib/edumintation absent (normal on build host; Clone this machine is disabled here)"
  fi

  # Required tools.
  local spec tool pkg missing_tools=0
  for spec in "${REQUIRED_TOOLS[@]}"; do
    tool="${spec%%:*}"; pkg="${spec#*:}"
    if ! command -v "$tool" >/dev/null 2>&1; then
      missing_tools=$((missing_tools + 1))
      doc_fail "missing tool '$tool' (package: $pkg); fix: sudo apt-get install -y $pkg"
    fi
  done
  if (( missing_tools == 0 )); then
    doc_ok "required build tools present (${#REQUIRED_TOOLS[@]} checked)"
  fi
  if command -v whiptail >/dev/null 2>&1; then
    doc_ok "whiptail available (TUI frontend)"
  elif command -v dialog >/dev/null 2>&1; then
    doc_ok "dialog available (TUI fallback; whiptail not installed)"
  else
    doc_warn "neither whiptail nor dialog installed; TUI unavailable (plain prompts will be used); fix: sudo apt-get install -y whiptail"
  fi
  if command -v guestfish >/dev/null 2>&1; then
    doc_ok "guestfish available (test-vm check-installed)"
  else
    doc_warn "guestfish not installed (optional, needed for test-vm check-installed); fix: sudo apt-get install -y libguestfs-tools"
  fi
  if command -v dpkg-repack >/dev/null 2>&1; then
    doc_ok "dpkg-repack available (replicator repacks missing delta debs)"
  else
    doc_warn "dpkg-repack not installed (replicate-usb needs it when delta debs are missing); fix: sudo apt-get install -y dpkg-repack"
  fi

  # Free disk space on the repo filesystem.
  local avail_kb avail
  avail_kb="$(df -Pk -- "$PROJECT_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
  if [[ "$avail_kb" =~ ^[0-9]+$ ]]; then
    avail=$(( avail_kb * 1024 ))
    if (( avail >= 6 * 1024 * 1024 * 1024 )); then
      doc_ok "free space: $(human_size "$avail") on repo filesystem (>= 6 GiB recommended)"
    elif (( avail >= 2 * 1024 * 1024 * 1024 )); then
      doc_warn "free space: $(human_size "$avail") on repo filesystem (< ~6 GB+ recommended for stock ISO + built ISO + payload); fix: free disk space"
    else
      doc_fail "low disk space: $(human_size "$avail") on repo filesystem (need ~6 GB+); fix: free at least 6 GB before building/writing"
    fi
  else
    doc_warn "could not determine free space on $PROJECT_DIR with df"
  fi

  # write-usb.sh preflight expectations.
  local iso_b=0 payload_b=0 req
  if (( ST_BUILT_OK )); then iso_b="$ST_BUILT_BYTES"; fi
  if [[ -d "$PAYLOAD_USED" ]]; then payload_b="$(dir_size "$PAYLOAD_USED")"; fi
  if (( iso_b > 0 )); then
    req=$(( iso_b * 2 + payload_b + SIZE_MARGIN ))
    doc_ok "write-usb preflight: needs sudo + whole USB/removable disk, unmounted, not root disk, read-write, >= $(human_size "$req") ($req bytes = ISO + payload + ISO copy + 128 MiB; 16 GB stick floor)"
  else
    doc_warn "write-usb preflight: build the ISO first to size the target (floor = ISO + payload + ISO copy + 128 MiB; 16 GB stick floor)"
  fi

  printf '\nDoctor summary: %d OK, %d warning(s), %d failure(s)\n' "$DOC_OK" "$DOC_WARN" "$DOC_FAIL"
  if (( DOC_FAIL > 0 )); then
    printf 'Result: NOT READY (fix failures above)\n'
    return 1
  fi
  printf 'Result: READY (warnings are advisory)\n'
  return 0
}

# ---------------------------------------------------------------------------
# Disk enumeration and safe disk picker.
# ---------------------------------------------------------------------------
parse_lsblk_line() {
  DISK_F_NAME=""; DISK_F_PATH=""; DISK_F_TYPE=""; DISK_F_SIZE="0"
  DISK_F_MODEL=""; DISK_F_SERIAL=""; DISK_F_TRAN=""; DISK_F_RM="0"; DISK_F_RO="0"
  local line="$1" key val
  while [[ "$line" =~ ([A-Z_]+)=\"(([^\"\\]|\\.)*)\" ]]; do
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    case "$key" in
      NAME)   DISK_F_NAME="$val" ;;
      PATH)   DISK_F_PATH="$val" ;;
      TYPE)   DISK_F_TYPE="$val" ;;
      SIZE)   DISK_F_SIZE="$val" ;;
      MODEL)  DISK_F_MODEL="$val" ;;
      SERIAL) DISK_F_SERIAL="$val" ;;
      TRAN)   DISK_F_TRAN="$val" ;;
      RM)     DISK_F_RM="$val" ;;
      RO)     DISK_F_RO="$val" ;;
    esac
    line="${line#*"${BASH_REMATCH[0]}"}"
  done
}

read_disk_model() {
  local out
  out="$(lsblk -dno MODEL -- "$1" 2>/dev/null | head -n 1 || true)"
  trim "$out"
}

read_disk_serial() {
  local out
  out="$(lsblk -dno SERIAL -- "$1" 2>/dev/null | head -n 1 || true)"
  trim "$out"
}

compute_required_for() {
  local purpose="$1" iso_file="" payload_dir="" label=""
  if [[ "$purpose" == "clone" ]]; then
    iso_file="$(find "$RETAINED_DIR/iso" -maxdepth 1 -type f -name '*.iso' -print 2>/dev/null | LC_ALL=C sort | head -n 1 || true)"
    if [[ -z "$iso_file" ]]; then iso_file="$BUILT_ISO_PATH"; fi
    payload_dir="$RETAINED_DIR/payload"
    if [[ ! -d "$payload_dir" ]]; then payload_dir="$PAYLOAD_USED"; fi
    label="clone"
  else
    iso_file="$BUILT_ISO_PATH"
    payload_dir="$PAYLOAD_USED"
    label="write"
  fi
  local iso_b=0 payload_b=0 key
  if [[ -f "$iso_file" ]]; then iso_b="$(file_size "$iso_file")"; fi
  if [[ -d "$payload_dir" ]]; then
    key="$payload_dir"
    if [[ -z "${PICKER_DU_CACHE[$key]:-}" ]]; then
      PICKER_DU_CACHE["$key"]="$(dir_size "$payload_dir")"
    fi
    payload_b="${PICKER_DU_CACHE[$key]}"
  fi
  REQUIRED_BYTES=$(( iso_b * 2 + payload_b + SIZE_MARGIN ))
  REQUIRED_TEXT="Size floor ($label): ISO $(human_size "$iso_b") + payload $(human_size "$payload_b") + ISO copy $(human_size "$iso_b") + 128 MiB margin = $(human_size "$REQUIRED_BYTES")."
}

collect_disks() {
  DISK_ALLOWED_PATHS=()
  DISK_EXCLUDED=()
  DISK_META=()

  local root_src="" root_disk="" swaps=""
  root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
  root_src="${root_src%%\[*}"
  if [[ -n "$root_src" && -b "$root_src" ]]; then
    root_disk="$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n 1 || true)"
    if [[ -z "$root_disk" ]]; then root_disk="$(basename -- "$root_src")"; fi
    root_disk="/dev/$root_disk"
  fi
  swaps="$(swapon --show=NAME --noheadings 2>/dev/null || true)"

  local line
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    [[ -n "$line" ]] || continue
    parse_lsblk_line "$line"
    local name="${DISK_F_NAME:-}" path="${DISK_F_PATH:-}" type="${DISK_F_TYPE:-}"
    if [[ -z "$path" && -n "$name" ]]; then path="/dev/$name"; fi
    [[ -n "$path" ]] || continue
    local model serial transport removable ro size
    model="$(trim "${DISK_F_MODEL:-}")"
    serial="$(trim "${DISK_F_SERIAL:-}")"
    transport="${DISK_F_TRAN:-}"
    removable="${DISK_F_RM:-0}"
    ro="${DISK_F_RO:-0}"
    size="${DISK_F_SIZE:-0}"
    if [[ ! "$size" =~ ^[0-9]+$ ]]; then size=0; fi

    local -a reasons=()
    case "$type" in
      disk)
        case "$name" in
          loop*|zram*|ram*|nbd*|pmem*|fd*|md*)
            reasons+=("virtual/pseudo disk ($name)") ;;
          *)
            if [[ ! -b "$path" ]]; then reasons+=("not a block device"); fi
            if command -v blockdev >/dev/null 2>&1; then
              local bro
              bro="$(blockdev --getro "$path" 2>/dev/null || echo "$ro")"
              if [[ "$bro" == "1" ]]; then ro=1; fi
            fi
            if [[ "$ro" == "1" ]]; then reasons+=("read-only"); fi
            if [[ -n "$root_disk" && "$path" == "$root_disk" ]]; then
              reasons+=("host root disk")
            fi

            local mounts_raw="" mounts_non_swap="" pdev has_swap=0
            mounts_raw="$(lsblk -nrpo NAME,MOUNTPOINTS -- "$path" 2>/dev/null || true)"
            mounts_non_swap="$(awk 'NF>1 && $2!="[SWAP]" {$1=""; sub(/^[ \t]+/,""); sub(/^ +/,""); vals[++n]=$0} END {for (i=1;i<=n;i++) printf "%s%s", (i>1?";":""), vals[i]}' <<< "$mounts_raw")"
            if [[ -n "$mounts_non_swap" ]]; then
              reasons+=("mounted at $mounts_non_swap")
            fi
            if grep -q '\[SWAP\]' <<< "$mounts_raw"; then has_swap=1; fi
            if (( has_swap == 0 )); then
              while IFS= read -r pdev; do
                [[ -n "$pdev" ]] || continue
                if grep -Fxq -- "$pdev" <<< "$swaps"; then has_swap=1; break; fi
              done < <(lsblk -nrpo PATH -- "$path" 2>/dev/null || true)
            fi
            if (( has_swap == 1 )); then reasons+=("in use as swap"); fi

            if [[ "$transport" != "usb" ]] && command -v udevadm >/dev/null 2>&1; then
              local ubus
              ubus="$(udevadm info --query=property --name="$path" 2>/dev/null | sed -n 's/^ID_BUS=//p' | head -n 1 || true)"
              if [[ -n "$ubus" ]]; then transport="$ubus"; fi
            fi
            if [[ "$removable" != "1" && "$transport" != "usb" ]]; then
              reasons+=("not removable/USB (removable=$removable, transport=${transport:-unknown})")
            fi
            if (( size < REQUIRED_BYTES )); then
              reasons+=("too small ($(human_size "$size") < required $(human_size "$REQUIRED_BYTES"))")
            fi
            ;;
        esac
        ;;
      rom)  reasons+=("optical drive (type=rom)") ;;
      loop) reasons+=("loop device (type=loop)") ;;
      *)    reasons+=("not a whole disk (type=${type:-unknown})") ;;
    esac

    if (( ${#reasons[@]} == 0 )); then
      DISK_ALLOWED_PATHS+=("$path")
      DISK_META["$path"]="${size}"$'\t'"${model}"$'\t'"${serial}"$'\t'"${transport}"
    else
      local joined="" r
      for r in "${reasons[@]}"; do
        if [[ -z "$joined" ]]; then joined="$r"; else joined="$joined; $r"; fi
      done
      DISK_EXCLUDED+=("$path: $joined")
    fi
  done < <(lsblk -bdnP -o NAME,PATH,TYPE,SIZE,MODEL,SERIAL,TRAN,RM,RO 2>/dev/null || true)
}

disk_menu_item() {
  local path="$1" meta="${DISK_META[$1]:-}" size model serial tran
  IFS=$'\t' read -r size model serial tran <<< "$meta" || true
  [[ -n "$model" ]] || model="(unknown model)"
  [[ -n "$serial" ]] || serial="(no serial)"
  [[ -n "$tran" ]] || tran="?"
  printf '%-10s %s | %s | SN %s | %s' "$(human_size "${size:-0}")" "$model" "$path" "$serial" "$tran"
}

# Sets PICKED_DEVICE/PICKED_SIZE/PICKED_MODEL/PICKED_SERIAL. Returns 1 if cancelled.
pick_usb_disk() {
  local purpose="$1" title="Select USB device"
  if [[ "$purpose" == "clone" ]]; then title="Clone — select USB device"; else title="Write USB — select USB device"; fi
  PICKED_DEVICE=""
  compute_required_for "$purpose"
  collect_disks

  local excluded_text="" e
  if (( ${#DISK_EXCLUDED[@]} == 0 )); then
    excluded_text="  (none detected)"
  else
    for e in "${DISK_EXCLUDED[@]}"; do excluded_text+="  - $e"$'\n'; done
    excluded_text="${excluded_text%$'\n'}"
  fi

  local info
  info="Choose a WHOLE USB/removable disk. ALL DATA ON IT WILL BE ERASED.
$REQUIRED_TEXT

Excluded devices:
$excluded_text"

  if (( ${#DISK_ALLOWED_PATHS[@]} == 0 )); then
    ui_msgbox "$title" "No eligible USB disk found.

$info

Insert a blank USB stick (16 GB+ recommended) and retry."
    return 1
  fi

  local -a pairs=()
  local dev
  for dev in "${DISK_ALLOWED_PATHS[@]}"; do
    pairs+=("$dev" "$(disk_menu_item "$dev")")
  done
  if ! ui_menu "$title" "$info

Eligible disks (${#DISK_ALLOWED_PATHS[@]}):" "${pairs[@]}"; then
    return 1
  fi

  local choice="$TUI_RESULT" matched=""
  for dev in "${DISK_ALLOWED_PATHS[@]}"; do
    if [[ "$dev" == "$choice" ]]; then matched="$dev"; break; fi
  done
  if [[ -z "$matched" ]]; then
    ui_msgbox "$title" "Selection '$choice' is not in the eligible disk list. Nothing was done; re-run the picker."
    return 1
  fi
  local meta="${DISK_META[$matched]:-}" sz model serial tran
  IFS=$'\t' read -r sz model serial tran <<< "$meta" || true
  PICKED_DEVICE="$matched"
  PICKED_SIZE="$sz"
  PICKED_MODEL="$model"
  PICKED_SERIAL="$serial"
  PICKED_TRAN="$tran"
  return 0
}

revalidate_picked_device() {
  local purpose="$1" path="$PICKED_DEVICE"
  REVALIDATE_REASON=""
  if [[ -z "$path" || ! -b "$path" ]]; then
    REVALIDATE_REASON="$path is no longer a block device"
    return 1
  fi
  if [[ -e "/sys/class/block/$(basename -- "$path")/partition" ]]; then
    REVALIDATE_REASON="$path became a partition; pass the whole disk"
    return 1
  fi
  local size model serial
  size="$(lsblk -bdno SIZE "$path" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
  if [[ ! "$size" =~ ^[0-9]+$ ]]; then
    size="$(blockdev --getsize64 "$path" 2>/dev/null || echo 0)"
  fi
  model="$(read_disk_model "$path")"
  serial="$(read_disk_serial "$path")"
  if [[ "$size" != "$PICKED_SIZE" || "$model" != "$PICKED_MODEL" || "$serial" != "$PICKED_SERIAL" ]]; then
    REVALIDATE_REASON="device identity changed (was size=$PICKED_SIZE model='$PICKED_MODEL' serial='$PICKED_SERIAL', now size=$size model='$model' serial='$serial')"
    return 1
  fi
  compute_required_for "$purpose"
  collect_disks
  local dev
  for dev in ${DISK_ALLOWED_PATHS[@]+"${DISK_ALLOWED_PATHS[@]}"}; do
    if [[ "$dev" == "$path" ]]; then return 0; fi
  done
  local e
  for e in ${DISK_EXCLUDED[@]+"${DISK_EXCLUDED[@]}"}; do
    case "$e" in
      "$path:"*) REVALIDATE_REASON="${e#*: }"; return 1 ;;
    esac
  done
  REVALIDATE_REASON="device is no longer in the eligible list"
  return 1
}

# ---------------------------------------------------------------------------
# Actions: Build ISO, Fetch payload, Write USB, Sync, Test VM, Clone, Doctor.
# ---------------------------------------------------------------------------
action_build_iso() {
  resolve_paths
  local stock="${STOCK_ISO:-$STOCK_PATH}" source="$STOCK_SOURCE"
  local preseed="${PRESEED_DIR:-$PROJECT_DIR/preseed}"
  local out="${OUT_ISO:-$BUILT_ISO_PATH}"
  local default_in="$stock"
  while true; do
    if ! ui_inputbox "Build ISO — stock ISO" "Path to the stock Linux Mint 22.3 Cinnamon ISO.
Detected source: $source

Press Enter to use the path as shown, or edit it." "$default_in"; then
      return 0
    fi
    stock="$(trim "$TUI_RESULT")"
    case "$stock" in "~/"*) stock="$HOME/${stock#\~/}" ;; esac
    if [[ -z "$stock" || ! -f "$stock" ]]; then
      ui_msgbox "Build ISO" "Stock ISO not found:
$stock

Enter an existing file (place linuxmint-22.3-cinnamon-64bit.iso in the repo root, or set STOCK_ISO=...)."
      default_in="$stock"
      continue
    fi
    local sz
    sz="$(file_size "$stock")"
    if (( sz < 512 * 1024 * 1024 )); then
      if ! ui_yesno "Build ISO" "Warning: $stock is only $(human_size "$sz") (expected ~3 GB).
Use this file anyway?"; then
        default_in="$stock"
        continue
      fi
    fi
    break
  done

  if [[ ! -d "$preseed" ]]; then
    ui_msgbox "Build ISO" "Preseed directory not found:
$preseed"
    return 0
  fi
  if ! ui_yesno "Build ISO" "Remaster the Linux Mint ISO?

Stock ISO: $stock
Preseed:   $preseed
Output:    $out

This runs scripts/build-iso.sh and can take several minutes."; then
    return 0
  fi

  local saved_out=""
  if [[ "$(realpath -m -- "$out" 2>/dev/null || printf '%s' "$out")" != "$(realpath -m -- "$DEFAULT_ISO" 2>/dev/null || printf '%s' "$DEFAULT_ISO")" ]]; then
    saved_out="$out"
  fi
  if save_config "$stock" "$saved_out"; then
    info "saved stock ISO to $CONFIG_FILE"
    CONFIG_STOCK_ISO="$stock"
    CONFIG_OUT_ISO="$saved_out"
  fi

  local rc=0
  if run_logged "build-iso" env STOCK_ISO="$stock" PRESEED_DIR="$preseed" OUT_ISO="$out" "$SCRIPT_DIR/build-iso.sh"; then
    ui_msgbox "Build ISO" "ISO built successfully:
$out

Log: $LAST_LOG"
  else
    rc=$?
    ui_msgbox "Build ISO" "build-iso.sh failed (exit $rc).
Log: $LAST_LOG

Check the log for details, then retry."
  fi
  pause_return
  return 0
}

action_fetch_payload() {
  resolve_paths
  local iso_state="MISSING (needed only for --update-base)"
  if [[ -f "$BUILT_ISO_PATH" ]]; then iso_state="$BUILT_ISO_PATH"; fi
  local text
  text="Build/refresh the offline payload in:
  $PAYLOAD_USED

Needs internet on this build host. Built ISO: $iso_state

Select optional flags (Space toggles, Enter accepts):"
  if ! ui_checklist "Fetch payload" "$text" \
      "skip-apps" "Basic repo-only build (--skip-apps; skips FreeCAD/PrusaSlicer/Calibre/Verdad)" "off" \
      "skip-files" "Skip ~/.sword copy into payload/files (--skip-files)" "off" \
      "update-base" "Download newer base package versions (--update-base; needs built ISO)" "off"; then
    return 0
  fi
  local sel="$TUI_RESULT" skip_apps=0 skip_files=0 update_base=0 line
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    [[ -n "$line" ]] || continue
    case "$line" in
      skip-apps) skip_apps=1 ;;
      skip-files) skip_files=1 ;;
      update-base) update_base=1 ;;
    esac
  done <<< "$sel"

  if ! ui_inputbox "Fetch payload — extra packages" "Optional extra APT package names (space or comma separated).
Leave empty for none, or cancel to use none." ""; then
    TUI_RESULT=""
  fi
  local extras_raw="${TUI_RESULT:-}" extra_pkgs=() p
  extras_raw="${extras_raw//,/ }"
  local -a extras=()
  read -ra extras <<< "$extras_raw" || true
  for p in ${extras[@]+"${extras[@]}"}; do
    [[ -n "$p" ]] || continue
    if [[ ! "$p" =~ ^[a-z0-9][a-z0-9+.-]*$ ]]; then
      ui_msgbox "Fetch payload" "Invalid package name: $p
Use lowercase APT package names only."
      return 0
    fi
    extra_pkgs+=("$p")
  done

  if (( update_base == 1 )) && [[ ! -f "$BUILT_ISO_PATH" ]]; then
    ui_msgbox "Fetch payload" "--update-base requires the built ISO first:
$BUILT_ISO_PATH

Build the ISO, or uncheck update-base."
    return 0
  fi

  local -a cmd=("$SCRIPT_DIR/refresh-payload.sh" --payload "$PAYLOAD_USED")
  if (( skip_apps == 1 )); then cmd+=(--skip-apps); fi
  if (( skip_files == 1 )); then cmd+=(--skip-files); fi
  if (( update_base == 1 )); then cmd+=(--update-base --iso "$BUILT_ISO_PATH"); fi
  if (( ${#extra_pkgs[@]} > 0 )); then cmd+=("${extra_pkgs[@]}"); fi
  local flags=""
  if (( skip_apps == 1 )); then flags+=" --skip-apps"; fi
  if (( skip_files == 1 )); then flags+=" --skip-files"; fi
  if (( update_base == 1 )); then flags+=" --update-base"; fi
  if [[ -z "$flags" ]]; then flags="(none)"; fi
  if ! ui_yesno "Fetch payload" "Run refresh-payload.sh?

Flags:$flags
Extra packages: ${extra_pkgs[*]:-none}
Payload dir: $PAYLOAD_USED
Built ISO:   $( ((update_base == 1)) && printf '%s' "$BUILT_ISO_PATH" || printf 'not needed' )

This downloads .debs, apps and files and can take a while."; then
    return 0
  fi

  local rc=0
  if run_logged "refresh-payload" "${cmd[@]}"; then
    ui_msgbox "Fetch payload" "Payload refresh finished.
Payload: $PAYLOAD_USED
Log: $LAST_LOG"
  else
    rc=$?
    ui_msgbox "Fetch payload" "refresh-payload.sh failed (exit $rc).
Log: $LAST_LOG

Check the log for a missing Verdad AppImage (place verdad-VERSION-Linux-x86_64.AppImage in assets/ or set VERDAD_APPIMAGE) or network problems."
  fi
  pause_return
  return 0
}

# Mirror write-usb.sh's stale-artifact detection exactly (same PRESEED_DIR
# resolution: PRESEED_DIR/PRESEED_USED, default <repo>/preseed), so the TUI
# only passes --yes when write-usb will find nothing stale to confirm.
# Fills STALE_WRITE_ARTIFACTS; returns 0 when at least one artifact is stale.
STALE_WRITE_ARTIFACTS=()
stale_write_artifacts() {
  STALE_WRITE_ARTIFACTS=()
  local iso="$1" payload="$2" f
  local preseed="${PRESEED_DIR:-${PRESEED_USED:-$PROJECT_DIR/preseed}}"
  if [[ -f "$iso" && -d "$preseed" ]]; then
    while IFS= read -r f; do
      if [[ -n "$f" ]]; then STALE_WRITE_ARTIFACTS+=("preseed file newer than ISO: $f"); fi
    done < <(find "$preseed" -type f -newer "$iso" -print 2>/dev/null | LC_ALL=C sort)
  fi
  if [[ -f "$PROJECT_DIR/config/packages.list" \
      && -f "$payload/debs/Packages.gz" \
      && "$PROJECT_DIR/config/packages.list" -nt "$payload/debs/Packages.gz" ]]; then
    STALE_WRITE_ARTIFACTS+=("config/packages.list is newer than $payload/debs/Packages.gz (run scripts/refresh-payload.sh)")
  fi
  (( ${#STALE_WRITE_ARTIFACTS[@]} > 0 ))
}

action_write_usb() {
  resolve_paths
  if [[ ! -f "$BUILT_ISO_PATH" ]]; then
    ui_msgbox "Write USB" "Built ISO not found:
$BUILT_ISO_PATH

Build the ISO first (Build remastered ISO)."
    return 0
  fi
  local iso="$BUILT_ISO_PATH" payload="$PAYLOAD_USED"
  if [[ ! -d "$payload" ]]; then
    ui_msgbox "Write USB" "Payload directory not found:
$payload

Run Fetch payload first."
    return 0
  fi
  if ! pick_usb_disk write; then return 0; fi
  local dev="$PICKED_DEVICE" model="$PICKED_MODEL" serial="$PICKED_SERIAL"
  if [[ -z "$model" ]]; then model="(unknown model)"; fi
  if [[ -z "$serial" ]]; then serial="(no serial)"; fi

  local warn_msg
  warn_msg="DESTRUCTIVE: erase all data on $dev?

Device: $dev
Size:   $(human_size "$PICKED_SIZE")
Model:  $model
Serial: $serial

Will write:
  ISO:     $iso
  Payload: $payload

All partitions and any existing MINT_DATA on this device will be destroyed."
  if ! ui_yesno "Write USB — confirm device (1/2)" "$warn_msg"; then return 0; fi

  if ! ui_inputbox "Write USB — final confirmation (2/2)" "Type ERASE (uppercase) to permanently destroy all data on:

  $dev
  $model | $serial | $(human_size "$PICKED_SIZE")" ""; then
    return 0
  fi
  if [[ "$TUI_RESULT" != "ERASE" ]]; then
    ui_msgbox "Write USB" "Confirmation did not match ERASE; aborted. Nothing was written."
    return 0
  fi

  if ! revalidate_picked_device write; then
    ui_msgbox "Write USB" "Device revalidation failed before launch:
$REVALIDATE_REASON

Aborted. Re-plug the stick and re-select the disk."
    return 0
  fi

  local -a args=(--device "$dev")
  local preseed="${PRESEED_DIR:-${PRESEED_USED:-$PROJECT_DIR/preseed}}"
  if stale_write_artifacts "$iso" "$payload"; then
    local stale_msg="Stale build artifacts detected before writing:
"
    local stale_item
    for stale_item in "${STALE_WRITE_ARTIFACTS[@]}"; do
      stale_msg+="  - $stale_item
"
    done
    stale_msg+="
write-usb.sh re-checks the same preseed ($preseed) and payload artifacts; without --yes it will warn about these stale artifacts and require confirmation before writing (or refuse if stdin is not a TTY). Rebuild the ISO/payload first to use fresh artifacts."
    ui_msgbox "Write USB — stale build artifacts" "$stale_msg"
    # Do not pass --yes: write-usb.sh must not silently bypass its stale gate.
  else
    # The TUI already confirmed the exact device; skip write-usb.sh's own erase
    # prompts only when there are no stale artifacts to confirm.
    args+=(--yes)
  fi
  local iso_canon payload_canon default_iso_canon default_payload_canon
  iso_canon="$(realpath -m -- "$iso" 2>/dev/null || printf '%s' "$iso")"
  payload_canon="$(realpath -m -- "$payload" 2>/dev/null || printf '%s' "$payload")"
  default_iso_canon="$(realpath -m -- "$DEFAULT_ISO" 2>/dev/null || printf '%s' "$DEFAULT_ISO")"
  default_payload_canon="$(realpath -m -- "$DEFAULT_PAYLOAD" 2>/dev/null || printf '%s' "$DEFAULT_PAYLOAD")"
  if [[ "$iso_canon" != "$default_iso_canon" ]]; then args+=(--iso "$iso"); fi
  if [[ "$payload_canon" != "$default_payload_canon" ]]; then args+=(--payload "$payload"); fi

  local rc=0
  local -a write_cmd=(env PRESEED_DIR="$preseed" "$SCRIPT_DIR/write-usb.sh" "${args[@]}")
  if [[ "$(id -u)" -ne 0 ]]; then write_cmd=(sudo "${write_cmd[@]}"); fi
  if run_logged "write-usb" "${write_cmd[@]}"; then
    ui_msgbox "Write USB" "Done: stick written on $dev.

Log: $LAST_LOG

Re-read the partition table and verify MINT_DATA (ISO names, debs/Packages.gz, apps, files, shared, tools)."
  else
    rc=$?
    ui_msgbox "Write USB" "write-usb.sh failed (exit $rc).
Log: $LAST_LOG

Inspect the log; the device may be partially written. Re-run write-usb.sh after fixing the cause."
  fi
  pause_return
  return 0
}

action_sync_stick() {
  resolve_paths
  local mount=""
  mount="$(find_mint_data_mount || true)"
  local -a dry_cmd=("$SCRIPT_DIR/sync-to-stick.sh" --dry-run)
  if [[ -n "$mount" ]]; then dry_cmd+=(--mount "$mount"); fi
  local out="" rc=0
  new_tmp sync-dryrun || return 0
  out="$NEW_TMP_PATH"
  "${dry_cmd[@]}" >"$out" 2>&1 || rc=$?
  ui_textbox_file "Sync changes — dry-run" "$out"
  if (( rc != 0 )); then
    ui_msgbox "Sync changes" "sync-to-stick.sh --dry-run failed (exit $rc).

See the dry-run output above (or terminal). Check that MINT_DATA is mounted and staging exists.
Mount tip: udisksctl mount -b /dev/disk/by-label/MINT_DATA"
    pause_return
    return 0
  fi
  local target_desc="${mount:-detected by sync-to-stick.sh}"
  if ! ui_yesno "Sync changes to stick" "Dry-run succeeded. Proceed to sync staging/ into MINT_DATA in place?

MINT_DATA: $target_desc
Staging:   $STAGING_USED

Existing files on the stick may be overwritten or deleted (see dry-run). No ISO reflash; runs sync-to-stick.sh directly (no extra sudo)."; then
    return 0
  fi
  local -a cmd=("$SCRIPT_DIR/sync-to-stick.sh" --yes)
  if [[ -n "$mount" ]]; then cmd+=(--mount "$mount"); fi
  if run_logged "sync-to-stick" "${cmd[@]}"; then
    ui_msgbox "Sync changes" "Sync finished.

Log: $LAST_LOG"
  else
    rc=$?
    ui_msgbox "Sync changes" "sync-to-stick.sh failed (exit $rc).
Log: $LAST_LOG"
  fi
  pause_return
  return 0
}

choose_vm_mode() {
  local title="$1"
  if ! ui_radiolist "$title" "Select firmware mode:" \
      "bios" "BIOS (default QEMU firmware)" "on" \
      "uefi" "UEFI (OVMF firmware)" "off"; then
    return 1
  fi
  return 0
}

action_test_vm() {
  resolve_paths
  while true; do
    local iso_state="MISSING ($BUILT_ISO_PATH)"
    if [[ -f "$BUILT_ISO_PATH" ]]; then iso_state="$BUILT_ISO_PATH"; fi
    local header
    header="Built ISO: $iso_state
VM state: $(vm_status_text bios); $(vm_status_text uefi)

Pick a VM action. Start/clean can delete VM disks only after confirmation.
Note: test-vm.sh runs QEMU/KVM offline; it does not touch real USB devices."
    if ! ui_menu "Test in VM (QEMU/KVM)" "$header" \
        "bios-fresh" "Start BIOS VM — fresh disks (deletes prior bios VM disks)" \
        "bios" "Start BIOS VM — existing disks" \
        "uefi-fresh" "Start UEFI VM — fresh disks (deletes prior uefi VM disks)" \
        "uefi" "Start UEFI VM — existing disks" \
        "status" "Show VM status (BIOS and UEFI)" \
        "screenshot" "Save a screenshot of a running VM" \
        "stop" "Stop a running VM" \
        "clean" "Clean: stop VM and delete its work directory/disks" \
        "back" "Back to main menu"; then
      return 0
    fi
    local choice="$TUI_RESULT" mode="" rc=0
    case "$choice" in
      back) return 0 ;;
      bios-fresh|bios|uefi-fresh|uefi)
        mode="bios"
        if [[ "$choice" == *uefi* ]]; then mode="uefi"; fi
        if [[ ! -f "$BUILT_ISO_PATH" ]]; then
          ui_msgbox "Test in VM" "Built ISO missing:
$BUILT_ISO_PATH

Build the ISO first."
          continue
        fi
        local -a cmd=("$SCRIPT_DIR/test-vm.sh" start --mode "$mode" --iso "$BUILT_ISO_PATH" --payload "$PAYLOAD_USED")
        if [[ "$choice" == *-fresh ]]; then
          if ! ui_yesno "Test in VM — fresh start" "Start $mode VM with --fresh?

This DELETES existing VM target disks and MINT_DATA image for mode '$mode' under:
  $SCRATCH/mint-vm-$mode

Then it boots the remastered ISO offline."; then
            continue
          fi
          cmd+=(--fresh --yes)
        fi
        if run_logged "test-vm-start-$mode" "${cmd[@]}"; then
          ui_msgbox "Test in VM" "VM start requested ($mode).
Log: $LAST_LOG

Use status and screenshot (or test-vm.sh key/type/hmp on the console)."
        else
          rc=$?
          ui_msgbox "Test in VM" "test-vm.sh start failed (exit $rc).
Log: $LAST_LOG"
        fi
        pause_return
        ;;
      status)
        local out=""
        new_tmp vm-status || continue
        out="$NEW_TMP_PATH"
        {
          printf '=== BIOS ===\n'
          "$SCRIPT_DIR/test-vm.sh" status --mode bios 2>&1 || true
          printf '\n=== UEFI ===\n'
          "$SCRIPT_DIR/test-vm.sh" status --mode uefi 2>&1 || true
        } > "$out"
        ui_textbox_file "VM status" "$out"
        pause_return
        ;;
      screenshot)
        if ! choose_vm_mode "Screenshot — firmware mode"; then continue; fi
        mode="$TUI_RESULT"
        if run_logged "test-vm-screenshot-$mode" "$SCRIPT_DIR/test-vm.sh" screenshot --mode "$mode"; then
          ui_msgbox "Test in VM" "Screenshot command finished ($mode).
Log: $LAST_LOG

The PNG path is printed in the output/log."
        else
          rc=$?
          ui_msgbox "Test in VM" "Screenshot failed (exit $rc; is the $mode VM running?).
Log: $LAST_LOG"
        fi
        pause_return
        ;;
      stop)
        if ! choose_vm_mode "Stop VM — firmware mode"; then continue; fi
        mode="$TUI_RESULT"
        if run_logged "test-vm-stop-$mode" "$SCRIPT_DIR/test-vm.sh" stop --mode "$mode"; then
          ui_msgbox "Test in VM" "Stopped $mode VM.
Log: $LAST_LOG"
        else
          rc=$?
          ui_msgbox "Test in VM" "Stop failed (exit $rc).
Log: $LAST_LOG"
        fi
        pause_return
        ;;
      clean)
        if ! choose_vm_mode "Clean VM — firmware mode"; then continue; fi
        mode="$TUI_RESULT"
        if ! ui_yesno "Test in VM — clean" "Stop the $mode VM and DELETE its work directory?

This permanently removes VM disks and scratch state under:
  $SCRATCH/mint-vm-$mode

Only VM scratch files are deleted; real disks and USB sticks are untouched."; then
          continue
        fi
        if run_logged "test-vm-clean-$mode" "$SCRIPT_DIR/test-vm.sh" clean --mode "$mode" --yes; then
          ui_msgbox "Test in VM" "Cleaned $mode VM work directory.
Log: $LAST_LOG"
        else
          rc=$?
          ui_msgbox "Test in VM" "Clean failed (exit $rc).
Log: $LAST_LOG"
        fi
        pause_return
        ;;
    esac
  done
}

action_clone() {
  resolve_paths
  local script
  script="$(clone_script_path || true)"
  if [[ -z "$script" ]]; then
    ui_msgbox "Clone this machine" "Replicator not available.

Clone requires the retained deployment at /var/lib/edumintation
(with tools/replicate-usb.sh), or that directory present in developer
mode with scripts/replicate-usb.sh in this repository."
    return 0
  fi
  if [[ ! -f "$script" ]]; then
    ui_msgbox "Clone this machine" "Replicator script not found:
$script"
    return 0
  fi
  if ! pick_usb_disk clone; then return 0; fi
  local dev="$PICKED_DEVICE" model="$PICKED_MODEL" serial="$PICKED_SERIAL"
  if [[ -z "$model" ]]; then model="(unknown model)"; fi
  if [[ -z "$serial" ]]; then serial="(no serial)"; fi
  if ! ui_menu "Clone this machine — package mode" "Replicator: $script
Device: $dev
$(disk_menu_item "$dev")

Choose how replicate-usb.sh selects extra installed packages.
Base deployment packages are never upgraded; delta packages are checked for
offline installability by the replicator." \
      "interactive" "Interactive: replicate-usb runs its own package chooser (and its own write confirmation)" \
      "all" "All available delta packages (--all-packages --yes), including hardware drivers"; then
    return 0
  fi
  local mode="$TUI_RESULT"
  local -a args=(--device "$dev")
  if [[ "$mode" == "all" ]]; then
    if ! ui_yesno "Clone — confirm all packages" "DESTRUCTIVE: clone this machine to $dev and erase all data on it?

Device: $dev
Size:   $(human_size "$PICKED_SIZE")
Model:  $model
Serial: $serial

Mode: ALL available delta packages (--all-packages --yes), INCLUDING hardware drivers/firmware.
The replicator will not show its own package chooser or erase prompt when --yes is passed.
The retained artifact at /var/lib/edumintation is verified and NOT modified."; then
      return 0
    fi
    args+=(--all-packages --yes)
    if ! revalidate_picked_device clone; then
      ui_msgbox "Clone this machine" "Device revalidation failed before launch:
$REVALIDATE_REASON

Aborted."
      return 0
    fi
  else
    if ! ui_yesno "Clone — confirm device" "Clone this machine's deployed setup to $dev?

Device: $dev
Size:   $(human_size "$PICKED_SIZE")
Model:  $model
Serial: $serial

DESTRUCTIVE: ALL DATA on $dev will be erased.
Mode: interactive — replicate-usb.sh will show its own package chooser and ask its own write confirmation on the terminal next."; then
      return 0
    fi
    if ! revalidate_picked_device clone; then
      ui_msgbox "Clone this machine" "Device revalidation failed before launch:
$REVALIDATE_REASON

Aborted."
      return 0
    fi
  fi
  local rc=0 run_fn=run_logged
  if [[ "$mode" == "interactive" ]]; then
    # replicate-usb's chooser/confirmation needs a real TTY; run_logged's
    # tee pipeline breaks that, so run this mode directly on the terminal.
    run_fn=run_tty
  fi
  local -a clone_cmd=("$script" "${args[@]}")
  if [[ "$(id -u)" -ne 0 ]]; then clone_cmd=(sudo "${clone_cmd[@]}"); fi
  if "$run_fn" "clone-setup" "${clone_cmd[@]}"; then
    ui_msgbox "Clone this machine" "Clone finished on $dev.

Log: $LAST_LOG"
  else
    rc=$?
    ui_msgbox "Clone this machine" "replicate-usb.sh failed (exit $rc).
Log: $LAST_LOG"
  fi
  pause_return
  return 0
}

action_doctor() {
  local out="" rc=0
  new_tmp doctor || return 0
  out="$NEW_TMP_PATH"
  run_doctor > "$out" 2>&1 || rc=$?
  ui_textbox_file "Doctor / preflight" "$out"
  pause_return
  return 0
}

# ---------------------------------------------------------------------------
# Menus and dispatch.
# ---------------------------------------------------------------------------
menu_pairs() {
  # Echo pairs via global array to avoid subshell loss.
  MAIN_PAIRS=(
    "build" "Build remastered ISO — remaster stock Mint 22.3 ISO with preseed/"
    "fetch" "Fetch offline payload — download APT repo, apps, files (~1.7 GB)"
    "write" "Write USB stick — DESTRUCTIVE: erase a whole USB disk, write ISO + MINT_DATA"
    "sync" "Sync changes to stick — copy staging/ changes into mounted MINT_DATA (no extra sudo)"
    "vm" "Test in VM (QEMU/KVM) — start/stop BIOS/UEFI VM, status, screenshot, clean"
  )
  if clone_script_available_quiet; then
    MAIN_PAIRS+=("clone" "Clone this machine — replicate this installed setup onto a USB stick")
  fi
  MAIN_PAIRS+=(
    "doctor" "Doctor / preflight — check tools, payload, ISO freshness, disk space"
    "quit" "Quit"
  )
}

clone_script_available_quiet() {
  local s
  s="$(clone_script_path || true)"
  [[ -n "$s" ]]
}

dispatch_action() {
  case "$1" in
    build)  action_build_iso ;;
    fetch)  action_fetch_payload ;;
    write)  action_write_usb ;;
    sync)   action_sync_stick ;;
    vm)     action_test_vm ;;
    clone)  action_clone ;;
    doctor) action_doctor ;;
    quit)   return 1 ;;
    *)      return 0 ;;
  esac
  return 0
}

run_plain_main() {
  if [[ "$NO_TUI" -eq 1 ]]; then
    info "using plain numbered-prompt menu (--no-tui)"
  else
    info "TUI unavailable (needs TTY, TERM!=dumb, whiptail/dialog); using plain menu"
  fi
  local -a MAIN_PAIRS=()
  local header
  while true; do
    header="$(print_summary)"
    menu_pairs
    if ! ui_menu "Edumintation — Mint 22.3 autoinstaller" "Status:
$header

Select an action:" "${MAIN_PAIRS[@]}"; then
      printf 'Bye.\n'
      return 0
    fi
    if ! dispatch_action "$TUI_RESULT"; then
      printf 'Bye.\n'
      return 0
    fi
  done
}

run_tui_main() {
  local -a MAIN_PAIRS=()
  local header
  while true; do
    header="$(print_summary)"
    menu_pairs
    if ! ui_menu "Edumintation — Mint 22.3 autoinstaller" "$header

Select an action:" "${MAIN_PAIRS[@]}"; then
      return 0
    fi
    if ! dispatch_action "$TUI_RESULT"; then
      return 0
    fi
  done
}

usage() {
  cat <<EOF
Usage: $(basename -- "$0") [command]

Unified terminal UI for the Edumintation Linux Mint 22.3 autoinstaller.

Commands:
  (none)          Interactive TUI (requires root; whiptail, else dialog, else plain menu)
  --no-tui        Plain numbered-prompt menus (requires root; TTY optional)
  status          Plain-text status dashboard, non-interactive (exit 0)
  doctor          Preflight report with [OK]/[WARN]/[FAIL] lines
                  (exit 0 if no failures, else 1)
  -h, --help      Show this help and exit

Interactive actions:
  Build remastered ISO     Guided stock ISO prompt; runs scripts/build-iso.sh
                           with STOCK_ISO/PRESEED_DIR/OUT_ISO
  Fetch offline payload    Guided --skip-apps/--skip-files/--update-base flags
                           and optional extra packages; runs refresh-payload.sh
  Write USB stick          Safe whole-USB disk picker + two-step erase
                           confirmation; write-usb.sh --device ... (--yes only
                           when there is no stale ISO/payload warning)
  Sync changes to stick    Shows sync-to-stick.sh --dry-run, confirms, runs directly
  Test in VM (QEMU/KVM)    start bios/uefi fresh/existing, status, screenshot,
                           stop, clean (confirmed); calls scripts/test-vm.sh
  Clone this machine       Only if /var/lib/edumintation is present (tools
                           replicator or repo developer mode); safe disk picker,
                           interactive or --all-packages mode; replicate-usb.sh
  Doctor / preflight       Same report as the doctor subcommand
  Quit                     Exit

The interactive TUI must run as root (e.g. sudo scripts/edumintation.sh); it
reads the root-owned /var/lib/edumintation artifact for Clone and runs
write-usb.sh / replicate-usb.sh directly. Non-interactive status and doctor
helpers also work as your normal user. Default state paths use the passwd home
of the effective user (root's /root when run as root, even if HOME was
preserved by sudo -E or env_keep); as a normal user your HOME is used.
Long actions are logged under:
  $LOG_DIR
Config file:
  $CONFIG_FILE
Stock ISO detection order: env STOCK_ISO, $CONFIG_FILE, repo root
  $DEFAULT_STOCK_ISO
Env overrides: STOCK_ISO, CONFIG_FILE, EDUMINTATION_CONFIG, LOG_DIR,
               XDG_CACHE_HOME, SCRATCH, PRESEED_DIR, OUT_ISO,
               PAYLOAD_DIR/PAYLOAD, STAGING, VERDAD_APPIMAGE (passed through to
               refresh-payload.sh), TMPDIR, EDUMINTATION_USB_LOCK_DIR (passed
               to write-usb.sh/sync-to-stick.sh), EDUMINTATION_USB_LOCK
               (legacy lock alias).
EOF
}

main() {
  case "${1:-}" in
    "")        CMD="interactive" ;;
    status)    CMD="status"; shift ;;
    doctor)    CMD="doctor"; shift ;;
    -h|--help|help) usage; exit 0 ;;
    --no-tui)  NO_TUI=1; CMD="interactive"; shift ;;
    *)
      err "unknown command: $1 (try --help)"
      usage >&2
      exit 2
      ;;
  esac
  if (( $# > 0 )); then
    err "unexpected argument: $1 (try --help)"
    usage >&2
    exit 2
  fi
  case "$CMD" in
    status)
      print_status
      exit 0
      ;;
    doctor)
      local rc=0
      run_doctor || rc=$?
      exit "$rc"
      ;;
    interactive)
      if [[ "$(id -u)" -ne 0 ]]; then
        err "the interactive TUI requires root (Clone reads /var/lib/edumintation; Write USB/Clone need root); re-run with sudo."
        local -a hint=(sudo "$0")
        if (( NO_TUI == 1 )); then hint+=(--no-tui); fi
        printf 'Run:' >&2
        printf ' %q' "${hint[@]}" >&2
        printf '\n' >&2
        printf 'Non-interactive helpers (status, doctor) still work without root.\n' >&2
        exit 1
      fi
      resolve_paths
      detect_tui
      if (( TUI_AVAILABLE == 1 )); then
        run_tui_main
      else
        run_plain_main
      fi
      ;;
  esac
}

# Only run main when executed (not when sourced).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
