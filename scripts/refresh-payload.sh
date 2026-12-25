#!/usr/bin/env bash
#
# Refresh the offline MINT_DATA payload for the Linux Mint 22.3 autoinstall.
#
#   - Resolves and downloads the full APT dependency closure for the packages
#     in config/packages.list (plus any extra packages or dropped .debs) into
#     payload/debs/ using a throwaway, root-less APT state on this build host.
#   - Regenerates payload/debs/Packages.gz with dpkg-scanpackages.
#   - Downloads the latest stable FreeCAD x86_64 AppImage, the pinned
#     PrusaSlicer 2.8.1 official AppImage, the Calibre x86_64 tarball, and the
#     pinned OpenRocket 24.12 Linux bundle (repacked as a tar.gz) into
#     payload/apps/, with README files recording URL/version/sha256.
#   - Stages the Verdad AppImage (no release zip required) into
#     payload/apps/verdad/ with a README recording file/sha256/source and
#     install destinations.
#   - Mirrors ~/.sword into payload/files/.sword/ when present.
#   - Creates payload/shared/ and mirrors staging/shared/ into it when present
#     (existing payload/shared/ contents are preserved when staging/shared is
#     absent).
#   - With --update-base, builds the build-time base-upgrade set: extracts the
#     ISO's filesystem.manifest (minus filesystem.manifest-remove), resolves
#     newer repo candidates in the throwaway APT state, downloads them (plus
#     dependencies) into payload/debs/ and writes payload/base-updates.tsv.
#
# Safe to re-run; existing downloads are reused and Packages.gz is rebuilt.
#
# Usage:
#   scripts/refresh-payload.sh [options] [extra-package ...]
#
# Options:
#   --deb PATH      Add a local .deb to payload/debs and pull its missing deps.
#                   May be given more than once.
#   --payload DIR   Write the payload to DIR (alias for PAYLOAD_DIR=DIR).
#   --skip-apps     Skip FreeCAD/PrusaSlicer/Calibre/Verdad/OpenRocket downloads
#                   (APT repo only). WARNING: provisioning requires all five app
#                   payloads and will fail at install time unless payload/apps
#                   already contains them.
#   --skip-files    Skip copying ~/.sword.
#   --update-base   Download newer repo versions of the ISO base packages into
#                   payload/debs/ and record them in payload/base-updates.tsv.
#                   Needs xorriso and the ISO. Kernel/boot-chain packages
#                   (linux-image*, linux-modules*, linux-headers*,
#                   linux-generic*, linux-signed*, grub*, shim*) are excluded.
#   --iso PATH      Installer ISO for --update-base
#                   (default: <repo>/out/linuxmint-22.3-autoinstall.iso)
#   -h, --help      Show this help.
#
# Environment overrides:
#   CONFIG_FILE=...      Package list file (default: <repo>/config/packages.list)
#   PAYLOAD_DIR=...      Payload output directory (default: <repo>/payload)
#   SCRATCH_DIR=...      Scratch/cache directory (default: ~/.cache/mint-autoinstall)
#   APT_STATE=...        Throwaway APT state directory (default: $SCRATCH_DIR/mint-payload-apt)
#   SWORD_SRC=...        SWORD data source directory (default: ~/.sword; when run
#                        as root/sudo this is root's home unless set explicitly)
#   VERDAD_APPIMAGE=...  Verdad AppImage file path (must exist, be a valid ELF
#                        AppImage, and live outside the payload destination).
#                        When unset, the script looks for
#                        verdad-*-Linux-x86_64.AppImage in assets/, then
#                        staging/appimage/verdad/. An existing
#                        payload/apps/verdad/ is never used as a source.
#   ISO=...              Installer ISO for --update-base
#                        (default: <repo>/out/linuxmint-22.3-autoinstall.iso)
#
# If no Verdad AppImage is found the script fails before any APT work: place
# verdad-VERSION-Linux-x86_64.AppImage in assets/ or set VERDAD_APPIMAGE.
#
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$PROJECT_DIR/config/packages.list}"
PAYLOAD_DIR="${PAYLOAD_DIR:-$PROJECT_DIR/payload}"
SCRATCH_DIR="${SCRATCH_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/mint-autoinstall}"
APT_STATE="${APT_STATE:-$SCRATCH_DIR/mint-payload-apt}"
VERDAD_APPIMAGE="${VERDAD_APPIMAGE:-}"
ISO_FILE="${ISO:-$PROJECT_DIR/out/linuxmint-22.3-autoinstall.iso}"

FREECAD_API="https://api.github.com/repos/FreeCAD/FreeCAD/releases/latest"
PRUSA_API="https://api.github.com/repos/prusa3d/PrusaSlicer/releases/tags/version_2.8.1"
PRUSA_VERSION="2.8.1"
PRUSA_ASSET="PrusaSlicer-2.8.1+linux-x64-newer-distros-GTK3-202409181416.AppImage"
CALIBRE_DIST_URL="https://calibre-ebook.com/dist/linux-x86_64"
OPENROCKET_VERSION="24.12"
OPENROCKET_ASSET="OpenRocket-24.12-installer-Linux-x86_64.sh"
OPENROCKET_URL="https://github.com/openrocket/openrocket/releases/download/release-24.12/OpenRocket-24.12-installer-Linux-x86_64.sh"
OPENROCKET_TARBALL="OpenRocket-24.12-linux-x86_64.tar.gz"

EXTRA_DEBS=()
EXTRA_PKGS=()
SKIP_APPS=0
SKIP_FILES=0
UPDATE_BASE=0

log()  { printf 'refresh-payload: %s\n' "$*"; }
warn() { printf 'refresh-payload: WARNING: %s\n' "$*" >&2; }
die()  { printf 'refresh-payload: ERROR: %s\n' "$*" >&2; exit 1; }
die_usage() { printf 'refresh-payload: ERROR: %s\n' "$*" >&2; usage >&2; exit 2; }
sha256_of() { sha256sum -- "$1" | awk '{print $1}'; }

# ---------------------------------------------------------------------------
# Temporary-file cleanup and atomic-copy helpers.
# ---------------------------------------------------------------------------
CLEANUP_PATHS=()
register_cleanup_path() {
  local p="$1"
  if [[ -n "$p" ]]; then
    CLEANUP_PATHS+=("$p")
  fi
}

cleanup_paths() {
  local p
  if ((${#CLEANUP_PATHS[@]})); then
    for p in "${CLEANUP_PATHS[@]}"; do
      if [[ -n "$p" ]]; then
        rm -rf -- "$p" 2>/dev/null || true
      fi
    done
  fi
}
trap cleanup_paths EXIT

# Creates a hidden temp file next to DEST (same filesystem, so mv is atomic)
# and stores its path in TMP_PATH; the EXIT trap removes it on any failure.
make_temp_beside() {
  local dest="$1" dir base
  dir="$(dirname -- "$dest")"
  base="$(basename -- "$dest")"
  mkdir -p -- "$dir" || return 1
  TMP_PATH="$(mktemp -- "$dir/.${base}.tmp.XXXXXX")" || return 1
  register_cleanup_path "$TMP_PATH"
}

# Creates a hidden temp directory under PARENT and stores its path in TMP_PATH.
make_tempdir_under() {
  local parent="$1" prefix="$2"
  mkdir -p -- "$parent" || return 1
  TMP_PATH="$(mktemp -d -- "$parent/.${prefix}.tmp.XXXXXX")" || return 1
  register_cleanup_path "$TMP_PATH"
}

hash_alg_supported() {
  case "$1" in
    SHA256|MD5|MD5Sum|SHA512) return 0 ;;
    *) return 1 ;;
  esac
}

file_hash_with_alg() {
  local alg="$1" file="$2"
  case "$alg" in
    SHA256) sha256sum -- "$file" | awk '{print $1}' ;;
    MD5|MD5Sum) md5sum -- "$file" | awk '{print $1}' ;;
    SHA512) sha512sum -- "$file" | awk '{print $1}' ;;
    *) return 1 ;;
  esac
}

verify_hash_spec() {
  local path="$1" alg="$2" expected="$3" actual expected_lc actual_lc
  [[ -n "$alg" && -n "$expected" && -f "$path" ]] || return 1
  actual="$(file_hash_with_alg "$alg" "$path")" || return 1
  expected_lc="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
  actual_lc="$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')"
  [[ "$actual_lc" == "$expected_lc" ]]
}

