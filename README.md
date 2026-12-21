# Mint Education Autoinstaller — Linux Mint 22.3 Cinnamon

An offline-installable, education-focused Linux Mint 22.3 Cinnamon desktop built from one USB stick. A remastered Mint ISO installs unattended on UEFI or BIOS machines, completely offline, and provisions a ready-to-use learning workstation at first boot.

*(firstly, something not generated with AI)*

I realize that making ready-to-use PC's for families with little or no Internet access is a niche. Projects like Edubuntu already exist, and there's no real shortage of education focused OS. Yet, it seems these are either focused on institutional deployments, Internet connectivity, or shall I say "competent" users. This projects focuses on none of those. Instead, it creates machines ready for offline use, and offline replication. No need for extra media, or Internet to re-download the core application set. One stick, a few brief steps, and you have a ready-to-use system that has basic user permissions and isolation from first boot. It is intended to be ran completely offline. It is intended for use by non-computer savy individuals. (If it falls short on that point, open an issue and let me know. I am computer savy, so sometimes I miss stuff.) There's a basic program set: it's not made to be the-last-OS-you'll-use, but a solid base that fulfills most needs. 

*(now back to the AI slop....)*

A finished machine has:

- **Two accounts** — an admin/parent account with full `sudo` and a private (`0700`) home that the learner cannot read, and a restricted learner account with no admin rights.
- **A read-only shared folder** at `/srv/shared`, populated from `MINT_DATA/shared/`, so the learner can read course material but not change it.
- **An educational software set** — GCompris, TuxMath, KBruch, Stellarium, Kalzium, Step, Krita, Solfege, Klavaro, Dia, dictionaries, LibreOffice, FreeCAD, PrusaSlicer, Calibre and more.
- **Parental controls** via Timekpr-nExT, configured from the admin account.
- **A per-user storage limit** on the learner account, enforced with an ext4 quota and adjustable from the admin account through a GUI tool launched via `pkexec`.
- **Optional CoMaps offline maps**, installed from a separately built payload when present.


## What it does

1. Boots a remastered Linux Mint 22.3 ISO (stock squashfs, kernel and initrd untouched; only boot entries and `/preseed` are added) into Ubiquity's automatic mode.
2. Before partitioning, shows a safety dialog listing internal disks (the installer USB is excluded), marks disks that are not empty, and requires an explicit choice and erase confirmation. Cancel aborts without touching any disk.
3. Prompts for the machine's hostname, full name, admin username and password (twice), plus a second, restricted learner account's username and password (twice). No auto-login. If an Ethernet/Wi-Fi adapter has no kernel driver bound, a non-blocking warning recommends connecting a network after install and running `mint-driver-check.sh`.
4. Partitions the selected disk (single atomic partition) and installs Mint with debconf answers from the preseed; no further interaction.
5. Runs an offline provisioning hook that reads an additional FAT32 partition (`MINT_DATA`, usually partition 3) on the same stick: installs the educational and office packages from a local APT repository, purges Thunderbird (including `thunderbird-locale-*`), creates the no-sudo restricted learner account, hides the admin's home (`0700`), populates the read-only `/srv/shared` folder, enables ext4 user quota for the restricted learner account only, enables Timekpr-nExT (`timekpr.service` or `timekprd.service`), installs the storage-limit GUI and AppImages/user files, leaves the Inkscape and LibreOffice PPAs configured for future online updates, and logs everything to `/var/log/mint-autoinstall.log`.
6. Rebooting gives a configured education workstation. No network is needed during install.

```
BIOS/UEFI boot (remastered Mint 22.3 ISO, /preseed)
        │
        ▼
  preinstall.sh  ── disk chooser + erase confirm + NIC warning + identity form (both accounts)
        │
        ▼
  Ubiquity automatic install ──► /target
        │  ubiquity/success_command
        ▼
  provision.sh (offline from MINT_DATA)
        ├── debs/      local APT repo → educational + office packages, Thunderbird removal
        ├── apps/      Verdad, FreeCAD, PrusaSlicer, Calibre; optional comaps/
        ├── files/     mirrored into the admin user's home
        └── shared/    copied to /srv/shared (read-only for restricted learner)
```

### Stick layout after writing

