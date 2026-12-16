# Detailed setup and operations

## Repository layout

```
config/packages.list       apt packages + build-host APT sources
preseed/mint.seed          Ubiquity preseed (debconf answers, hooks)
preseed/preinstall.sh      disk chooser, erase confirm, NIC warning, user form
preseed/provision.sh       offline post-install provisioning into /target
preseed/mint-driver-check.sh  helper on the installed system for missing drivers
scripts/build-iso.sh       remaster stock ISO (xorriso) → out/linuxmint-22.3-autoinstall.iso
scripts/refresh-payload.sh build payload/ (local APT repo + apps + files)
scripts/write-usb.sh       write ISO to USB, add FAT32 MINT_DATA, copy payload
scripts/sync-to-stick.sh   copy staging changes onto a mounted MINT_DATA in place
scripts/test-vm.sh         QEMU/KVM BIOS/UEFI harness (offline, QMP helpers)
docs/SETUP.md              this file
```

Build artifacts are ignored: `out/`, `payload/`, `staging/`, `scratch/`, `assets/`.

## 1. Build host packages (Debian/Ubuntu/Mint)

```bash
sudo apt-get install xorriso python3 curl unzip dpkg-dev rsync util-linux \
  qemu-system-x86 ovmf
# optional but handy for inspecting screenshots:
sudo apt-get install tesseract-ocr imagemagick
```

## 2. Configure packages and sources

Edit [`../config/packages.list`](../config/packages.list):

- Lines that do not start with `deb ` are package names installed on every target.
- `deb [trusted=yes ...]` lines are temporary APT sources used only on the build host to download those packages and their dependencies. Noble sources are Ubuntu 24.04; PPAs supply Inkscape and LibreOffice.

If you change the package list, also update the `PKGS=(...)` array in `preseed/provision.sh` so the offline installer installs and verifies the same names. (The preseed hook runs entirely offline; it does not read `config/packages.list` from the host.)

## 3. Build the offline payload

```bash
scripts/refresh-payload.sh
```

What it does (safe to re-run; existing downloads are reused):

- Creates a throwaway root-less APT state in the cache directory, downloads the dependency closure for `config/packages.list` with `apt-get --download-only --no-install-recommends` into `payload/debs/`, and regenerates `packages.gz` with `dpkg-scanpackages`.
- Downloads the latest stable FreeCAD x86_64 AppImage, pinned PrusaSlicer 2.8.1 AppImage, and the official Calibre tarball into `payload/apps/<app>/` with README/sha256.
- Extracts the Verdad AppImage from `assets/verdad-linux-x86_64.zip` (override with `VERDAD_ZIP=/path/to/zip`) into `payload/apps/verdad/`.
- Mirrors `~/.sword` (if present) into `payload/files/.sword/`.

Useful flags: `--skip-apps`, `--skip-files`, `--deb PATH` (add a local `.deb` plus missing dependencies; registers the package for installation).

## 4. Build the remastered ISO

```bash
STOCK_ISO=/path/to/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh
```

The script extracts the stock GRUB and ISOLINUX configs, prepends a default autoinstall entry with a 5-second timeout, overlays `preseed/` at `/preseed`, replays the El Torito/isohybrid boot metadata with `xorriso`, and verifies BIOS+UEFI boot images and preseed files. The stock casper UUID is read from the ISO's own boot configs. Output: `out/linuxmint-22.3-autoinstall.iso`.

Only Mint 22.x images using Ubiquity are supported. Boot arguments added: `boot=casper automatic-ubiquity file=/cdrom/preseed/mint.seed quiet splash noprompt`.

## 5. Write the USB stick

```bash
sudo scripts/write-usb.sh --device /dev/sdX --yes
```

This is destructive — it erases the whole device. The script dd's the ISO (partitions 1/2), appends partition 3 after the ISO, formats it FAT32 as `MINT_DATA`, and copies `payload/`. With no arguments it only prints usage.

Layout after writing:

```
/dev/sdX1  ISO9660   remastered ISO (~2.9 GB)
/dev/sdX2  VFAT      EFI System Partition (5 MB, from ISO)
/dev/sdX3  FAT32     MINT_DATA (rest of stick)
  debs/       local APT repo (.deb + Packages.gz)
  apps/verdad, freecad, prusaslicer, calibre
  files/      mirrored into the new user's home
  extra-packages.txt  optional package names for drop-in debs
```

## 6. Staging changes without reflashing

Everything installed at runtime comes from `MINT_DATA`, so app/deb/file changes never require rebuilding or rewriting the ISO. Use a staging tree:

```
staging/
  files/            → MINT_DATA/files/ → /home/<user>/
  debs/             → dependency-resolved, added to MINT_DATA/debs + extra-packages.txt
  apps/<app>/       → MINT_DATA/apps/<app>/ (old AppImages/tarballs removed on sync)
```

