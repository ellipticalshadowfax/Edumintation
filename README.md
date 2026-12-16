# Mint Education Autoinstaller — Linux Mint 22.3 Cinnamon

An offline-installable, education-focused Linux Mint 22.3 Cinnamon desktop built from one USB stick. A remastered Mint ISO installs unattended on UEFI or BIOS machines, completely offline, and provisions a ready-to-use learning workstation at first boot.

A finished machine has:

- **Two accounts** — an admin/parent account with full `sudo`, and a restricted learner account with no admin rights and a private (`0700`) admin home behind it.
- **A read-only shared folder** at `/srv/shared`, populated from `MINT_DATA/shared/`, so the learner can read course material but not change it.
- **An educational software set** — GCompris, TuxMath, KBruch, Stellarium, Kalzium, Step, Krita, Solfege, Klavaro, Dia, dictionaries, LibreOffice, FreeCAD, PrusaSlicer, Calibre and more.
- **Parental controls** via Timekpr-nExT, configured from the admin account.
- **A per-user storage limit** on the learner account, enforced with an ext4 quota and adjustable through a GUI tool launched via `pkexec`.
- **Optional CoMaps offline maps**, installed from a separately built payload when present.

## What it does

1. Boots a remastered Linux Mint 22.3 ISO (stock squashfs, kernel and initrd untouched; only boot entries and `/preseed` are added) into Ubiquity's automatic mode.
2. Before partitioning, shows a safety dialog listing internal disks (the installer USB is excluded), marks disks that are not empty, and requires an explicit choice and erase confirmation. Cancel aborts without touching any disk.
3. Prompts for the machine's hostname, full name, admin username and password (twice), plus a second, restricted account's username and password (twice). No auto-login. If an Ethernet/Wi-Fi adapter has no kernel driver bound, a non-blocking warning recommends connecting a network after install.
4. Partitions the selected disk (single atomic partition) and installs Mint with debconf answers from the preseed; no further interaction.
5. Runs an offline provisioning hook that reads a second FAT32 partition (`MINT_DATA`) on the same stick: installs the educational and office packages from a local APT repository, purges Thunderbird, creates the no-sudo restricted account, hides the admin's home, populates the read-only `/srv/shared` folder, enables ext4 user quota for the restricted account only, enables Timekpr-nExT, installs the storage-limit GUI and AppImages/user files, leaves the Inkscape and LibreOffice PPAs configured for future online updates, and logs everything to `/var/log/mint-autoinstall.log`.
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
        └── shared/    copied to /srv/shared (read-only for restricted user)
```

### Stick layout after writing

```
/dev/sdX1  ISO9660  remastered ISO (~2.9 GB)
/dev/sdX2  VFAT     EFI System Partition (from ISO)
/dev/sdX3  FAT32    MINT_DATA (rest of stick)
  debs/       local APT repository (.deb + Packages.gz)
  apps/       verdad, freecad, prusaslicer, calibre; optional comaps/ (built separately)
  files/      mirrored into the admin user's home
  shared/     copied to /srv/shared (read-only for the restricted user)
  extra-packages.txt  optional package names for drop-in debs
```

## Applications in the default configuration

Package list lives in [`config/packages.list`](config/packages.list): Inkscape (stable PPA), LibreOffice (PPA), GIMP, klavaro, mc, dict + dictd + dict-gcide, GoldenDict-ng + WordNet (GUI dictionary), NetworkManager OpenVPN plugin, Recoll (full-text document search), `quota`, the educational set `gcompris-qt`, `tuxmath`, `qalculate-gtk` + `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `dia`, and `timekpr-next` (Timekpr-nExT) from `ppa:mjasnik/ppa`. App payloads fetched by `scripts/refresh-payload.sh`: FreeCAD (latest stable AppImage), PrusaSlicer 2.8.1 (official AppImage), Calibre (official offline tarball), and Verdad (AppImage from its release zip). CoMaps (offline maps and navigation) is not available from the repositories: it is built separately and placed in `MINT_DATA/apps/comaps/`; provisioning installs it to `/opt/comaps` with a menu entry and skips it with a warning if the payload is absent. Thunderbird is purged. Edit the list for your own setup (also update the `PKGS` array in `preseed/provision.sh`).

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

- **Admin / parent.** The account created by the installer is the **admin** (uid 1000, member of `sudo`, full system access). `/home/<admin>` is mode `0700`; the restricted user cannot list or traverse it.
- **Restricted learner.** A second account is created during provisioning with an ordinary Cinnamon session and terminal, but no `sudo` and not in `adm`, `lpadmin`, `sambashare`, `dialout`, or `cdrom`. Both accounts appear in the LightDM greeter; auto-login stays off and fast user switching works. No root password is set and no root GUI login is enabled.
- **Shared folder.** Files in `MINT_DATA/shared/` are installed to `/srv/shared`, owned by `admin:shared`, directories `0750`, files `0640` (scripts/desktop files `0750`). The restricted user is in group `shared` and can read, but cannot create, rename, edit, or delete anything there. Both homes get a `Shared` symlink.
- **Storage limit.** An ext4 user quota is enforced on the restricted account only. The default limit is the free space at install time minus 1 GiB. Quota covers the root ext4 filesystem only and does not limit tmpfs/RAM use.
- **Parental controls.** Timekpr-nExT is installed and `timekprd` is enabled, with no limits seeded. Daily time windows and PlayTime limits are configured from the admin account.
- **Hidden launchers (cosmetic).** In the restricted user's menu, Software Manager, Update Manager, Disks, GParted, Users and Groups, and the Timekpr admin entry are hidden via `Hidden=true` overrides in `~/.local/share/applications/`. Terminal, browsers, and educational/office apps stay visible; these tools would fail without sudo anyway.
- **Optional CoMaps payload.** If `MINT_DATA/apps/comaps/` exists (a prebuilt CoMaps payload with `CoMaps`, `share/`, and `maps/`), provisioning installs it to `/opt/comaps` with a `/usr/local/bin/comaps` wrapper, a desktop entry, and world/regional maps preloaded for both accounts. If absent, provisioning logs a warning and skips it.