```
/dev/sdX1  ISO9660  remastered ISO (~3.1 GB / ~2.9 GiB)
/dev/sdX2  VFAT     EFI System Partition (5 MiB, from ISO)
/dev/sdX3  FAT32    MINT_DATA (rest of stick; usually sdX3, else first free slot)
  debs/       local APT repository (.deb + Packages.gz)
  apps/       verdad, freecad, prusaslicer, calibre; optional comaps/ (built separately)
  files/      mirrored into the admin user's home
  shared/     copied to /srv/shared (read-only for the restricted learner)
  extra-packages.txt  optional package names for drop-in debs
```

The `MINT_DATA` partition slot is chosen as the first free partition slot in the ISO's MBR and GPT tables, so it is **usually `/dev/sdX3`** but may differ; mount it by label (`MINT_DATA`) rather than by device number.

## Applications in the default configuration

Package list lives in [`config/packages.list`](config/packages.list).

- **From the repositories:** Inkscape (stable PPA), LibreOffice (PPA), GIMP, Klavaro, `mc`, `dict` + `dictd` + `dict-gcide`, GoldenDict-ng + WordNet (GUI dictionary), NetworkManager OpenVPN plugin, Recoll (full-text document search), `quota`, the educational set (`gcompris-qt`, `tuxmath`, `qalculate-gtk` + `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `dia`), and `timekpr-next` (Timekpr-nExT) from `ppa:mjasnik/ppa`.
- **App payloads fetched by `scripts/refresh-payload.sh`:** FreeCAD (latest stable AppImage), PrusaSlicer 2.8.1 (official AppImage), Calibre (official offline tarball), and Verdad (AppImage from its release zip). The Verdad zip at `assets/verdad-linux-x86_64.zip` (or `VERDAD_ZIP=`) is **required** by the default refresh; use `--skip-apps` only for a basic repo-only build.
- **Reproducibility:** AppImage versions are not all pinned. PrusaSlicer is pinned to 2.8.1, but FreeCAD tracks GitHub `releases/latest`, so re-running `refresh-payload.sh` later can fetch a newer FreeCAD.
- **CoMaps (offline maps and navigation):** not available from the repositories. Build it separately and place it in `MINT_DATA/apps/comaps/`; provisioning installs it to `/opt/comaps` with a menu entry and skips it with a warning if the payload is absent.
- **Thunderbird is purged** (including `thunderbird-locale-*`).

Edit the list for your own setup (also update the `PKGS` array in `preseed/provision.sh`).

### Educational apps by subject

| Subject | Applications |
|---|---|
| Early learning | GCompris (`gcompris-qt`, activity-based) |
| Mathematics | TuxMath (`tuxmath`, bundled lesson curriculum), KBruch (`kbruch`), Qalculate! (`qalculate-gtk`) with `gnuplot` |
| Science | Stellarium (astronomy), Kalzium (chemistry), Step (physics) |
| Art and design | Krita, GIMP, Inkscape, Dia (diagrams) |
| Music | Solfege (`solfege`) |
| Typing | Klavaro |
| Dictionaries | `dict`/`dictd`/`dict-gcide`, GoldenDict-ng + WordNet |
| Office | LibreOffice |
| Engineering | FreeCAD, PrusaSlicer (app payloads) |
| Reading | Calibre (app payload) |
| Maps | CoMaps (optional, separately built payload) |

## Accounts and restrictions

- **Admin / parent.** The account created by the installer is the **admin** (uid 1000, member of `sudo`, full system access). Its home `/home/<admin>` is mode `0700`, so the restricted learner cannot list or traverse it.
- **Restricted learner.** A second account is created during provisioning with an ordinary Cinnamon session and terminal, but no `sudo` and not in `adm`, `lpadmin`, `sambashare`, `dialout`, or `cdrom`. Both accounts appear in the LightDM greeter; auto-login stays off and fast user switching works. No root password is set and no root GUI login is enabled.
- **Shared folder.** Files in `MINT_DATA/shared/` are installed to `/srv/shared`, owned by `admin:shared`, directories `0750`, files `0640` (scripts/desktop files `0750`). The restricted learner is in group `shared` and can read, but cannot create, rename, edit, or delete anything there. Both homes get a `Shared` symlink.
- **Storage limit.** An ext4 user quota is enforced on the restricted learner account only. The default limit is the free space at install time minus 1 GiB. Quota covers the root ext4 filesystem only and does not limit tmpfs/RAM use.
- **Parental controls.** Timekpr-nExT is installed and `timekpr.service` (or `timekprd.service`, whichever the package ships) is enabled, with no limits seeded. Daily time windows and PlayTime limits are configured from the admin account.
- **Hidden launchers (cosmetic).** In the restricted learner's menu, Software Manager, Update Manager, Disks, GParted, Users and Groups, the Timekpr admin entry, and the admin **Set User Storage Limit** launcher are hidden via `Hidden=true` overrides in `~/.local/share/applications/`. Terminal, browsers, and educational/office apps stay visible; these tools would fail without sudo anyway. **Set User Storage Limit** is an admin-only tool.
- **Optional CoMaps payload.** If `MINT_DATA/apps/comaps/` exists (a prebuilt CoMaps payload with `CoMaps`, `share/`, and `maps/`), provisioning installs it to `/opt/comaps` with a `/usr/local/bin/comaps` wrapper, a desktop entry, and world/regional maps preloaded for both accounts. If absent, provisioning logs a warning and skips it.

## Managing the machine

- **Set User Storage Limit** (admin menu entry; hidden from the restricted learner) opens a zenity dialog showing the restricted learner's usage and limit and accepting a new maximum in GB. It runs through `pkexec`, so it asks for the admin password; a polkit rule limits changes to members of `sudo`.
- **Command line:** `sudo /usr/local/bin/mint-user-limit --set N` (GB) applies a new limit immediately. The setting is stored in `/etc/mint-user-limit.conf` (`USER=`, `LIMIT_GB=`).
- **Timekpr-nExT:** open **"(SU) Timekpr-nExT Control Panel"** as the admin to set daily time windows and PlayTime limits for the restricted learner. The restricted learner cannot change them.
- **Shared files and payload updates:** edit the staging tree (`staging/shared/`, `staging/files/`, `staging/apps/`, `staging/debs/`) and run `scripts/sync-to-stick.sh`; changes apply on the next install, with no ISO rebuild or reflash.

## First boot as admin

After the first real install, log in as the admin and:

- [ ] Set Timekpr-nExT limits in **"(SU) Timekpr-nExT Control Panel"** (daily time windows and PlayTime).
- [ ] Review/adjust the restricted learner's disk quota with **Set User Storage Limit** (admin menu; hidden for the learner).
- [ ] Copy course material into `/srv/shared` (owned `admin:shared`; the learner can read it but not change it).
- [ ] Confirm the restricted learner can log in, use educational apps, and read `/srv/shared` without admin rights.

### Honest limits

- This is **not a security sandbox**: no AppArmor, bubblewrap, chroot, or kiosk lockdown. The restricted learner can run installed apps, read world-readable files, use the network, and mount USB storage. The terminal stays available as an ordinary unprivileged shell.
- **Physical access bypasses all permissions** — anyone who can boot the machine or pull the disk can read everything.
- **Web content filtering is out of scope.** Timekpr-nExT limits time and app PlayTime; DNS/router-level filtering is the place for content blocking.
- The quota applies only to the root ext4 filesystem and the restricted uid; root-owned system growth and tmpfs/RAM are not covered.

## Requirements

- **Build host:** Linux (developed on Mint 22.3 / Ubuntu 24.04 base), `bash`, `xorriso`, `python3`, `curl`, `unzip`, `dpkg-dev`/`dpkg-scanpackages`, `rsync`, `util-linux` (sfdisk, lsblk, blockdev).
- **USB/stick tools:** `dosfstools` (`mkfs.vfat`) for `write-usb.sh`; `mtools` (`mcopy`/`mmd`/`mdir`) for `test-vm.sh`.
- **VM tests:** `qemu-system-x86_64`, `qemu-utils` (`qemu-img`), KVM, OVMF firmware; optional `libguestfs-tools` (`guestfish`) for `test-vm.sh check-installed`.
- **Screenshots:** ImageMagick (`convert`) is **required** for `test-vm.sh screenshot` PNG output. `tesseract-ocr` is not used by the scripts.
- **Privileges:** `sudo` is needed only for `write-usb.sh` (and for installing build packages). The rest runs as your user.
- **Internet:** needed only for `refresh-payload.sh` (and `apt-get install`); ISO build, USB write, and installs are offline.
- **Disk space:** allow ~6 GB+ free for the stock ISO (~3 GB), the remastered ISO (~3.1 GB / ~2.9 GiB), and the payload (~1.7 GB).
- **Stock ISO:** default `linuxmint-22.3-cinnamon-64bit.iso` in the repo root (override with `STOCK_ISO=`). Ubuntu 24.04 "noble" base, Ubiquity installer.
- **Verdad zip:** `assets/verdad-linux-x86_64.zip` is required by the default payload refresh (`assets/*.zip` is gitignored); override with `VERDAD_ZIP=`.
- **USB stick:** 8 GB minimum for the ISO alone; a 16 GB+ stick leaves room for `MINT_DATA` (the educational packages and optional CoMaps maps add several hundred MB). Measured: ESP ~5 MiB, ISO ~2.9 GiB, payload ~1.7 GB. The writer creates the data partition from the remaining space.
- **Optional:** a `~/.sword` directory (copied to `MINT_DATA/files/.sword` if present).

See [`docs/SETUP.md`](docs/SETUP.md) for the full build, payload, USB, staging and VM-testing workflow.

## Quick start

```bash
# 0. Fresh clone: staging/ is gitignored and missing (it may be a symlink)
mkdir -p staging/{files,shared,debs,apps}

# 1. Build the remastered ISO (defaults to ./linuxmint-22.3-cinnamon-64bit.iso)
STOCK_ISO=/path/to/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh
#   scripts/build-iso.sh --help shows env vars STOCK_ISO, PRESEED_DIR, OUT_ISO

# 2. Fetch the offline payload (needs internet on the build host only)
#    Verdad zip is required by default: assets/verdad-linux-x86_64.zip
VERDAD_ZIP=/path/to/verdad-linux-x86_64.zip scripts/refresh-payload.sh
#    Basic repo-only build: scripts/refresh-payload.sh --skip-apps

# 3. Test in QEMU/KVM offline before touching a real machine
scripts/test-vm.sh start --mode bios --fresh --data-size 3G
#   ... drive dialogs with screenshots/keys, then:
scripts/test-vm.sh stop --mode bios

# 4. Write the stick (DESTRUCTIVE: erases the whole device; prints usage with no args)
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT   # identify the stick, e.g. /dev/sdX
sudo scripts/write-usb.sh --device /dev/sdX --yes

# 5. Later changes — no ISO rebuild, no reflash:
#    put files in staging/files, shared files in staging/shared, debs in staging/debs,
#    apps in staging/apps/<app>/ (e.g. comaps), mount MINT_DATA, then:
scripts/sync-to-stick.sh
```

### Verify the stick

Before using it on a real machine:

- Re-read the partition table / replug the stick and run `lsblk -o NAME,SIZE,LABEL,FSTYPE` — you should see the ISO partitions plus a FAT32 partition labelled `MINT_DATA`.
- Mount `MINT_DATA` and check `debs/Packages.gz`, `apps/` (including `verdad/`), and `files/`/`shared/` are present.
- Optionally compare `sha256sum` of the ISO written to the device with the build output.

## Troubleshooting

- **`build-iso.sh`: stock ISO not found** — place `linuxmint-22.3-cinnamon-64bit.iso` in the repo root or set `STOCK_ISO=/path/to/iso`.
- **`refresh-payload.sh`: Verdad zip not found** — put it at `assets/verdad-linux-x86_64.zip`, set `VERDAD_ZIP=`, or use `--skip-apps` for a basic build (provisioning will then fail on the missing Verdad app unless removed from provisioning).
- **`sync-to-stick.sh`: staging directory not found** — on a fresh clone `staging/` is missing (gitignored); run `mkdir -p staging/{files,shared,debs,apps}` (or point `--staging` at an existing tree/symlink target).
- **`sync-to-stick.sh`: MINT_DATA not mounted** — mount the stick by label (`/dev/disk/by-label/MINT_DATA`) or pass `--mount /path/to/mount`.
- **Blank VM screen** — the VM may not have booted the ISO yet; take a screenshot. If `MINT_DATA` is too small for the payload, `test-vm.sh` auto-enlarges `--data-size` to payload × 1.5 + 128 MiB, so the default 512M is bumped automatically; check the `test-vm:` output for the actual size.
- **Provisioning failed dialog** — the installer shows a zenity error with **Retry provisioning** / **Stop here (stay live)**. The log is `/target/var/log/mint-autoinstall.log` (and `/tmp/preinstall.log` for the pre-install phase). Press `Ctrl+Alt+F2` for a console to inspect/fix the cause, then re-run `sudo /cdrom/preseed/provision.sh` (or choose Retry). On Stop the system stays live and does not reboot.
- **No network driver after install** — run `sudo /usr/local/bin/mint-driver-check.sh --install` on the installed machine (it reports missing NIC/GPU drivers and installs firmware/drivers when network is available; `--report` only reports).
- **`write-usb.sh` refuses to run** — expected unless you pass a whole USB disk with `--device /dev/sdX` and `--yes`; it refuses partitions, mounted disks, the root disk, non-USB/non-removable disks, read-only devices, and swap devices.
- **`sync-to-stick.sh` refuses to run** — it verifies the target is a vfat filesystem labelled `MINT_DATA`; pass `--mount PATH` if auto-detection fails, or `--yes` for non-interactive use.
- **`test-vm.sh check-installed` fails** — it needs `guestfish` (`libguestfs-tools`); if guestfish cannot read the host kernel, use `scripts/test-vm.sh boot-installed` instead.

## Flags and environment variables

| Script | Options | Environment |
|---|---|---|
| `scripts/build-iso.sh` | `-h`, `--help` (unknown args rejected) | `STOCK_ISO` (default `./linuxmint-22.3-cinnamon-64bit.iso`), `PRESEED_DIR` (default `preseed/`), `OUT_ISO` (default `out/linuxmint-22.3-autoinstall.iso`) |
| `scripts/refresh-payload.sh` | `[extra-package ...]` positional extra packages, `--deb PATH` (repeatable), `--skip-apps`, `--skip-files`, `-h`/`--help` | `VERDAD_ZIP`, `CONFIG_FILE`, `PAYLOAD_DIR`, `SCRATCH_DIR`, `SWORD_SRC` |
| `scripts/write-usb.sh` | `--device /dev/sdX`, `--yes`, `--iso PATH`, `--payload DIR`, `--no-copy`, `-h`/`--help` | `ISO`, `PAYLOAD` |
| `scripts/sync-to-stick.sh` | `--mount PATH`, `--staging DIR`, `--no-debs`, `--dry-run`, `--yes`, `-h`/`--help` | `STAGING` |
| `scripts/test-vm.sh` | actions: `start`, `stop`, `status`, `screenshot`, `key`, `type`, `hmp`, `qmp`, `clean`, `check-installed`, `boot-installed`; options: `--mode bios or uefi`, `--iso`, `--payload`, `--work`, `--name`, `--targets`, `--target-size`, `--mem`, `--smp`, `--data-size`, `--fresh`, `--hold-ms`, `--yes`, `-h`/`--help` | `SCRATCH`, `MODE`, `NAME`, `WORK`, `ISO`, `PAYLOAD`, `TARGETS`, `TARGET_SIZE`, `MEM`, `SMP`, `DATA_SIZE`, `HOLD_MS` |

## Other distributions

Not a drop-in for other distros yet. The automation relies on Linux Mint 22.x **Ubiquity** debconf preseeding (`partman/early_command`, `ubiquity/success_command`, `automatic-ubiquity`). Mint 23 and LMDE use `live-installer`, which has no equivalent seed support; Ubuntu 24.04+ uses Subiquity's YAML `autoinstall`; Debian uses a different preseed flow. Porting would mean new early/success hooks and boot entries for that installer — the partitioning flow and `MINT_DATA` payload layout could be reused.

## Safety and trust model

- The installer **wipes the one disk you select**; the dialog requires confirmation and never auto-picks a disk, and the live USB device is excluded from the list.
- The local APT repo is marked `[trusted=yes]` because machines have no network and no keyring exchange; packages come from the Ubuntu/Mint archives and the PPAs at build time on your own machine. Review `config/packages.list` and `scripts/refresh-payload.sh` before building.
- The Inkscape and LibreOffice PPA keyrings/sources are installed on the target so online updates work later; the temporary local repo source is removed after provisioning and NOT left behind. Timekpr-nExT's PPA is build-time only.
- Files in `MINT_DATA/files/` are copied into the admin user's home. FAT32 cannot store permissions or symlinks; the ISO side is read-only.
- Permissions on the installed system (two accounts, `0700` admin home, read-only `/srv/shared`, quota, Timekpr-nExT, hidden launchers) deter casual misuse but are not a security sandbox; see [Honest limits](#honest-limits).
- `write-usb.sh` **destroys everything on the target device**, including any existing `MINT_DATA`; `sync-to-stick.sh --delete` removes files from `MINT_DATA` that are no longer in staging; `test-vm.sh clean`/`--fresh` delete VM disks and images.

## Status

Developed and smoke-tested against Linux Mint 22.3 Cinnamon (BIOS + UEFI boot, preseed dialogs, offline payload resolution). The full unattended provisioning pass inside a VM was not completed end-to-end, so **test in QEMU first** and treat the scripts as a solid starting point rather than a hardened fleet installer.

## License

MIT — see [LICENSE](LICENSE).