# Validate symlinks reachable from source paths and warn before copying them
# into the payload. Symlinks to regular files/directories are allowed and will
# be dereferenced (copied as regular files/directories, never left as links).
# Broken links, symlink loops, and links to special files (devices/FIFOs/
# sockets) are refused with the link and target named. A warning summary lists
# the count and first 20 path -> target samples.
declare -A SYMLINK_WARNED_PATHS=()
warn_symlink_derefs() {
    local label="$1"; shift
    local path link target parent_real target_real type rerr special sample
    local scan_tmp scan_err rc
    local -a samples=()
    local count=0 shown=0
    for path in "$@"; do
        [[ -e "$path" || -L "$path" ]] || continue
        if [[ -n "${SYMLINK_WARNED_PATHS[$path]:-}" ]]; then continue; fi
        SYMLINK_WARNED_PATHS["$path"]=1
        scan_tmp="$(mktemp "${TMPDIR:-/tmp}/edumintation-symlink-scan.XXXXXX")" \
            || die "$label: could not create temporary file to scan symlinks under $path"
        rc=0
        scan_err="$(find -L "$path" -xtype l -print0 2>&1 > "$scan_tmp")" || rc=$?
        if (( rc != 0 )); then
            rm -f -- "$scan_tmp"
            if [[ "$scan_err" == *"loop detected"* || "$scan_err" == *"symbolic links"* ]]; then
                die "$label: refusing symlink loop under $path: ${scan_err:-loop detected}"
            fi
            die "$label: cannot scan symlinks under $path: ${scan_err:-find failed}"
        fi
        while IFS= read -r -d '' link; do
            target="$(readlink -- "$link" 2>/dev/null || echo '?')"
            if [[ ! -e "$link" ]]; then
                rerr="$(realpath -e -- "$link" 2>&1 >/dev/null || true)"
                rm -f -- "$scan_tmp"
                if [[ "$rerr" == *"Too many levels"* || "$rerr" == *"symbolic links"* ]]; then
                    die "$label: refusing symlink loop: $link -> $target (target cannot be resolved)"
                fi
                die "$label: refusing broken symlink: $link -> $target (target does not exist; replace it with the real file or remove the link)"
            fi
            if [[ -d "$link" ]]; then
                if ! parent_real="$(realpath -e -- "$(dirname -- "$link")" 2>/dev/null)" \
                    || ! target_real="$(realpath -e -- "$link" 2>/dev/null)"; then
                    rm -f -- "$scan_tmp"
                    die "$label: refusing unresolvable directory symlink: $link -> $target"
                fi
                if [[ "$parent_real" == "$target_real" || "$parent_real" == "$target_real"/* ]]; then
                    rm -f -- "$scan_tmp"
                    die "$label: refusing directory symlink loop: $link -> $target (resolves to $target_real, an ancestor of $parent_real)"
                fi
            elif [[ ! -f "$link" ]]; then
                type="$(stat -Lc %F -- "$link" 2>/dev/null || echo 'special file')"
                rm -f -- "$scan_tmp"
                die "$label: refusing symlink to non-regular/non-directory special file ($type): $link -> $target"
            fi
            count=$((count + 1))
            if (( shown < 20 )); then
                samples+=("  $link -> $target")
                shown=$((shown + 1))
            fi
        done < "$scan_tmp"
        rm -f -- "$scan_tmp"
        special="$(find -L "$path" \( -type b -o -type c -o -type p -o -type s \) -print -quit 2>/dev/null || true)"
        if [[ -n "$special" ]]; then
            die "$label: refusing special file (device/FIFO/socket) in source: $special"
        fi
        if (( count > 0 )); then
            warn "$label: $count symlink(s) will be dereferenced when copying into the payload (targets become regular files/directories):"
            for sample in "${samples[@]}"; do
                printf '%s\n' "$sample" >&2
            done
            if (( count > shown )); then
                warn "  ... $((count - shown)) more symlink(s) not listed"
            fi
            count=0
            shown=0
            samples=()
        fi
    done
}

# Validate a file source path before copying into the payload: symlinks to
# regular files are allowed and dereferenced with a warning (the staged copy
# is a regular file); missing paths, broken links, directories and other
# non-regular files are refused with the path and link target named.
validate_source_regular_file() {
  local path="$1" label="$2"
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    die "$label source not found: $path"
  fi
  warn_symlink_derefs "$label" "$path"
  if [[ -d "$path" ]]; then
    die "$label source is a directory, expected a regular file: $path"
  fi
  if [[ ! -f "$path" ]]; then
    die "$label source is not a regular file: $path"
  fi
}

# Atomic copy with byte-for-byte verification of the staged copy before mv.
copy_file_atomic_verified() {
  local src="$1" dest="$2" label="$3" tmp
  validate_source_regular_file "$src" "$label"
  make_temp_beside "$dest" \
    || die "could not create temporary file for $label next to $dest"
  tmp="$TMP_PATH"
  cp -f -- "$src" "$tmp" || die "failed to copy $label: $src -> $dest"
  cmp -s -- "$src" "$tmp" \
    || die "copy verification failed for $label (content differs from source): $src -> $dest"
  chmod --reference="$src" -- "$tmp" 2>/dev/null || chmod 0644 -- "$tmp" || true
  mv -f -- "$tmp" "$dest" || die "failed to move $label into place: $dest"
}

# Validate a deb staged at TMP (same directory as DEST) using checksum/size
# metadata when available, content equality for cache copies, or at least a
# structural dpkg-deb check when the source supplies no checksum metadata.
verify_staged_deb() {
  local tmp="$1" dest="$2" label="$3" alg="$4" expected="$5" size_spec="$6" cmp_src="${7:-}"
  local actual_size
  [[ -s "$tmp" ]] || die "$label is empty after staging: $dest"
  if [[ -n "$alg" && -n "$expected" ]]; then
    verify_hash_spec "$tmp" "$alg" "$expected" \
      || die "$label failed $alg verification (expected $expected): $dest"
  elif [[ -n "$cmp_src" ]]; then
    cmp -s -- "$cmp_src" "$tmp" \
      || die "$label copy verification failed (content differs from source): $dest"
  else
    dpkg-deb --info "$tmp" >/dev/null 2>&1 \
      || die "$label is not a structurally valid .deb (and no checksum metadata was available): $dest"
  fi
  if [[ "$size_spec" =~ ^[0-9]+$ ]] && (( size_spec > 0 )); then
    actual_size="$(stat -c %s -- "$tmp")" || die "could not stat staged $label: $tmp"
    [[ "$actual_size" == "$size_spec" ]] \
      || die "$label size mismatch (expected $size_spec bytes, got $actual_size): $dest"
  fi
}

# Atomically copy a deb from SRC to DEST, verifying metadata (or content
# equality when no checksum metadata is available) before mv.
copy_deb_atomic() {
  local src="$1" dest="$2" label="$3" alg="${4:-}" expected="${5:-}" size_spec="${6:-}" tmp
  validate_source_regular_file "$src" "$label"
  make_temp_beside "$dest" \
    || die "could not create temporary file for $label next to $dest"
  tmp="$TMP_PATH"
  cp -f -- "$src" "$tmp" || die "failed to copy $label: $src -> $dest"
  verify_staged_deb "$tmp" "$dest" "$label" "$alg" "$expected" "$size_spec" "$src"
  chmod --reference="$src" -- "$tmp" 2>/dev/null || chmod 0644 -- "$tmp" || true
  mv -f -- "$tmp" "$dest" || die "failed to move $label into place: $dest"
}

# Re-fetch a deb from an apt --print-uris URI into a temp file, verify it, then
# atomically install it at DEST.
fetch_deb_from_uri() {
  local uri="$1" dest="$2" label="$3" alg="${4:-}" expected="${5:-}" size_spec="${6:-}" tmp
  make_temp_beside "$dest" \
    || die "could not create temporary file for $label next to $dest"
  tmp="$TMP_PATH"
  case "$uri" in
    file:*)
      local file_uri="${uri#file:}" src_path
      if [[ "$file_uri" == //* ]]; then
        file_uri="${file_uri#//}"
      fi
      src_path="$(printf '%b' "${file_uri//%/\\x}")"
      validate_source_regular_file "$src_path" "$label local URI"
      cp -f -- "$src_path" "$tmp" || die "failed to copy $label from $src_path"
      ;;
    https://*)
      command -v curl >/dev/null 2>&1 \
        || die "curl is required to re-download $label from $uri"
      log "re-downloading $label: $uri"
      curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 -o "$tmp" "$uri" \
        || die "failed to re-download $label from $uri"
      ;;
    *)
      if [[ "${uri%%:*}" == "http" ]]; then
        die "refusing to re-download $label over plain HTTP (update the APT source to https://): $uri"
      fi
      die "unsupported URI scheme while re-fetching $label: $uri"
      ;;
  esac
  verify_staged_deb "$tmp" "$dest" "$label" "$alg" "$expected" "$size_spec"
  chmod 0644 -- "$tmp" || true
  mv -f -- "$tmp" "$dest" || die "failed to move $label into place: $dest"
}

usage() {
  awk '
    NR==1 { next }
    /^#/ {
      line=$0
      sub(/^# ?/, "", line)
      if (!started && line == "") next
      started=1
      print line
      next
    }
    { exit }
  ' "${BASH_SOURCE[0]}"
}

while (($#)); do
  case "$1" in
    --deb)
      if [[ $# -lt 2 ]] || [[ -z "$2" ]] || [[ "$2" == -* ]]; then
        die_usage "--deb requires a path"
      fi
      EXTRA_DEBS+=("$2")
      shift 2
      ;;
    --deb=*)
      deb_arg="${1#--deb=}"
      if [[ -z "$deb_arg" ]] || [[ "$deb_arg" == -* ]]; then
        die_usage "--deb requires a path"
      fi
      EXTRA_DEBS+=("$deb_arg")
      shift
      ;;
    --payload)
      if [[ $# -lt 2 ]] || [[ -z "$2" ]] || [[ "$2" == -* ]]; then
        die_usage "--payload requires a directory"
      fi
      PAYLOAD_DIR="$2"
      shift 2
      ;;
    --payload=*)
      payload_arg="${1#--payload=}"
      if [[ -z "$payload_arg" ]] || [[ "$payload_arg" == -* ]]; then
        die_usage "--payload requires a directory"
      fi
      PAYLOAD_DIR="$payload_arg"
      shift
      ;;
    --skip-apps)
      SKIP_APPS=1
      shift
      ;;
    --skip-files)
      SKIP_FILES=1
      shift
      ;;
    --update-base)
      UPDATE_BASE=1
      shift
      ;;
    --iso)
      if [[ $# -lt 2 ]] || [[ -z "$2" ]] || [[ "$2" == -* ]]; then
        die_usage "--iso requires a path"
      fi
      ISO_FILE="$2"
      shift 2
      ;;
    --iso=*)
      iso_arg="${1#--iso=}"
      if [[ -z "$iso_arg" ]] || [[ "$iso_arg" == -* ]]; then
        die_usage "--iso requires a path"
      fi
      ISO_FILE="$iso_arg"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while (($#)); do EXTRA_PKGS+=("$1"); shift; done
      ;;
    -*)
      die_usage "unknown option: $1 (try --help)"
      ;;
    *)
      EXTRA_PKGS+=("$1")
      shift
      ;;
  esac
done

# Derived paths (after --payload / --help parsing).
DEBS_DIR="$PAYLOAD_DIR/debs"
APPS_DIR="$PAYLOAD_DIR/apps"
FILES_DIR="$PAYLOAD_DIR/files"
SHARED_DIR="$PAYLOAD_DIR/shared"
WORK_DIR="$SCRATCH_DIR/refresh-work"
BASE_SUPERSEDED_FILE="$WORK_DIR/base-superseded.txt"
PAYLOAD_MARKER=".edumintation-payload"
PAYLOAD_MARKER_MAGIC="EDUMINTATION-PAYLOAD-MARKER v1"
PAYLOAD_MARKER_TEXT='Edumintation offline payload directory. Managed by scripts/refresh-payload.sh.'
LEGACY_PAYLOAD_MARKER_TEXT='Edumintation payload marker: refresh-payload.sh refuses non-empty directories without it.'

# Trust a marker only if it is a regular non-symlink file owned by the invoking
# user (effective UID, or SUDO_UID when invoked via sudo) with the exact marker
# magic/content. The exact one-line marker written by older script versions is
# accepted for compatibility.
payload_marker_valid() {
    local marker="$1" owner euid sudo_uid marker_size content expected_current
    [[ -f "$marker" && ! -L "$marker" && -r "$marker" ]] || return 1
    owner="$(stat -c '%u' -- "$marker" 2>/dev/null)" || return 1
    [[ "$owner" =~ ^[0-9]+$ ]] || return 1
    euid="$(id -u)"
    sudo_uid="${SUDO_UID:-}"
    if [[ "$owner" != "$euid" ]]; then
        if [[ -z "$sudo_uid" || ! "$sudo_uid" =~ ^[0-9]+$ || "$owner" != "$sudo_uid" ]]; then
            return 1
        fi
    fi
    marker_size="$(stat -c '%s' -- "$marker" 2>/dev/null)" || return 1
    [[ "$marker_size" =~ ^[0-9]+$ ]] || return 1
    (( marker_size <= 4096 )) || return 1
    content="$(cat -- "$marker" 2>/dev/null)" || return 1
    expected_current="${PAYLOAD_MARKER_MAGIC}"$'\n'"${PAYLOAD_MARKER_TEXT}"
    [[ "$content" == "$expected_current" || "$content" == "$LEGACY_PAYLOAD_MARKER_TEXT" ]]
}

# Refuse dangerous --payload targets before creating or deleting anything.
# An existing non-empty directory must carry a validated marker; the
# checkout's own payload/ path is trusted because it is managed inside this
# repository (and fresh checkouts may predate the marker). New/empty
# directories get a new-format marker written atomically.
validate_payload_dir() {
    local pd_real home_real project_real project_payload_real trusted_project=0
    local payload_nonempty=0 marker
    [[ -n "$PAYLOAD_DIR" ]] || die "payload directory path is empty"
    pd_real="$(realpath -m -- "$PAYLOAD_DIR" 2>/dev/null || printf '%s' "$PAYLOAD_DIR")"
    [[ "$pd_real" != "/" ]] || die "refusing --payload / (choose a dedicated payload directory)"
    home_real="$(realpath -m -- "${HOME:-}" 2>/dev/null || true)"
    if [[ -n "$home_real" && "$pd_real" == "$home_real" ]]; then
        die "refusing --payload $PAYLOAD_DIR: that is your home directory (choose a dedicated payload directory)"
    fi
    project_real="$(realpath -m -- "$PROJECT_DIR" 2>/dev/null || true)"
    project_payload_real=""
    if [[ -n "$project_real" ]]; then
        project_payload_real="$project_real/payload"
        if [[ "$pd_real" == "$project_payload_real" ]]; then trusted_project=1; fi
        if [[ "$pd_real" == "$project_real" ]]; then
            die "refusing --payload $PAYLOAD_DIR: that is the repository directory itself"
        fi
        case "$project_real/" in
            "$pd_real"/*) die "refusing --payload $PAYLOAD_DIR: it contains this repository ($project_real)" ;;
        esac
    fi
    if [[ -e "$PAYLOAD_DIR" && ! -d "$PAYLOAD_DIR" ]]; then
        die "--payload path exists and is not a directory: $PAYLOAD_DIR"
    fi
    marker="$PAYLOAD_DIR/$PAYLOAD_MARKER"
    if [[ -d "$PAYLOAD_DIR" ]] && [[ -n "$(find "$PAYLOAD_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]]; then
        payload_nonempty=1
    fi
    if [[ "$trusted_project" -eq 0 && "$payload_nonempty" -eq 1 ]]; then
        payload_marker_valid "$marker" \
            || die "refusing to use non-empty $PAYLOAD_DIR as payload: $PAYLOAD_MARKER must be a regular non-symlink file owned by the invoking user with the expected Edumintation marker content (exact legacy one-line marker accepted); choose an empty/new directory, or replace the marker after verifying the directory is a payload"
    fi
    mkdir -p -- "$PAYLOAD_DIR" || die "could not create payload directory $PAYLOAD_DIR"
    if [[ "$trusted_project" -eq 0 && ! -e "$marker" ]]; then
        local tmp
        make_temp_beside "$marker" \
            || die "could not create temporary payload marker next to $marker"
        tmp="$TMP_PATH"
        printf '%s\n%s\n' "$PAYLOAD_MARKER_MAGIC" "$PAYLOAD_MARKER_TEXT" > "$tmp" \
            || die "could not write payload marker $marker"
        chmod 0644 -- "$tmp" || true
        mv -f -- "$tmp" "$marker" \
            || die "could not install payload marker $marker"
    fi
}
validate_payload_dir
if [[ -n "${SWORD_SRC:-}" ]]; then
  SWORD_SRC_SET=1
else
  SWORD_SRC="$HOME/.sword"
  SWORD_SRC_SET=0
fi

if [[ "$(id -u)" -eq 0 ]] && [[ "$SWORD_SRC_SET" -eq 0 ]]; then
  warn "running as root/sudo: default SWORD_SRC is $SWORD_SRC (root's home), not your user's ~/.sword; set SWORD_SRC=/path/to/user/.sword to copy that user's SWORD modules"
fi

command -v apt-get >/dev/null || die "apt-get not found (install: sudo apt-get install apt)"
command -v dpkg-scanpackages >/dev/null || die "dpkg-scanpackages not found (install: sudo apt-get install dpkg-dev)"
command -v dpkg-deb >/dev/null || die "dpkg-deb not found (install: sudo apt-get install dpkg)"
command -v gzip >/dev/null || die "gzip not found (install: sudo apt-get install gzip)"
if ((SKIP_APPS == 0)); then
  command -v curl >/dev/null || die "curl not found (install: sudo apt-get install curl)"
  command -v python3 >/dev/null || die "python3 not found (install: sudo apt-get install python3)"
fi
if ((SKIP_FILES == 0)); then
  command -v rsync >/dev/null || die "rsync not found (install: sudo apt-get install rsync)"
fi
[[ -f "$CONFIG_FILE" ]] || die "config file not found: $CONFIG_FILE"
if ((UPDATE_BASE == 1)); then
  command -v xorriso >/dev/null || die "--update-base requires xorriso (install: sudo apt-get install xorriso)"
  command -v dpkg >/dev/null || die "--update-base requires dpkg (install: sudo apt-get install dpkg)"
  [[ -f "$ISO_FILE" ]] || die "--update-base: ISO not found: $ISO_FILE (use --iso PATH or ISO=...)"
fi

# ---------------------------------------------------------------------------
# 0a. Preflight: resolve the Verdad AppImage before any APT/payload work.
# ---------------------------------------------------------------------------
ASSETS_DIR="$PROJECT_DIR/assets"
STAGING_VERDAD_DIR="$PROJECT_DIR/staging/appimage/verdad"
PAYLOAD_VERDAD_DIR="$APPS_DIR/verdad"
VERDAD_SRC=""
VERDAD_SRC_SOURCE=""

# Reject empty files, directories and non-ELF payloads (e.g. HTML error pages
# saved under an AppImage name) before a Verdad source is copied/blessed.
validate_verdad_appimage_file() {
  local path="$1" label="${2:-Verdad AppImage}" size magic
  validate_source_regular_file "$path" "$label"
  [[ -s "$path" ]] || die "$label is empty: $path"
  size="$(stat -Lc '%s' -- "$path" 2>/dev/null)" || die "could not stat $label: $path"
  if [[ ! "$size" =~ ^[0-9]+$ ]] || (( size <= 0 )); then
    die "$label is empty or unreadable: $path"
  fi
  magic="$(od -An -tx1 -N4 -- "$path" 2>/dev/null | tr -d ' \n')" \
    || die "could not read magic bytes of $label: $path"
  [[ "$magic" == "7f454c46" ]] \
    || die "$label is not an ELF/AppImage executable (magic '$magic', expected 7f454c46): $path"
}

resolve_verdad_appimage() {
  local payload_verdad_real explicit_real cand_real dir candidate
  payload_verdad_real="$(realpath -m -- "$PAYLOAD_VERDAD_DIR" 2>/dev/null || printf '%s' "$PAYLOAD_VERDAD_DIR")"
  if [[ -n "$VERDAD_APPIMAGE" ]]; then
    explicit_real="$(realpath -m -- "$VERDAD_APPIMAGE" 2>/dev/null || printf '%s' "$VERDAD_APPIMAGE")"
    if [[ "$explicit_real" == "$payload_verdad_real" || "$explicit_real" == "$payload_verdad_real"/* ]]; then
      die "VERDAD_APPIMAGE points inside the payload destination ($PAYLOAD_VERDAD_DIR): $VERDAD_APPIMAGE; refusing to treat existing payload contents as a validated source (place the original AppImage in assets/ or staging/appimage/verdad/, or set VERDAD_APPIMAGE to a path outside payload)"
    fi
    validate_verdad_appimage_file "$VERDAD_APPIMAGE" "VERDAD_APPIMAGE"
    VERDAD_SRC="$VERDAD_APPIMAGE"
    VERDAD_SRC_SOURCE="VERDAD_APPIMAGE=$VERDAD_APPIMAGE"
    return 0
  fi
  local candidates=()
  for dir in "$ASSETS_DIR" "$STAGING_VERDAD_DIR"; do
    candidates=()
    if [[ -d "$dir" ]]; then
      while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        cand_real="$(realpath -m -- "$candidate" 2>/dev/null || printf '%s' "$candidate")"
        if [[ "$cand_real" == "$payload_verdad_real" || "$cand_real" == "$payload_verdad_real"/* ]]; then
          warn "ignoring Verdad AppImage that resolves inside the payload destination ($PAYLOAD_VERDAD_DIR): $candidate"
          continue
        fi
        candidates+=("$candidate")
      done < <(find -L "$dir" -maxdepth 1 -type f -name 'verdad-*-Linux-x86_64.AppImage' -print 2>/dev/null | LC_ALL=C sort)
    fi
    if (( ${#candidates[@]} > 0 )); then
      if (( ${#candidates[@]} > 1 )); then
        warn "multiple Verdad AppImages found in $dir; using ${candidates[0]} (set VERDAD_APPIMAGE to choose explicitly)"
      fi
      VERDAD_SRC="${candidates[0]}"
      validate_verdad_appimage_file "$VERDAD_SRC" "Verdad AppImage $VERDAD_SRC"
      VERDAD_SRC_SOURCE="$dir/$(basename -- "${candidates[0]}")"
      return 0
    fi
  done
  die "Verdad AppImage not found (checked VERDAD_APPIMAGE, $ASSETS_DIR/verdad-*-Linux-x86_64.AppImage, and $STAGING_VERDAD_DIR/verdad-*-Linux-x86_64.AppImage; existing payload/apps/verdad/ is never used as a source). Place verdad-VERSION-Linux-x86_64.AppImage in assets/ or set VERDAD_APPIMAGE=/path/to/verdad-VERSION-Linux-x86_64.AppImage, then re-run (no release zip is needed)."
}

if ((SKIP_APPS == 0)); then
  resolve_verdad_appimage
  log "Verdad AppImage source: $VERDAD_SRC_SOURCE"
else
  warn "--skip-apps: skipping FreeCAD/PrusaSlicer/Calibre/Verdad/OpenRocket staging; provisioning requires those app payloads and will fail unless payload/apps already contains them"
fi

mkdir -p "$DEBS_DIR" "$APPS_DIR" "$FILES_DIR" "$SHARED_DIR" "$SCRATCH_DIR" "$WORK_DIR"

# ---------------------------------------------------------------------------
# 0b. Preserve payload/shared: mirror staging/shared when it is a directory.
# ---------------------------------------------------------------------------
STAGING_SHARED="$PROJECT_DIR/staging/shared"
if [[ -d "$STAGING_SHARED" ]]; then
  warn_symlink_derefs "staging/shared" "$STAGING_SHARED"
  if command -v rsync >/dev/null 2>&1; then
    rsync -aL --delete "$STAGING_SHARED/" "$SHARED_DIR/" \
      || die "rsync failed mirroring $STAGING_SHARED -> $SHARED_DIR"
  else
    rm -rf -- "$SHARED_DIR"
    mkdir -p "$SHARED_DIR"
    cp -aL "$STAGING_SHARED/." "$SHARED_DIR/" \
      || die "cp -aL failed copying $STAGING_SHARED -> $SHARED_DIR"
  fi
  log "mirrored $STAGING_SHARED -> payload/shared (symlinks dereferenced; $(find -L "$SHARED_DIR" -type f | wc -l) files, $(du -shL "$SHARED_DIR" | awk '{print $1}'))"
else
  log "no staging/shared directory at $STAGING_SHARED; preserving payload/shared contents"
fi

# ---------------------------------------------------------------------------
# 1. Add dropped .debs to the local repo and collect package requests.
# ---------------------------------------------------------------------------
DROPPED_SPECS=()   # pkg=version requests so apt resolves the exact dropped deb
for deb in "${EXTRA_DEBS[@]}"; do
  [[ -e "$deb" || -L "$deb" ]] || die "dropped .deb not found: $deb"
  validate_source_regular_file "$deb" "dropped .deb"
  dpkg-deb --info "$deb" >/dev/null 2>&1 || die "not a valid .deb: $deb"
  pkg="$(dpkg-deb -f "$deb" Package)"
  ver="$(dpkg-deb -f "$deb" Version)"
  arch="$(dpkg-deb -f "$deb" Architecture)"
  # Reject foreign-architecture debs before copying or registering them.
  if [[ "$arch" != "amd64" && "$arch" != "all" ]]; then
    die "$(basename -- "$deb") has architecture $arch; target is amd64 (refusing to copy/register it)"
  fi
  deb_base="$(basename -- "$deb")"
  dest_deb="$DEBS_DIR/$deb_base"
  if [[ ! -f "$dest_deb" || -L "$dest_deb" ]] || [[ ! "$deb" -ef "$dest_deb" ]]; then
    copy_file_atomic_verified "$deb" "$dest_deb" "dropped .deb $deb_base"
  fi
  DROPPED_SPECS+=("${pkg}=${ver}")
  # Remember dropped package names so preseed/provision.sh installs them too.
  extra_list="$PAYLOAD_DIR/extra-packages.txt"
  touch "$extra_list"
  grep -qxF "$pkg" "$extra_list" || printf '%s\n' "$pkg" >> "$extra_list"
  log "queued dropped deb: $pkg $ver ($arch)"
done

# ---------------------------------------------------------------------------
# 2. Build the temporary root-less APT configuration.
# ---------------------------------------------------------------------------
mkdir -p \
  "$APT_STATE/etc/apt/sources.list.d" \
  "$APT_STATE/etc/apt/apt.conf.d" \
  "$APT_STATE/etc/apt/preferences.d" \
  "$APT_STATE/etc/apt/trusted.gpg.d" \
  "$APT_STATE/var/lib/apt/lists/partial" \
  "$APT_STATE/var/lib/dpkg" \
  "$APT_STATE/var/cache/apt/archives/partial"
# Deliberately empty: we want the full closure, not just what this host lacks.
: > "$APT_STATE/var/lib/dpkg/status"

grep -E '^[[:space:]]*deb[[:space:]]' "$CONFIG_FILE" > "$APT_STATE/etc/apt/sources.list" \
  || die "no deb source lines found in $CONFIG_FILE"
# Local repo for dropped .debs / re-resolving existing payload debs.
printf 'deb [trusted=yes arch=amd64] file:%s ./\n' "$DEBS_DIR" \
  >> "$APT_STATE/etc/apt/sources.list"

# Keep jammy (ICU 70) strictly as a fallback source so analogous packages
# from the much older release can never win version selection over noble.
cat > "$APT_STATE/etc/apt/preferences" <<'EOF'
Package: *
Pin: release a=jammy
Pin-Priority: 100
EOF

cat > "$APT_STATE/etc/apt/apt.conf" <<EOF
Dir "$APT_STATE";
Dir::Etc "$APT_STATE/etc/apt";
Dir::Etc::sourcelist "$APT_STATE/etc/apt/sources.list";
Dir::Etc::sourceparts "$APT_STATE/etc/apt/sources.list.d";
Dir::Etc::trusted "$APT_STATE/etc/apt/trusted.gpg";
Dir::Etc::trustedparts "$APT_STATE/etc/apt/trusted.gpg.d";
Dir::Etc::preferences "$APT_STATE/etc/apt/preferences";
Dir::Etc::preferencesparts "$APT_STATE/etc/apt/preferences.d";
Dir::State "$APT_STATE/var/lib/apt";
Dir::State::status "$APT_STATE/var/lib/dpkg/status";
Dir::Cache "$APT_STATE/var/cache/apt";
APT::Architecture "amd64";
APT::Architectures "amd64";
Acquire::Languages "none";
APT::Get::List-Cleanup "0";
EOF
export APT_CONFIG="$APT_STATE/etc/apt/apt.conf"

# ---------------------------------------------------------------------------
# 3. Parse package list from config and collect requested packages.
# ---------------------------------------------------------------------------
CONFIG_PKGS=()
while IFS= read -r line; do
  line="${line%%#*}"
  line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -z "$line" ]] && continue
  [[ "$line" == deb[[:space:]]* ]] && continue
  words=()
  read -r -a words <<< "$line" || true
  if ((${#words[@]})); then
    CONFIG_PKGS+=("${words[@]}")
  fi
done < "$CONFIG_FILE"

REQ_TARGETS=("${CONFIG_PKGS[@]}" "${EXTRA_PKGS[@]}" "${DROPPED_SPECS[@]}")
((${#REQ_TARGETS[@]})) || die "no packages requested"

# ---------------------------------------------------------------------------
# 4. Generate Packages.gz from whatever is already in debs/, then apt update.
# ---------------------------------------------------------------------------
# Validate a newly generated Packages.gz before it replaces the live index:
# gzip integrity plus every Filename must exist in the debs directory.
validate_index_file() {
  local gz="$1" debs_dir="$2" list_file="$WORK_DIR/index-filenames.txt" fname
  gzip -t -- "$gz" \
    || die "corrupt Packages.gz after index rebuild: $gz"
  gzip -dc -- "$gz" | awk '/^Filename: / { print $2 }' > "$list_file" \
    || die "failed to read back Packages.gz during validation: $gz"
  while IFS= read -r fname; do
    [[ -n "$fname" ]] || continue
    [[ -f "$debs_dir/$fname" ]] \
      || die "refusing to install Packages.gz: it references missing file $debs_dir/$fname"
  done < "$list_file"
}

# Atomically rebuild Packages.gz from SCAN_DIR (default: $DEBS_DIR). The live
# Packages.gz is never truncated: scan/gzip into a same-directory temp file,
# validate it (gzip -t + referenced files exist), then mv -f into place. Any
# failure leaves the previous Packages.gz intact.
rebuild_index() {
  local scan_dir="${1:-$DEBS_DIR}"
  local err="$WORK_DIR/dpkg-scanpackages.err"
  local index="$DEBS_DIR/Packages.gz" tmp
  make_temp_beside "$index" \
    || die "could not create temporary Packages.gz next to $index"
  tmp="$TMP_PATH"
  (cd "$scan_dir" && dpkg-scanpackages -m . /dev/null 2>"$err" | gzip -9n > "$tmp") \
    || { if [ -s "$err" ]; then cat "$err" >&2; fi; die "failed to rebuild $index (dpkg-scanpackages/gzip failed; check $scan_dir permissions and free space)"; }
  validate_index_file "$tmp" "$DEBS_DIR"
  chmod 0644 -- "$tmp" || true
  mv -f -- "$tmp" "$index" \
    || die "failed to move rebuilt Packages.gz into place: $index"
}
rebuild_index
log "indexed $(find "$DEBS_DIR" -maxdepth 1 -name '*.deb' | wc -l) existing debs"

log "updating temporary APT lists (noble, noble-updates, PPAs, jammy fallback)"
apt-get update -qq \
  || die "apt-get update failed (check network connectivity and deb sources in $CONFIG_FILE; APT_CONFIG=$APT_CONFIG)"

# ---------------------------------------------------------------------------
# 5. Download the dependency closure (download-only, no recommends).
# ---------------------------------------------------------------------------
log "resolving closure for: ${REQ_TARGETS[*]}"
apt-get install -y --download-only --no-install-recommends "${REQ_TARGETS[@]}" \
  || die "apt-get download failed resolving closure for: ${REQ_TARGETS[*]} (check network and deb sources in $CONFIG_FILE; APT_CONFIG=$APT_CONFIG)"

# Copy downloaded debs into payload/debs (apt cache filenames use %3a for ':').
# Ask apt for the exact install set against an empty cache dir so we only copy
# packages belonging to this closure (not leftovers from other payload runs).
copy_target_debs() {
  local label="$1"
  shift
  local targets=("$@")
  local empty_archives="$WORK_DIR/empty-archives"
  local print_uris_out="$WORK_DIR/print-uris-$label.out"
  local print_uris_err="$WORK_DIR/print-uris-$label.err"
  local uris_file="$WORK_DIR/uris-$label.tsv"
  rm -rf -- "$empty_archives"
  mkdir -p "$empty_archives/partial"
  if ! apt-get install -y --no-install-recommends --print-uris \
    -o "Dir::Cache::archives=$empty_archives" \
    "${targets[@]}" >"$print_uris_out" 2>"$print_uris_err"; then
    if [ -s "$print_uris_err" ]; then cat "$print_uris_err" >&2; fi
    die "apt-get --print-uris failed while resolving $label: ${targets[*]}"
  fi
  # Capture uri, filename, size and checksum token (e.g. SHA256:..., MD5Sum:...).
  awk '
    substr($0, 1, 1) != sprintf("%c", 39) { next }
    {
      rest = substr($0, 2)
      q = index(rest, sprintf("%c", 39))
      if (q == 0) next
      uri = substr(rest, 1, q - 1)
      tail = substr(rest, q + 1)
      sub(/^[ \t]+/, "", tail)
      n = split(tail, f, /[ \t]+/)
      if (n < 2) next
      print uri "\t" f[1] "\t" f[2] "\t" (n >= 3 ? f[3] : "")
    }
  ' "$print_uris_out" > "$uris_file"
  (($(wc -l < "$uris_file") > 0)) || die "apt-get --print-uris returned no package URIs for $label"
  COPY_NEW_COUNT=0
  COPY_REUSED_COUNT=0
  COPY_LIST_FILE="$WORK_DIR/debs-$label.txt"
  : > "$COPY_LIST_FILE"
  local uri fname size_spec hash_spec cached dest alg expected raw_alg raw_hash fname_base
  while IFS=$'\t' read -r uri fname size_spec hash_spec; do
    fname_base="$(basename -- "$fname")"
    [[ -n "$fname_base" ]] || continue
    fname="$fname_base"
    printf '%s\n' "$fname" >> "$COPY_LIST_FILE"
    alg=""
    expected=""
    if [[ "$hash_spec" == *:* ]]; then
      raw_alg="${hash_spec%%:*}"
      raw_hash="${hash_spec#*:}"
      if hash_alg_supported "$raw_alg" && [[ "$raw_hash" =~ ^[0-9a-fA-F]+$ ]]; then
        alg="$raw_alg"
        expected="$(printf '%s' "$raw_hash" | tr '[:upper:]' '[:lower:]')"
      elif [[ -n "$hash_spec" ]]; then
        warn "unsupported checksum metadata '$hash_spec' for $fname; verifying by content/valid .deb check instead"
      fi
    fi
    cached="$APT_STATE/var/cache/apt/archives/$fname"
    dest="$DEBS_DIR/$fname"
    if [[ -f "$cached" ]]; then
      if [[ -f "$dest" && ! -L "$dest" ]]; then
        if [[ -n "$alg" ]]; then
          if verify_hash_spec "$dest" "$alg" "$expected"; then
            COPY_REUSED_COUNT=$((COPY_REUSED_COUNT + 1))
            continue
          fi
          warn "existing payload deb failed $alg verification; replacing from verified APT cache: $dest"
        elif cmp -s -- "$cached" "$dest"; then
          COPY_REUSED_COUNT=$((COPY_REUSED_COUNT + 1))
          continue
        else
          warn "existing payload deb differs from APT cache; replacing: $dest"
        fi
      fi
      copy_deb_atomic "$cached" "$dest" "$label deb $fname" "$alg" "$expected" "$size_spec"
      COPY_NEW_COUNT=$((COPY_NEW_COUNT + 1))
    elif [[ -f "$dest" && ! -L "$dest" ]]; then
      if [[ -n "$alg" ]] && verify_hash_spec "$dest" "$alg" "$expected"; then
        COPY_REUSED_COUNT=$((COPY_REUSED_COUNT + 1))
        continue
      fi
      if [[ -n "$alg" ]]; then
        warn "existing payload deb failed $alg verification; re-downloading to verify: $dest"
      else
        warn "no checksum metadata for $fname; re-downloading existing payload deb to verify: $dest"
      fi
      fetch_deb_from_uri "$uri" "$dest" "$label deb $fname" "$alg" "$expected" "$size_spec"
      COPY_NEW_COUNT=$((COPY_NEW_COUNT + 1))
    else
      if [[ -e "$dest" || -L "$dest" ]]; then
        warn "replacing non-regular payload deb path: $dest"
      else
        warn "$label deb missing from APT cache and payload; fetching from URI: $fname"
      fi
      fetch_deb_from_uri "$uri" "$dest" "$label deb $fname" "$alg" "$expected" "$size_spec"
      COPY_NEW_COUNT=$((COPY_NEW_COUNT + 1))
    fi
  done < "$uris_file"
  log "payload/debs: $(find "$DEBS_DIR" -maxdepth 1 -name '*.deb' | wc -l) debs ($COPY_NEW_COUNT applied, $COPY_REUSED_COUNT verified/reused this run)"
}

copy_target_debs closure "${REQ_TARGETS[@]}"

# ---------------------------------------------------------------------------
# 5b. Optional build-time base-upgrade set (--update-base).
# ---------------------------------------------------------------------------
# Atomically write payload/base-updates.tsv (sorted by package) via a same-dir
# temp file; existing file is preserved on failure. Pass no argument for empty.
write_base_updates_tsv() {
  local src="${1:-}" tmp
  make_temp_beside "$PAYLOAD_DIR/base-updates.tsv" \
    || die "could not create temporary base-updates.tsv next to $PAYLOAD_DIR/base-updates.tsv"
  tmp="$TMP_PATH"
  if [[ -n "$src" ]]; then
    LC_ALL=C sort -t $'\t' -k1,1 -- "$src" > "$tmp" \
      || die "failed to write sorted base-updates.tsv: $tmp"
  else
    : > "$tmp" || die "failed to write empty base-updates.tsv: $tmp"
  fi
  chmod 0644 -- "$tmp" || true
  mv -f -- "$tmp" "$PAYLOAD_DIR/base-updates.tsv" \
    || die "failed to move base-updates.tsv into place: $PAYLOAD_DIR/base-updates.tsv"
}

# Parse `apt-cache policy` output into pkg<TAB>candidate rows. Validate that
# the output actually has package stanzas with installed/candidate fields so a
# zero-exit empty or malformed run cannot be mistaken for "no newer packages"
# and silently overwrite base-updates.tsv with an empty file.
parse_apt_policy_candidates() {
  local policy="$1" cand_out="$2" err_out="$3"
  : > "$err_out"
  awk -v errfile="$err_out" '
    function check_stanza() {
      if (pkg == "") return
      if (!has_installed || !has_candidate) {
        printf "package stanza %s is missing required fields (Installed:%s, Candidate:%s)\n", \
          pkg, (has_installed ? "present" : "missing"), (has_candidate ? "present" : "missing") > errfile
        bad = 1
      }
      if (has_candidate && cand != "" && cand != "(none)") {
        print pkg "\t" cand
      }
      pkg = ""
    }
    BEGIN { pkg = ""; has_installed = 0; has_candidate = 0; cand = ""; stanzas = 0; bad = 0 }
    /^[[:space:]]*$/ { next }
    /^[^[:space:]]+:$/ {
      check_stanza()
      pkg = substr($0, 1, length($0) - 1)
      has_installed = 0; has_candidate = 0; cand = ""
      stanzas++
      next
    }
    {
      if (pkg == "") {
        printf "unexpected line outside package stanza: %s\n", $0 > errfile
        bad = 1
        next
      }
      if ($0 ~ /^[[:space:]]+Installed:/) {
        if (NF < 2) {
          printf "package %s has an empty Installed field\n", pkg > errfile
          bad = 1
        }
        has_installed = 1
        next
      }
      if ($0 ~ /^[[:space:]]+Candidate:/) {
        if (NF < 2) {
          printf "package %s has an empty Candidate field\n", pkg > errfile
          bad = 1
        }
        has_candidate = 1
        cand = (NF >= 2 ? $2 : "")
        next
      }
    }
    END {
      check_stanza()
      if (stanzas == 0) {
        print "no package stanzas found" > errfile
        bad = 1
      }
      exit bad
    }
  ' "$policy" > "$cand_out"
}

update_base() {
  local iso_file="$ISO_FILE"
  local manifest="$WORK_DIR/filesystem.manifest"
  local manifest_remove="$WORK_DIR/filesystem.manifest-remove"
  local xorriso_err="$WORK_DIR/xorriso.err"
  local all_tsv="$WORK_DIR/base-all.tsv"
  local remove_txt="$WORK_DIR/base-remove.txt"
  local packages_tsv="$WORK_DIR/base-packages.tsv"
  local policy="$WORK_DIR/apt-policy.txt"
  local policy_err="$WORK_DIR/apt-policy.err"
  local cand_tsv="$WORK_DIR/base-candidates.tsv"
  local compare_tsv="$WORK_DIR/base-compare.tsv"
  local selected_names="$WORK_DIR/base-selected-names.txt"
  local selected_versions="$WORK_DIR/base-selected-versions.tsv"
  local deb_index="$WORK_DIR/deb-index.tsv"
  local selected_files="$WORK_DIR/base-selected-files.tsv"
  local tmp_tsv="$WORK_DIR/base-updates.tsv.tmp"
  local tsv="$PAYLOAD_DIR/base-updates.tsv"
  : > "$BASE_SUPERSEDED_FILE"

  rm -f -- "$manifest" "$manifest_remove"
  if ! xorriso -osirrox on -indev "$iso_file" \
      -extract /casper/filesystem.manifest "$manifest" >/dev/null 2>"$xorriso_err"; then
    [[ -s "$xorriso_err" ]] && cat "$xorriso_err" >&2
    die "failed to extract /casper/filesystem.manifest from $iso_file"
  fi
  [[ -f "$manifest" ]] || die "xorriso did not extract /casper/filesystem.manifest from $iso_file"
  if xorriso -osirrox on -indev "$iso_file" \
      -extract /casper/filesystem.manifest-remove "$manifest_remove" >/dev/null 2>"$xorriso_err" \
      && [[ -f "$manifest_remove" ]]; then
    :
  else
    warn "no /casper/filesystem.manifest-remove in $iso_file; treating as empty"
    : > "$manifest_remove"
  fi

  # Manifest lines are "<name>\t<version>"; strip :arch, comments and blanks.
  awk '
    {
      sub(/\r$/, "")
      sub(/^[[:space:]]+/, "")
      if ($0 == "" || $0 ~ /^#/) next
      n = split($0, f, /[[:space:]]+/)
      if (n < 2) next
      name = f[1]; ver = f[2]
      sub(/:.*/, "", name)
      if (name != "" && ver != "") print name "\t" ver
    }
  ' "$manifest" > "$all_tsv"
  awk '
    {
      sub(/\r$/, "")
      sub(/^[[:space:]]+/, "")
      if ($0 == "" || $0 ~ /^#/) next
      n = split($0, f, /[[:space:]]+/)
      name = f[1]
      sub(/:.*/, "", name)
      if (name != "") print name
    }
  ' "$manifest_remove" > "$remove_txt"
  local manifest_count
  manifest_count="$(awk 'END {print NR}' "$all_tsv")"
  ((manifest_count > 0)) || die "ISO manifest is empty: $manifest"

  # Remove manifest-remove names and v1 boot-chain packages.
  awk -F'\t' '
    FILENAME == ARGV[1] { rm[$1] = 1; next }
    !($1 in rm) && $1 !~ /^(linux-image|linux-modules|linux-headers|linux-generic|linux-signed|grub|shim)/ { print $1 "\t" $2 }
  ' "$remove_txt" "$all_tsv" > "$packages_tsv"
  local package_count
  package_count="$(awk 'END {print NR}' "$packages_tsv")"
  log "base update: $manifest_count manifest entries, $((manifest_count - package_count)) removed or boot-chain excluded, $package_count evaluated"

  if (( package_count == 0 )); then
    log "base update: no eligible base packages; writing empty $tsv"
    write_base_updates_tsv ""
    return 0
  fi

  local names=()
  local name mver cver
  while IFS=$'\t' read -r name mver; do
    names+=("$name")
  done < "$packages_tsv"

  if ! apt-cache policy "${names[@]}" > "$policy" 2>"$policy_err"; then
    if [ -s "$policy_err" ]; then cat "$policy_err" >&2; fi
    die "apt-cache policy failed for base packages; refusing to overwrite $tsv (APT_CONFIG=$APT_CONFIG)"
  fi
  if [[ ! -s "$policy" ]]; then
    if [ -s "$policy_err" ]; then cat "$policy_err" >&2; fi
    die "apt-cache policy returned empty output for base packages; refusing to overwrite $tsv (APT_CONFIG=$APT_CONFIG)"
  fi
  local policy_parse_err="$WORK_DIR/apt-policy-parse.err"
  if ! parse_apt_policy_candidates "$policy" "$cand_tsv" "$policy_parse_err"; then
    if [ -s "$policy_parse_err" ]; then cat "$policy_parse_err" >&2; fi
    if [ -s "$policy_err" ]; then cat "$policy_err" >&2; fi
    die "apt-cache policy output for base packages is malformed/unparseable; refusing to overwrite $tsv (APT_CONFIG=$APT_CONFIG)"
  fi
  if [[ ! -s "$cand_tsv" ]]; then
    if [ -s "$policy_err" ]; then cat "$policy_err" >&2; fi
    die "apt-cache policy returned no candidate versions for base packages; refusing to overwrite $tsv (APT_CONFIG=$APT_CONFIG)"
  fi

  awk -F'\t' '
    FILENAME == ARGV[1] { cand[$1] = $2; next }
    {
      if ($1 in cand) print $1 "\t" $2 "\t" cand[$1]
      else print $1 "\t" $2 "\t"
    }
  ' "$cand_tsv" "$packages_tsv" > "$compare_tsv"

  local specs=()
  local checked=0 newer=0 missing=0
  : > "$selected_names"
  : > "$selected_versions"
  while IFS=$'\t' read -r name mver cver; do
    checked=$((checked + 1))
    if [[ -z "$cver" ]]; then
      warn "base package not found in APT cache, skipping: $name (manifest $mver)"
      missing=$((missing + 1))
      continue
    fi
    if dpkg --compare-versions "$cver" gt "$mver" 2>/dev/null; then
      printf '%s\n' "$name" >> "$selected_names"
      printf '%s\t%s\n' "$name" "$cver" >> "$selected_versions"
      specs+=("${name}=${cver}")
      newer=$((newer + 1))
    fi
  done < "$compare_tsv"
  log "base update: checked $checked, $newer newer than manifest, $missing not found in APT cache"
  if (( newer == 0 )); then
    log "base update: no newer base packages; writing empty $tsv"
    write_base_updates_tsv ""
    return 0
  fi

  log "base update: downloading $newer package(s) plus dependencies"
  apt-get install -y --download-only --no-install-recommends "${specs[@]}" \
    || die "apt-get --download-only failed for base-upgrade set; APT_CONFIG=$APT_CONFIG"
  copy_target_debs base-updates "${specs[@]}"

  # Index all debs currently in payload/debs (package, version, file, size).
  : > "$deb_index"
  local d pkg ver size
  for d in "$DEBS_DIR"/*.deb; do
    [[ -f "$d" || -L "$d" ]] || continue
    validate_source_regular_file "$d" "payload deb"
    pkg="$(dpkg-deb -f "$d" Package 2>/dev/null || true)"
    ver="$(dpkg-deb -f "$d" Version 2>/dev/null || true)"
    [[ -n "$pkg" && -n "$ver" ]] || continue
    printf '%s\t%s\t%s\t%s\n' "$pkg" "$ver" "$(basename -- "$d")" "$(stat -Lc %s -- "$d")" >> "$deb_index"
  done

  # Match the exact selected package/version pairs to their .deb files.
  awk -F'\t' '
    FILENAME == ARGV[1] { sel[$1 "\t" $2] = 1; next }
    (($1 "\t" $2) in sel) { print $1 "\t" $2 "\t" $3 }
  ' "$selected_versions" "$deb_index" \
    | LC_ALL=C sort -t $'\t' -k1,1 \
    | awk -F'\t' '!seen[$1]++' > "$selected_files"

  : > "$tmp_tsv"
  local total_size=0 base_count=0 fname deb_path sha
  while IFS=$'\t' read -r pkg ver fname; do
    [[ -n "$pkg" ]] || continue
    deb_path="$DEBS_DIR/$fname"
    [[ -f "$deb_path" ]] || die "base-update deb missing: $deb_path"
    sha="$(sha256_of "$deb_path")"
    printf '%s\t%s\t%s\n' "$pkg" "$ver" "$sha" >> "$tmp_tsv"
    total_size=$((total_size + $(stat -Lc %s -- "$deb_path")))
    base_count=$((base_count + 1))
  done < "$selected_files"
  if (( base_count != newer )); then
    die "base-updates.tsv has $base_count entries but $newer base packages were selected (missing .deb?)"
  fi
  write_base_updates_tsv "$tmp_tsv"

  # Record superseded copies of the same package (different Version only) for
  # deletion only AFTER a new validated Packages.gz that excludes them has been
  # committed (see commit_superseded_removals). The live index therefore never
  # references a file that has already been deleted.
  local superseded=0 olds old
  while IFS=$'\t' read -r pkg ver sha; do
    [[ -n "$pkg" ]] || continue
    olds="$(awk -F'\t' -v p="$pkg" -v v="$ver" '$1 == p && $2 != v { print $3 }' "$deb_index")"
    while IFS= read -r old; do
      [[ -n "$old" ]] || continue
      printf '%s\n' "$old" >> "$BASE_SUPERSEDED_FILE"
      superseded=$((superseded + 1))
    done <<< "$olds"
  done < "$tsv"

  log "base update: wrote $tsv ($base_count packages, $total_size bytes / $((total_size / 1024 / 1024)) MiB, $superseded superseded deb(s) queued for removal after index rebuild)"
}

# Remove superseded debs only after a new validated Packages.gz that excludes
# them has been atomically installed. The index is built in a hidden staging
# directory of hardlinks (or copies as fallback) containing only kept debs, so
# even an interruption after index commit but before deletion cannot leave the
# live Packages.gz referencing a missing file.
commit_superseded_removals() {
  local list_file="$1" stage d base old removed=0
  make_tempdir_under "$DEBS_DIR" "index-stage" \
    || die "could not create index staging directory under $DEBS_DIR"
  stage="$TMP_PATH"
  for d in "$DEBS_DIR"/*.deb; do
    [[ -f "$d" || -L "$d" ]] || continue
    validate_source_regular_file "$d" "payload deb"
    base="$(basename -- "$d")"
    if grep -qxF -- "$base" "$list_file"; then
      continue
    fi
    if ln -L -- "$d" "$stage/$base" 2>/dev/null; then
      :
    else
      cp -fL -- "$d" "$stage/$base" \
        || die "failed to stage $d for index rebuild in $stage"
    fi
  done
  rebuild_index "$stage"
  rm -rf -- "$stage" \
    || die "failed to remove index staging directory: $stage"
  while IFS= read -r old; do
    [[ -n "$old" ]] || continue
    if [[ -f "$DEBS_DIR/$old" ]]; then
      rm -f -- "$DEBS_DIR/$old" \
        || die "failed to remove superseded deb after index rebuild: $DEBS_DIR/$old"
      removed=$((removed + 1))
      log "base update: removed superseded deb $old"
    fi
  done < "$list_file"
  log "base update: removed $removed superseded deb(s) after validated index rebuild"
}

if ((UPDATE_BASE == 1)); then
  update_base
  if [[ -s "$BASE_SUPERSEDED_FILE" ]]; then
    commit_superseded_removals "$BASE_SUPERSEDED_FILE"
  fi
fi

# Rebuild repo index with all debs now present.
rebuild_index
log "wrote $DEBS_DIR/Packages.gz ($(gzip -dc "$DEBS_DIR/Packages.gz" | grep -c '^Package:') entries)"

# ---------------------------------------------------------------------------
# 6. Helper: download a URL to a path only if needed; update README.
# ---------------------------------------------------------------------------

download_file() {
  local url="$1" dest="$2" name="$3"
  log "downloading $name: $url"
  local tmp="${dest}.part"
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 30 -o "$tmp" "$url" \
    || { rm -f -- "$tmp"; die "download failed: $url"; }
  mv -f -- "$tmp" "$dest" \
    || { rm -f -- "$tmp"; die "failed to move downloaded file into place: $dest"; }
}

# ---------------------------------------------------------------------------
# 7. FreeCAD latest stable x86_64 AppImage.
# ---------------------------------------------------------------------------
fetch_freecad() {
  local dir="$APPS_DIR/freecad" json="$WORK_DIR/freecad-release.json"
  mkdir -p "$dir"
  log "resolving latest stable FreeCAD release"
  curl -fsSL --retry 3 --connect-timeout 30 -o "$json" "$FREECAD_API" \
    || die "could not query FreeCAD GitHub releases"
  local tag url asset_name
  tag="$(python3 - "$json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(d["tag_name"])
PY
)"
  # Prefer the asset that exactly matches the release tag.
  url="$(python3 - "$json" "$tag" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); tag = sys.argv[2]
assets = [a for a in d.get("assets", []) if a["name"].endswith("Linux-x86_64.AppImage")]
exact = [a for a in assets if a["name"] == f"FreeCAD_{tag}-Linux-x86_64.AppImage"]
pick = (exact or assets or [None])[0]
if pick:
    print(pick["browser_download_url"])
PY
)"
  [[ -n "$url" ]] || die "no x86_64 AppImage asset in FreeCAD release $tag"
  asset_name="$(basename -- "$url")"
  local dest="$dir/$asset_name"

  # Reuse an existing matching file if its sha256 is recorded in the README.
  local old_sha=""
  if [[ -f "$dir/README" ]]; then
    old_sha="$(sed -n 's/^SHA256:[[:space:]]*//p' "$dir/README" | head -n 1)"
    if [[ -f "$dest" && ! -L "$dest" && "$old_sha" == "$(sha256_of "$dest")" && "$(grep -c "^Asset: $asset_name\$" "$dir/README" || true)" == "1" ]]; then
      log "FreeCAD $tag already downloaded"
    else
      download_file "$url" "$dest" "FreeCAD $tag"
    fi
  else
    download_file "$url" "$dest" "FreeCAD $tag"
  fi

  # Remove older FreeCAD AppImages so the stick only holds the current one.
  local f
  for f in "$dir"/FreeCAD_*Linux-x86_64.AppImage; do
    [[ -e "$f" ]] || continue
    [[ "$(basename -- "$f")" == "$asset_name" ]] || rm -f -- "$f"
  done

  local sha size
  sha="$(sha256_of "$dest")"
  size="$(stat -c %s -- "$dest")"
  cat > "$dir/README" <<EOF
FreeCAD (latest stable x86_64 AppImage) — fetched by scripts/refresh-payload.sh
Version: $tag
Asset: $asset_name
URL: $url
Size: $size bytes
SHA256: $sha
Release API: $FREECAD_API
Notes:
  - Self-contained AppImage; provisioning copies it to /opt/freecad/ and
    installs a launcher.
  - Do not rely on the executable bit surviving FAT32; provision.sh runs chmod +x.
EOF
  log "FreeCAD $tag: $asset_name ($size bytes, sha256 $sha)"
}

# ---------------------------------------------------------------------------
# 7b. PrusaSlicer 2.8.1 official AppImage (pinned release version_2.8.1).
# ---------------------------------------------------------------------------
fetch_prusaslicer() {
  local dir="$APPS_DIR/prusaslicer" json="$WORK_DIR/prusa-release.json"
  mkdir -p "$dir"
  log "verifying PrusaSlicer $PRUSA_VERSION release asset via GitHub API"
  curl -fsSL --retry 3 --connect-timeout 30 -o "$json" "$PRUSA_API" \
    || die "could not query PrusaSlicer $PRUSA_VERSION GitHub release"
  local tag url
  tag="$(python3 - "$json" <<'PY'
import json, sys
print(json.load(open(sys.argv[1])).get("tag_name", ""))
PY
)"
  [[ "$tag" == "version_$PRUSA_VERSION" ]] \
    || die "PrusaSlicer release tag mismatch: got '$tag', want 'version_$PRUSA_VERSION'"
  url="$(python3 - "$json" "$PRUSA_ASSET" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); want = sys.argv[2]
for a in d.get("assets", []):
    if a["name"] == want:
        print(a["browser_download_url"]); break
PY
)"
  [[ -n "$url" ]] || die "PrusaSlicer asset not found in release: $PRUSA_ASSET"
  local dest="$dir/$PRUSA_ASSET"

  local old_sha=""
  if [[ -f "$dir/README" ]]; then
    old_sha="$(sed -n 's/^SHA256:[[:space:]]*//p' "$dir/README" | head -n 1)"
    if [[ -f "$dest" && ! -L "$dest" && "$old_sha" == "$(sha256_of "$dest")" && "$(grep -c "^Asset: $PRUSA_ASSET\$" "$dir/README" || true)" == "1" ]]; then
      log "PrusaSlicer $PRUSA_VERSION already downloaded"
    else
      download_file "$url" "$dest" "PrusaSlicer $PRUSA_VERSION"
    fi
  else
    download_file "$url" "$dest" "PrusaSlicer $PRUSA_VERSION"
  fi

  local f
  for f in "$dir"/PrusaSlicer-*.AppImage; do
    [[ -e "$f" ]] || continue
    [[ "$(basename -- "$f")" == "$PRUSA_ASSET" ]] || rm -f -- "$f"
  done

  local sha size
  sha="$(sha256_of "$dest")"
  size="$(stat -c %s -- "$dest")"
  cat > "$dir/README" <<EOF