Mount `MINT_DATA` (file manager or `udisksctl mount -b /dev/disk/by-label/MINT_DATA`), then:

```bash
scripts/sync-to-stick.sh            # default staging dir: ./staging
scripts/sync-to-stick.sh --staging /path/to/staging --dry-run
```

The sync is in-place: no formatting, no ISO writes. It dereferences symlinks (`rsync -L`) so linked folders on network shares become real files on FAT32. New `.deb`s are processed online on the build host to pull missing dependencies and update the repo index; plain files need no extra step. `extra-packages.txt` is read by `provision.sh` on the next install.

## 7. Test in a VM (offline)

```bash
scripts/test-vm.sh start --mode bios --fresh --data-size 3G
scripts/test-vm.sh screenshot --mode bios /tmp/shot.png
scripts/test-vm.sh key --mode bios tab ret
scripts/test-vm.sh type --mode bios 'mint-test'
scripts/test-vm.sh stop --mode bios
```

- `--mode uefi` uses OVMF (`/usr/share/OVMF/OVMF_CODE_4M.fd` + vars).
- QEMU runs with `-nic none`; the VM has only the ISO, a FAT32 `MINT_DATA` image built from `payload/`, and qcow2 target disk(s).
- `--data-size` must be larger than the payload (payload can exceed 1.5 GB).
- Helpers: `screenshot`, `key <combos>` (HMP sendkey), `type <text>`, `hmp`, `qmp`, `boot-installed`, `check-installed <qcow2>` (may need readable host kernel for guestfish; `boot-installed` is the fallback).
- Test both UEFI and BIOS, offline provisioning, the Cancel path in the disk dialog, and a dirty target disk warning before using a real machine.

## 8. What the dialogs and provisioning do

`preseed/preinstall.sh` (Ubiquity `partman/early_command`, live environment):

- Lists internal disks from `lsblk` excluding the live boot device, USB/removable media, and pseudo disks; marks empty vs. dirty (partitions/filesystems/wipefs signatures).
- Requires selecting one disk and confirming erase; Cancel clears disk keys and stops Ubiquity/partman so nothing is partitioned.
- Warns non-blocking if `lspci -nnk` shows an Ethernet/Wi-Fi device with no kernel driver.
- Collects hostname, full name, username, password twice; validates and writes answers via debconf (`partman-auto/disk`, `grub-installer/bootdev`, `passwd/*`, `netcfg/get_hostname`, `user-setup/allow-password-weak`). Force UTF-8 locale so zenity never fails.

`preseed/provision.sh` (Ubiquity `success_command`, live environment, target at `/target`):

- Mounts `MINT_DATA` read-only by label; bind-mounts `/dev /sys /proc /run` into `/target`; copies `files/` to `/home/<user>` with uid/gid 1000.
- Backs up target network APT sources, adds only the local repo (`file:/opt/mint-autoinstall/debs`), runs `apt-get update`, purges Thunderbird + locales, installs base packages + any `extra-packages.txt` entries, verifies each package, removes the local source and restores network sources.
- Installs Verdad AppImage to `/opt/verdad`, FreeCAD to `/opt/freecad`, PrusaSlicer to `/opt/prusaslicer`, Calibre tarball to `/opt/calibre` + post-install, each with `/usr/local/bin` launcher and `.desktop` entry.
- Enables `dictd`, sets a default Recoll config in the user's home, installs Inkscape/LibreOffice PPA keyrings + source lists, installs `/usr/local/bin/mint-driver-check.sh`.
- Logs to `/var/log/mint-autoinstall.log`; idempotent and re-runnable against `/target`. On any failure it shows a zenity error and leaves the live session up without rebooting.

## 9. Customizing

- **Default locale/keyboard/timezone**: edit the first block of `preseed/mint.seed` (currently `en_US`, `us`, `America/Chicago`, NTP off for offline installs).
- **Apps**: change `config/packages.list`, `scripts/refresh-payload.sh` fetchers (or drop files in `staging/apps/<name>/`), and the matching `install_*` function in `preseed/provision.sh`. Any app folder containing a `*.AppImage` is handled by pattern, but the launcher/desktop entry is scripted per app.
- **Files**: drop them in `staging/files/` (hidden files/folders such as `.sword` are fine). FAT32 limits: 4 GB per file, no symlinks/permissions.
- **Per-machine identity**: the dialog handles it; nothing machine-specific is baked into the ISO.

## 10. Known limitations

- Mint 22.3 Cinnamon (Ubiquity) only; see the README for distro notes.
- Whole-disk atomic install only (no dual-boot/custom partition layout, no encryption).
- The local payload trusts packages fetched on the build host (`[trusted=yes]`); it does not verify archive signatures at install time.
- `preseed/` end-of-install crashes have been reported on some Mint 22.x builds — test the generated ISO in a VM before wiping hardware.
- Payload changes are limited to what `provision.sh` understands; the ISO itself must be rebuilt only if preseed scripts or boot entries change.
