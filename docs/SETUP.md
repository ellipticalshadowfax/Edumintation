# Detailed setup and operations

New to the project? Follow the README's [Prerequisites → Install → Run → Verify](../README.md) flow first; this file is the full reference for building, writing sticks, staging changes, VM testing and provisioning.

Contents:

1. [Build host packages](#1-build-host-packages-debianubuntumint)
2. [Configure packages and sources](#2-configure-packages-and-sources)
3. [Build the offline payload](#3-build-the-offline-payload)
4. [Build the remastered ISO](#4-build-the-remastered-iso)
5. [Write the USB stick](#5-write-the-usb-stick)
6. [Staging changes without reflashing](#6-staging-changes-without-reflashing)
7. [Two accounts, shared folder, quota and parental controls](#7-two-accounts-shared-folder-quota-and-parental-controls)
8. [Test in a VM (offline)](#8-test-in-a-vm-offline)
9. [What the dialogs and provisioning do](#9-what-the-dialogs-and-provisioning-do)
10. [Customizing](#10-customizing)
11. [Known limitations](#11-known-limitations)
12. [Before your first real install](#12-before-your-first-real-install)

[Repository layout](#repository-layout)

## Repository layout

```
config/packages.list       apt packages + build-host APT sources
preseed/mint.seed          Ubiquity preseed (debconf answers, hooks)
preseed/preinstall.sh      disk chooser (serial/WWN, size policy), erase confirm,
                           NIC warning, two identity forms, final review
preseed/provision.sh       offline post-install provisioning into /target
                           (progress phases, first-boot guides/reports, explicit reboot)
preseed/success.sh         Ubiquity success_command wrapper (runs provision.sh,
                           keeps the session live if it fails)
preseed/mint-driver-check.sh  helper on the installed system for missing drivers
scripts/edumintation.sh    unified TUI/CLI entry point (status dashboard, doctor, actions)
scripts/build-iso.sh       remaster stock ISO (xorriso) → out/linuxmint-22.3-autoinstall.iso
                           (atomic output; failed rebuild keeps previous ISO)
scripts/refresh-payload.sh build payload/ (local APT repo + apps + files)
scripts/write-usb.sh       preflight, write ISO to USB, add FAT32 MINT_DATA, copy payload/ISO/tools
scripts/replicate-usb.sh   clone an installed machine's setup onto a blank USB stick
scripts/sync-to-stick.sh   copy staging changes onto a mounted MINT_DATA in place
scripts/test-vm.sh         QEMU/KVM BIOS/UEFI harness (offline, QMP helpers)
man/                       roff manual pages: edumintation(1), one per script, mint-autoinstall(7)
docs/SETUP.md              this file
```

Build artifacts are ignored: `out/`, `payload/`, `staging/`, `scratch/`. Binary inputs/outputs (`*.iso`, `*.deb`, `assets/*.zip`) are ignored too.

**Easiest entry point:** run `sudo scripts/edumintation.sh` for the interactive TUI menu (Build remastered ISO, Fetch offline payload, Write USB stick, Sync changes to stick, Test in VM, Clone this machine, Doctor / preflight, Quit) with a status dashboard.

- The interactive TUI (including `--no-tui`) requires root/sudo; a non-root invocation exits 1 and prints a `sudo` hint.
- `scripts/edumintation.sh status` prints a plain status dashboard; `scripts/edumintation.sh doctor` prints a non-interactive preflight report (`[OK]`/`[WARN]`/`[FAIL]`, exit 0 if no failures else 1; `doctor` does not require `unzip`). Both work as your normal user or root.
- `--no-tui` uses numbered plain prompts. The TUI picks `whiptail`, else `dialog`, else plain menus.
- The TUI runs `write-usb.sh`/`replicate-usb.sh` directly as root, passes `--payload "$PAYLOAD_USED"` to `refresh-payload.sh` (so `PAYLOAD`/`PAYLOAD_DIR` are honored), and passes `--yes` to `write-usb.sh` only when no stale ISO/payload artifacts need confirmation (stale artifacts leave write-usb's own warning/gate active).
- Long actions log to `${XDG_CACHE_HOME:-$HOME/.cache}/edumintation/logs/` (when run as root, defaults use root's passwd home, e.g. `/root/.cache/edumintation/logs/`, even if `HOME` is preserved; explicit `LOG_DIR`/`XDG_CACHE_HOME`/`CONFIG_FILE`/`EDUMINTATION_CONFIG` honored). Interactive Clone runs directly on the terminal so its chooser/confirmation gets a TTY (its log records only the command and exit status). The chosen stock ISO and out ISO are saved in `~/.config/edumintation.conf` (`/root/.config/edumintation.conf` as root).
- Environment overrides: `STOCK_ISO`, `PRESEED_DIR`, `MAN_DIR`, `OUT_ISO`, `PAYLOAD_DIR`/`PAYLOAD`, `STAGING`, `VERDAD_APPIMAGE`, `TMPDIR`, `CONFIG_FILE`/`EDUMINTATION_CONFIG`, `LOG_DIR`/`XDG_CACHE_HOME`.

Manual pages live in `man/` and are copied into the ISO at `/preseed/man/` by `scripts/build-iso.sh`. Provisioning installs the target helper pages (`mint-driver-check(1)`, `mint-user-limit(1)`, `mint-first-steps(1)`, `mint-autoinstall(7)`) and the application launcher pages (`verdad(1)`, `freecad(1)`, `prusa-slicer(1)`, `calibre(1)`, `openrocket(1)`, `comaps(1)`) into `/usr/share/man` on the installed system; the build-host script pages are only in `/preseed/man` and the repository. View any page from the repository root with `man -l man/mint-autoinstall.7` (install flow, logs, offline recovery) or, for a script or application, `man -l man/write-usb.1` (replace `write-usb` with `edumintation`, `build-iso`, `refresh-payload`, `replicate-usb`, `sync-to-stick`, `test-vm`, `mint-driver-check`, `mint-user-limit`, `mint-first-steps`, `verdad`, `freecad`, `prusa-slicer`, `calibre`, `openrocket` or `comaps`). Each script's `--help` prints the same options at runtime.

## 1. Build host packages (Debian/Ubuntu/Mint)

```bash
sudo apt-get install xorriso python3 curl dpkg-dev rsync util-linux \
  dosfstools mtools qemu-system-x86 qemu-utils ovmf imagemagick
# optional TUI front ends (plain numbered menus work without them):
sudo apt-get install whiptail
# optional, only for test-vm.sh check-installed (guestfish):
sudo apt-get install libguestfs-tools
```

- `xorriso`, `python3`, `curl`, `dpkg-dev`/`dpkg-scanpackages`, `rsync`, `util-linux` (sfdisk, lsblk, blockdev) build the ISO/payload. Verdad is staged as a self-contained AppImage, so no zip/unzip is required. Tool errors print `apt-get install` hints.
- `dosfstools` (`mkfs.vfat`) is needed by `write-usb.sh`; `mtools` (`mcopy`/`mmd`/`mdir`) and `qemu-utils` (`qemu-img`) by `test-vm.sh`.
- **ImageMagick (`convert`) is required** for `test-vm.sh screenshot` PNG output and is checked before screendump. `tesseract-ocr` is not used by the scripts.
- `whiptail` (preferred) or `dialog` (fallback) give `scripts/edumintation.sh` and `replicate-usb.sh` their full-screen TUI; without either, plain numbered/prompt menus are used.
- `sudo` is needed for the interactive `scripts/edumintation.sh` TUI (including `--no-tui`), `write-usb.sh` (build host), and `replicate-usb.sh` (installed machine), plus installing these packages; `scripts/edumintation.sh status`/`doctor` and the other build scripts (`build-iso.sh`, `refresh-payload.sh`, `sync-to-stick.sh`, `test-vm.sh`) run as your normal user or root.
- Internet is needed only for `refresh-payload.sh` (and `apt-get install`). Disk space on the build host: allow ~10 GB+ free for the stock ISO (~3.1 GB), build ISO (~3.1 GB / ~2.9 GiB), and payload (~3.3 GB / ~3.1 GiB); total artifacts ~9.5 GB (~8.8 GiB) with the current default payload. Replacing an existing ISO peaks at ~12.6 GB because `build-iso.sh` writes a sibling temporary ISO before `mv`. Each installed machine keeps a ~6.4 GB (~6.0 GiB) retained artifact at `/var/lib/edumintation/`.
- USB stick: **16 GB recommended.** `write-usb.sh` refuses only devices below the computed minimum — ISO partitions ~2.9 GiB + `MINT_DATA` (payload ~3.1 GiB + ISO copy ~2.9 GiB) + 128 MiB margin (about 9.6 GB / 9.0 GiB with the current default payload). Installed target disks under 8 GiB are refused by the installer; 8–16 GiB disks warn clearly (base OS may proceed, offline provisioning/cloning need more; 16 GB+ recommended) and require explicit confirmation.
- **Stock ISO:** download Linux Mint 22.3 Cinnamon (Zena) from <https://www.linuxmint.com/edition.php?id=326> (direct mirror: <https://pub.linuxmint.io/stable/22.3/>) and verify it per <https://linuxmint.com/verify.php>; save as `linuxmint-22.3-cinnamon-64bit.iso` in the repository root or point `STOCK_ISO` at it.
- **Verdad AppImage:** download `verdad-<version>-Linux-x86_64.AppImage` from <https://github.com/mozmck/verdad/releases> into `assets/` or point `VERDAD_APPIMAGE` at it. No release zip/unzip is needed.

## 2. Configure packages and sources

Edit [`../config/packages.list`](../config/packages.list):

- Lines that do not start with `deb ` are package names installed on every target.
- `deb [trusted=yes ...]` lines are HTTPS temporary APT sources used only on the build host to download those packages and their dependencies. Noble sources are Ubuntu 24.04; PPAs supply Inkscape, LibreOffice, and Timekpr-nExT. Only `ppa:mjasnik/ppa` (Timekpr-nExT) is build-time only; the Inkscape and LibreOffice PPA keyrings/sources ARE installed on the target so online updates work later. The default list also includes `quota`, the educational apps (`gcompris-qt`, `tuxmath`, `qalculate-gtk`, `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `dia`), and the Qt6 runtime packages for CoMaps.

If you change the package list, also update the `PKGS=(...)` array in `preseed/provision.sh` so the offline installer installs and verifies the same names. (The preseed hook runs entirely offline; it does not read `config/packages.list` from the host.)

## 3. Build the offline payload

```bash
scripts/refresh-payload.sh
```

What it does (safe to re-run; existing downloads are reused after verification):

- Creates a throwaway root-less APT state in the cache directory, downloads the dependency closure for `config/packages.list` with `apt-get --download-only --no-install-recommends` into `payload/debs/`, and regenerates `Packages.gz` with `dpkg-scanpackages`. `Packages.gz` and `.deb` copies are installed atomically via same-directory temp file + `mv`; existing payload debs are verified against APT checksum metadata (SHA256/SHA512/MD5) or byte-compared with the APT cache before reuse, and a mismatch is replaced. All APT sources are HTTPS (still `[trusted=yes]`).
- Downloads the latest stable FreeCAD x86_64 AppImage (tracks GitHub `releases/latest`, unpinned), pinned PrusaSlicer 2.8.1 AppImage, the official Calibre tarball, and the pinned OpenRocket 24.12 official Linux installer (unpacked at build time into `OpenRocket-24.12-linux-x86_64.tar.gz` with its bundled JRE 17) into `payload/apps/<app>/` with README/sha256.
- Stages the Verdad Linux x86_64 AppImage into `payload/apps/verdad/` (removing older Verdad AppImages) and writes a README recording file, version, source, size, sha256 and install destinations. **No release zip is needed** (no zip/unzip tool is used). Download the AppImage from <https://github.com/mozmck/verdad/releases>. The source is resolved before any APT work from `VERDAD_APPIMAGE` (set to the AppImage path), `assets/verdad-*-Linux-x86_64.AppImage`, or `staging/appimage/verdad/verdad-*-Linux-x86_64.AppImage`. An existing `payload/apps/verdad/` is **never** a source; destinations are excluded by canonical path, and a `VERDAD_APPIMAGE` resolving inside `payload/apps/verdad/` is rejected. The source must be a non-empty regular file with ELF magic (`7f454c46`), is validated before hashing/README, and is staged atomically; if none is found the script fails before any APT work.
- Mirrors `~/.sword` (if present) into `payload/files/.sword/`. Note: when run as root/sudo the default `~/.sword` is root's home; set `SWORD_SRC` explicitly to your user's `.sword` directory.
- Creates `payload/shared/` and mirrors `staging/shared/` into it when present (existing `payload/shared/` contents are preserved when `staging/shared/` is absent).

Options:

- `[extra-package ...]` — extra package names may be passed as positional arguments (`scripts/refresh-payload.sh extra-pkg ...`).
- `--deb PATH` — add a local `.deb` plus its missing dependencies and register the package (repeatable).
- `--payload DIR` (or `--payload=DIR`) — write the payload to another dedicated directory (alias for `PAYLOAD_DIR=DIR`). `/`, `$HOME`, directories containing this repository, and existing non-empty directories without a valid `.edumintation-payload` marker are refused. A valid marker is a regular non-symlink file owned by the invoking user (effective UID, or `SUDO_UID` under sudo), ≤4096 bytes, whose content is exactly `EDUMINTATION-PAYLOAD-MARKER v1` plus the explanatory `Edumintation offline payload directory. Managed by scripts/refresh-payload.sh.` line; the exact legacy one-line marker (`Edumintation payload marker: refresh-payload.sh refuses non-empty directories without it.`) is also accepted. New/empty directories get the current two-line marker atomically; the checkout's own `payload/` is trusted by path.
- `--skip-apps` — skip FreeCAD/PrusaSlicer/Calibre/Verdad/OpenRocket staging (APT repo only). Warns that provisioning requires all five app payloads and will fail at install time unless `payload/apps/` already contains them.
- `--skip-files` — skip copying `~/.sword`.
- `--update-base` — add newer base-package versions (see below).
- `--iso PATH` — installer ISO for `--update-base` (default: `out/linuxmint-22.3-autoinstall.iso`).
- `-h`/`--help` — show help.

Symlinks in local sources (`--deb` files, the Verdad AppImage source, `staging/shared/`, and `SWORD_SRC`/`~/.sword`) are allowed and dereferenced to regular files/directories with a visible warning listing the count and sample target paths; broken links, symlink loops, and links or direct entries to special files such as FIFOs/devices/sockets are refused (`staging/shared/` and `~/.sword` mirror with `rsync -aL`/`cp -aL`; size checks follow symlinks).

Environment: `CONFIG_FILE`, `PAYLOAD_DIR`, `SCRATCH_DIR`, `APT_STATE`, `SWORD_SRC`, `VERDAD_APPIMAGE`, `ISO`.

### Optional build-time base updates (`--update-base`)

By default the deployed base packages are the versions frozen in the Linux Mint ISO. To ship newer repository versions without touching the ISO squashfs, build the ISO first and then run:

```bash
scripts/refresh-payload.sh --update-base --iso out/linuxmint-22.3-autoinstall.iso
```

`--update-base` extracts `/casper/filesystem.manifest` (minus `filesystem.manifest-remove`) from the ISO with `xorriso`, resolves each package's newer candidate in the throwaway APT state (`apt-cache policy` failure aborts rather than overwriting `base-updates.tsv` with an empty list), downloads the newer `.deb`s plus dependencies into `payload/debs/`, and writes `payload/base-updates.tsv` atomically (sorted `name<TAB>version<TAB>sha256` lines). Superseded copies of the same package are deleted only after a validated new `Packages.gz` excluding them has been installed atomically. Kernel/boot-chain packages are excluded in v1 (`linux-image*`, `linux-modules*`, `linux-headers*`, `linux-generic*`, `linux-signed*`, `grub*`, `shim*`); `linux-firmware` is included. At install time `provision.sh` installs the listed names from the local repo with `--no-remove` after the normal packages, verifies each is at the recorded version, and aborts on any proposed removal. The replicator uses the `base-updates.tsv` versions as baseline overrides, and the file is retained in `/var/lib/edumintation/payload/`. Measured on the 22.3 build host the update set was ~667 packages / ~0.8 GB in a worst case; a 16 GB stick remains the practical recommendation (the writer enforces the computed minimum).

## 4. Build the remastered ISO

```bash
scripts/build-iso.sh
# If the stock ISO is elsewhere (or named differently):
# STOCK_ISO=~/Downloads/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh
```

Download the stock ISO from <https://www.linuxmint.com/edition.php?id=326> (direct mirror: <https://pub.linuxmint.io/stable/22.3/>) and verify it per <https://linuxmint.com/verify.php>; save it as `linuxmint-22.3-cinnamon-64bit.iso` in the repository root.

Environment variables: `STOCK_ISO` (default `./linuxmint-22.3-cinnamon-64bit.iso` in the repo root), `PRESEED_DIR` (default `preseed/`), `OUT_ISO` (default `out/linuxmint-22.3-autoinstall.iso`), `TMPDIR` (working directory parent). `-h`/`--help` prints usage; unknown arguments are rejected. Missing-tool errors include `apt-get install` hints (`xorriso`, `python3`, `coreutils`).

The script:

- extracts the stock GRUB and ISOLINUX configs, prepends a default autoinstall entry with a 5-second timeout, overlays `preseed/` at `/preseed` and `man/` at `/preseed/man`, replays the El Torito/isohybrid boot metadata with `xorriso`, and verifies BIOS+UEFI boot images, an actual hybrid-MBR partition entry row (not just the header), the preseed files and the installed-target man pages byte-for-byte;
- validates before touching any output that the mandatory preseed files `mint.seed`, `preinstall.sh`, `provision.sh`, `success.sh` and `mint-driver-check.sh` exist and are non-empty;
- writes to a sibling temporary ISO and moves it over `OUT_ISO` only after every check passes, so a failed or interrupted rebuild leaves any previous output ISO untouched;
- reads the stock casper UUID from the ISO's own boot configs.

Output: `out/linuxmint-22.3-autoinstall.iso` (~3.1 GB / ~2.9 GiB). Editing any file in `preseed/` requires this rebuild (the ISO copy is what boots).

Only Mint 22.x images using Ubiquity are supported. Boot arguments added:
- GRUB: `boot=casper automatic-ubiquity file=/cdrom/preseed/mint.seed uuid=<casper> username=mint hostname=mint iso-scan/filename=... quiet splash noprompt --`
- ISOLINUX: the same arguments plus `initrd=/casper/initrd.lz`.

## 5. Write the USB stick

```bash
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT   # identify the stick
sudo scripts/write-usb.sh --device /dev/sdX
# --yes confirms non-interactively (required when stdin is not a TTY)
```

**Destructive:** this erases the whole device, including any existing `MINT_DATA`.

Preflight (before any write):
- requires a valid payload `debs/Packages.gz` (`gzip -t`) and the five required app payloads (`apps/verdad`, `apps/freecad`, `apps/prusaslicer` each with an AppImage; `apps/calibre` and `apps/openrocket` each with a tarball);
- requires an ISO containing `/preseed/provision.sh` plus an autoinstall boot entry (checked with `xorriso`);
- warns if any `preseed/*` file is newer than the ISO or `config/packages.list` is newer than `Packages.gz`, and asks before proceeding on a TTY.

What it does:
1. dd's the hybrid ISO to the device (partitions 1/2 come from the ISO).
2. Appends the `MINT_DATA` partition in the first free slot (type 0x0c, 1 MiB aligned) and formats it FAT32 with label `MINT_DATA`.
3. Mounts it, copies `payload/` (`debs/`, `apps/`, `files/`, `shared/`, plus `extra-packages.txt`/`base-updates.tsv` when present), copies the ISO to `ISO/<name>.iso`, and copies `write-usb.sh`, `replicate-usb.sh` and `edumintation.sh` (when present in `scripts/`) into `tools/`.
4. Post-write verifies the copied ISO size, `Packages.gz`, required app dirs and tools.

Confirmation and safety:
- With no arguments it only prints usage. It refuses to run without `--device`.
- It shows disk model/serial/size, ISO and payload; on a TTY it asks for confirmation unless `--yes` is given, while non-TTY stdin still requires `--yes`.
- Device identity (canonical path, major:minor, model, serial, WWN/by-id, size) is captured at validation and re-verified after the prompt/wait and before every destructive step (dd, partition table, `mkfs.vfat`, mount/copy), while holding a cross-process directory `flock` on `/run/lock` (`EDUMINTATION_USB_LOCK_DIR` override; legacy `EDUMINTATION_USB_LOCK` accepted; `/tmp` fallback if `/run/lock` is missing).
- Symlinks anywhere in the payload tree are allowed and dereferenced to regular files/directories with a warning listing the count and sample target paths when copying; broken links, symlink loops, and links or direct entries to special files are refused (size checks follow symlinks; existing staging symlinks no longer need replacing).
- It refuses a target below the computed minimum: ISO partitions + payload + ISO copy + 128 MiB margin (about 9.0 GB / 8.4 GiB with the default payload; a 16 GB stick is the practical recommendation).

Options: `--iso PATH`, `--payload DIR`, `--no-copy` (create/format `MINT_DATA` only; `MINT_DATA` stays empty — no payload/ISO/tools are copied), `--device /dev/sdX`, `--yes`/`-y` (required non-interactively; on a TTY confirmation is shown unless supplied), `-h`/`--help`.

It refuses devices that are partitions, have mounted filesystems, host the running root filesystem, are not USB/removable, are read-only, are in use as swap, have layered block devices/active holders (LVM, dm-crypt, MD RAID, multipath; checked via lsblk types and sysfs holders/slaves even when unmounted), or change identity/state between validation and any destructive step. Environment: `ISO`, `PAYLOAD`, `PRESEED_DIR`, `EDUMINTATION_USB_LOCK_DIR` (legacy `EDUMINTATION_USB_LOCK` accepted as directory or legacy file path whose parent directory is locked).

The `MINT_DATA` partition slot is the first free slot in the ISO's MBR/GPT tables, so it is usually partition 3 (`/dev/sdX3`) but may differ; mount it by label.

Layout after writing:

```
/dev/sdX1  ISO9660   remastered ISO (~3.1 GB / ~2.9 GiB)
/dev/sdX2  VFAT      EFI System Partition (5 MiB, from ISO)
/dev/sdX3  FAT32     MINT_DATA (rest of stick; usually sdX3, else first free slot)
  ISO/<name>.iso      plain copy of the written ISO (~3.1 GB)
  debs/       local APT repo (.deb + Packages.gz)
  apps/verdad, freecad, prusaslicer, calibre, openrocket; optional apps/comaps/
  files/      mirrored into the admin user's home
  shared/     optional shared files, copied to /srv/shared
  tools/      replicate-usb.sh, write-usb.sh, edumintation.sh (when present)
  extra-packages.txt  optional package names for drop-in debs
  base-updates.tsv    optional build-time base package upgrades
```

### Retained artifact on installed machines

During provisioning, `provision.sh` copies the deployed artifact from `MINT_DATA` to `/var/lib/edumintation/` on the installed system (~6.4 GB / ~6.0 GiB, `root:root`, `go-rwx`):

- `iso/` ← `MINT_DATA/ISO/*.iso` (provisioning fails if `MINT_DATA/ISO/` or a `.iso` file is missing);
- `payload/` ← `debs/`, `apps/`, `files/`, `shared/`, `extra-packages.txt`, `base-updates.tsv` (when present), plus a generated `inventory.txt` listing every payload file;
- `tools/` ← `MINT_DATA/tools/` (`replicate-usb.sh`, `write-usb.sh`, `edumintation.sh` when present);
- `baseline-packages.tsv` ← exact `Package<TAB>Version` list of installed packages after provisioning (`#` comments allowed);
- `fingerprint.sha256` ← checksums of the ISO(s), `payload/debs/Packages.gz`, `payload/extra-packages.txt`, `payload/base-updates.tsv` (when present), `payload/inventory.txt`, and `baseline-packages.tsv`.

Before copying, provisioning checks that `/target` has space for ISO + payload + a 512 MiB margin and fails with a clear disk-space message if short. The retained copy is treated as read-only golden state; the replicator verifies it against `fingerprint.sha256` and refuses to continue on mismatch.

### Cloning a machine (setup replicator)

On machine 1 (the already-installed reference machine), insert a blank **16 GB+** USB stick and run:

```bash
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT   # identify the stick, e.g. /dev/sdX
sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdX
```

The replicator runs completely offline from the retained artifact (needs root, `xorriso`, `dpkg-deb`, `dpkg-query`, `dpkg-scanpackages`, `dpkg-repack`, `gzip`, and `write-usb.sh` beside it; `whiptail`/`dialog` are optional — plain prompts are used without them). It checks free space for the temporary work tree under `TMPDIR` (default `/tmp`) before copying and reports `df` details if short; retained-artifact path errors include suggestions for explicit `--iso`/`--payload` paths. It:

1. verifies the retained artifact (`fingerprint.sha256` and payload inventory);
2. reads the deployed baseline from `baseline-packages.tsv` (falling back to the ISO manifest minus `manifest-remove` plus the payload's `Packages.gz` and `base-updates.tsv` overrides when no retained baseline is available or a custom `--payload` is given);
3. reports base-package version drift on machine 1 (version differences and removed baseline packages) — reported, never cloned;
4. finds installed packages outside the baseline and captures them as `.deb`s from APT's cache, `--deb-dir DIR`, `--deb FILE`, or by repacking with `dpkg-repack`; repacked `.deb`s are validated before use (Package/Version must match, the file list must equal `dpkg-query -L`, files must match installed md5sums and conffile hashes, control maintainer scripts/triggers/shlibs must match `/var/lib/dpkg/info/<pkg>.<script>` byte-for-byte (including presence/absence), and symlink targets must match installed links and resolve inside `/usr,/etc,/lib*,/bin,/sbin,/opt,/var,/run,/dev`; any mismatch/missing/modified file marks the package unavailable — supply a pristine `.deb`); a package whose `.deb` is missing is listed as unavailable in the chooser (use `--deb-dir`/`--deb` or `--all-packages` to repack missing debs);
5. computes an offline dependency closure and installability guard against the deployed baseline: a package needing a newer base version, or a `Breaks`/`Conflicts` with the base, is marked unavailable and cannot be selected (base packages are never upgraded);
6. shows a chooser (whiptail/dialog checklist, with a separate labelled hardware drivers/firmware group selected by default; includes sizes and free-space budget), clones `/srv/shared` by default (symlinks in `/srv/shared`, `payload/shared`, payload inputs, `--deb`/`--deb-dir` sources and app inputs are allowed and dereferenced to regular files/directories with a warning listing the count and sample target paths; broken links, symlink loops, and links or direct entries to special files are refused), and optionally copies `--files DIR` folders into `files/` (symlinks dereferenced with the same warning, alongside dotfile/sensitive-dir warnings);
7. assembles a temporary payload tree (base `debs/` + selected debs, base `apps/`, cloned `shared/`, opt-in `files/`, sorted union `extra-packages.txt`, rebuilt `Packages.gz`) and writes the stick with `write-usb.sh --iso PATH --payload TREE`; the confirmation shows model/serial/size and device identity is revalidated before calling `write-usb.sh` (which owns the USB writer lock).

With `--dry-run` it stops after the verification/reporting/planning stage: verifies the artifact/fingerprint, reports base drift, lists delta packages (availability and sizes), computed space, and the shared/files plan; it builds no payload and writes no USB stick. `--device` is optional for a dry run and `--yes` is not required, but root is still required.

Options:

- `--deb-dir DIR` and `--deb FILE` — repeatable extra `.deb` sources (symlinks dereferenced with a warning).
- `--files DIR` — repeatable; contents copied into `MINT_DATA/files/`, symlinks dereferenced with a warning, broken links/loops/special-file links refused, dotfile/sensitive-dir warnings.
- `--no-shared` — keep the base payload's `shared/` instead of cloning `/srv/shared`.
- `--packages-file FILE` — one selected package name per line.
- `--all-packages` — select all available deltas; repacks missing debs (mutually exclusive with `--packages-file`).
- `--yes`/`-y` — skip confirmation prompts only — it does **not** select packages. Non-interactive runs must pass `--packages-file FILE` or `--all-packages`, or they fail; interactive runs use the chooser.
- `--dry-run` — preview only (checks and plan; see above).
- `--keep-work` — keep the temporary payload tree.
- `--iso PATH`, `--payload DIR`, `--no-tui`, `-h`/`--help`.

`TMPDIR` sets the temporary work-tree parent (free space is preflighted). Without `--yes` it refuses non-interactive runs; without an explicit selection and with no TTY it refuses too.

The new stick has the same layout as a build-host stick, including `ISO/<name>.iso`, `tools/replicate-usb.sh`, `tools/write-usb.sh`, `tools/edumintation.sh` (when present), and `shared/`. Install it on machine 2 like any Edumintation stick: provisioning installs the base deployment plus the selected delta packages, copies the cloned `/srv/shared` and any `files/` into the admin home, and retains its own artifact at `/var/lib/edumintation/`, so the new stick and machine 2 can replicate onward.

## 6. Staging changes without reflashing

Everything installed at runtime comes from `MINT_DATA`, so app/deb/file changes never require rebuilding or rewriting the ISO. The staging tree is gitignored and absent on a fresh clone; create it (it may be a symlink to another location):

```bash
mkdir -p staging/{files,shared,debs,apps}
```

```
staging/
  files/            → MINT_DATA/files/ → /home/<admin>/ (a .sword tree becomes shared, see below)
  shared/           → MINT_DATA/shared/ → /srv/shared at install (read-only for restricted learner)
  debs/             → dependency-resolved, added to MINT_DATA/debs + extra-packages.txt
  apps/<app>/       → MINT_DATA/apps/<app>/ (old AppImages/tarballs removed on sync)
  apps/comaps/      → optional prebuilt CoMaps payload (built separately); apps/comaps/maps/ holds map preload data
```

`ISO/` and `tools/` in `MINT_DATA` are written by `write-usb.sh`, not synced from
`staging/`; `base-updates.tsv` comes from `refresh-payload.sh --update-base`.
`refresh-payload.sh` mirrors `staging/shared/` into `payload/shared/`.

### Payload paths and destinations

| What | Build / staging input | `MINT_DATA/` on stick | Installed system |
|---|---|---|---|
| Verdad AppImage | `VERDAD_APPIMAGE` env (outside the payload destination), `assets/verdad-*-Linux-x86_64.AppImage`, or `staging/appimage/verdad/verdad-*-Linux-x86_64.AppImage` (staged by `refresh-payload.sh`; existing `payload/apps/verdad/` is never a source) | `apps/verdad/` | `/opt/verdad/verdad.AppImage`, `/usr/local/bin/verdad` wrapper, `/usr/share/applications/verdad.desktop`, icon (`/usr/share/icons/hicolor/...` or `apps/verdad/verdad.png`) |
| OpenRocket Linux bundle | fetched by `refresh-payload.sh` from the pinned official 24.12 installer into `payload/apps/openrocket/` (unpacked launcher, jar, bundled JRE 17) | `apps/openrocket/` | `/opt/openrocket/`, `/usr/local/bin/openrocket` wrapper, `/usr/share/applications/openrocket.desktop`, hicolor 256×256 icon |
| Verdad SWORD modules | `staging/files/.sword/` or `staging/shared/.sword/` (or `~/.sword` mirrored by `refresh-payload.sh` into `payload/files/.sword/`) | `files/.sword` or `shared/.sword` | `/srv/shared/.sword`; each account's `~/.sword` symlinked to it. Per-user Verdad study pads, tags, reading plans, preferences, imports and search indexes stay per-account in `~/.config/verdad` and are never shared. |
| CoMaps app payload | `staging/apps/comaps/` | `apps/comaps/` | optional `/opt/comaps/CoMaps`, `/usr/local/bin/comaps`, desktop entry; alternative: a locally built `comaps` `.deb` staged in `staging/debs/` supplies `/usr/bin/CoMaps` |
| CoMaps maps | `staging/apps/comaps/maps/` (preserve version dirs such as `261213/*.mwm`, plus `countries.txt`) | `apps/comaps/maps/` | `/srv/shared/.comaps/` (stored once); each account's real `~/.local/share/CoMaps/` gets a writable `countries.txt` copy and a real version directory with per-file symlinks to the shared `.mwm` maps |

Mount `MINT_DATA` (file manager or `udisksctl mount -b /dev/disk/by-label/MINT_DATA`), then:

```bash
scripts/sync-to-stick.sh            # default staging dir: ./staging
scripts/sync-to-stick.sh --dry-run
scripts/sync-to-stick.sh --mount /media/$USER/MINT_DATA --no-debs
```

Options:

- `--mount PATH` — MINT_DATA mount point. Auto-detection checks `/media/$SUDO_USER/MINT_DATA` then `/media/$USER/MINT_DATA`, and tries `udisksctl` when present.
- `--staging DIR` — staging tree.
- `--no-debs` — skip `.deb` dependency resolution/repo sync.
- `--dry-run` — validate target, print planned changes/commands and the refresh command only (no prompt, no writes, no lock).
- `--yes`/`-y` — skip the interactive `Proceed? [y/N]` confirmation (required when stdin is not a TTY for a real sync).
- `-h`/`--help`.

Environment: `STAGING=DIR` (default `./staging`), `EDUMINTATION_USB_LOCK_DIR` (legacy `EDUMINTATION_USB_LOCK` accepted).

Behaviour:
- The script verifies the target is a vfat filesystem labelled `MINT_DATA` (even under `--dry-run`), prints a summary of what it will copy, and prompts on a TTY (or requires `--yes` when non-interactive for a real sync).
- Symlinks in staged `files/`, `shared/`, `apps/`, `debs/` (and in `payload/debs/`/`extra-packages.txt` when copying the rebuilt repo) are allowed and dereferenced to regular files/directories with a warning listing the count and sample target paths; broken links, symlink loops, and links or direct entries to special files are refused, and `--dry-run` and size checks follow symlinks.
- A real sync takes the cross-process USB writer lock (directory `flock` on `/run/lock`, override `EDUMINTATION_USB_LOCK_DIR`; `/tmp` fallback if `/run/lock` is missing). `--dry-run` validates, prints the planned-change summary and the actual `refresh-payload.sh --skip-apps --skip-files --deb ...` command it would run, changes nothing, does not lock, and does not prompt.

The sync is in-place: no formatting, no ISO writes. Symlinks are dereferenced with `rsync -L` semantics (sync runs `rsync -rtL`; payload refresh/replication use `rsync -aL`/`cp -aL` and `cp -L`) with a visible warning listing the count and sample target paths before copying; existing staging symlinks no longer need replacing. Broken links, symlink loops, and links or direct entries to special files are refused, and `--dry-run` and size checks follow symlinks.

Sync always uses `rsync --delete` (there is no `--delete` flag) for `files/`, `shared/`, and `apps/` directories, so files removed from staging are removed from the stick. Caveat: an empty `staging/files/` skips the files sync entirely, so removing all files from staging does not propagate removals to the stick. New `.deb`s are processed online on the build host to pull missing dependencies and update the repo index. `extra-packages.txt` is read by `provision.sh` on the next install.

## 7. Two accounts, shared folder, quota and parental controls

Each installed machine gets two graphical accounts, both listed in the LightDM greeter (auto-login off, fast user switching enabled, no root password):

- **Admin** — the existing uid-1000 account created by the installer (provisioning resolves the admin and restricted UID/GID dynamically instead of assuming 1000/1001), member of `sudo`, full access to everything including its own home.
- **Restricted learner** — uid 1001 (or next free), ordinary Cinnamon session and terminal, no `sudo`, and explicitly not in `adm`, `lpadmin`, `sambashare`, `dialout`, or `cdrom`; groups are `users`, `shared`, `audio`, `video`, `plugdev`; display name/GECOS `Restricted Learner`.

Account details are collected in two zenity forms during preinstall (admin first, then restricted learner; validation preserves non-secret fields, clears only failed password fields, and the learner username must differ from the admin name) and confirmed on a final review screen (disk model/size/serial, hostname, full name, usernames; **Start install** / **Go back**; Cancel inside an edit form returns to review without aborting the install). Learner credentials pass to provisioning in `/run/mint-autoinstall/second-user` (root-only, tmpfs).

What provisioning puts in place:

- **Private admin home**: `/home/<admin>` mode `0700` (the restricted learner cannot list or traverse it). Both homes get a `Shared` symlink to `/srv/shared`; the restricted learner also gets a Nemo bookmark.
- **Shared folder**: `MINT_DATA/shared/` is copied to `/srv/shared`, owned `admin:shared`, directories `2750` (setgid), files `0640` (scripts/desktop files `0750`). The restricted learner can read it but has no write bit and does not own it, so create/rename/edit/delete fail. A missing `shared/` yields an empty folder. A SWORD module tree supplied as `files/.sword` or `shared/.sword` ends up at `/srv/shared/.sword` (same `admin:shared` ownership/modes), and both accounts' `~/.sword` are symlinks to it; verification checks both symlinks and that the restricted learner can read a `mods.d/*.conf`.
- **Storage limit tool**: ext4 user quota on `/` for the restricted uid only. `/etc/mint-user-limit.conf` holds `USER=<name>` and `LIMIT_GB=<n>`.
  - The default limit is computed at install time from the free space then minus 1 GiB, with an inode limit of `blocks/4`; soft equals hard, no grace period.
  - Quota setup is idempotent on retry (already-enabled quotas are skipped and an `EBUSY` from `quotaon` is tolerated when quotas are already on).
  - Usage parsing uses `quota -w -v --hide-device --show-mntpoint` with a `repquota -u -v` fallback so zero-usage users are handled.
  - The admin launches **Set User Storage Limit** from the menu (desktop file runs `/usr/local/bin/mint-user-limit`, which prompts with zenity and applies changes via `pkexec /usr/local/bin/mint-user-limit-apply`), or from a console runs `sudo /usr/local/bin/mint-user-limit --set N` (GB). The GUI shows current usage via `pkexec /usr/local/bin/mint-user-limit-apply --usage` (only root may query another user's quota).
  - Changes are capped at current usage + current free space − 1 GiB (admin reserve); `--set` rejects values below 1 GB or above that cap (if an inherited limit already exceeds the cap, choose a value at or below it).
  - It is **admin-only**: the launcher is hidden in the restricted learner's menu, and a polkit rule restricts applying changes to members of `sudo`.
- **Timekpr-nExT**: `timekpr-next` installed from the PPA and `timekpr.service` (or `timekprd.service`, whichever the package ships) enabled, with no limits seeded. The admin sets daily time windows and PlayTime limits from **"(SU) Timekpr-nExT Control Panel"**; the restricted learner cannot change them.
- **Hidden launchers**: `Hidden=true` overrides in the restricted learner's `~/.local/share/applications/` for Software Manager, Update Manager, Disks, GParted, Users and Groups, all Timekpr admin launchers (`timekpr-admin*.desktop`, both `timekpr-admin.desktop` and `timekpr-admin-su.desktop` where present), and the admin **Set User Storage Limit** launcher (admin-only tool). Cosmetic only (no sudo anyway); terminal, browsers, and educational/office apps remain visible.
- **First-boot artifacts**: admin `~/README-first-boot.txt`, `~/Desktop/First Steps.desktop` (clickable launcher running `/usr/local/bin/mint-first-steps`, owned `1000:1000` mode `0755`), `~/edumintation-setup-report.txt`, and `~/first-boot-warnings.txt` (both `1000:1000`, `0644`); restricted learner `~/README-welcome.txt`; and a comment-only LightDM greeter hint at `/etc/lightdm/lightdm.conf.d/90-edumintation-greeter-hint.conf` that changes no login behavior. The setup report lists PASS lines and warnings; the warnings file summarizes provisioning warnings.
- **Optional CoMaps payload**: `MINT_DATA/apps/comaps/` is produced by a separate build task.
  - A `CoMaps` executable there (with `share/` resources) is installed to `/opt/comaps` with `/usr/local/bin/comaps` and a desktop entry; the executable is optional so a locally built `comaps` .deb in `staging/debs/` can supply `/usr/bin/CoMaps` instead.
  - Maps go under `apps/comaps/maps/` and are copied once to `/srv/shared/.comaps/` (owned `admin:shared`, dirs `2750`, files `0640`), preserving version subdirectories (for example `261213/*.mwm`) and `countries.txt`.
  - Each account gets a real, writable `/home/<user>/.local/share/CoMaps/` directory containing a real version subdirectory (for example `261213/`) with per-file symlinks to the shared `.mwm` maps and its own writable copy of `countries.txt`. The version directory and `countries.txt` are not symlinked because CoMaps keeps its per-user bookmarks (`bm.json`), GPS/tracks, newly downloaded maps and `countries.txt` updates there.
  - Missing executable and missing maps each log a warning without failing the install.
  - Verdad's per-user data is separate: study pads, tags (`tags.db`), reading plans (`reading_plans.db`), imports, preferences (`preferences.conf`) and the search index (`module_index.db`) live in each account's own private, writable `~/.config/verdad`; only the SWORD modules under `/srv/shared/.sword` are shared (read-only for the restricted learner).
- **Verification**: provisioning fails (Retry / Show log / Stop dialog) if:
  - the restricted learner's uid is missing or in an admin group, or either home is not `0700`;
  - the restricted learner can write to `/srv/shared`, a shared-file sample is unreadable, or the admin cannot write to `/srv/shared`;
  - quota is not active, or neither `timekpr.service` nor `timekprd.service` is enabled;
  - the restricted-account marker (`/etc/mint-restricted-user`) is reconciled: it is written before `useradd` and reconciled on retry, and an existing account that does not match the installer-created profile and has no matching marker is refused as foreign.
  - When an `.sword` tree is deployed, it checks both accounts' `~/.sword` symlinks point to `/srv/shared/.sword` and the restricted learner can read a shared `mods.d/*.conf`.
  - When shared CoMaps maps exist, it checks both accounts have a real writable `~/.local/share/CoMaps`, real writable version directories, per-file symlinks for shared `.mwm` maps pointing into `/srv/shared/.comaps`, a writable per-user `countries.txt` (not a symlink), and that the restricted learner can read a shared `.mwm`.
  - It also verifies the first-boot guide, `First Steps.desktop` launcher, `/usr/local/bin/mint-first-steps`, `edumintation-setup-report.txt`, `first-boot-warnings.txt` (`1000:1000 0644`) and learner `README-welcome.txt`.

Limits to document for operators: this is permission-based, **not a security sandbox** (no AppArmor, bubblewrap, chroot, or kiosk lockdown); **physical access to the disk bypasses all permissions**; **web content filtering is out of scope** (use DNS/router filtering; Timekpr-nExT only limits time and app PlayTime); the quota covers the root ext4 filesystem only (not tmpfs/RAM or root-owned system growth).

### VM verification points

In addition to the general VM checks below, confirm after provisioning:

- Greeter lists both accounts; verbose log in `/var/log/mint-autoinstall.log` shows PASS lines for the restricted-user checks.
- Restricted learner session: `ls /home/<admin>` fails; `ls /srv/shared` works; `touch /srv/shared/x` fails; `sudo -l` fails; `id` shows no `sudo`/`adm`.
- Admin session: `touch /srv/shared/x` succeeds; `/home/<admin>` is `0700`; **Set User Storage Limit** is available to admin.
- `quota -u <restricted>` (or `repquota -u /`) reports the computed limit; **Set User Storage Limit** opens, pkexec accepts the admin password, shows usage (root quota query), and a new limit applies immediately; `--set` rejects values below 1 or above current usage + current free − 1 GiB.
- `(SU) Timekpr-nExT Control Panel` opens as admin; `systemctl is-enabled timekpr` (or `timekprd`) is `enabled`.
- Restricted learner's menu lacks the hidden launchers (including Set User Storage Limit); `gcompris-qt`, `tuxmath`, `qalculate-gtk` (with `gnuplot`), `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, and `dia` launch.
- With `MINT_DATA/apps/comaps/` present, `/opt/comaps/CoMaps` and the CoMaps menu entry exist when the executable payload was supplied, and preloaded maps load for both accounts from one shared copy at `/srv/shared/.comaps` (per-file map symlinks in each real `~/.local/share/CoMaps/<version>/`, with a per-user writable `countries.txt`); maps-only or app-only payloads log warnings for the missing half without failing the install. Verdad study pads/tags/preferences/search index remain per-account in `~/.config/verdad` and are writable by each login.

## 8. Test in a VM (offline)

```bash
scripts/test-vm.sh start --mode bios --fresh --data-size 3G
scripts/test-vm.sh screenshot --mode bios /tmp/shot.png
scripts/test-vm.sh key --mode bios tab ret
scripts/test-vm.sh type --mode bios 'mint-test'
scripts/test-vm.sh status --mode bios
scripts/test-vm.sh stop --mode bios
```

Actions: `start`, `stop`, `status`, `screenshot [FILE]`, `key <combo> ...`, `type <text>`, `hmp <command>`, `qmp <json>`, `check-installed <qcow2>`, `boot-installed`, `clean`. The active VM is recorded in `$SCRATCH/mint-vm-current`; `status`, `stop`, `screenshot`, `key`, `type`, `hmp` and `qmp` default to the active VM when `--mode`, `--name` or `--work` is omitted (falling back to the only running `$SCRATCH/mint-vm-*/qemu.pid`). If no VM is running but `mint-vm-current` exists (dead marker), these helper actions and `clean` use the marker's work directory; `clean` clears the marker. `start` refuses to run if any VM under `$SCRATCH` is already running. The script runs with `umask 077`: the work directory is mode `0700` and the QMP/HMP monitor sockets are mode `0700`; `WORK/run.env` is plain percent-escaped `KEY=value` lines (`ACTION`, `MODE`, `ISO`, `WORK`) parsed with shell builtins only and is never sourced/evaluated.

Options:
- `--scratch DIR` (or `SCRATCH=DIR`) changes the scratch root; default `$XDG_CACHE_HOME/mint-autoinstall/scratch` (usually `~/.cache/mint-autoinstall/scratch`). The `--scratch` alias overrides `SCRATCH`.
- `--mode bios|uefi` (default `bios`); `--mode uefi` uses OVMF (`/usr/share/OVMF/OVMF_CODE_4M.fd` + vars).
- `--name NAME` (work dir `$SCRATCH/mint-vm-<NAME>`), `--work DIR`, `--iso PATH`, `--payload DIR`.
- `--targets N` (default 1), `--target-size SIZE` (default 40G), `--mem MB` (default 4096), `--smp N` (default 2), `--hold-ms N` (default 100).
- `--data-size SIZE` (default 512M): the MINT_DATA image is automatically enlarged to (payload + ISO) × 1.5 + 128 MiB when they do not fit, so the default 512M is bumped for a full payload and the ISO copy.
- `--fresh` recreates target disks and the MINT_DATA image. **`--fresh` and `clean` delete VM state/disks; both prompt for confirmation (or require `--yes` non-interactively).** Tool checks (including OVMF for UEFI) run before `--fresh` deletes any disks. Before creating or deleting VM assets, a free-space preflight checks `df` on the nearest existing parent of the work directory: the auto-sized MINT_DATA image (current blocks counted as reclaimable when recreated), `TARGET_RESERVE_GIB` GiB per new target qcow2, and a 128 MiB margin must fit; otherwise it refuses with need/available figures.
- `--yes`, `-h`/`--help`. Environment (options override): `SCRATCH`, `MODE`, `NAME`, `WORK`, `ISO`, `PAYLOAD`, `TARGETS`, `TARGET_SIZE`, `MEM`, `SMP`, `DATA_SIZE`, `HOLD_MS`, `TARGET_RESERVE_GIB` (default 20 GiB per new target disk; all documented in `--help`).

Behaviour and helpers:
- QEMU runs with `-nic none`; the VM has only the ISO, a FAT32 `MINT_DATA` image built from `payload/` with the ISO copied into `ISO/<name>.iso` (so provisioning exercises the retention path), and qcow2 target disk(s). If `payload/` is missing/empty, dummy directories are created; `shared/`, `ISO/` and `tools/` directories exist in the image.
- `screenshot` requires ImageMagick `convert` to produce the PNG (`convert` is checked before the screendump).
- `check-installed` needs `guestfish` (`libguestfs-tools`) and may fail if the host kernel is unreadable; `boot-installed` is the fallback. `clean` removes the VM work directory (disks included) after the safety check.
- Test both UEFI and BIOS, offline provisioning, the Cancel path in the disk dialog, and a dirty target disk warning before using a real machine.

## 9. What the dialogs and provisioning do

`preseed/preinstall.sh` (Ubiquity `partman/early_command`, live environment):

- Reads debconf values safely over the inherited confmodule channel or `debconf-communicate` (never `/bin/debconf-get` shell echo); diagnostics/logs use private `mktemp` files (a 0700 directory with a 0600 log file), and error dialogs show the actual log path.
- Before disk selection or erase, runs a read-only `MINT_DATA` payload preflight: finds the FAT32 partition labelled `MINT_DATA` via `/dev/disk/by-label` then `blkid`/`lsblk`, mounts it read-only (private mount point), checks `debs/Packages.gz` is non-empty and passes `gzip -t`, required app payloads (`apps/verdad`, `apps/freecad`, `apps/prusaslicer` with non-empty `*.AppImage`, `apps/calibre` and `apps/openrocket` with non-empty tarballs), and `ISO/*.iso`; on failure it shows a zenity error and aborts before any disk is partitioned or erased.
- Lists internal disks from `lsblk` excluding the boot/live disk (by mountpoints), USB/removable media (transport, removable flag, sysfs/udev), and pseudo disks; shows device, size, bus, model, serial/WWN and empty-vs-dirty contents (partitions/filesystems/wipefs signatures). Hard-refuses disks whose size cannot be determined (`Unknown Disk Size`) and disks smaller than 8 GiB (the base installed filesystem from `/casper/filesystem.size` is 8,354,459,648 bytes ≈ 7.78 GiB); for 8–16 GiB it warns clearly that the base OS may proceed but offline payload/provisioning/cloning need more (~16 GB+ recommended) and requires explicit confirmation.
- Requires selecting one disk and confirming erase; Cancel clears disk keys and stops Ubiquity/partman so nothing is partitioned. A zenity cancel (rc 1) is distinguished from a zenity failure (other rc, retried then aborts safely before touching disk).
- Warns non-blocking if `lspci -nnk` shows an Ethernet/Wi-Fi device with no kernel driver.
- Collects identity in two zenity forms: machine + admin account (hostname, full name, admin username and password twice), then restricted learner account (username and password twice). Validation preserves non-secret fields and clears only failed password fields on retry. A final review screen shows target disk model/size/serial, hostname, full name and both usernames with **Start install** / **Go back** (**Go back** returns to editable details; passwords must be re-entered; Cancel in an edit form returns to the review screen without aborting the install). Whitespace in full names and passwords is escaped under the debconf escape capability and all values are verified after write. It writes answers via debconf (`partman-auto/disk`, `grub-installer/bootdev`, `passwd/*`, `netcfg/get_hostname`, `user-setup/allow-password-weak`), writes restricted credentials to `/run/mint-autoinstall/second-user` (mode 0600), and forces a UTF-8 locale so zenity never fails.

`preseed/provision.sh` (Ubiquity `success_command`, live environment, target at `/target`):

- Shows a zenity progress dialog with phases (**Preparing target**, Setting up shared folder, Installing packages, Installing applications, Retaining deployment, Configuring storage quota, Creating first-boot files, Verifying setup) and a **Keep the USB stick inserted** notice; phase changes are also logged if zenity/display is unavailable. `ubiquity/reboot` is false. INT/TERM/EXIT traps restore network APT sources, unmount binds/`MINT_DATA` and clean temp state. If `provision.sh` exits unexpectedly before its normal failure UI, an early-failure notice dialog is shown.
- Mounts `MINT_DATA` read-only by label; bind-mounts `/dev /sys /proc /run` into `/target`; copies `files/` to `/home/<admin>` and chowns to the dynamically resolved admin UID/GID (not hardcoded 1000).
- Creates the restricted learner account (no sudo) with GECOS/display name `Restricted Learner`, sets both homes to `0700`, installs `/srv/shared` from `shared/` with read-only permissions for the restricted learner (directories `2750`, files `0640`, scripts/desktop `0750`; including shared `.sword` handling), and adds `Shared` symlinks. The restricted-learner marker `/etc/mint-restricted-user` is written before `useradd` and reconciled on retry; foreign existing accounts are refused.
- Backs up target network APT sources, adds only the local repo (`file:/opt/mint-autoinstall/debs`), runs `apt-get update`, purges Thunderbird + all `thunderbird-locale-*` packages, installs base packages + any `extra-packages.txt` entries with `--no-remove` (aborting if removals are proposed), verifies each package, removes the local source and restores network sources.
- Enables ext4 user quota on `/` and applies the restricted learner's default limit (idempotent: skips already-enabled quotas/EBUSY); installs `/usr/local/bin/mint-user-limit`, `/usr/local/bin/mint-user-limit-apply`, the **Set User Storage Limit** desktop entry, the polkit rule, and `/etc/mint-user-limit.conf`. Usage parsing uses `quota -w -v --hide-device --show-mntpoint` with a `repquota -u -v` fallback so zero-usage users work.
- Installs Verdad AppImage to `/opt/verdad` (plus `/usr/local/bin/verdad`, desktop entry and icon), FreeCAD to `/opt/freecad`, PrusaSlicer to `/opt/prusaslicer`, Calibre tarball to `/opt/calibre` + post-install, and OpenRocket to `/opt/openrocket` (launcher, jar, bundled JRE, `/usr/local/bin/openrocket`, `.desktop` entry and icon), each with `/usr/local/bin` launcher and `.desktop` entry. These five payloads are **required**: missing Verdad/FreeCAD/PrusaSlicer/Calibre/OpenRocket payloads fail provisioning. A CoMaps executable payload in `apps/comaps/` (or a `comaps` package from the local repo) and maps under `apps/comaps/maps/` are optional; maps are excluded from the `/opt/comaps` app copy and installed once at `/srv/shared/.comaps`, and missing pieces log warnings and are skipped.
- Configures `/etc/timidity/timidity.cfg` to use `soundfont /usr/share/sounds/sf2/default-GM.sf2` (replacing the `source /etc/timidity/fluidr3_gm.cfg` line whose `fluid-soundfont-gm` package is not installed under `--no-install-recommends`), and verifies that alternatives link in the target.
- Pre-install validates usernames against Mint's `user-setup` reserved-usernames list (including `admin`) and existing live/system accounts, so the installer's own user page does not re-prompt.
- Enables `dictd` and `timekpr.service` (or `timekprd.service`, whichever exists), hides all admin launchers for the restricted learner (`timekpr-admin*.desktop`, both admin and admin-su), sets a default Recoll config in the admin user's home, installs Inkscape/LibreOffice PPA keyrings + source lists, installs `/usr/local/bin/mint-driver-check.sh`.
- Creates first-boot files and verifies them: admin `~/README-first-boot.txt`, `~/Desktop/First Steps.desktop`, `/usr/local/bin/mint-first-steps`, `~/edumintation-setup-report.txt`, `~/first-boot-warnings.txt` (1000:1000 0644); learner `~/README-welcome.txt`; and a comment-only LightDM greeter hint.
- Verifies the two-account/permission/quota/Timekpr setup and first-boot report files before finishing; logs to `/var/log/mint-autoinstall.log`; idempotent and re-runnable against `/target` (retries preserve an existing `~/.sword` symlink instead of copying over it). On failure it shows a single zenity dialog with **Retry** / **Show log** / **Stop** and plain-language guidance (whiptail/console fallbacks), keeps the live session up and never reboots. On success it shows **Remove the USB stick, then reboot** (Reboot now / Stay live) and reboots explicitly only after the operator confirms; failure/stop paths never reboot. On any non-zero exit, the seed's `ubiquity/success_command` wrapper writes `/run/mint-autoinstall/provision-failed` (0600), logs to the console/syslog, shows a zenity error when a display exists, and blocks in a sleep loop instead of returning to Ubiquity's success screen or rebooting.

## 10. Customizing

- **Default locale/keyboard/timezone**: edit the first block of `preseed/mint.seed` (currently `en_US`, `us`, `America/Chicago`, NTP off for offline installs).
- **Apps**: change `config/packages.list`, `scripts/refresh-payload.sh` fetchers (or drop files in `staging/apps/<name>/`), and the matching `install_*` function in `preseed/provision.sh`. Only `verdad`, `freecad`, `prusaslicer`, `calibre`, and `openrocket` have `install_*` functions; a new `staging/apps/<name>/` directory is **not** auto-installed and needs a new provision function. Missing Verdad/FreeCAD/PrusaSlicer/Calibre/OpenRocket payloads fail provisioning (only CoMaps skips gracefully). Verdad is staged from a self-contained AppImage (`VERDAD_APPIMAGE` outside the payload destination, `assets/`, or `staging/appimage/verdad/`; an existing `payload/apps/verdad/` is never a source; no release zip is needed). Source validation requires a non-empty ELF AppImage.
- **Files**: drop them in `staging/files/` (hidden files/folders are fine). FAT32 limits: 4 GB per file, and it cannot store symlinks or permissions (symlinks in staged inputs are dereferenced to regular files/directories with a warning; broken links, loops and special-file links or entries are refused). A `.sword` tree in `files/` is relocated to `/srv/shared/.sword` and symlinked to `~/.sword` for both accounts; `shared/.sword` works the same way and takes the shared path directly.
- **Shared files**: drop them in `staging/shared/`; they appear read-only to the restricted learner at `/srv/shared` (the admin can edit them). Permissions are reapplied at install, since FAT32 cannot store them.
- **Per-machine identity**: the two-step identity forms and final review handle both accounts; nothing machine-specific is baked into the ISO. Any change to `preseed/` requires rebuilding the ISO (section 4).

## 11. Known limitations

- Mint 22.3 Cinnamon (Ubiquity) only; see the README for distro notes.
- Whole-disk atomic install only (no dual-boot/custom partition layout, no encryption).
- The local payload trusts packages fetched on the build host (`[trusted=yes]`); it does not verify archive signatures at install time.
- `preseed/` end-of-install crashes have been reported on some Mint 22.x builds — test the generated ISO in a VM before wiping hardware.
- Payload changes are limited to what `provision.sh` understands; the ISO itself must be rebuilt only if preseed scripts or boot entries change.
- The restricted learner account, `0700` admin home, read-only `/srv/shared`, quota, Timekpr-nExT, and hidden launchers are permission-based deterrence, not a security sandbox; physical disk access bypasses them and DNS/web content filtering is out of scope. CoMaps is not included unless its payload is built and placed in `MINT_DATA/apps/comaps/`.
- Replication reproduces the deployed version, not machine 1's later live state: base-package version drift and removals on machine 1 are reported, not cloned, and delta packages needing a newer base version are marked unavailable. Only `.deb` delta packages, `/srv/shared`, and opt-in `--files` folders are cloned (not `/etc`, credentials, hostname, or arbitrary `/opt` binaries). Build-time base updates exclude kernel/boot-chain packages in v1.

## 12. Before your first real install

Work through this checklist before writing a stick for real hardware:

- [ ] **Build host ready:** packages from [section 1](#1-build-host-packages-debianubuntumint) installed; ~10 GB+ free disk space (~12.6 GB when replacing an ISO); internet available only for the payload refresh.
- [ ] **Inputs in place:** stock Linux Mint 22.3 Cinnamon ISO (`linuxmint-22.3-cinnamon-64bit.iso`) in the repository root or `STOCK_ISO` set; Verdad AppImage in `assets/` or `VERDAD_APPIMAGE` set; `staging/{files,shared,debs,apps}` created (`mkdir -p staging/{files,shared,debs,apps}`).
- [ ] **Doctor preflight:** `scripts/edumintation.sh doctor` shows no `[FAIL]` lines (review any `[WARN]`); `scripts/edumintation.sh status` summarizes the build state.
- [ ] **Payload built:** `scripts/refresh-payload.sh` completed and `payload/debs/Packages.gz` includes `timekpr-next`, `quota`, the educational packages and the Qt6 runtime packages; `payload/apps/{verdad,freecad,prusaslicer,calibre,openrocket}` exist. (`--skip-apps` produces a repo-only payload and provisioning fails without the five app payloads; only CoMaps is optional.)
- [ ] **Optional base updates:** if wanted, `scripts/refresh-payload.sh --update-base` ran and `payload/base-updates.tsv` exists (kernel/boot-chain packages stay at ISO versions).
- [ ] **CoMaps (optional):** prebuilt app payload under `staging/apps/comaps/` (and/or a locally built `comaps` `.deb` in `staging/debs/`) with maps under `apps/comaps/maps/`, preserving version subdirectories such as `261213/*.mwm` with `countries.txt` beside them. Missing executable or maps log warnings and are skipped.
- [ ] **ISO built:** `scripts/build-iso.sh` produced `out/linuxmint-22.3-autoinstall.iso` (~3.1 GB). A failed rebuild keeps the previous ISO (atomic).
- [ ] **VM test (BIOS and UEFI):** `scripts/test-vm.sh start --mode bios --fresh --data-size 3G` (and `--mode uefi`), complete the disk chooser/review screen, both identity forms and the review screen, then let provisioning finish. `status`/`stop`/`screenshot` default to the active VM; `--scratch DIR` changes the scratch root; `start` refuses while any VM under `$SCRATCH` is running. Add `--yes` for non-interactive runs.
- [ ] **Provisioning log clean:** `/target/var/log/mint-autoinstall.log` shows `PASS:` lines for account/permission/quota/Timekpr verification and first-boot file checks (`README-first-boot.txt`, `First Steps.desktop`, `mint-first-steps`, `edumintation-setup-report.txt`, `first-boot-warnings.txt`, learner `README-welcome.txt`).
- [ ] **Post-install checks in the VM:** both logins work; greeter lists both accounts (learner display name `Restricted Learner`), auto-login off; restricted learner cannot `sudo`, cannot read `/home/<admin>`, can read `/srv/shared` but not write; **Set User Storage Limit** is available to admin, asks for the admin password, shows usage and applies a new limit (hidden from the restricted learner); `(SU) Timekpr-nExT Control Panel` opens; educational apps launch offline; CoMaps loads if supplied; admin desktop has **First Steps** and the setup report/warnings files. Detailed checks: [VM verification points](#vm-verification-points).
- [ ] **Failure/success dialogs:** **Retry** / **Show log** / **Stop** keeps the session live without rebooting on failure/stop; an unexpected early exit shows the early-failure notice and writes `/run/mint-autoinstall/provision-failed`; success prompts **Remove the USB stick, then reboot** before rebooting explicitly.
- [ ] **Write the stick:** `lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT` to identify the device, then `sudo scripts/write-usb.sh --device /dev/sdX` and confirm (**destroys the whole device and any existing `MINT_DATA`**). Add `--yes` for non-interactive use. Preflight validates `Packages.gz`, required app payloads and the ISO's `/preseed/provision.sh` + autoinstall boot entry; it warns on stale artifacts, enforces the computed minimum size (~9.0 GB / ~8.4 GiB with the default payload; 16 GB stick recommended), re-verifies device identity before each destructive step, and takes the USB writer lock.
- [ ] **Verify the stick:** re-read the partition table; confirm the FAT32 `MINT_DATA` partition (usually `sdX3`, else first free slot). Mount it (`udisksctl mount -b /dev/disk/by-label/MINT_DATA`) and check `ISO/<name>.iso`, `debs/Packages.gz`, `apps/`, `files/`, `shared/`, and `tools/replicate-usb.sh`/`tools/write-usb.sh`/`tools/edumintation.sh` (when present). Compare `sha256sum out/linuxmint-22.3-autoinstall.iso` with `sha256sum <mount>/ISO/linuxmint-22.3-autoinstall.iso`; they must match.
- [ ] **First real install:** after the first successful install, log in as admin: open **First Steps**, set Timekpr-nExT limits, review the learner's storage limit, and copy course files into `/srv/shared`.
- [ ] **Retained artifact / cloning:** `/var/lib/edumintation/` exists (`root:root`, `go-rwx`) with `iso/`, `payload/`, `tools/`, `baseline-packages.tsv` and `fingerprint.sha256`; with a blank 16 GB+ stick, `sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdX` writes a clone stick. `--dry-run` previews checks and plan without building/writing; `--yes` skips confirmation prompts only (non-interactive runs need `--packages-file` or `--all-packages`); `TMPDIR` needs enough free space for the work tree.

See the README's Troubleshooting and Flags/environment-variable sections for recovery steps and script options.