PrusaSlicer $PRUSA_VERSION (official x86_64 AppImage, newer-distros GTK3 build)
Version: $PRUSA_VERSION
Asset: $PRUSA_ASSET
URL: $url
Release API: $PRUSA_API
Size: $size bytes
SHA256: $sha
Notes:
  - Pinned official PrusaSlicer $PRUSA_VERSION release AppImage (newer-distros build).
  - Provisioning copies it to /opt/prusaslicer/ and installs launcher + .desktop entry.
  - Do not rely on the executable bit surviving FAT32; provision.sh runs chmod +x.
EOF
  log "PrusaSlicer $PRUSA_VERSION: $PRUSA_ASSET ($size bytes, sha256 $sha)"
}

# ---------------------------------------------------------------------------
# 8. Calibre official x86_64 tarball (offline installer).
# ---------------------------------------------------------------------------
fetch_calibre() {
  local dir="$APPS_DIR/calibre"
  mkdir -p "$dir"
  log "resolving latest Calibre tarball"
  local url
  # Resolve only the first redirect: calibre-ebook.com/dist/linux-x86_64 points
  # at the canonical GitHub release asset (following all redirects lands on a
  # short-lived signed storage URL that is useless to record in the README).
  url="$(curl -fsS --max-time 60 -o /dev/null -w '%{redirect_url}' "$CALIBRE_DIST_URL")" \
    || die "could not resolve Calibre release URL"
  if [[ "$url" != *.txz ]]; then
    url="$(curl -fsSL --max-time 60 -o /dev/null -w '%{url_effective}' "$CALIBRE_DIST_URL")" \
      || die "could not resolve Calibre release URL"
  fi
  [[ "$url" == *.txz ]] || die "unexpected Calibre URL (not .txz): $url"
  local asset_name ver dest
  asset_name="$(basename -- "$url")"
  ver="$(printf '%s' "$asset_name" | sed -n 's/^calibre-\([^-]*\)-x86_64\.txz$/\1/p')"
  [[ -n "$ver" ]] || die "could not parse Calibre version from $asset_name"
  dest="$dir/$asset_name"

  local old_sha=""
  if [[ -f "$dir/README" ]]; then
    old_sha="$(sed -n 's/^SHA256:[[:space:]]*//p' "$dir/README" | head -n 1)"
    if [[ -f "$dest" && ! -L "$dest" && "$old_sha" == "$(sha256_of "$dest")" && "$(grep -c "^Asset: $asset_name\$" "$dir/README" || true)" == "1" ]]; then
      log "Calibre $ver already downloaded"
    else
      download_file "$url" "$dest" "Calibre $ver"
    fi
  else
    download_file "$url" "$dest" "Calibre $ver"
  fi

  local f
  for f in "$dir"/calibre-*-x86_64.txz; do
    [[ -e "$f" ]] || continue
    [[ "$(basename -- "$f")" == "$asset_name" ]] || rm -f -- "$f"
  done

  local sha size
  sha="$(sha256_of "$dest")"
  size="$(stat -c %s -- "$dest")"
  cat > "$dir/README" <<EOF
Calibre (official x86_64 offline tarball) — fetched by scripts/refresh-payload.sh
Version: $ver
Asset: $asset_name
URL: $url
Resolved from: $CALIBRE_DIST_URL
Size: $size bytes
SHA256: $sha
Notes:
  - Official calibre portable tarball; provisioning extracts it to /opt/calibre
    and runs calibre_postinstall from there.
  - Do not rely on stored executable bits on FAT32; provision.sh extracts and fixes modes.
EOF
  log "Calibre $ver: $asset_name ($size bytes, sha256 $sha)"
}

