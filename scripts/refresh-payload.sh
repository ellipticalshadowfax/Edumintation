#!/usr/bin/env bash
#
# Refresh the offline MINT_DATA payload for the Linux Mint 22.3 autoinstall.
#
#   - Resolves and downloads the full APT dependency closure for the packages
#     in config/packages.list (plus any extra packages or dropped .debs) into
#     payload/debs/ using a throwaway, root-less APT state on this build host.
#   - Regenerates payload/debs/Packages.gz with dpkg-scanpackages.
#   - Downloads the latest stable FreeCAD x86_64 AppImage, the pinned
#     PrusaSlicer 2.8.1 official AppImage and the Calibre x86_64 tarball into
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
#   --skip-apps     Skip FreeCAD/PrusaSlicer/Calibre/Verdad downloads (APT repo
#                   only). WARNING: provisioning requires all four app payloads
#                   and will fail at install time unless payload/apps already
#                   contains them.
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
#   VERDAD_APPIMAGE=...  Verdad AppImage file path (must exist). When unset, the
#                        script looks for verdad-*-Linux-x86_64.AppImage in:
#                        assets/, staging/appimage/verdad/, then payload/apps/verdad/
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
PAYLOAD_MARKER=".edumintation-payload"

# Refuse dangerous --payload targets before creating or deleting anything.
# An existing non-empty directory must carry our marker (the checkout's own
# payload/ is trusted); new/empty directories get the marker written.
validate_payload_dir() {
    local pd_real home_real project_real project_payload_real trusted_project=0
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
        case "$project_real/" in
            "$pd_real"/*) die "refusing --payload $PAYLOAD_DIR: it contains this repository ($project_real)" ;;
        esac
    fi
    if [[ -e "$PAYLOAD_DIR" && ! -d "$PAYLOAD_DIR" ]]; then
        die "--payload path exists and is not a directory: $PAYLOAD_DIR"
    fi
    if [[ -d "$PAYLOAD_DIR" ]] && [[ -n "$(find "$PAYLOAD_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]]; then
        if [[ "$trusted_project" -eq 0 && ! -f "$PAYLOAD_DIR/$PAYLOAD_MARKER" ]]; then
            die "refusing to use non-empty $PAYLOAD_DIR as payload: missing marker $PAYLOAD_MARKER (choose an empty/new directory, or add the marker after verifying the directory is a payload)"
        fi
    fi
    mkdir -p -- "$PAYLOAD_DIR" || die "could not create payload directory $PAYLOAD_DIR"
    if [[ "$trusted_project" -eq 0 && ! -f "$PAYLOAD_DIR/$PAYLOAD_MARKER" ]]; then
        printf 'Edumintation payload marker: refresh-payload.sh refuses non-empty directories without it.\n' \
            > "$PAYLOAD_DIR/$PAYLOAD_MARKER" \
            || die "could not write payload marker $PAYLOAD_DIR/$PAYLOAD_MARKER"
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

resolve_verdad_appimage() {
  if [[ -n "$VERDAD_APPIMAGE" ]]; then
    [[ -f "$VERDAD_APPIMAGE" ]] \
      || die "VERDAD_APPIMAGE is set but is not a regular file: $VERDAD_APPIMAGE (place verdad-VERSION-Linux-x86_64.AppImage in assets/ or point VERDAD_APPIMAGE at an existing AppImage)"
    [[ -s "$VERDAD_APPIMAGE" ]] || die "VERDAD_APPIMAGE is empty: $VERDAD_APPIMAGE"
    VERDAD_SRC="$VERDAD_APPIMAGE"
    VERDAD_SRC_SOURCE="VERDAD_APPIMAGE=$VERDAD_APPIMAGE"
    return 0
  fi
  local dir candidate
  local candidates=()
  for dir in "$ASSETS_DIR" "$STAGING_VERDAD_DIR" "$PAYLOAD_VERDAD_DIR"; do
    candidates=()
    if [[ -d "$dir" ]]; then
      while IFS= read -r candidate; do
        [[ -n "$candidate" ]] && candidates+=("$candidate")
      done < <(find -L "$dir" -maxdepth 1 -type f -name 'verdad-*-Linux-x86_64.AppImage' -print 2>/dev/null | LC_ALL=C sort)
    fi
    if (( ${#candidates[@]} > 0 )); then
      if (( ${#candidates[@]} > 1 )); then
        warn "multiple Verdad AppImages found in $dir; using ${candidates[0]} (set VERDAD_APPIMAGE to choose explicitly)"
      fi
      VERDAD_SRC="${candidates[0]}"
      VERDAD_SRC_SOURCE="$dir/$(basename -- "${candidates[0]}")"
      return 0
    fi
  done
  die "Verdad AppImage not found (checked VERDAD_APPIMAGE, $ASSETS_DIR/verdad-*-Linux-x86_64.AppImage, $STAGING_VERDAD_DIR/verdad-*-Linux-x86_64.AppImage, and $PAYLOAD_VERDAD_DIR/verdad-*-Linux-x86_64.AppImage). Place verdad-VERSION-Linux-x86_64.AppImage in assets/ or set VERDAD_APPIMAGE=/path/to/verdad-VERSION-Linux-x86_64.AppImage, then re-run (no release zip is needed)."
}

if ((SKIP_APPS == 0)); then
  resolve_verdad_appimage
  log "Verdad AppImage source: $VERDAD_SRC_SOURCE"
else
  warn "--skip-apps: skipping FreeCAD/PrusaSlicer/Calibre/Verdad staging; provisioning requires those app payloads and will fail unless payload/apps already contains them"
fi

mkdir -p "$DEBS_DIR" "$APPS_DIR" "$FILES_DIR" "$SHARED_DIR" "$SCRATCH_DIR" "$WORK_DIR"

# ---------------------------------------------------------------------------
# 0b. Preserve payload/shared: mirror staging/shared when it is a directory.
# ---------------------------------------------------------------------------
STAGING_SHARED="$PROJECT_DIR/staging/shared"
if [[ -d "$STAGING_SHARED" ]]; then
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete "$STAGING_SHARED/" "$SHARED_DIR/" \
      || die "rsync failed mirroring $STAGING_SHARED -> $SHARED_DIR"
  else
    rm -rf -- "$SHARED_DIR"
    mkdir -p "$SHARED_DIR"
    cp -a "$STAGING_SHARED/." "$SHARED_DIR/" \
      || die "cp -a failed copying $STAGING_SHARED -> $SHARED_DIR"
  fi
  log "mirrored $STAGING_SHARED -> payload/shared ($(find "$SHARED_DIR" -type f | wc -l) files, $(du -sh "$SHARED_DIR" | awk '{print $1}'))"
else
  log "no staging/shared directory at $STAGING_SHARED; preserving payload/shared contents"
fi

# ---------------------------------------------------------------------------
# 1. Add dropped .debs to the local repo and collect package requests.
# ---------------------------------------------------------------------------
DROPPED_SPECS=()   # pkg=version requests so apt resolves the exact dropped deb
for deb in "${EXTRA_DEBS[@]}"; do
  [[ -f "$deb" ]] || die "dropped .deb not found: $deb"
  dpkg-deb --info "$deb" >/dev/null 2>&1 || die "not a valid .deb: $deb"
  pkg="$(dpkg-deb -f "$deb" Package)"
  ver="$(dpkg-deb -f "$deb" Version)"
  arch="$(dpkg-deb -f "$deb" Architecture)"
  # Reject foreign-architecture debs before copying or registering them.
  if [[ "$arch" != "amd64" && "$arch" != "all" ]]; then
    die "$(basename -- "$deb") has architecture $arch; target is amd64 (refusing to copy/register it)"
  fi
  cp -f -- "$deb" "$DEBS_DIR/$(basename -- "$deb")" \
    || die "failed to copy dropped .deb $deb into $DEBS_DIR (check permissions/free space)"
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
rebuild_index() {
  local err="$WORK_DIR/dpkg-scanpackages.err"
  (cd "$DEBS_DIR" && dpkg-scanpackages -m . /dev/null 2>"$err" | gzip -9n > Packages.gz) \
    || { if [ -s "$err" ]; then cat "$err" >&2; fi; die "failed to rebuild $DEBS_DIR/Packages.gz (dpkg-scanpackages/gzip failed; check $DEBS_DIR permissions and free space)"; }
  gzip -t "$DEBS_DIR/Packages.gz" \
    || die "corrupt $DEBS_DIR/Packages.gz after index rebuild"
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
  local uris_file="$WORK_DIR/uris-$label.txt"
  local print_uris_err="$WORK_DIR/print-uris-$label.err"
  rm -rf -- "$empty_archives"
  mkdir -p "$empty_archives/partial"
  if ! apt-get install -y --no-install-recommends --print-uris \
    -o "Dir::Cache::archives=$empty_archives" \
    "${targets[@]}" 2>"$print_uris_err" \
    | awk 'substr($0,1,1) == "\x27" {print $2}' > "$uris_file"; then
    if [ -s "$print_uris_err" ]; then cat "$print_uris_err" >&2; fi
    die "apt-get --print-uris failed while resolving $label: ${targets[*]}"
  fi
  (($(wc -l < "$uris_file") > 0)) || die "apt-get --print-uris returned no package URIs for $label"
  COPY_NEW_COUNT=0
  COPY_MISSING_COUNT=0
  COPY_LIST_FILE="$WORK_DIR/debs-$label.txt"
  : > "$COPY_LIST_FILE"
  local fname cached dest
  while IFS= read -r fname; do
    fname="$(basename -- "$fname")"
    [[ -n "$fname" ]] || continue
    printf '%s\n' "$fname" >> "$COPY_LIST_FILE"
    cached="$APT_STATE/var/cache/apt/archives/$fname"
    dest="$DEBS_DIR/$fname"
    if [[ -f "$cached" ]]; then
      if [[ -f "$dest" ]] && cmp -s -- "$cached" "$dest"; then
        continue
      fi
      cp -f -- "$cached" "$dest"
      COPY_NEW_COUNT=$((COPY_NEW_COUNT + 1))
    elif [[ -f "$dest" ]]; then
      continue
    else
      warn "$label deb missing from cache and payload: $fname"
      COPY_MISSING_COUNT=$((COPY_MISSING_COUNT + 1))
    fi
  done < "$uris_file"
  if (( COPY_MISSING_COUNT > 0 )); then
    die "$COPY_MISSING_COUNT $label deb(s) missing from cache and payload; payload/debs is incomplete"
  fi
  log "payload/debs: $(find "$DEBS_DIR" -maxdepth 1 -name '*.deb' | wc -l) debs ($COPY_NEW_COUNT updated this run)"
}

copy_target_debs closure "${REQ_TARGETS[@]}"

# ---------------------------------------------------------------------------
# 5b. Optional build-time base-upgrade set (--update-base).
# ---------------------------------------------------------------------------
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
    : > "$tsv"
    return 0
  fi

  local names=()
  local name mver cver
  while IFS=$'\t' read -r name mver; do
    names+=("$name")
  done < "$packages_tsv"

  apt-cache policy "${names[@]}" > "$policy" 2>"$policy_err" || true
  awk '
    /^[^[:space:]]+:$/ {
      pkg = substr($0, 1, length($0) - 1)
      next
    }
    /^[[:space:]]+Candidate:/ {
      v = $2
      if (pkg != "" && v != "" && v != "(none)") print pkg "\t" v
      pkg = ""
    }
  ' "$policy" > "$cand_tsv"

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
    : > "$tsv"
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
    [[ -f "$d" ]] || continue
    pkg="$(dpkg-deb -f "$d" Package 2>/dev/null || true)"
    ver="$(dpkg-deb -f "$d" Version 2>/dev/null || true)"
    [[ -n "$pkg" && -n "$ver" ]] || continue
    printf '%s\t%s\t%s\t%s\n' "$pkg" "$ver" "$(basename -- "$d")" "$(stat -c %s -- "$d")" >> "$deb_index"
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
    total_size=$((total_size + $(stat -c %s -- "$deb_path")))
    base_count=$((base_count + 1))
  done < "$selected_files"
  if (( base_count != newer )); then
    die "base-updates.tsv has $base_count entries but $newer base packages were selected (missing .deb?)"
  fi
  LC_ALL=C sort -t $'\t' -k1,1 "$tmp_tsv" > "$tsv"

  # Drop superseded copies of the same package (different Version only).
  local removed=0 olds old
  while IFS=$'\t' read -r pkg ver sha; do
    [[ -n "$pkg" ]] || continue
    olds="$(awk -F'\t' -v p="$pkg" -v v="$ver" '$1 == p && $2 != v { print $3 }' "$deb_index")"
    while IFS= read -r old; do
      [[ -n "$old" ]] || continue
      if [[ -f "$DEBS_DIR/$old" ]]; then
        rm -f -- "$DEBS_DIR/$old"
        removed=$((removed + 1))
        log "base update: removed superseded deb $old (kept $pkg $ver)"
      fi
    done <<< "$olds"
  done < "$tsv"

  log "base update: wrote $tsv ($base_count packages, $total_size bytes / $((total_size / 1024 / 1024)) MiB, $removed superseded deb(s) removed)"
}

if ((UPDATE_BASE == 1)); then
  update_base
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
    if [[ -f "$dest" && "$old_sha" == "$(sha256_of "$dest")" && "$(grep -c "^Asset: $asset_name\$" "$dir/README" || true)" == "1" ]]; then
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
    if [[ -f "$dest" && "$old_sha" == "$(sha256_of "$dest")" && "$(grep -c "^Asset: $PRUSA_ASSET\$" "$dir/README" || true)" == "1" ]]; then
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
    if [[ -f "$dest" && "$old_sha" == "$(sha256_of "$dest")" && "$(grep -c "^Asset: $asset_name\$" "$dir/README" || true)" == "1" ]]; then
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
# 9. Verdad AppImage staging.
# ---------------------------------------------------------------------------
fetch_verdad() {
  local dir="$APPS_DIR/verdad"
  local src="${VERDAD_SRC:-}"
  [[ -n "$src" && -f "$src" ]] \
    || die "Verdad AppImage source not available: ${src:-<unresolved>} (place verdad-VERSION-Linux-x86_64.AppImage in assets/ or set VERDAD_APPIMAGE)"
  mkdir -p "$dir"

  local base dest
  base="$(basename -- "$src")"
  dest="$dir/$base"
  if [[ "$src" -ef "$dest" ]]; then
    log "Verdad AppImage already in payload: $base"
  else
    cp -f -- "$src" "$dest" \
      || die "failed to copy Verdad AppImage $src into $dir"
  fi

  # Remove older Verdad AppImages so the stick holds only the current one.
  local f
  for f in "$dir"/verdad-*.AppImage; do
    [[ -e "$f" ]] || continue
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
  if [[ ! -d "$SWORD_SRC" ]] || [[ -z "$(find "$SWORD_SRC" -type f -print -quit 2>/dev/null)" ]]; then
    log "no SWORD user data at $SWORD_SRC; skipping files/.sword"
    return 0
  fi
  mkdir -p "$FILES_DIR/.sword"
  rsync -a --delete "$SWORD_SRC/" "$FILES_DIR/.sword/" \
    || die "rsync failed mirroring $SWORD_SRC -> $FILES_DIR/.sword"
  log "mirrored $SWORD_SRC -> payload/files/.sword ($(find "$FILES_DIR/.sword" -type f | wc -l) files, $(du -sh "$FILES_DIR/.sword" | awk '{print $1}'))"
}

if ((SKIP_APPS == 0)); then
  fetch_freecad
  fetch_prusaslicer
  fetch_calibre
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
log "  debs:  $(find "$DEBS_DIR" -maxdepth 1 -name '*.deb' | wc -l) files, $(du -sh "$DEBS_DIR" | awk '{print $1}')"
log "  apps:  $(du -sh "$APPS_DIR" | awk '{print $1}')"
log "  files: $(du -sh "$FILES_DIR" | awk '{print $1}')"
log "  shared: $(du -sh "$SHARED_DIR" | awk '{print $1}')"
if ((UPDATE_BASE == 1)) && [[ -f "$PAYLOAD_DIR/base-updates.tsv" ]]; then
  log "  base-updates.tsv: $(awk 'END {print NR}' "$PAYLOAD_DIR/base-updates.tsv") packages"
fi