## Managing the machine

- **Set User Storage Limit** (menu entry) opens a zenity dialog showing the restricted user's usage and limit and accepting a new maximum in GB. It runs through `pkexec`, so it asks for the admin password; a polkit rule limits changes to members of `sudo`.
- **Command line:** `sudo /usr/local/bin/mint-user-limit --set N` (GB) applies a new limit immediately. The setting is stored in `/etc/mint-user-limit.conf` (`USER=`, `LIMIT_GB=`).
- **Timekpr-nExT:** open **"(SU) Timekpr-nExT Control Panel"** as the admin to set daily time windows and PlayTime limits for the restricted account. The restricted user cannot change them.
- **Shared files and payload updates:** edit the staging tree (`staging/shared/`, `staging/files/`, `staging/apps/`, `staging/debs/`) and run `scripts/sync-to-stick.sh`; changes apply on the next install, with no ISO rebuild or reflash.

### Honest limits

- This is **not a security sandbox**: no AppArmor, bubblewrap, chroot, or kiosk lockdown. The restricted user can run installed apps, read world-readable files, use the network, and mount USB storage. The terminal stays available as an ordinary unprivileged shell.
- **Physical access bypasses all permissions** — anyone who can boot the machine or pull the disk can read everything.
- **Web content filtering is out of scope.** Timekpr-nExT limits time and app PlayTime; DNS/router-level filtering is the place for content blocking.
- The quota applies only to the root ext4 filesystem and the restricted uid; root-owned system growth and tmpfs/RAM are not covered.

## Requirements

- Build host: Linux (developed on Mint 22.3 / Ubuntu 24.04 base), `bash`, `xorriso`, `python3`, `curl`, `unzip`, `dpkg-dev`/`dpkg-scanpackages`, `rsync`, `util-linux`. For VM tests: `qemu-system-x86_64`, KVM, OVMF firmware.
- Stock ISO: `linuxmint-22.3-cinnamon-64bit.iso` (Ubuntu 24.04 "noble" base, Ubiquity installer).
- USB stick: 8 GB minimum for the ISO alone; a 16 GB+ stick leaves room for `MINT_DATA` (the educational packages and optional CoMaps maps add several hundred MB). The writer creates the data partition from the remaining space.
- Optional: a `~/.sword` directory (copied to `MINT_DATA/files/.sword` if present), and the Verdad release zip at `assets/verdad-linux-x86_64.zip` (or set `VERDAD_ZIP=`).

See [`docs/SETUP.md`](docs/SETUP.md) for the full build, payload, USB, staging and VM-testing workflow.

## Quick start

```bash
# 1. Build the remastered ISO
STOCK_ISO=/path/to/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh

# 2. Fetch the offline payload (needs internet on the build host only)
VERDAD_ZIP=/path/to/verdad-linux-x86_64.zip scripts/refresh-payload.sh

# 3. Test in QEMU/KVM offline before touching a real machine
scripts/test-vm.sh start --mode bios --fresh --data-size 3G
#   ... drive dialogs with screenshots/keys, then:
scripts/test-vm.sh stop --mode bios

# 4. Write the stick (DESTRUCTIVE: erases the whole device; prints usage with no args)
sudo scripts/write-usb.sh --device /dev/sdX --yes

# 5. Later changes — no ISO rebuild, no reflash:
#    put files in staging/files, shared files in staging/shared, debs in staging/debs,
#    apps in staging/apps/<app>/ (e.g. comaps), mount MINT_DATA, then:
scripts/sync-to-stick.sh
```

## Other distributions

Not a drop-in for other distros yet. The automation relies on Linux Mint 22.x **Ubiquity** debconf preseeding (`partman/early_command`, `ubiquity/success_command`, `automatic-ubiquity`). Mint 23 and LMDE use `live-installer`, which has no equivalent seed support; Ubuntu 24.04+ uses Subiquity's YAML `autoinstall`; Debian uses a different preseed flow. Porting would mean new early/success hooks and boot entries for that installer — the partitioning flow and `MINT_DATA` payload layout could be reused.

## Safety and trust model

- The installer **wipes the one disk you select**; the dialog requires confirmation and never auto-picks a disk, and the live USB device is excluded from the list.
- The local APT repo is marked `[trusted=yes]` because machines have no network and no keyring exchange; packages come from the Ubuntu/Mint archives and the PPAs at build time on your own machine. Review `config/packages.list` and `scripts/refresh-payload.sh` before building.
- The Inkscape and LibreOffice PPA keyrings/sources are installed on the target so online updates work later; the temporary local repo source is removed after provisioning and NOT left behind. Timekpr-nExT's PPA is build-time only.
- Files in `MINT_DATA/files/` are copied into the admin user's home. FAT32 cannot store permissions or symlinks; the ISO side is read-only.
- Permissions on the installed system (two accounts, `0700` admin home, read-only `/srv/shared`, quota, Timekpr-nExT, hidden launchers) deter casual misuse but are not a security sandbox; see [Honest limits](#honest-limits).

## Status

Developed and smoke-tested against Linux Mint 22.3 Cinnamon (BIOS + UEFI boot, preseed dialogs, offline payload resolution). The full unattended provisioning pass inside a VM was not completed end-to-end, so **test in QEMU first** and treat the scripts as a solid starting point rather than a hardened fleet installer.

## License

MIT — see [LICENSE](LICENSE).