# ---------------------------------------------------------------------------
# 8b. OpenRocket 24.12 official Linux installer (pinned, unpacked to tarball).
# ---------------------------------------------------------------------------
fetch_openrocket() {
  local dir="$APPS_DIR/openrocket"
  local dest="$dir/$OPENROCKET_TARBALL"
  local installer="$WORK_DIR/$OPENROCKET_ASSET"
  mkdir -p "$dir"
  log "fetching OpenRocket $OPENROCKET_VERSION ($OPENROCKET_ASSET)"

  local old_sha=""
  local rebuild=1
  if [[ -f "$dir/README" && -f "$dest" && ! -L "$dest" ]]; then
    old_sha="$(sed -n 's/^SHA256:[[:space:]]*//p' "$dir/README" | head -n 1)"
    if [[ "$old_sha" == "$(sha256_of "$dest")" \
        && "$(grep -c "^Asset: $OPENROCKET_ASSET$" "$dir/README" || true)" == "1" \
        && "$(grep -c "^Tarball: $OPENROCKET_TARBALL$" "$dir/README" || true)" == "1" ]]; then
      rebuild=0
      log "OpenRocket $OPENROCKET_VERSION already staged: $OPENROCKET_TARBALL"
    fi
  fi

  if (( rebuild == 1 )); then
    download_file "$OPENROCKET_URL" "$installer" "OpenRocket $OPENROCKET_VERSION"
    local build
    build="$(mktemp -d "$WORK_DIR/openrocket-build.XXXXXX")" \
      || die "could not create temporary directory for OpenRocket unpack"
    register_cleanup_path "$build"

    # The official install4j installer is a shell script with an embedded app
    # zip followed by a gzip-compressed tar holding the bundled JRE and
    # launcher jars.  Carve those out and build one relocatable tarball.
    python3 - "$installer" "$build" "$OPENROCKET_VERSION" <<'PY' \
      || die "could not unpack OpenRocket installer $OPENROCKET_ASSET"
import io, os, shutil, sys, tarfile, zipfile, zlib

installer, build_dir, version = sys.argv[1:4]
with open(installer, "rb") as fh:
    data = fh.read()

zip_start = data.find(b"PK\x03\x04")
eocd = data.rfind(b"PK\x05\x06")
if zip_start < 0 or eocd < 0 or eocd < zip_start:
    raise SystemExit("embedded application zip not found")
comment_len = int.from_bytes(data[eocd + 20:eocd + 22], "little")
zip_end = eocd + 22 + comment_len
zip_bytes = data[zip_start:zip_end]

required = [
    "OpenRocket",
    "OpenRocket.vmoptions",
    "jar/OpenRocket-%s.jar" % version,
    ".install4j/OpenRocket.png",
    ".install4j/s_q7tte4.png",
]
with zipfile.ZipFile(io.BytesIO(zip_bytes)) as zf:
    names = set(zf.namelist())
    missing = [n for n in required if n not in names]
    if missing:
        raise SystemExit("application zip missing: " + ", ".join(missing))
    for rel in required:
        target = os.path.join(build_dir, rel)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with zf.open(rel) as src, open(target, "wb") as dst:
            shutil.copyfileobj(src, dst)
        os.chmod(target, 0o755 if rel == "OpenRocket" else 0o644)

decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
tar_bytes = decomp.decompress(data[zip_end:])
if not decomp.eof:
    raise SystemExit("embedded installer payload gzip stream is truncated")
with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as tf:
    members = {m.name: m for m in tf.getmembers()}
    for name in ("jre.tar.gz", "i4jruntime.jar", "launcher47cd7162.jar"):
        if name not in members:
            raise SystemExit("installer payload missing: " + name)
    for name in ("i4jruntime.jar", "launcher47cd7162.jar"):
        out = os.path.join(build_dir, ".install4j", name)
        with tf.extractfile(members[name]) as src, open(out, "wb") as dst:
            shutil.copyfileobj(src, dst)
        os.chmod(out, 0o644)
    jre_tar = tf.extractfile(members["jre.tar.gz"]).read()

jre_dir = os.path.join(build_dir, "jre")
os.makedirs(jre_dir, exist_ok=True)
with tarfile.open(fileobj=io.BytesIO(jre_tar), mode="r:gz") as jt:
    root = os.path.realpath(jre_dir)
    for m in jt.getmembers():
        target = os.path.realpath(os.path.join(root, m.name))
        if target != root and not target.startswith(root + os.sep):
            raise SystemExit("unsafe path in bundled JRE archive: " + m.name)
    jt.extractall(jre_dir)
java = os.path.join(jre_dir, "bin", "java")
if not os.path.isfile(java):
    raise SystemExit("bundled JRE is missing bin/java")
os.chmod(java, 0o755)
PY

    rm -f -- "$installer"
    chmod 0755 "$build"
    make_temp_beside "$dest" || die "could not create temporary file for $dest"
    tar --owner=0 --group=0 --numeric-owner -C "$build" -czf "$TMP_PATH" . \
      || die "could not build OpenRocket tarball $dest"
    chmod 0644 "$TMP_PATH" 2>/dev/null || true
    mv -f -- "$TMP_PATH" "$dest" || die "could not move OpenRocket tarball into place: $dest"
    rm -rf -- "$build"
  fi

  local f
  for f in "$dir"/OpenRocket-*.tar.gz; do
    [[ -e "$f" ]] || continue
    [[ "$(basename -- "$f")" == "$OPENROCKET_TARBALL" ]] || rm -f -- "$f"
  done

  local sha size
  sha="$(sha256_of "$dest")"
  size="$(stat -c %s -- "$dest")"
  cat > "$dir/README" <<EOF
OpenRocket $OPENROCKET_VERSION (official Linux installer bundle) — fetched by scripts/refresh-payload.sh
Version: $OPENROCKET_VERSION
Asset: $OPENROCKET_ASSET
Tarball: $OPENROCKET_TARBALL
URL: $OPENROCKET_URL
Size: $size bytes
SHA256: $sha
Notes:
  - Unpacked from the official install4j Linux installer: application launcher,
    OpenRocket-$OPENROCKET_VERSION.jar, bundled OpenJDK 17 JRE and install4j
    launcher jars.
  - Provisioning extracts it to /opt/openrocket, creates the
    /usr/local/bin/openrocket wrapper, desktop entry and hicolor icon.
EOF
  log "OpenRocket $OPENROCKET_VERSION staged: $OPENROCKET_TARBALL ($size bytes, sha256 $sha)"
}

