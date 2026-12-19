# Mint Education Autoinstaller — Linux Mint 22.3 Cinnamon

An offline-installable, education-focused Linux Mint 22.3 Cinnamon desktop built from one USB stick. A remastered Mint ISO installs unattended on UEFI or BIOS machines, completely offline, and provisions a ready-to-use learning workstation at first boot.

The easiest entry point is [`scripts/edumintation.sh`](scripts/edumintation.sh) — an interactive TUI menu with a status dashboard, guided Build ISO / Fetch payload / Write USB / Sync changes / Test VM / Clone machine actions, and a doctor preflight. Run it as your normal user; for a non-interactive preflight run `scripts/edumintation.sh doctor` (exit 0 if no failures, 1 otherwise).

A finished machine has:

- **Two accounts** — an admin/parent account with full `sudo` and a private (`0700`) home that the learner cannot read, and a restricted learner account with no admin rights.
- **A read-only shared folder** at `/srv/shared`, populated from `MINT_DATA/shared/`, so the learner can read course material but not change it.
- **A retained deployment** at `/var/lib/edumintation/` (ISO, base payload, replicator tools, installed package baseline and checksum fingerprint, ~4.8 GB), so the machine can clone its setup onto a new USB stick offline.
- **An educational software set** — GCompris, TuxMath, KBruch, Stellarium, Kalzium, Step, Krita, Solfege, Klavaro, Dia, dictionaries, LibreOffice, FreeCAD, PrusaSlicer, Calibre and more.
- **Parental controls** via Timekpr-nExT, configured from the admin account.
- **A per-user storage limit** on the learner account, enforced with an ext4 quota and adjustable from the admin account through a GUI tool launched via `pkexec`.
- **First-boot guidance** — admin desktop **First Steps** (`~/README-first-boot.txt`), `~/edumintation-setup-report.txt`, `~/first-boot-warnings.txt`, and learner `~/README-welcome.txt`.
- **Optional CoMaps offline maps**, installed from a separately built payload when present.

## What it does

1. Boots a remastered Linux Mint 22.3 ISO (stock squashfs, kernel and initrd untouched; only boot entries and `/preseed` are added) into Ubiquity's automatic mode.
2. Before partitioning, shows a safety dialog listing internal disks (the installer USB is excluded) with device, size, bus, model, serial/WWN and empty-vs-has-data state; refuses disks whose size cannot be determined and disks smaller than 8 GiB, warns for 8–16 GiB (16 GB+ recommended), marks disks that are not empty, and requires an explicit choice and erase confirmation. Cancel aborts without touching any disk; a cancelled dialog is distinguished from a zenity failure.
3. Warns non-blocking if an Ethernet/Wi-Fi adapter has no kernel driver bound. Collects machine details in two zenity forms — first hostname, full name, admin username and password (twice), then the restricted learner username and password (twice). Validation re-prompts only failed fields and clears only failed password fields; a final review screen shows the target disk model/size/serial, hostname, full name and both usernames with **Start install** / **Go back** before any disk is written; Cancel inside an edit form returns to the review screen without aborting the install. No auto-login.
4. Partitions the selected disk (single atomic partition) and installs Mint with debconf answers from the preseed; no further interaction.
5. Runs an offline provisioning hook that reads an additional FAT32 partition (`MINT_DATA`, usually partition 3) on the same stick: installs the educational and office packages from a local APT repository (plus any build-time base package upgrades listed in `base-updates.tsv`), purges Thunderbird (including `thunderbird-locale-*`), creates the no-sudo restricted learner account (display name/GECOS `Restricted Learner`), hides the admin's home (`0700`), populates the read-only `/srv/shared` folder, enables ext4 user quota for the restricted learner account only, enables Timekpr-nExT (`timekpr.service` or `timekprd.service`), installs the storage-limit GUI and AppImages/user files, leaves the Inkscape and LibreOffice PPAs configured for future online updates, creates first-boot guides/reports (`~/README-first-boot.txt`, `~/Desktop/First Steps.desktop`, `/usr/local/bin/mint-first-steps`, `~/edumintation-setup-report.txt`, `~/first-boot-warnings.txt`, learner `~/README-welcome.txt`, LightDM greeter hint comment), retains the deployed ISO/payload/tools/baseline at `/var/lib/edumintation/` for cloning, and logs everything to `/var/log/mint-autoinstall.log`. A zenity progress dialog shows phases with a **Keep the USB stick inserted** notice.
6. On success a dialog tells the operator to remove the USB stick and confirm; only then does provisioning reboot explicitly. `ubiquity/reboot` is forced false, and failures/stops never reboot. If provisioning fails, a single dialog offers **Retry** / **Show log** / **Stop** with plain-language guidance (whiptail/console fallbacks) and leaves the live session up. Rebooting gives a configured education workstation. No network is needed during install.

```
BIOS/UEFI boot (remastered Mint 22.3 ISO, /preseed)
        │
        ▼
  preinstall.sh  ── disk chooser (serial/WWN, size policy) + erase confirm + NIC warning
        │            two identity forms (admin, restricted learner) + review screen
        ▼
  Ubiquity automatic install ──► /target
        │  ubiquity/success_command (ubiquity/reboot false)
        ▼
  provision.sh (offline from MINT_DATA; progress phases; explicit reboot on confirm)
        ├── debs/      local APT repo → educational + office packages, base-updates.tsv, Thunderbird removal
        ├── apps/      Verdad, FreeCAD, PrusaSlicer, Calibre; optional comaps/
        ├── files/     mirrored into the admin user's home (a .sword tree becomes shared)
        ├── shared/    copied to /srv/shared (read-only for restricted learner)
        ├── first-boot guides, Desktop/First Steps.desktop, setup report + warnings
        └── retention  ISO + payload + tools + baseline + fingerprint → /var/lib/edumintation/
```

