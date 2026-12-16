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
- `deb [trusted=yes ...]` lines are temporary APT sources used only on the build host to download those packages and their dependencies. Noble sources are Ubuntu 24.04; PPAs supply Inkscape, LibreOffice, and Timekpr-nExT (`ppa:mjasnik/ppa`, build-time only — no PPA source is left on the target). The default list also includes `quota`, the educational apps (`gcompris-qt`, `tuxmath`, `qalculate-gtk`, `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `dia`), and the Qt6 runtime packages for CoMaps.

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
  apps/verdad, freecad, prusaslicer, calibre; optional apps/comaps/
  files/      mirrored into the admin user's home
  shared/     optional shared files, copied to /srv/shared
  extra-packages.txt  optional package names for drop-in debs
```

## 6. Staging changes without reflashing

Everything installed at runtime comes from `MINT_DATA`, so app/deb/file changes never require rebuilding or rewriting the ISO. Use a staging tree:

```
staging/
  files/            → MINT_DATA/files/ → /home/<admin>/
  shared/           → MINT_DATA/shared/ → /srv/shared at install (read-only for restricted user)
  debs/             → dependency-resolved, added to MINT_DATA/debs + extra-packages.txt
  apps/<app>/       → MINT_DATA/apps/<app>/ (old AppImages/tarballs removed on sync)
  apps/comaps/      → optional prebuilt CoMaps payload (built separately)
```

Mount `MINT_DATA` (file manager or `udisksctl mount -b /dev/disk/by-label/MINT_DATA`), then:

```bash
scripts/sync-to-stick.sh            # default staging dir: ./staging
scripts/sync-to-stick.sh --staging /path/to/staging --dry-run
```

The sync is in-place: no formatting, no ISO writes. It dereferences symlinks (`rsync -L`) so linked folders on network shares become real files on FAT32. `staging/shared/` is mirrored to `MINT_DATA/shared/` with `--delete` (so removing a file from staging removes it from the stick); plain files need no extra step. New `.deb`s are processed online on the build host to pull missing dependencies and update the repo index. `extra-packages.txt` is read by `provision.sh` on the next install.

## 7. Two accounts, shared folder, quota and parental controls

Each installed machine gets two graphical accounts, both listed in the LightDM greeter (auto-login off, fast user switching enabled, no root password):

- **Admin** — the existing uid-1000 account created by the installer, member of `sudo`, full access to everything including its own home.
- **Restricted user** — uid 1001 (or next free), ordinary Cinnamon session and terminal, no `sudo`, and explicitly not in `adm`, `lpadmin`, `sambashare`, `dialout`, or `cdrom`; groups are `users`, `shared`, `audio`, `video`, `plugdev`.

The second username/password are entered in the preinstall form (validated, must differ from the admin name) and passed to provisioning in `/run/mint-autoinstall/second-user` (root-only, tmpfs).

What provisioning puts in place:

- **Private admin home**: `/home/<admin>` mode `0700` (restricted user cannot list or traverse it). Both homes get a `Shared` symlink to `/srv/shared`; the restricted user also gets a Nemo bookmark.
- **Shared folder**: `MINT_DATA/shared/` is copied to `/srv/shared`, owned `admin:shared`, directories `0750`, files `0640` (scripts/desktop files `0750`). The restricted user can read it but has no write bit and does not own it, so create/rename/edit/delete fail. A missing `shared/` yields an empty folder.
- **Storage limit tool**: ext4 user quota on `/` for the restricted uid only. `/etc/mint-user-limit.conf` holds `USER=<name>` and `LIMIT_GB=<n>`. The default limit is computed at install time from the free space then minus 1 GiB, with an inode limit of `blocks/4`; soft equals hard, no grace period. The admin launches **Set User Storage Limit** from the menu (desktop file runs `/usr/local/bin/mint-user-limit`, which prompts with zenity and applies changes via `pkexec /usr/local/bin/mint-user-limit-apply`), or from a console runs `sudo /usr/local/bin/mint-user-limit --set N` (GB). A polkit rule restricts applying changes to members of `sudo`.
- **Timekpr-nExT**: `timekpr-next` installed from the PPA and `timekprd` enabled, with no limits seeded. The admin sets daily time windows and PlayTime limits from **"(SU) Timekpr-nExT Control Panel"**; the restricted user cannot change them.
- **Hidden launchers**: `Hidden=true` overrides in the restricted user's `~/.local/share/applications/` for Software Manager, Update Manager, Disks, GParted, Users and Groups, and the Timekpr admin entry. Cosmetic only (no sudo anyway); terminal, browsers, and educational/office apps remain visible.
- **Optional CoMaps payload**: `MINT_DATA/apps/comaps/` is produced by a separate build task and contains the `CoMaps` executable, `share/`, and `maps/*.mwm` (world + any preloaded regions). Provisioning copies it to `/opt/comaps`, adds `/usr/local/bin/comaps` and a desktop entry, and preloads maps into `/home/<admin>/.local/share/CoMaps` and the restricted home. If `MINT_DATA/apps/comaps/CoMaps` is missing it logs a warning and skips CoMaps without failing the install.
- **Verification**: provisioning fails (zenity retry dialog) if the restricted uid is missing or in an admin group, either home is not `0700`, the restricted user can write to `/srv/shared`, a shared-file sample is unreadable, the admin cannot write to `/srv/shared`, quota is not active, or `timekprd` is not enabled.

Limits to document for operators: this is permission-based, **not a security sandbox** (no AppArmor, bubblewrap, chroot, or kiosk lockdown); **physical access to the disk bypasses all permissions**; **web content filtering is out of scope** (use DNS/router filtering; Timekpr-nExT only limits time and app PlayTime); the quota covers the root ext4 filesystem only (not tmpfs/RAM or root-owned system growth).

### VM verification points

In addition to the general VM checks below, confirm after provisioning:

- Greeter lists both accounts; verbose log in `/var/log/mint-autoinstall.log` shows PASS lines for the restricted-user checks.
- Restricted session: `ls /home/<admin>` fails; `ls /srv/shared` works; `touch /srv/shared/x` fails; `sudo -l` fails; `id` shows no `sudo`/`adm`.
- Admin session: `touch /srv/shared/x` succeeds; `/home/<admin>` is `0700`.
- `quota -u <restricted>` (or `repquota -u /`) reports the computed limit; **Set User Storage Limit** opens, pkexec accepts the admin password, and a new limit applies immediately; `--set` rejects values below 1 or beyond free space.
- `(SU) Timekpr-nExT Control Panel` opens as admin; `systemctl is-enabled timekprd` is `enabled`.
- Restricted user's menu lacks the hidden launchers; `gcompris-qt`, `tuxmath`, `qalculate-gtk` (with `gnuplot`), `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, and `dia` launch.
- With `MINT_DATA/apps/comaps/` present, `/opt/comaps/CoMaps` and the CoMaps menu entry exist and maps load; with it absent, the install still succeeds and the log contains the skip warning.

## 8. Test in a VM (offline)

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

## 9. What the dialogs and provisioning do

`preseed/preinstall.sh` (Ubiquity `partman/early_command`, live environment):

- Lists internal disks from `lsblk` excluding the live boot device, USB/removable media, and pseudo disks; marks empty vs. dirty (partitions/filesystems/wipefs signatures).
- Requires selecting one disk and confirming erase; Cancel clears disk keys and stops Ubiquity/partman so nothing is partitioned.
- Warns non-blocking if `lspci -nnk` shows an Ethernet/Wi-Fi device with no kernel driver.
- Collects hostname, full name, admin username and password twice, plus the restricted account's username and password twice; validates and writes answers via debconf (`partman-auto/disk`, `grub-installer/bootdev`, `passwd/*`, `netcfg/get_hostname`, `user-setup/allow-password-weak`). Writes the restricted credentials to `/run/mint-autoinstall/second-user` (mode 0600). Force UTF-8 locale so zenity never fails.

`preseed/provision.sh` (Ubiquity `success_command`, live environment, target at `/target`):

- Mounts `MINT_DATA` read-only by label; bind-mounts `/dev /sys /proc /run` into `/target`; copies `files/` to `/home/<admin>` with uid/gid 1000.
- Creates the restricted account (no sudo), sets both homes to `0700`, installs `/srv/shared` from `shared/` with read-only permissions for the restricted user, and adds `Shared` symlinks.
- Backs up target network APT sources, adds only the local repo (`file:/opt/mint-autoinstall/debs`), runs `apt-get update`, purges Thunderbird + locales, installs base packages + any `extra-packages.txt` entries, verifies each package, removes the local source and restores network sources.
- Enables ext4 user quota on `/` and applies the restricted account's default limit; installs `/usr/local/bin/mint-user-limit`, `/usr/local/bin/mint-user-limit-apply`, the **Set User Storage Limit** desktop entry, the polkit rule, and `/etc/mint-user-limit.conf`.
- Installs Verdad AppImage to `/opt/verdad`, FreeCAD to `/opt/freecad`, PrusaSlicer to `/opt/prusaslicer`, Calibre tarball to `/opt/calibre` + post-install, each with `/usr/local/bin` launcher and `.desktop` entry; installs CoMaps from `apps/comaps/` if present (warning + skip otherwise).
- Enables `dictd` and `timekprd`, hides admin launchers for the restricted user, sets a default Recoll config in the user's home, installs Inkscape/LibreOffice PPA keyrings + source lists, installs `/usr/local/bin/mint-driver-check.sh`.
- Verifies the two-account/permission/quota/Timekpr setup before finishing; logs to `/var/log/mint-autoinstall.log`; idempotent and re-runnable against `/target`. On any failure it shows a zenity error and leaves the live session up without rebooting.

## 10. Customizing

- **Default locale/keyboard/timezone**: edit the first block of `preseed/mint.seed` (currently `en_US`, `us`, `America/Chicago`, NTP off for offline installs).
- **Apps**: change `config/packages.list`, `scripts/refresh-payload.sh` fetchers (or drop files in `staging/apps/<name>/`), and the matching `install_*` function in `preseed/provision.sh`. Any app folder containing a `*.AppImage` is handled by pattern, but the launcher/desktop entry is scripted per app.
- **Files**: drop them in `staging/files/` (hidden files/folders such as `.sword` are fine). FAT32 limits: 4 GB per file, no symlinks/permissions.
- **Shared files**: drop them in `staging/shared/`; they appear read-only to the restricted user at `/srv/shared` (the admin can edit them). Permissions are reapplied at install, since FAT32 cannot store them.
- **Per-machine identity**: the dialog handles both accounts; nothing machine-specific is baked into the ISO.

## 11. Known limitations

- Mint 22.3 Cinnamon (Ubiquity) only; see the README for distro notes.
- Whole-disk atomic install only (no dual-boot/custom partition layout, no encryption).
- The local payload trusts packages fetched on the build host (`[trusted=yes]`); it does not verify archive signatures at install time.
- `preseed/` end-of-install crashes have been reported on some Mint 22.x builds — test the generated ISO in a VM before wiping hardware.
- Payload changes are limited to what `provision.sh` understands; the ISO itself must be rebuilt only if preseed scripts or boot entries change.
- The restricted account, `0700` admin home, read-only `/srv/shared`, quota, Timekpr-nExT, and hidden launchers are permission-based deterrence, not a security sandbox; physical disk access bypasses them and DNS/web content filtering is out of scope. CoMaps is not included unless its payload is built and placed in `MINT_DATA/apps/comaps/`.

## 12. Status and next steps (handoff checklist)

The two-account / parental-controls / educational-distro changes are implemented and committed, and pass host-side checks (`bash -n` on all scripts; generated helper scripts syntax-checked; fstab/launcher/repquota transforms and `sync-to-stick.sh --dry-run` tested on fixtures). They have **not** been run through `refresh-payload.sh` or the QEMU end-to-end install yet.

Do these in order before writing a real stick:

- [ ] **Refresh the offline payload** (network on build host; needs several GB free):
  - [ ] `scripts/refresh-payload.sh --skip-apps --skip-files` (or full refresh if app payloads are missing).
  - [ ] Confirm `payload/debs/Packages` contains `timekpr-next`, `quota`, the educational packages (`gcompris-qt`, `tuxmath`, `qalculate-gtk`, `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `dia`) and the Qt6 runtime packages.
  - [ ] If CoMaps was built in the separate task, place it under `payload/apps/comaps/` (`CoMaps` executable, data, optional `maps/*.mwm`); otherwise the installer skips it with a warning.
- [ ] **QEMU install test** (`scripts/test-vm.sh`, BIOS and UEFI, fresh `MINT_DATA`): complete the identity form with admin + restricted accounts. Highest-risk items to watch in `/target/var/log/mint-autoinstall.log`:
  - [ ] quota enable sequence (`mount -o remount,usrquota /target` → `quotacheck -cumf /` → `quotaon -u /` → `setquota` → `repquota` reports the hard limit): confirm `setup_user_quota` passes and `/etc/mint-user-limit.conf` is written.
  - [ ] `verify_restricted_setup`: all `PASS:` lines (uid/groups, 0700 homes, `/srv/shared` write denied for restricted + allowed for admin, quota active, tool/config/desktop/polkit present, `timekprd` enabled).
  - [ ] `runuser -u ...` checks inside the chroot work in the live environment.
- [ ] **Post-install checks in the VM** (both logins, greeter lists both, auto-login off): restricted cannot `sudo`, cannot read `/home/<admin>`, can read `/srv/shared` but not write; **Set User Storage Limit** launches via pkexec, accepts admin password, shows usage, applies a new limit; `(SU) Timekpr-nExT Control Panel` opens; hidden launchers absent from restricted menu; educational apps launch offline (GCompris, TuxMath, Qalculate!+plot, Stellarium, Krita, Kalzium, Step, Solfege, KBruch, Dia); CoMaps loads if payload supplied.
- [ ] Fix any failures found, re-run the VM test, and commit the fixes.
- [ ] Smoke-test on a real machine with a spare disk before fleet use.
- [ ] Optional follow-ups: browser content filtering at DNS/router level; firmware/boot password or disk encryption if physical-access threat matters; extra packages previously passed on (Thonny/KTurtle, Parley, KGeography, TuxPaint/TuxType, MuseScore/LMMS, Pencil2D, Fritzing, etc.).