# ---------------------------------------------------------------------------
# 9. Verdad AppImage staging.
# ---------------------------------------------------------------------------
fetch_verdad() {
  local dir="$APPS_DIR/verdad"
  local src="${VERDAD_SRC:-}"
  [[ -n "$src" && -f "$src" ]] \
    || die "Verdad AppImage source not available: ${src:-<unresolved>} (place verdad-VERSION-Linux-x86_64.AppImage in assets/ or staging/appimage/verdad/, or set VERDAD_APPIMAGE)"
  validate_verdad_appimage_file "$src" "Verdad AppImage source"
  mkdir -p "$dir"

  local payload_verdad_real src_real base dest dest_real
  payload_verdad_real="$(realpath -m -- "$PAYLOAD_VERDAD_DIR" 2>/dev/null || printf '%s' "$PAYLOAD_VERDAD_DIR")"
  src_real="$(realpath -m -- "$src" 2>/dev/null || printf '%s' "$src")"
  base="$(basename -- "$src")"
  dest="$dir/$base"
  dest_real="$(realpath -m -- "$dest" 2>/dev/null || printf '%s' "$dest")"
  if [[ "$src_real" == "$payload_verdad_real" || "$src_real" == "$payload_verdad_real"/* || "$src_real" == "$dest_real" ]] \
      || [[ -e "$dest" && "$src" -ef "$dest" ]]; then
    die "refusing to hash/bless Verdad AppImage already in the payload destination as a fresh source: $src (supply the original from assets/, staging/appimage/verdad/, or VERDAD_APPIMAGE outside payload)"
  fi
  if [[ -f "$dest" && ! -L "$dest" ]]; then
    if cmp -s -- "$src" "$dest"; then
      log "Verdad AppImage already staged and verified: $base"
    else
      copy_file_atomic_verified "$src" "$dest" "Verdad AppImage $base"
      log "Verdad AppImage staged atomically: $base"
    fi
  else
    copy_file_atomic_verified "$src" "$dest" "Verdad AppImage $base"
    log "Verdad AppImage staged atomically: $base"
  fi
  validate_verdad_appimage_file "$dest" "staged Verdad AppImage"

  # Remove older Verdad AppImages so the stick holds only the current one.
  local f
  for f in "$dir"/verdad-*.AppImage; do
    [[ -e "$f" || -L "$f" ]] || continue
    if [[ "$(basename -- "$f")" != "$base" ]]; then
      rm -f -- "$f" || die "failed to remove older Verdad AppImage: $f"
      log "removed older Verdad AppImage: $(basename -- "$f")"
    fi
  done

  local ver sha size source_label
  ver="$(printf '%s' "$base" | sed -n 's/^verdad-\([^-]*\)-Linux-x86_64\.AppImage$/\1/p')"
  [[ -n "$ver" ]] || ver="unknown"
  sha="$(sha256_of "$dest")"
  size="$(stat -c %s -- "$dest")"
  source_label="${VERDAD_SRC_SOURCE:-$src}"
  cat > "$dir/README" <<EOF
Verdad $ver (Linux x86_64 AppImage) — staged by scripts/refresh-payload.sh
File: $base
Version: $ver
Source: $source_label
Size: $size bytes
SHA256: $sha
Install destinations (preseed/provision.sh):
  - AppImage          -> /opt/verdad/verdad.AppImage
  - launcher wrapper  -> /usr/local/bin/verdad
  - desktop entry     -> /usr/share/applications/verdad.desktop
  - icon              -> /usr/share/icons/hicolor/... (or apps/verdad/verdad.png)

Notes:
  - Self-contained AppImage (no release zip is required or unpacked).
  - SWORD modules are shared separately: MINT_DATA/files/.sword (or
    shared/.sword) is moved to /srv/shared/.sword and symlinked as ~/.sword
    for both accounts; Verdad per-user data stays under ~/.config/verdad.
EOF
  log "Verdad $ver staged: $base ($size bytes, sha256 $sha, source $source_label)"
}

# ---------------------------------------------------------------------------
# 10. Mirror ~/.sword to payload/files/.sword.
# ---------------------------------------------------------------------------
sync_sword() {
  if [[ ! -d "$SWORD_SRC" ]]; then
    log "no SWORD user data at $SWORD_SRC; skipping files/.sword"
    return 0
  fi
  warn_symlink_derefs "SWORD_SRC" "$SWORD_SRC"
  if [[ -z "$(find -L "$SWORD_SRC" -type f -print -quit 2>/dev/null)" ]]; then
    log "no SWORD user data at $SWORD_SRC; skipping files/.sword"
    return 0
  fi
  mkdir -p "$FILES_DIR/.sword"
  rsync -aL --delete "$SWORD_SRC/" "$FILES_DIR/.sword/" \
    || die "rsync failed mirroring $SWORD_SRC -> $FILES_DIR/.sword"
  log "mirrored $SWORD_SRC -> payload/files/.sword (symlinks dereferenced; $(find -L "$FILES_DIR/.sword" -type f | wc -l) files, $(du -shL "$FILES_DIR/.sword" | awk '{print $1}'))"
}

if ((SKIP_APPS == 0)); then
  fetch_freecad
  fetch_prusaslicer
  fetch_calibre
  fetch_openrocket
  fetch_verdad
else
  log "skipping app downloads (--skip-apps)"
fi
if ((SKIP_FILES == 0)); then
  sync_sword
else
  log "skipping ~/.sword copy (--skip-files)"
fi

# ---------------------------------------------------------------------------
# 11. Summary.
# ---------------------------------------------------------------------------
log "done. payload: $PAYLOAD_DIR"
log "  debs:  $(find -L "$DEBS_DIR" -maxdepth 1 -name '*.deb' | wc -l) files, $(du -shL "$DEBS_DIR" | awk '{print $1}')"
log "  apps:  $(du -shL "$APPS_DIR" | awk '{print $1}')"
log "  files: $(du -shL "$FILES_DIR" | awk '{print $1}')"
log "  shared: $(du -shL "$SHARED_DIR" | awk '{print $1}')"
if ((UPDATE_BASE == 1)) && [[ -f "$PAYLOAD_DIR/base-updates.tsv" ]]; then
  log "  base-updates.tsv: $(awk 'END {print NR}' "$PAYLOAD_DIR/base-updates.tsv") packages"
fi