### Stick layout after writing

```
/dev/sdX1  ISO9660  remastered ISO (~3.1 GB / ~2.9 GiB)
/dev/sdX2  VFAT     EFI System Partition (5 MiB, from ISO)
/dev/sdX3  FAT32    MINT_DATA (rest of stick; usually sdX3, else first free slot)
  ISO/<name>.iso      plain copy of the written installer ISO (~3.1 GB)
  debs/               local APT repository (.deb + Packages.gz)
  apps/               verdad, freecad, prusaslicer, calibre; optional comaps/ (built separately)
  files/              mirrored into the admin user's home
  shared/             copied to /srv/shared (read-only for the restricted learner)
  tools/replicate-usb.sh  setup replicator, run on an installed machine
  tools/write-usb.sh      stick writer used by the replicator
  tools/edumintation.sh   unified TUI/CLI tool (copied when present in scripts/)
  extra-packages.txt  optional package names for drop-in debs
  base-updates.tsv    optional build-time base package upgrades (name<TAB>version<TAB>sha256)
```

The `MINT_DATA` partition slot is chosen as the first free partition slot in the ISO's MBR and GPT tables, so it is **usually `/dev/sdX3`** but may differ; mount it by label (`MINT_DATA`) rather than by device number.

### What goes where

| Staging / build input | `MINT_DATA/` on the stick | Installed system |
|---|---|---|
| `staging/files/` (`payload/files/`) | `files/` | copied into `/home/<admin>/`; a `.sword` tree is moved to `/srv/shared/.sword` with `~/.sword` symlinked for both accounts |
| `staging/shared/` (`payload/shared/`) | `shared/` | `/srv/shared` (read-only for the restricted learner); a `.sword` tree is shared the same way as `files/.sword` |
| `staging/debs/` (`payload/debs/`) | `debs/` + `extra-packages.txt` | local APT repository used during provisioning; a locally built `comaps` `.deb` can supply `/usr/bin/CoMaps` |
| `staging/apps/<app>/` (`payload/apps/<app>/`) | `apps/<app>/` | `/opt/<app>` (only for apps provisioning installs) |
| Verdad AppImage: `VERDAD_APPIMAGE` env, `assets/verdad-*-Linux-x86_64.AppImage`, `staging/appimage/verdad/verdad-*-Linux-x86_64.AppImage`, or existing `payload/apps/verdad/` | `apps/verdad/` (staged by `refresh-payload.sh`) | `/opt/verdad/verdad.AppImage`, `/usr/local/bin/verdad` wrapper, `/usr/share/applications/verdad.desktop`, icon (`/usr/share/icons/hicolor/...` or `apps/verdad/verdad.png`) |
| `staging/files/.sword/` or `staging/shared/.sword/` | `files/.sword` or `shared/.sword` | `/srv/shared/.sword`; each account's `~/.sword` symlinked to it (per-user Verdad data stays `~/.config/verdad`) |
| `staging/apps/comaps/` | `apps/comaps/` | optional CoMaps payload: `/opt/comaps/CoMaps`, `/usr/local/bin/comaps`, desktop entry (or a `comaps` `.deb` from `staging/debs/` supplying `/usr/bin/CoMaps`) |
| `staging/apps/comaps/maps/` (version dirs like `261213/*.mwm`, `countries.txt`) | `apps/comaps/maps/` | `/srv/shared/.comaps/` with each account's real `~/.local/share/CoMaps/` containing symlinks to entries |
| built ISO (`--iso PATH`) | `ISO/<name>.iso` | retained at `/var/lib/edumintation/iso/` |
| `scripts/` (copied by `write-usb.sh`) | `tools/replicate-usb.sh`, `tools/write-usb.sh`, `tools/edumintation.sh` when present | retained at `/var/lib/edumintation/tools/` |
| base payload | `debs/`, `apps/`, `files/`, `shared/`, `extra-packages.txt`, `base-updates.tsv` | retained at `/var/lib/edumintation/payload/` |
| installed package state | — | `/var/lib/edumintation/baseline-packages.tsv` (exact `Package<TAB>Version` list) |

`refresh-payload.sh` mirrors `staging/shared/` into `payload/shared/` when present. The retained `/var/lib/edumintation/` directory is root-owned (`root:root`, `go-rwx`) and is the golden deployed artifact the replicator reads; `/srv/shared` is the live shared folder a clone copies by default. Verdad's study pads, tags, reading plans, preferences, imports and search indexes remain per-user under `~/.config/verdad`; only the SWORD modules are shared read-only.

## Cloning a machine (setup replicator)

Every installed machine keeps the exact stick deployment it was installed from in `/var/lib/edumintation/` (~4.8 GB, `root:root`, `go-rwx`): the ISO (`iso/`), the base payload (`payload/`), the tools (`tools/`), the installed package baseline (`baseline-packages.tsv`), a payload file inventory (`payload/inventory.txt`) and `fingerprint.sha256`. No build host, network, or original stick is needed to clone it.

On machine 1, insert a blank **16 GB+** USB stick and run:

```bash
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT   # identify the stick, e.g. /dev/sdX
sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdX
```

The replicator verifies the retained artifact against `fingerprint.sha256`, reads the deployed baseline from `baseline-packages.tsv`, reports base-package version drift on machine 1 (base packages are never cloned or upgraded), finds installed packages outside the baseline, and shows a chooser (whiptail/dialog checklist; plain prompts when unavailable). Added packages are captured as `.deb` files (APT cache, `--deb-dir`/`--deb`, or repacked with `dpkg-repack`; repacked `.deb`s are validated against the installed package file list, md5sums and recorded conffile hashes, and a modified or missing file marks the package unavailable), placed in a driver/firmware group when they are hardware/kernel packages, and checked against an offline installability guard: a package that needs a newer base package version or conflicts with the base is marked unavailable and cannot be selected. `/srv/shared` is cloned by default; admin files are copied only with `--files`. The new payload tree is written with `write-usb.sh`, so the new stick has the same layout including `ISO/`, `MINT_DATA/tools/replicate-usb.sh`, `tools/write-usb.sh`, `shared/` and `tools/edumintation.sh` when present.

Options: `--deb-dir DIR` and `--deb FILE` (repeatable extra `.deb` sources), `--files DIR` (repeatable folder copied into the admin home), `--no-shared` (keep the base payload's `shared/` instead of `/srv/shared`), `--packages-file FILE` (one selected package name per line), `--all-packages` (select all available deltas; repacks missing debs), `--yes`/`-y` (skips confirmation prompts only — it does **not** select packages; non-interactive runs must pass `--packages-file FILE` or `--all-packages`, otherwise the script fails, while interactive runs use the chooser), `--dry-run` (preview only: verifies the retained artifact/fingerprint, base drift, delta packages/availability/sizes, space and the shared/files plan; builds no payload and writes no USB; `--device` is optional and `--yes` is not required, but root is still required), `--keep-work` (keep the temporary payload tree), `--iso PATH`, `--payload DIR` and `--no-tui`; `--help` shows all options. `TMPDIR` sets the parent of the temporary work tree and is checked for free space before copying. Retained-artifact path errors include suggestions for explicit paths. Everything is offline.

Installing from the new stick on machine 2 works like any Edumintation stick and produces a clone of the deployed version: the stock Edumintation setup plus the selected packages, `/srv/shared` and any chosen admin files. Machine 2 also retains its own deployed artifact, and the new stick carries the replicator onward, so machine 2 can replicate to machine 3.

## Applications in the default configuration

Package list lives in [`config/packages.list`](config/packages.list).

- **From the repositories:** Inkscape (stable PPA), LibreOffice (PPA), GIMP, Klavaro, `mc`, `dict` + `dictd` + `dict-gcide`, GoldenDict-ng + WordNet (GUI dictionary), `wordnet` (WordNet lexical database + `wn`/`wordnet` CLI), NetworkManager OpenVPN plugin, Recoll (full-text document search), `quota`, the educational set (`gcompris-qt`, `tuxmath`, `qalculate-gtk` + `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `kgeography`, `dia`), and `timekpr-next` (Timekpr-nExT) from `ppa:mjasnik/ppa`.
- **App payloads fetched by `scripts/refresh-payload.sh`:** FreeCAD (latest stable AppImage), PrusaSlicer 2.8.1 (official AppImage), Calibre (official offline tarball), and Verdad (Linux x86_64 AppImage). Verdad **no longer uses a release zip**: the AppImage is staged from `VERDAD_APPIMAGE` (file path), `assets/verdad-*-Linux-x86_64.AppImage`, `staging/appimage/verdad/verdad-*-Linux-x86_64.AppImage`, or an existing `payload/apps/verdad/` into `payload/apps/verdad/`, with a README recording source, version and sha256. No zip/unzip or release-archive variable is needed. `--skip-apps` only makes a basic repo-only build, and provisioning requires all four app payloads (Verdad, FreeCAD, PrusaSlicer, Calibre).
- **Reproducibility:** AppImage versions are not all pinned. PrusaSlicer is pinned to 2.8.1, but FreeCAD tracks GitHub `releases/latest`, so re-running `refresh-payload.sh` later can fetch a newer FreeCAD.
- **CoMaps (offline maps and navigation):** not available from the repositories. Build it separately and place the app payload in `staging/apps/comaps/` (or `MINT_DATA/apps/comaps/`), or stage a locally built `comaps` `.deb` in `staging/debs/`. Maps for preloading go in `staging/apps/comaps/maps/` (or `MINT_DATA/apps/comaps/maps/`), preserving version subdirectories such as `261213/*.mwm` with `countries.txt` beside them; provisioning stores them once in `/srv/shared/.comaps/` and symlinks the entries into each account's `~/.local/share/CoMaps/` (no per-user copy), and skips missing pieces with a warning. The app payload installs to `/opt/comaps` with a menu entry. See the paths/destinations table above.
- **Thunderbird is purged** (including `thunderbird-locale-*`).

Edit the list for your own setup (also update the `PKGS` array in `preseed/provision.sh`).

### Educational apps by subject

| Subject | Applications |
|---|---|
| Early learning | GCompris (`gcompris-qt`, activity-based) |
| Mathematics | TuxMath (`tuxmath`, bundled lesson curriculum), KBruch (`kbruch`), Qalculate! (`qalculate-gtk`) with `gnuplot` |
| Science | Stellarium (astronomy), Kalzium (chemistry), Step (physics) |
| Geography | KGeography (`kgeography`, capitals, flags, regions) |
| Art and design | Krita, GIMP, Inkscape, Dia (diagrams) |
| Music | Solfege (`solfege`) |
| Typing | Klavaro |
| Dictionaries | `dict`/`dictd`/`dict-gcide`, GoldenDict-ng + WordNet, `wordnet` CLI |
| Office | LibreOffice |
| Engineering | FreeCAD, PrusaSlicer (app payloads) |
| Reading | Calibre (app payload) |
| Maps | CoMaps (optional, separately built payload) |

## Accounts and restrictions

- **Admin / parent.** The account created by the installer is the **admin** (uid 1000, member of `sudo`, full system access). Its home `/home/<admin>` is mode `0700`, so the restricted learner cannot list or traverse it.
- **Restricted learner.** A second account is created during provisioning with an ordinary Cinnamon session and terminal, but no `sudo` and not in `adm`, `lpadmin`, `sambashare`, `dialout`, or `cdrom`; its display name/GECOS is `Restricted Learner`. Both accounts appear in the LightDM greeter; auto-login stays off and fast user switching works. No root password is set and no root GUI login is enabled.
- **Shared folder.** Files in `MINT_DATA/shared/` are installed to `/srv/shared`, owned by `admin:shared`, directories `0750`, files `0640` (scripts/desktop files `0750`). The restricted learner is in group `shared` and can read, but cannot create, rename, edit, or delete anything there. Both homes get a `Shared` symlink. A SWORD module tree supplied as `files/.sword` (or `shared/.sword`) is moved to `/srv/shared/.sword`, with each account's `~/.sword` symlinked to it, so Verdad's modules are available to both accounts (the restricted learner can read them but not modify them).
- **Storage limit.** An ext4 user quota is enforced on the restricted learner account only. The default limit is the free space at install time minus 1 GiB. Changes are capped at current usage + current free space − 1 GiB (the admin reserve), so raising the limit cannot starve the admin account; usage is read with a root quota query via pkexec. Quota covers the root ext4 filesystem only and does not limit tmpfs/RAM use.
- **Parental controls.** Timekpr-nExT is installed and `timekpr.service` (or `timekprd.service`, whichever the package ships) is enabled, with no limits seeded. Daily time windows and PlayTime limits are configured from the admin account.
- **Hidden launchers (cosmetic).** In the restricted learner's menu, Software Manager, Update Manager, Disks, GParted, Users and Groups, the Timekpr admin entry, and the admin **Set User Storage Limit** launcher are hidden via `Hidden=true` overrides in `~/.local/share/applications/`. Terminal, browsers, and educational/office apps stay visible; these tools would fail without sudo anyway. **Set User Storage Limit** is an admin-only tool.
- **Optional CoMaps payload.** If `MINT_DATA/apps/comaps/` exists, provisioning installs a `CoMaps` executable payload to `/opt/comaps` with a `/usr/local/bin/comaps` wrapper and desktop entry. Maps from `apps/comaps/maps/` (version subdirectories and `countries.txt` preserved) are installed once at `/srv/shared/.comaps/` and each account's `~/.local/share/CoMaps/` gets symlinks to those entries, so both users share a single 2.6 GB copy. A maps-only payload works too (for a `comaps` package installed from `staging/debs/`); never-present pieces log a warning and are skipped. Verdad's study pads, tags, reading plans, preferences, imports and search indexes are separate per-account files under `~/.config/verdad` and are never shared; only the SWORD modules are shared read-only.

## Managing the machine

- **Set User Storage Limit** (admin menu entry; hidden from the restricted learner) opens a zenity dialog showing the restricted learner's usage and limit and accepting a new maximum in GB. It runs through `pkexec`, so it asks for the admin password; a polkit rule limits changes to members of `sudo`.
- **Command line:** `sudo /usr/local/bin/mint-user-limit --set N` (GB) applies a new limit immediately. The setting is stored in `/etc/mint-user-limit.conf` (`USER=`, `LIMIT_GB=`).
- **Timekpr-nExT:** open **"(SU) Timekpr-nExT Control Panel"** as the admin to set daily time windows and PlayTime limits for the restricted learner. The restricted learner cannot change them.
- **Shared files and payload updates:** edit the staging tree (`staging/shared/`, `staging/files/`, `staging/apps/`, `staging/debs/`) and run `scripts/sync-to-stick.sh`; changes apply on the next install, with no ISO rebuild or reflash.

## First boot as admin

After the first real install, log in as the admin:

On the admin desktop, **First Steps** opens `~/README-first-boot.txt` via `/usr/local/bin/mint-first-steps`. `~/edumintation-setup-report.txt` lists the verified items and warnings from provisioning; `~/first-boot-warnings.txt` summarizes warnings; the restricted learner has `~/README-welcome.txt`. A comment-only LightDM greeter hint points to the admin setup files and changes no login behavior.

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

- **Easiest entry point / TUI:** `scripts/edumintation.sh` runs as your normal user (it refuses interactive use as root and spawns `sudo` only for `write-usb.sh`/`replicate-usb.sh` after leaving whiptail/dialog). `whiptail` is preferred, `dialog` is the fallback, and plain numbered menus work without either (`--no-tui` forces plain). It writes long-action logs to `~/.cache/edumintation/logs/` and saves the stock ISO path to `~/.config/edumintation.conf`.
- **Build host:** Linux (developed on Mint 22.3 / Ubuntu 24.04 base), `bash`, `xorriso`, `python3`, `curl`, `dpkg-dev`/`dpkg-scanpackages`, `rsync`, `util-linux` (sfdisk, lsblk, blockdev). `scripts/build-iso.sh` builds to a temporary sibling and atomically replaces the output only after verification; tool failures print install hints.
- **USB/stick tools:** `dosfstools` (`mkfs.vfat`) for `write-usb.sh`; `mtools` (`mcopy`/`mmd`/`mdir`) for `test-vm.sh`.
- **Setup replicator (on an installed machine):** runs offline as root; needs `xorriso`, `dpkg-repack`, `dpkg-scanpackages`, `dpkg-deb`, `dpkg-query`, and `write-usb.sh` beside the script; `whiptail`/`dialog` are optional. `TMPDIR` selects the work-tree parent (default `/tmp`), and its free space is checked before copying.
- **VM tests:** `qemu-system-x86_64`, `qemu-utils` (`qemu-img`), KVM, OVMF firmware; optional `libguestfs-tools` (`guestfish`) for `test-vm.sh check-installed`.
- **Screenshots:** ImageMagick (`convert`) is **required** for `test-vm.sh screenshot` PNG output and is checked before screendump; `tesseract-ocr` is not used by the scripts.
- **Privileges:** `sudo` is needed for `write-usb.sh` and `replicate-usb.sh` (and for installing build packages). The rest—including `scripts/edumintation.sh`, `build-iso.sh`, `refresh-payload.sh`, `sync-to-stick.sh`, and `test-vm.sh`—runs as your user.
- **Internet:** needed only for `refresh-payload.sh` (and `apt-get install`); ISO build, USB write, installs, and replication are offline.
- **Disk space:** allow ~6 GB+ free on the build host for the stock ISO (~3 GB), the remastered ISO (~3.1 GB / ~2.9 GiB), and the payload (~1.7 GB). Each installed machine reserves ~4.8 GB at `/var/lib/edumintation/` for the retained artifact.
- **Stock ISO:** default `linuxmint-22.3-cinnamon-64bit.iso` in the repo root (override with `STOCK_ISO=` or save it via `scripts/edumintation.sh`). Ubuntu 24.04 "noble" base, Ubiquity installer.
- **Verdad AppImage:** no release zip is required. Provide `verdad-VERSION-Linux-x86_64.AppImage` via `VERDAD_APPIMAGE=/path/to/AppImage`, `assets/verdad-*-Linux-x86_64.AppImage`, `staging/appimage/verdad/verdad-*-Linux-x86_64.AppImage`, or an existing `payload/apps/verdad/`; `refresh-payload.sh` stages it into `payload/apps/verdad/`.
- **USB stick:** **16 GB minimum** (floor): ISO partitions ~2.9 GiB + `MINT_DATA` ~4.8 GB (payload ~1.7 GB + ISO copy ~3.1 GB) + 128 MiB margin. Measured: ESP ~5 MiB, ISO ~2.9 GiB, payload ~1.7 GB. The writer creates the data partition from the remaining space.
- **Optional base updates:** `scripts/refresh-payload.sh --update-base --iso PATH` downloads newer repo versions of the ISO's base packages into `payload/debs/` and records them in `payload/base-updates.tsv` (provisioning applies them offline; kernel/boot-chain packages are excluded in v1).
- **Optional:** a `~/.sword` directory (copied to `MINT_DATA/files/.sword` if present; or supply `staging/shared/.sword`). Provisioning moves it to `/srv/shared/.sword` (readable by both accounts) and symlinks each account's `~/.sword` to it, so Verdad's SWORD modules are shared.

See [`docs/SETUP.md`](docs/SETUP.md) for the full build, payload, USB, staging and VM-testing workflow.

## Quick start

```bash
# 0. Easiest entry point — interactive menu with status dashboard and doctor:
scripts/edumintation.sh
scripts/edumintation.sh doctor      # non-interactive preflight, exit 0/1
#    Or run the manual workflow below. The TUI runs as your normal user and
#    calls sudo only for Write USB stick and Clone this machine.

# 1. Fresh clone: staging/ is gitignored and missing (it may be a symlink)
mkdir -p staging/{files,shared,debs,apps}

# 2. Build the remastered ISO (defaults to ./linuxmint-22.3-cinnamon-64bit.iso)
#    Writes to a temp sibling; a failed rebuild keeps the previous ISO.
STOCK_ISO=/path/to/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh
#   scripts/build-iso.sh --help shows env vars STOCK_ISO, PRESEED_DIR, OUT_ISO

# 3. Fetch the offline payload (needs internet on the build host only)
#    Verdad no longer needs a release zip: place verdad-*-Linux-x86_64.AppImage
#    in assets/ or pass VERDAD_APPIMAGE=/path/to/AppImage (no zip/unzip).
VERDAD_APPIMAGE=/path/to/verdad-VERSION-Linux-x86_64.AppImage scripts/refresh-payload.sh
#    Basic repo-only build: scripts/refresh-payload.sh --skip-apps
#    (provisioning requires Verdad/FreeCAD/PrusaSlicer/Calibre payloads)
#    Optional: ship newer repo versions of base packages (after step 2):
#    scripts/refresh-payload.sh --update-base --iso out/linuxmint-22.3-autoinstall.iso

# 4. Test in QEMU/KVM offline before touching a real machine
scripts/test-vm.sh start --mode bios --fresh --data-size 3G
#   ... drive dialogs with screenshots/keys (status/stop default to active VM):
scripts/test-vm.sh status
scripts/test-vm.sh stop
#   New work-dir root: --scratch DIR; active VM recorded in $SCRATCH/mint-vm-current

# 5. Write the stick (DESTRUCTIVE: erases the whole device; prints usage with no args)
#    Preflights payload index/apps/ISO, shows model/serial/size and confirms on a
#    TTY (non-TTY still requires --yes); copies ISO, payload and tools/ including
#    edumintation.sh when present.
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT   # identify the stick, e.g. /dev/sdX
sudo scripts/write-usb.sh --device /dev/sdX --yes

# 6. Later changes — no ISO rebuild, no reflash:
#    put files in staging/files, shared files in staging/shared, debs in staging/debs,
#    apps in staging/apps/<app>/ (e.g. comaps), mount MINT_DATA, then:
scripts/sync-to-stick.sh --dry-run   # validates target + shows planned changes/commands
scripts/sync-to-stick.sh

# 7. Clone an installed machine (run on machine 1 with a blank 16 GB+ stick):
sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdX
#    Preview only (no payload build/USB write): --dry-run (--device optional)
```

### Verify the stick

Before using it on a real machine:

- Re-read the partition table / replug the stick and run `lsblk -o NAME,SIZE,LABEL,FSTYPE` — you should see the ISO partitions plus a FAT32 partition labelled `MINT_DATA`.
- Mount `MINT_DATA` and check `ISO/<name>.iso`, `debs/Packages.gz`, `apps/` (including `verdad/`), `files/`, `shared/`, and `tools/replicate-usb.sh`/`tools/write-usb.sh` (plus `tools/edumintation.sh` when present) are present. `write-usb.sh` runs the same post-write checks before reporting success.
- Optionally compare `sha256sum` of the ISO written to the device with the build output.

## Troubleshooting

- **`build-iso.sh`: stock ISO not found or a tool is missing** — place `linuxmint-22.3-cinnamon-64bit.iso` in the repo root or set `STOCK_ISO=/path/to/iso`; missing-tool errors print `apt-get install` hints (`xorriso`, `python3`, `coreutils`). A failed rebuild leaves any previous output ISO in place because the new ISO is built to a temporary sibling and moved into place only after verification.
- **`refresh-payload.sh`: Verdad AppImage not found** — place `verdad-VERSION-Linux-x86_64.AppImage` in `assets/`, `staging/appimage/verdad/`, or `payload/apps/verdad/`, or set `VERDAD_APPIMAGE=/path/to/AppImage`. No release zip/unzip is needed. `--skip-apps` makes a repo-only payload; provisioning requires the four app payloads unless removed from provisioning. If run as root, set `SWORD_SRC=` explicitly because the default `~/.sword` is root's home.
- **`edumintation.sh` refuses to start** — the interactive menu refuses to run as root/sudo; run it as your normal user (it calls `sudo` only for Write USB stick and Clone this machine). Use `scripts/edumintation.sh doctor` for a `[OK]/[WARN]/[FAIL]` preflight report; long action logs are under `~/.cache/edumintation/logs/` (interactive Clone runs on the terminal so its chooser gets a TTY and records only its command and exit status).
- **`sync-to-stick.sh`: staging directory not found** — on a fresh clone `staging/` is missing (gitignored); run `mkdir -p staging/{files,shared,debs,apps}` (or point `--staging`/`STAGING` at an existing tree/symlink target).
- **`sync-to-stick.sh`: MINT_DATA not mounted or not vfat/labelled** — mount the stick by label (`/dev/disk/by-label/MINT_DATA`) or pass `--mount /path/to/mount`. Mount auto-detection checks `/media/$SUDO_USER/MINT_DATA` then `/media/$USER/MINT_DATA` (or mounts via `udisksctl`). Both a real sync and `--dry-run` validate the target is vfat labelled `MINT_DATA`; `--dry-run` only prints the planned changes and the `refresh-payload.sh --deb` command, changes nothing, and does not prompt.
- **Blank VM screen** — the VM may not have booted the ISO yet; take a screenshot. If `MINT_DATA` is too small, `test-vm.sh` auto-enlarges `--data-size` to (payload + ISO) × 1.5 + 128 MiB, so the default 512M is bumped automatically; check the `test-vm:` output for the actual size. `start` refuses if any VM under `$SCRATCH` is running (including another mode/name); `--scratch DIR` changes the scratch root. ImageMagick `convert` is checked before screendump. Before creating VM assets, `start`/`--fresh` run a free-space preflight on the nearest existing parent of the work directory: the auto-sized MINT_DATA image (current blocks reclaimable when recreated), `TARGET_RESERVE_GIB` GiB (default 20) per new target qcow2, and a 128 MiB margin must fit in available space; otherwise it refuses with need/available figures before creating or deleting anything.
- **Provisioning failed dialog** — the installer shows a single dialog with **Retry** / **Show log** / **Stop** and plain-language guidance (whiptail/console fallbacks); the log is `/target/var/log/mint-autoinstall.log` (and `/tmp/preinstall.log` for the pre-install phase). Press `Ctrl+Alt+F2` for a console to inspect/fix the cause, then re-run `sudo /cdrom/preseed/provision.sh` (or choose Retry). On Stop or dialog close the system stays live and does not reboot. On success a dialog says to remove the USB stick and confirm; only then does provisioning reboot explicitly (`ubiquity/reboot` is false).
- **No network driver after install** — run `sudo /usr/local/bin/mint-driver-check.sh --install` on the installed machine (it reports missing NIC/GPU drivers and installs firmware/drivers when network is available; `--report` only reports). The admin desktop **First Steps** launcher opens `~/README-first-boot.txt`; `~/edumintation-setup-report.txt` and `~/first-boot-warnings.txt` summarize verification and warnings.
- **`write-usb.sh` refuses to run** — expected unless you pass a whole USB disk with `--device /dev/sdX` (plus `--yes` when stdin is not a TTY). On a TTY it shows disk model/serial/size and asks for confirmation; non-interactively it still requires `--yes`. It refuses partitions, mounted disks, the root disk, non-USB/non-removable disks, read-only devices, swap devices, and devices with layered block devices or active holders (LVM, dm-crypt, MD RAID, multipath — detected even when unmounted), and devices too small for the ISO partitions + payload + ISO copy + 128 MiB margin (16 GB floor). Preflight also requires a valid payload `debs/Packages.gz` (`gzip -t`), required app payloads (`verdad`, `freecad`, `prusaslicer`, `calibre`), an ISO with `/preseed/provision.sh` and an autoinstall boot entry (checked via `xorriso`), and warns if `preseed/*` is newer than the ISO or `config/packages.list` is newer than `Packages.gz`. `--no-copy` leaves `MINT_DATA` empty.
- **`replicate-usb.sh` refuses to run** — it needs root, `dpkg-repack`, `xorriso`, `dpkg-scanpackages`, and `write-usb.sh` beside it. `--yes` skips confirmation prompts only; non-interactive runs must pass `--packages-file FILE` or `--all-packages` (otherwise it fails, also in `--dry-run` if no TTY and no selection). `--dry-run` previews artifact/fingerprint verification, drift, delta availability/sizes, space and shared/files plan without building a payload or writing a stick (`--device` optional, `--yes` not needed, root still required). Check `TMPDIR` free space — the work tree preflight reports `df` details if short. A `fingerprint.sha256` mismatch means the retained `/var/lib/edumintation/` artifact was modified; retained-artifact path errors include suggestions for explicit `--iso`/`--payload`. A package needing a newer base version is marked unavailable rather than carried. Repacked `.deb`s are validated against the installed package file list, md5sums and recorded conffile hashes; modified or missing files mark the package unavailable (supply a pristine `.deb` with `--deb` or `--deb-dir`). The target device is refused if it has layered block devices or active holders, even when unmounted.
- **`sync-to-stick.sh` refuses to run** — it verifies the target is a vfat filesystem labelled `MINT_DATA` (including under `--dry-run`); pass `--mount PATH` if auto-detection fails, or `--yes` for non-interactive real sync.
- **`test-vm.sh check-installed` fails** — it needs `guestfish` (`libguestfs-tools`); if guestfish cannot read the host kernel, use `scripts/test-vm.sh boot-installed` instead.
- **First-boot files missing** — provisioning verifies `~/README-first-boot.txt`, `~/Desktop/First Steps.desktop`, `/usr/local/bin/mint-first-steps`, `~/edumintation-setup-report.txt`, `~/first-boot-warnings.txt` (1000:1000 0644) and the learner's `~/README-welcome.txt`; check the provisioning log for the specific `PASS:`/failure line.

## Flags and environment variables

| Script | Options | Environment |
|---|---|---|
| `scripts/edumintation.sh` | `(none)` interactive TUI menu (whiptail -> dialog -> plain), `--no-tui` plain numbered menu, `status` plain dashboard, `doctor` preflight (exit 0/1), `-h`/`--help` | `STOCK_ISO`, `PRESEED_DIR`, `OUT_ISO`, `PAYLOAD_DIR`/`PAYLOAD`, `STAGING`, `VERDAD_APPIMAGE`, `TMPDIR`; saves stock ISO/out ISO in `~/.config/edumintation.conf`; logs under `~/.cache/edumintation/logs/` |
| `scripts/build-iso.sh` | `-h`, `--help` (unknown args rejected); builds atomically and keeps previous ISO on failure | `STOCK_ISO` (default `./linuxmint-22.3-cinnamon-64bit.iso`), `PRESEED_DIR` (default `preseed/`), `OUT_ISO` (default `out/linuxmint-22.3-autoinstall.iso`), `TMPDIR` |
| `scripts/refresh-payload.sh` | `[extra-package ...]` positional extra packages, `--deb PATH` (repeatable), `--payload DIR`/`--payload=DIR` (dedicated directory: non-empty dirs need marker `.edumintation-payload`; `/`, `$HOME` and dirs containing the repo refused), `--skip-apps` (warns), `--skip-files`, `--update-base`, `--iso PATH`, `-h`/`--help` | `VERDAD_APPIMAGE`, `CONFIG_FILE`, `PAYLOAD_DIR`, `SCRATCH_DIR`, `APT_STATE`, `SWORD_SRC`, `ISO` |
| `scripts/write-usb.sh` | `--device /dev/sdX`, `--yes`/`-y` (required when stdin is not a TTY; on a TTY shows model/serial/size and confirms), `--iso PATH`, `--payload DIR`, `--no-copy` (leaves `MINT_DATA` empty), `-h`/`--help`; preflights payload/apps/ISO, copies `shared/`, `ISO/<name>.iso` and `tools/` (`write-usb.sh`, `replicate-usb.sh`, `edumintation.sh` when present), post-write verifies | `ISO`, `PAYLOAD` |
| `scripts/replicate-usb.sh` | `--device /dev/sdX`, `--iso PATH`, `--payload DIR`, `--deb-dir DIR` (repeatable), `--deb FILE` (repeatable), `--files DIR` (repeatable), `--no-shared`, `--no-tui`, `--packages-file FILE`, `--all-packages`, `--yes`/`-y` (skips confirmation prompts only; does not select packages), `--dry-run`, `--keep-work`, `-h`/`--help` | `TMPDIR` (temporary work tree parent; free-space preflight) |
| `scripts/sync-to-stick.sh` | `--mount PATH`, `--staging DIR`, `--no-debs`, `--dry-run` (validates vfat/label, prints planned changes + refresh command, changes nothing, no prompt), `--yes`/`-y`, `-h`/`--help` | `STAGING` |
| `scripts/test-vm.sh` | actions: `start`, `stop`, `status`, `screenshot`, `key`, `type`, `hmp`, `qmp`, `clean`, `check-installed`, `boot-installed` (helper actions default to the active VM in `$SCRATCH/mint-vm-current` when `--mode/--name/--work` omitted, including a dead marker's work dir; `clean` clears the marker); options: `--scratch DIR`, `--mode bios or uefi`, `--iso`, `--payload`, `--work`, `--name`, `--targets`, `--target-size`, `--mem`, `--smp`, `--data-size`, `--fresh`, `--hold-ms`, `--yes`, `-h`/`--help` | `SCRATCH`, `MODE`, `NAME`, `WORK`, `ISO`, `PAYLOAD`, `TARGETS`, `TARGET_SIZE`, `MEM`, `SMP`, `DATA_SIZE`, `HOLD_MS`, `TARGET_RESERVE_GIB` (default 20) |

## Manual pages

roff manual pages for the user-facing scripts and an operational overview live in `man/` (repository only; they are not copied into the ISO). From the repository root:

```bash
man -l man/edumintation.1
man -l man/build-iso.1
man -l man/refresh-payload.1
man -l man/sync-to-stick.1
man -l man/write-usb.1
man -l man/replicate-usb.1
man -l man/test-vm.1
man -l man/mint-driver-check.1
man -l man/mint-autoinstall.7
```

`man -l` reads the file directly, so there is no installation step. Viewing requires `man-db` (the `man` command, usually installed; its formatter dependency `groff-base` is sufficient and the full `groff` package is not required). `scripts/<name>.sh --help` and `preseed/mint-driver-check.sh --help` print the same options at runtime.

## Other distributions

Not a drop-in for other distros yet. The automation relies on Linux Mint 22.x **Ubiquity** debconf preseeding (`partman/early_command`, `ubiquity/success_command`, `automatic-ubiquity`). Mint 23 and LMDE use `live-installer`, which has no equivalent seed support; Ubuntu 24.04+ uses Subiquity's YAML `autoinstall`; Debian uses a different preseed flow. Porting would mean new early/success hooks and boot entries for that installer — the partitioning flow and `MINT_DATA` payload layout could be reused.

## Safety and trust model

- The installer **wipes the one disk you select**; the dialog requires confirmation, shows disk model/serial/WWN and refuses disks under 8 GiB (warns for 8–16 GiB), never auto-picks a disk, and the live USB device is excluded from the list (by USB/removable transport, removable flag and boot-disk mountpoints); disks whose size cannot be determined are refused. A final review screen (disk, hostname, full name, usernames) must be confirmed with **Start install** before partitioning; **Go back** returns to the editable details, and Cancel inside an edit form returns to review without cancelling the install.
- Provisioning never reboots on failure or stop: `ubiquity/reboot` is false, and success shows a **Remove the USB stick, then reboot** confirmation before rebooting explicitly.
- The local APT repo is marked `[trusted=yes]` because machines have no network and no keyring exchange; packages come from the Ubuntu/Mint archives and the PPAs at build time on your own machine. Review `config/packages.list` and `scripts/refresh-payload.sh` before building.
- The Inkscape and LibreOffice PPA keyrings/sources are installed on the target so online updates work later; the temporary local repo source is removed after provisioning and NOT left behind. Timekpr-nExT's PPA is build-time only.
- Files in `MINT_DATA/files/` are copied into the admin user's home. FAT32 cannot store permissions or symlinks; the ISO side is read-only.
- Permissions on the installed system (two accounts, `0700` admin home, read-only `/srv/shared`, quota, Timekpr-nExT, hidden launchers) deter casual misuse but are not a security sandbox; see [Honest limits](#honest-limits).
- `write-usb.sh` **destroys everything on the target device**, including any existing `MINT_DATA`, and preflights the payload/ISO first; `--no-copy` leaves `MINT_DATA` empty. `sync-to-stick.sh` mirrors with `rsync --delete` (no `--delete` flag), so files removed from staging are removed from `MINT_DATA` (an empty staging directory is skipped); `test-vm.sh clean`/`--fresh` delete VM disks and images, and `test-vm.sh start` refuses while any VM under `$SCRATCH` is running. `scripts/edumintation.sh` runs interactive actions as your normal user and asks for confirmation (including typing `ERASE` before Write USB); only Write USB and Clone invoke `sudo`.

## Status

Developed and smoke-tested against Linux Mint 22.3 Cinnamon (BIOS + UEFI boot, preseed dialogs, offline payload resolution). The full unattended provisioning pass inside a VM was not completed end-to-end, so **test in QEMU first** and treat the scripts as a solid starting point rather than a hardened fleet installer.

## License

MIT — see [LICENSE](LICENSE).
