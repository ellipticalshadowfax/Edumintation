# Mint Education Autoinstaller — Linux Mint 22.3 Cinnamon

Builds an offline, education-focused Linux Mint 22.3 Cinnamon desktop from one USB stick. A remastered Mint ISO installs unattended on UEFI or BIOS machines and provisions a ready-to-use learning workstation at first boot.

The easiest way to run it is the interactive menu:

```bash
sudo scripts/edumintation.sh
```

It provides a status dashboard, guided Build ISO / Fetch payload / Write USB / Sync changes / Test VM / Clone machine actions, and a doctor preflight. The interactive menu (including `--no-tui`) requires root; a non-root invocation exits 1 with a `sudo` hint. Non-interactive checks — `scripts/edumintation.sh status` and `scripts/edumintation.sh doctor` (exit 0 when there are no failures, 1 otherwise) — work as your normal user or root.

*(firstly, something not generated with AI)*

I realize that making ready-to-use PC's for families with little or no Internet access is a niche. Projects like Edubuntu already exist, and there's no real shortage of education focused OS. Yet, it seems these are either focused on institutional deployments, Internet connectivity, or shall I say "competent" users. This projects focuses on none of those. Instead, it creates machines ready for offline use, and offline replication. No need for extra media, or Internet to re-download the core application set. One stick, a few brief steps, and you have a ready-to-use system that has basic user permissions and isolation from first boot. It is intended to be ran completely offline. It is intended for use by non-computer savy individuals. (If it falls short on that point, open an issue and let me know. I am computer savy, so sometimes I miss stuff.) There's a basic program set: it's not made to be the-last-OS-you'll-use, but a solid base that fulfills most needs. 

*(now back to the AI slop....)*

A finished machine has:

- **Two accounts** — an admin/parent account with full `sudo` and a private (`0700`) home that the learner cannot read, and a restricted learner account with no admin rights.
- **A read-only shared folder** at `/srv/shared`, populated from `MINT_DATA/shared/`, so the learner can read course material but not change it.
- **A retained deployment** at `/var/lib/edumintation/` (ISO, base payload, replicator tools, installed package baseline and checksum fingerprint, ~6.4 GB / ~6.0 GiB), so the machine can clone its setup onto a new USB stick offline.
- **An educational software set** — GCompris, TuxMath, KBruch, Stellarium, Kalzium, Step, Krita, Solfege, Klavaro, Dia, dictionaries, LibreOffice, FreeCAD, SolidCraft, PrusaSlicer, OpenRocket, Calibre and more.
- **Parental controls** via Timekpr-nExT, configured from the admin account.
- **A per-user storage limit** on the learner account, enforced with an ext4 quota and adjustable from the admin account through a GUI tool launched via `pkexec`.
- **First-boot guidance** — admin desktop **First Steps** (`~/README-first-boot.txt`), `~/edumintation-setup-report.txt`, `~/first-boot-warnings.txt`, and learner `~/README-welcome.txt`.
- **Optional CoMaps offline maps**, installed from a separately built payload when present.

Full build, operations and recovery reference: [`docs/SETUP.md`](docs/SETUP.md). Every script also has `--help`, and manual pages live in [`man/`](man/).

## Prerequisites

- **Linux build host** (developed on Mint 22.3 / Ubuntu 24.04 base) with `bash` and the tools below. Install them in one step:

  ```bash
  sudo apt-get install xorriso python3 curl dpkg-dev rsync util-linux \
    dosfstools mtools qemu-system-x86 qemu-utils ovmf imagemagick
  # optional: full-screen TUI menus (plain numbered menus work without it)
  sudo apt-get install whiptail
  # optional: only for test-vm.sh check-installed
  sudo apt-get install libguestfs-tools
  # optional: view the manual pages
  sudo apt-get install man-db groff-base
  ```

  The first line covers ISO building (`xorriso`, `python3`), payload fetching (`curl`, `dpkg-dev`, `rsync`), USB writing (`dosfstools`, `util-linux`), and VM testing (`qemu-system-x86`, `qemu-utils`, `ovmf`). `test-vm.sh screenshot` requires ImageMagick (`convert`); `tesseract-ocr` is not used.

- **Stock Linux Mint 22.3 Cinnamon ISO** — download from <https://www.linuxmint.com/edition.php?id=326> (or the direct mirror <https://pub.linuxmint.io/stable/22.3/>) and verify it as described at <https://linuxmint.com/verify.php>. Save it as `linuxmint-22.3-cinnamon-64bit.iso` in the repository root, or pass its path with `STOCK_ISO=...`.

- **Verdad Linux x86_64 AppImage** — download `verdad-<version>-Linux-x86_64.AppImage` from <https://github.com/mozmck/verdad/releases> and place it in `assets/`, or point `VERDAD_APPIMAGE` at it. No release zip/unzip is needed.

- **Internet on the build host** — only `scripts/refresh-payload.sh` needs it (to download FreeCAD, PrusaSlicer 2.8.1, Calibre, Verdad deps and the APT dependency closure). ISO build, USB write, installation and replication are fully offline.

- **Disk space** — allow ~10 GB+ free on the build host for the stock ISO (~3.1 GB), the remastered ISO (~3.1 GB / ~2.9 GiB) and the payload (~3.3 GB / ~3.1 GiB); the three total ~9.5 GB (~8.8 GiB) with the current default payload. Replacing an existing output ISO peaks at ~12.6 GB free because `build-iso.sh` writes a sibling temporary ISO first. Each installed machine reserves ~6.4 GB (~6.0 GiB) at `/var/lib/edumintation/`.

- **USB stick** — **16 GB recommended.** `write-usb.sh` computes the minimum from the current payload (ISO partitions ~2.9 GiB + payload ~3.1 GiB + ISO copy ~2.9 GiB + 128 MiB margin ≈ 9.6 GB / ~9.0 GiB) and refuses smaller devices.

- **Target machine** — 64-bit PC booting UEFI or BIOS, with 16 GB+ free on the installation disk (the installer hard-refuses disks under 8 GiB, warns on 8–16 GiB and requires confirmation). **The whole selected disk is erased.**

- **Privileges** — `sudo` is needed for the interactive `scripts/edumintation.sh` (including `--no-tui`), `write-usb.sh`, `replicate-usb.sh`, and installing build packages. `scripts/edumintation.sh status`/`doctor`, `build-iso.sh`, `refresh-payload.sh`, `sync-to-stick.sh` and `test-vm.sh` run as your normal user or root.
- **Cloning an installed machine (setup replicator)** — runs offline as root on the installed Mint machine; uses `xorriso`, `dpkg-deb`, `dpkg-query`, `dpkg-scanpackages`, `dpkg-repack` and `gzip` (part of the base Mint image) plus `write-usb.sh` beside the script; `whiptail`/`dialog` are optional (plain prompts otherwise). `TMPDIR` selects the temporary work-tree parent (default `/tmp`) and its free space is checked before copying.

- **Optional inputs** —
  - `.sword` module tree: place in `staging/files/.sword/` or `staging/shared/.sword/` (or have `~/.sword` present when running `refresh-payload.sh`). It becomes `/srv/shared/.sword`, shared read-only by both accounts.
  - CoMaps offline maps/navigation: a separately built payload placed in `staging/apps/comaps/` (app and/or `maps/`). See [Applications](#applications-in-the-default-configuration).
  - Build-time base package upgrades: `scripts/refresh-payload.sh --update-base` after building the ISO (see below).

## Install

```bash
git clone https://github.com/ellipticalshadowfax/Edumintation.git
cd Edumintation
mkdir -p staging/{files,shared,debs,apps} assets
mv ~/Downloads/linuxmint-22.3-cinnamon-64bit.iso .
mv ~/Downloads/verdad-*-Linux-x86_64.AppImage assets/
```

`staging/` is gitignored and absent in a fresh clone (it may be a symlink to another tree, in which case use that instead). `out/`, `payload/` and `staging/` are local build artifacts. The two `mv` commands assume the downloads are in `~/Downloads`; adjust paths or set `STOCK_ISO` / `VERDAD_APPIMAGE` instead.

Then follow [Run](#run) below. For build-host package details and per-step behavior, see [`docs/SETUP.md`](docs/SETUP.md).

## Run

Use the interactive menu (recommended):

```bash
sudo scripts/edumintation.sh
```

Or run the steps directly (commands assume the repository root). The manual pages in [`man/`](man/) and each script's `--help` list every option and environment variable.

```bash
# 1. Build the remastered ISO -> out/linuxmint-22.3-autoinstall.iso
#    Expects the stock ISO in the repository root; for another location:
#    STOCK_ISO=~/Downloads/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh
scripts/build-iso.sh

# 2. Fetch the offline payload (needs internet)
#    Expects the Verdad AppImage in assets/; for another location:
#    VERDAD_APPIMAGE=~/Downloads/verdad-0.7.5-Linux-x86_64.AppImage scripts/refresh-payload.sh
scripts/refresh-payload.sh

#    Optional: ship newer repository versions of base packages (run after step 1;
#    kernel/boot-chain packages are excluded)
scripts/refresh-payload.sh --update-base

# 3. Test in QEMU/KVM offline before touching real hardware
#    --fresh asks for confirmation on a TTY; add --yes for scripts/non-interactive use.
scripts/test-vm.sh start --mode bios --fresh --data-size 3G
scripts/test-vm.sh screenshot /tmp/vm-bios.png
scripts/test-vm.sh status
scripts/test-vm.sh stop
#    For a UEFI test, replace --mode bios with --mode uefi.

# 4. Write the USB stick (DESTRUCTIVE: erases the whole target device)
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT   # identify the stick, e.g. /dev/sdX
sudo scripts/write-usb.sh --device /dev/sdX
#    On a TTY it shows disk model/serial/size and asks for confirmation.
#    --yes confirms non-interactively (required when stdin is not a TTY).

# 5. Later payload/file changes — no ISO rebuild, no reflash.
#    Put files in staging/files, shared files in staging/shared, debs in
#    staging/debs, apps in staging/apps/<app>/ (e.g. comaps), then mount MINT_DATA:
udisksctl mount -b /dev/disk/by-label/MINT_DATA
scripts/sync-to-stick.sh --dry-run   # validate target + preview planned changes
scripts/sync-to-stick.sh             # apply in place

# 6. Clone an installed machine (run on machine 1 with a blank 16 GB+ stick):
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT
sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdX
```

Notes:

- `scripts/build-iso.sh` only rebuilds the ISO. It is required whenever anything in `preseed/` changes (the ISO carries `/preseed`), but not for app/deb/file payload changes.
- `scripts/refresh-payload.sh` is safe to re-run; existing verified downloads are reused. `--skip-apps` writes a repo-only payload, and `--skip-files` skips `~/.sword`; provisioning requires all five app payloads (Verdad, FreeCAD, PrusaSlicer, Calibre, OpenRocket) unless you remove them from provisioning.
- `scripts/edumintation.sh status` and `scripts/edumintation.sh doctor` show the current build state and a `[OK]/[WARN]/[FAIL]` preflight without running anything; `doctor` exits 0 only when there are no failures.
- If `write-usb.sh` is refused, see [Troubleshooting](#troubleshooting) or `man -l man/write-usb.1`. With no arguments it only prints usage.

## Verify

After building the ISO and payload:

```bash
scripts/edumintation.sh doctor              # expect no [FAIL] lines
ls -lh out/linuxmint-22.3-autoinstall.iso   # ~3.1 GB
```

After writing the stick, and before using it on a real machine:

```bash
lsblk -o NAME,SIZE,LABEL,FSTYPE             # ISO partitions + FAT32 partition labelled MINT_DATA
udisksctl mount -b /dev/disk/by-label/MINT_DATA
ls /media/$USER/MINT_DATA                   # or the mount point udisksctl printed
sha256sum out/linuxmint-22.3-autoinstall.iso
sha256sum /media/$USER/MINT_DATA/ISO/linuxmint-22.3-autoinstall.iso
```

The two checksums must match, and `MINT_DATA` should contain:

- `ISO/linuxmint-22.3-autoinstall.iso`
- `debs/Packages.gz` and the `.deb` files
- `apps/verdad/`, `apps/freecad/`, `apps/prusaslicer/`, `apps/calibre/`, `apps/openrocket/` (and optional `apps/comaps/`)
- `files/` and `shared/`
- `tools/replicate-usb.sh`, `tools/write-usb.sh`, and `tools/edumintation.sh` when present
- optional `extra-packages.txt` and `base-updates.tsv`

`write-usb.sh` runs the same checks itself before reporting success. For the VM test pass criteria and post-install account checks, see [`docs/SETUP.md`](docs/SETUP.md) sections **VM verification points** and **Before your first real install**.

## How it works

1. Boots a remastered Linux Mint 22.3 ISO (stock squashfs, kernel and initrd untouched; only boot entries and `/preseed` are added) into Ubiquity's automatic mode.
2. Runs a read-only `MINT_DATA` preflight before any disk is touched (payload index, required app payloads, `ISO/*.iso`), then shows a safety dialog listing internal disks with device, size, bus, model, serial/WWN and empty-vs-has-data state. The installer USB is excluded. Unknown-size and <8 GiB disks are refused; 8–16 GiB disks warn (offline provisioning/cloning need more, 16 GB+ recommended) and require explicit confirmation; the selected disk always needs an explicit erase confirmation. A non-blocking warning appears if an Ethernet/Wi-Fi adapter has no kernel driver bound.
3. Collects machine and account details in two zenity forms — hostname, full name, admin username/«redacted:secret-source» (twice), then restricted learner username/«redacted:secret-source» (twice) — followed by a final review screen showing the target disk, hostname, full name and both usernames with **Start install** / **Go back**. No auto-login. Usernames must follow Mint's rules and are rejected if reserved/system accounts (including `admin`).
4. Partitions the selected disk (single atomic partition) and installs Mint offline using debconf answers from the preseed.
5. Runs an offline provisioning hook from `MINT_DATA`:
   - installs the educational/office packages from the local APT repo (plus any `base-updates.tsv` versions), points TiMidity++ at `/usr/share/sounds/sf2/default-GM.sf2`, removes Thunderbird (`thunderbird-locale-*` included);
   - creates the restricted learner account (no `sudo`), sets both homes to `0700`, populates `/srv/shared` read-only for the learner, enables an ext4 quota for the learner only, enables Timekpr-nExT, installs AppImages and user files, and leaves the Inkscape/LibreOffice PPAs configured for future online updates;
   - writes first-boot guides/reports (`~/README-first-boot.txt`, `Desktop/First Steps.desktop`, `/usr/local/bin/mint-first-steps`, `~/edumintation-setup-report.txt`, `~/first-boot-warnings.txt`, learner `~/README-welcome.txt`);
   - retains the deployment at `/var/lib/edumintation/` for cloning and logs to `/var/log/mint-autoinstall.log`.
   A plain-language progress dialog lists phases and reminds the operator to **keep the USB stick inserted**.
6. On success, a dialog says to remove the USB stick and confirm; only then does provisioning reboot. Failures or Stop keep the live session up and never reboot; the failure dialog offers **Retry** / **Show log** / **Stop** (and an unexpected exit shows an early-failure notice and writes `/run/mint-autoinstall/provision-failed`).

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
        ├── apps/      Verdad, FreeCAD, PrusaSlicer, Calibre, OpenRocket; optional comaps/
        ├── files/     mirrored into the admin user's home (a .sword tree becomes shared)
        ├── shared/    copied to /srv/shared (read-only for restricted learner)
        ├── first-boot guides, Desktop/First Steps.desktop, setup report + warnings
        └── retention  ISO + payload + tools + baseline + fingerprint → /var/lib/edumintation/
```

Provisioning details, validation rules and recovery behavior: [`docs/SETUP.md`](docs/SETUP.md) section 9 and `man -l man/mint-autoinstall.7`.

### Stick layout after writing

```
/dev/sdX1  ISO9660  remastered ISO (~3.1 GB / ~2.9 GiB)
/dev/sdX2  VFAT     EFI System Partition (5 MiB, from ISO)
/dev/sdX3  FAT32    MINT_DATA (rest of stick; usually sdX3, else first free slot)
  ISO/<name>.iso      plain copy of the written installer ISO (~3.1 GB)
  debs/               local APT repository (.deb + Packages.gz)
  apps/               verdad, freecad, prusaslicer, calibre, openrocket; optional comaps/ (built separately)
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
| Verdad AppImage: `VERDAD_APPIMAGE` env (outside the payload destination), `assets/verdad-*-Linux-x86_64.AppImage`, or `staging/appimage/verdad/verdad-*-Linux-x86_64.AppImage` | `apps/verdad/` (staged by `refresh-payload.sh`) | `/opt/verdad/verdad.AppImage`, `/usr/local/bin/verdad` wrapper, `/usr/share/applications/verdad.desktop`, icon (`/usr/share/icons/hicolor/...` or `apps/verdad/verdad.png`) |
| OpenRocket Linux bundle: fetched by `refresh-payload.sh` from the pinned official 24.12 installer | `apps/openrocket/OpenRocket-24.12-linux-x86_64.tar.gz` | `/opt/openrocket/` (launcher, jar, bundled JRE 17), `/usr/local/bin/openrocket` wrapper, `/usr/share/applications/openrocket.desktop`, 256×256 icon |
| `staging/files/.sword/` or `staging/shared/.sword/` | `files/.sword` or `shared/.sword` | `/srv/shared/.sword`; each account's `~/.sword` symlinked to it (per-user Verdad data stays `~/.config/verdad`) |
| `staging/apps/comaps/` | `apps/comaps/` | optional CoMaps payload: `/opt/comaps/CoMaps`, `/usr/local/bin/comaps`, desktop entry (or a `comaps` `.deb` from `staging/debs/` supplying `/usr/bin/CoMaps`) |
| `staging/apps/comaps/maps/` (version dirs like `261213/*.mwm`, `countries.txt`) | `apps/comaps/maps/` | `/srv/shared/.comaps/` (stored once); each account's real `~/.local/share/CoMaps/` gets a writable `countries.txt` copy and a real version directory with per-file symlinks to the shared `.mwm` maps |
| built ISO (`--iso PATH`) | `ISO/<name>.iso` | retained at `/var/lib/edumintation/iso/` |
| `scripts/` (copied by `write-usb.sh`) | `tools/replicate-usb.sh`, `tools/write-usb.sh`, `tools/edumintation.sh` when present | retained at `/var/lib/edumintation/tools/` |
| base payload | `debs/`, `apps/`, `files/`, `shared/`, `extra-packages.txt`, `base-updates.tsv` | retained at `/var/lib/edumintation/payload/` |
| installed package state | — | `/var/lib/edumintation/baseline-packages.tsv` (exact `Package<TAB>Version` list) |

`refresh-payload.sh` mirrors `staging/shared/` into `payload/shared/` when present. The retained `/var/lib/edumintation/` directory is root-owned (`root:root`, `go-rwx`) and is the golden deployed artifact the replicator reads; `/srv/shared` is the live shared folder a clone copies by default. Verdad's study pads, tags, reading plans, preferences, imports and search indexes remain per-user under `~/.config/verdad`; only the SWORD modules are shared read-only.

## Cloning a machine (setup replicator)

Every installed machine keeps the exact stick deployment it was installed from in `/var/lib/edumintation/` (~6.4 GB / ~6.0 GiB, `root:root`, `go-rwx`): the ISO (`iso/`), the base payload (`payload/`), the tools (`tools/`), the installed package baseline (`baseline-packages.tsv`), a payload file inventory (`payload/inventory.txt`) and `fingerprint.sha256`. No build host, network, or original stick is needed to clone it.

On machine 1, insert a blank **16 GB+** USB stick and run:

```bash
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,MOUNTPOINT   # identify the stick, e.g. /dev/sdX
sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdX
```

The replicator verifies the retained artifact against `fingerprint.sha256`, reads the deployed baseline from `baseline-packages.tsv`, reports base-package version drift on machine 1 (base packages are never cloned or upgraded), finds installed packages outside the baseline, and shows a chooser (whiptail/dialog checklist; plain prompts when unavailable). Added packages are captured as `.deb` files (APT cache, `--deb-dir`/`--deb`, or repacked with `dpkg-repack`; repacked debs are validated against the installed package file list, checksums, maintainer scripts and symlink targets, and a mismatch or missing file marks the package unavailable), placed in a driver/firmware group when they are hardware/kernel packages, and checked against an offline installability guard (a package that needs a newer base package version or conflicts with the base is marked unavailable and cannot be selected). `/srv/shared` is cloned by default; admin files are copied only with `--files`. The new payload tree is written by `write-usb.sh`, so the new stick has the same layout including `ISO/`, `MINT_DATA/tools/replicate-usb.sh`, `tools/write-usb.sh`, `shared/` and `tools/edumintation.sh` when present.

Options (full list: `man -l man/replicate-usb.1` or `--help`): `--deb-dir DIR` and `--deb FILE` (repeatable extra `.deb` sources), `--files DIR` (repeatable folder copied into the admin home), `--no-shared` (keep the base payload's `shared/` instead of `/srv/shared`), `--packages-file FILE` (one selected package name per line), `--all-packages` (select all available deltas; repacks missing debs), `--yes`/`-y` (skips confirmation prompts only — it does **not** select packages; non-interactive runs must pass `--packages-file FILE` or `--all-packages`, otherwise the script fails, while interactive runs use the chooser), `--dry-run` (preview only: verifies the retained artifact/fingerprint, base drift, delta packages/availability/sizes, space and the shared/files plan; builds no payload and writes no USB; `--device` is optional and `--yes` is not required, but root is still required), `--keep-work`, `--iso PATH`, `--payload DIR`, `--no-tui`. `TMPDIR` sets the parent of the temporary work tree and is checked for free space before copying.

Installing from the new stick on machine 2 works like any Edumintation stick and produces a clone of the deployed version: the stock Edumintation setup plus the selected packages, `/srv/shared` and any chosen admin files. Machine 2 also retains its own deployed artifact, and the new stick carries the replicator onward, so machine 2 can replicate to machine 3.

Provisioning details for the clone (and what is deliberately not cloned — `/etc`, credentials, hostname, arbitrary `/opt` binaries, base-package drift/removals): [`docs/SETUP.md`](docs/SETUP.md) section 5.

## Applications in the default configuration

Package list lives in [`config/packages.list`](config/packages.list).

- **From the repositories:** Inkscape (stable PPA), LibreOffice (PPA), GIMP, Klavaro, `mc`, `dict` + `dictd` + `dict-gcide`, `dict-wn` (WordNet database for `dictd`/`dict`, with synonyms), `dict-freedict-eng-spa` + `dict-freedict-spa-eng` (English↔Spanish for `dict`), GoldenDict-ng + WordNet (GUI dictionary), `wordnet` (WordNet lexical database + `wn`/`wordnet` CLI), NetworkManager OpenVPN plugin, Recoll (full-text document search), `testdisk` (recovery tools: `photorec` + `testdisk`), `solidcraft` (parametric 3D CAD, from the SolidCraft apt repository), `quota`, the educational set (`gcompris-qt`, `tuxmath`, `qalculate-gtk` + `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `kgeography`, `dia`), and `timekpr-next` (Timekpr-nExT) from `ppa:mjasnik/ppa`.
- **App payloads fetched by `scripts/refresh-payload.sh`:** FreeCAD (latest stable AppImage), PrusaSlicer 2.8.1 (official AppImage), Calibre (official offline tarball), OpenRocket 24.12 (unpacked from the official Linux installer into a relocatable tarball with its bundled JRE 17), and Verdad (Linux x86_64 AppImage). FreeCAD tracks GitHub `releases/latest` and is not version-pinned, so a later refresh can fetch a newer FreeCAD; PrusaSlicer and OpenRocket are pinned. Verdad is resolved before any APT work from `VERDAD_APPIMAGE` (a path outside the payload destination), `assets/verdad-*-Linux-x86_64.AppImage`, or `staging/appimage/verdad/verdad-*-Linux-x86_64.AppImage`; an existing `payload/apps/verdad/` is never used as a source. The source must be a non-empty valid ELF AppImage and is staged atomically into `payload/apps/verdad/` with a README recording source, version and sha256. No zip/unzip tool is needed.
- **CoMaps (optional; not in the repositories):** build it separately and place the app payload in `staging/apps/comaps/` (or `MINT_DATA/apps/comaps/`), or stage a locally built `comaps` `.deb` in `staging/debs/`. Maps for preloading go in `staging/apps/comaps/maps/`, preserving version subdirectories such as `261213/*.mwm` with `countries.txt` beside them. Provisioning stores maps once in `/srv/shared/.comaps/` and gives each account its own writable `~/.local/share/CoMaps/` with per-file symlinks to the shared maps and a writable copy of `countries.txt`; missing executable or maps log a warning and are skipped.
- **Thunderbird is purged** (including `thunderbird-locale-*`). Only packages provisioning knows (the list above plus `extra-packages.txt`) are installed offline; to add an app, also update the `PKGS=(...)` array in `preseed/provision.sh` (same names, same count as `config/packages.list`).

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
| Dictionaries | `dict`/`dictd`: `dict-gcide` (English dictionary), `dict-wn` (WordNet synonyms), `dict-freedict-eng-spa` + `dict-freedict-spa-eng` (EN↔ES); GoldenDict-ng + WordNet; `wordnet` CLI |
| Office | LibreOffice |
| Engineering | FreeCAD (app payload), SolidCraft (`solidcraft`), PrusaSlicer (app payload), OpenRocket (app payload) |
| Reading | Calibre (app payload) |
| Maps | CoMaps (optional, separately built payload) |

## Accounts and restrictions

- **Admin / parent.** The account created by the installer is the **admin** (typically uid 1000, member of `sudo`, full system access). Its home `/home/<admin>` is mode `0700`, so the restricted learner cannot list or traverse it. Provisioning resolves the admin/restricted UID and GID dynamically rather than assuming 1000/1001.
- **Restricted learner.** Created during provisioning with an ordinary Cinnamon session and terminal, but no `sudo` and not in `adm`, `lpadmin`, `sambashare`, `dialout`, or `cdrom`; its display name/GECOS is `Restricted Learner`. Both accounts appear in the LightDM greeter; auto-login stays off and fast user switching works. No root password is set and no root GUI login is enabled.
- **Shared folder.** Files in `MINT_DATA/shared/` are installed to `/srv/shared`, owned by `admin:shared`, directories `2750` (setgid), files `0640` (scripts/desktop files `0750`). The restricted learner is in group `shared` and can read, but cannot create, rename, edit, or delete anything there. Both homes get a `Shared` symlink. A SWORD module tree supplied as `files/.sword` (or `shared/.sword`) is moved to `/srv/shared/.sword`, with each account's `~/.sword` symlinked to it, so Verdad's modules are available to both accounts (the restricted learner can read them but not modify them).
- **Storage limit.** An ext4 user quota is enforced on the restricted learner account only. The default limit is the free space at install time minus 1 GiB. Changes are capped at current usage + current free space − 1 GiB (the admin reserve), so raising the limit cannot starve the admin account; usage is read with a root quota query via pkexec. Quota covers the root ext4 filesystem only and does not limit tmpfs/RAM use.
- **Parental controls.** Timekpr-nExT is installed and `timekpr.service` (or `timekprd.service`, whichever the package ships) is enabled, with no limits seeded. Daily time windows and PlayTime limits are configured from the admin account.
- **Hidden launchers (cosmetic).** In the restricted learner's menu, Software Manager, Update Manager, Disks, GParted, Users and Groups, all Timekpr admin launchers (`timekpr-admin*.desktop`, both `timekpr-admin.desktop` and `timekpr-admin-su.desktop` where present), and the admin **Set User Storage Limit** launcher are hidden via `Hidden=true` overrides in `~/.local/share/applications/`. Terminal, browsers, and educational/office apps stay visible; these tools would fail without sudo anyway. **Set User Storage Limit** is an admin-only tool.
- **Optional CoMaps payload.** When present, the app installs to `/opt/comaps` with a menu entry and maps are shared once from `/srv/shared/.comaps/` as described in [Applications](#applications-in-the-default-configuration). Verdad's study pads, tags, reading plans, preferences, imports and search indexes are separate per-account files under `~/.config/verdad` and are never shared; only the SWORD modules are shared read-only.

Provisioning is idempotent and re-runnable against `/target`, has `--no-remove` guards, and verifies the accounts, permissions, quota, Timekpr-nExT, shared folder and first-boot files before finishing (failures show the Retry / Show log / Stop dialog). Provisioning cleanup runs on INT/TERM/EXIT to restore network APT sources and unmount binds.

### Honest limits

- This is **not a security sandbox**: no AppArmor, bubblewrap, chroot, or kiosk lockdown. The restricted learner can run installed apps, read world-readable files, use the network, and mount USB storage. The terminal stays available as an ordinary unprivileged shell.
- **Physical access bypasses all permissions** — anyone who can boot the machine or pull the disk can read everything.
- **Web content filtering is out of scope.** Timekpr-nExT limits time and app PlayTime; DNS/router-level filtering is the place for content blocking.
- The quota applies only to the root ext4 filesystem and the restricted uid; root-owned system growth and tmpfs/RAM are not covered.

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

## Troubleshooting

Each script's `--help` and manual page list all options, defaults and environment variables; start there (`man -l man/<script>.1`, e.g. `man -l man/write-usb.1`). Logs: provisioning `/var/log/mint-autoinstall.log` (on the live system `/target/var/log/mint-autoinstall.log`), TUI long-action logs under `${XDG_CACHE_HOME:-$HOME/.cache}/edumintation/logs/`.

- **`build-iso.sh`: stock ISO not found or a tool is missing** — save `linuxmint-22.3-cinnamon-64bit.iso` in the repo root or set `STOCK_ISO` to its path; missing-tool errors print the `apt-get install` hint. A failed rebuild leaves any previous output ISO in place (it builds to a temporary sibling and moves it only after verification).
- **`refresh-payload.sh`: Verdad AppImage not found** — place `verdad-<version>-Linux-x86_64.AppImage` in `assets/` or `staging/appimage/verdad/`, or set `VERDAD_APPIMAGE` to the AppImage path outside the payload destination (an existing `payload/apps/verdad/` is never used as a source). No zip/unzip is needed. If run as root, set `SWORD_SRC=` explicitly because the default `~/.sword` is root's home. `--skip-apps` makes a repo-only payload; provisioning requires the five app payloads unless removed from provisioning.
- **`edumintation.sh` exits with a sudo hint** — the interactive TUI (including `--no-tui`) requires root: run `sudo scripts/edumintation.sh`. `status` and `doctor` work as a normal user or root; `doctor` exits 0 when there are no `[FAIL]` lines.
- **`sync-to-stick.sh`: staging directory not found** — on a fresh clone `staging/` is missing (gitignored): run `mkdir -p staging/{files,shared,debs,apps}` (or point `--staging`/`STAGING` at an existing tree/symlink target).
- **`sync-to-stick.sh`: MINT_DATA not mounted or not vfat/labelled** — mount the stick by label (`udisksctl mount -b /dev/disk/by-label/MINT_DATA`) or pass `--mount PATH`. Both a real sync and `--dry-run` validate the target is vfat labelled `MINT_DATA`; `--dry-run` only prints planned changes and the `refresh-payload.sh --deb ...` command, changes nothing, and does not prompt.
- **Blank VM screen** — the VM may not have booted the ISO yet; take a screenshot (`scripts/test-vm.sh screenshot /tmp/vm.png`). `test-vm.sh` auto-enlarges `--data-size` when the payload + ISO copy do not fit (check its `test-vm:` output for the actual size), refuses `start` while any VM under `$SCRATCH` is running, and refuses before creating/deleting assets if free space on the work-dir parent is short. `--scratch DIR` changes the scratch root.
- **Provisioning failed dialog** — choose **Retry** or **Show log**, or press `Ctrl+Alt+F2` for a console and re-run `sudo /cdrom/preseed/provision.sh`. The log is `/target/var/log/mint-autoinstall.log`. On Stop or dialog close the system stays live and does not reboot; an unexpected exit shows an early-failure notice and writes `/run/mint-autoinstall/provision-failed`. On success the **Remove the USB stick, then reboot** dialog must be confirmed before rebooting.
- **No network driver after install** — run `sudo /usr/local/bin/mint-driver-check.sh --install` on the installed machine (it reports missing NIC/GPU drivers and installs firmware/drivers when network is available; `--report` only reports). The admin desktop **First Steps** launcher opens `~/README-first-boot.txt`; `~/edumintation-setup-report.txt` and `~/first-boot-warnings.txt` summarize verification and warnings.
- **`write-usb.sh` refuses to run** — it needs a whole USB disk (`--device /dev/sdX`), not a partition; on a TTY it shows disk model/serial/size and asks for confirmation, while non-interactive use still requires `--yes`. It refuses partitions, mounted/root/swap/read-only/non-USB disks, layered block devices or active holders (LVM, dm-crypt, MD RAID, multipath, even unmounted), and devices below the computed minimum size. Preflight requires a valid payload `debs/Packages.gz`, the required app payloads, and an ISO with `/preseed/provision.sh` and an autoinstall boot entry; it warns if `preseed/*` is newer than the ISO or `config/packages.list` is newer than `Packages.gz`. Device identity is re-verified before every destructive step and writers serialize on the USB writer lock. `--no-copy` leaves `MINT_DATA` empty. Full rules: `man -l man/write-usb.1`.
- **`replicate-usb.sh` refuses to run** — it needs root, `dpkg-repack`, `xorriso`, `dpkg-scanpackages`, and `write-usb.sh` beside it. `--yes` skips confirmation prompts only; non-interactive runs must pass `--packages-file FILE` or `--all-packages` (otherwise it fails, including in `--dry-run` without a TTY and a selection). `--dry-run` previews checks and plan without building a payload or writing a stick (`--device` optional, `--yes` not needed, root still required). A `fingerprint.sha256` mismatch means the retained `/var/lib/edumintation/` artifact was modified. Check `TMPDIR` free space. Full rules: `man -l man/replicate-usb.1`.
- **`sync-to-stick.sh` refuses to run** — it verifies the target is a vfat filesystem labelled `MINT_DATA` (also under `--dry-run`); pass `--mount PATH` if auto-detection fails, or `--yes` for a non-interactive real sync. A real sync takes the USB writer lock; `--dry-run` does not. Full rules: `man -l man/sync-to-stick.1`.
- **`test-vm.sh check-installed` fails** — it needs `guestfish` (`sudo apt-get install libguestfs-tools`); if guestfish cannot read the host kernel, use `scripts/test-vm.sh boot-installed` instead.
- **First-boot files missing** — provisioning verifies `~/README-first-boot.txt`, `~/Desktop/First Steps.desktop`, `/usr/local/bin/mint-first-steps`, `~/edumintation-setup-report.txt`, `~/first-boot-warnings.txt` (1000:1000 0644) and the learner's `~/README-welcome.txt`; check the provisioning log for the specific `PASS:`/failure line.

## Flags and environment variables

Common options and environment variables are listed below. Every script also accepts `-h`/`--help`, which prints the full option list and current defaults; the manual pages have the complete reference.

| Script | Options | Environment | Manual page |
|---|---|---|---|
| `scripts/edumintation.sh` | interactive menu (requires root/sudo), `--no-tui` plain numbered menu (root), `status` dashboard (user or root), `doctor` preflight (user or root; exit 0/1), `-h`/`--help` | `STOCK_ISO`, `PRESEED_DIR`, `OUT_ISO`, `PAYLOAD_DIR`/`PAYLOAD`, `STAGING`, `VERDAD_APPIMAGE`, `TMPDIR`, `CONFIG_FILE`/`EDUMINTATION_CONFIG`, `LOG_DIR`/`XDG_CACHE_HOME` | `man/edumintation.1` |
| `scripts/build-iso.sh` | `-h`/`--help` | `STOCK_ISO`, `PRESEED_DIR`, `MAN_DIR`, `OUT_ISO`, `TMPDIR` | `man/build-iso.1` |
| `scripts/refresh-payload.sh` | `[extra-package ...]`, `--deb PATH`, `--payload DIR`, `--skip-apps`, `--skip-files`, `--update-base`, `--iso PATH`, `-h`/`--help` | `VERDAD_APPIMAGE`, `CONFIG_FILE`, `PAYLOAD_DIR`, `SCRATCH_DIR`, `APT_STATE`, `SWORD_SRC`, `ISO` | `man/refresh-payload.1` |
| `scripts/write-usb.sh` | `--device /dev/sdX`, `--yes`/`-y`, `--iso PATH`, `--payload DIR`, `--no-copy`, `-h`/`--help` | `ISO`, `PAYLOAD`, `PRESEED_DIR`, `EDUMINTATION_USB_LOCK_DIR` | `man/write-usb.1` |
| `scripts/replicate-usb.sh` | `--device /dev/sdX`, `--iso PATH`, `--payload DIR`, `--deb-dir DIR`, `--deb FILE`, `--files DIR`, `--no-shared`, `--no-tui`, `--packages-file FILE`, `--all-packages`, `--yes`/`-y`, `--dry-run`, `--keep-work`, `-h`/`--help` | `TMPDIR` | `man/replicate-usb.1` |
| `scripts/sync-to-stick.sh` | `--mount PATH`, `--staging DIR`, `--no-debs`, `--dry-run`, `--yes`/`-y`, `-h`/`--help` | `STAGING`, `EDUMINTATION_USB_LOCK_DIR` | `man/sync-to-stick.1` |
| `scripts/test-vm.sh` | actions `start`, `stop`, `status`, `screenshot`, `key`, `type`, `hmp`, `qmp`, `clean`, `check-installed`, `boot-installed`; options `--scratch DIR`, `--mode bios\|uefi`, `--iso`, `--payload`, `--work`, `--name`, `--targets`, `--target-size`, `--mem`, `--smp`, `--data-size`, `--fresh`, `--hold-ms`, `--yes`, `-h`/`--help` | `SCRATCH`, `MODE`, `NAME`, `WORK`, `ISO`, `PAYLOAD`, `TARGETS`, `TARGET_SIZE`, `MEM`, `SMP`, `DATA_SIZE`, `HOLD_MS`, `TARGET_RESERVE_GIB` | `man/test-vm.1` |

Notes:

- `edumintation.sh` saves the chosen stock ISO/output ISO in `~/.config/edumintation.conf` (`/root/.config/edumintation.conf` as root), and logs long actions under `${XDG_CACHE_HOME:-$HOME/.cache}/edumintation/logs/` (root's passwd home when run via `sudo`, even if `HOME` is preserved). `status`/`doctor` and the TUI run logs as above.
- `refresh-payload.sh --payload DIR` only writes to dedicated directories: `/`, `$HOME`, directories containing this repo, and existing non-empty directories without a valid `.edumintation-payload` marker are refused (the checkout's own `payload/` is trusted; new/empty directories get the marker). Symlinks in local sources are dereferenced to regular files/directories with a warning; broken links, symlink loops, and links or entries to special files are refused.
- The USB writer lock is a cross-process `flock` on the `/run/lock` directory (`EDUMINTATION_USB_LOCK_DIR` overrides; legacy `EDUMINTATION_USB_LOCK` accepted; falls back to `/tmp` if `/run/lock` is missing). `write-usb.sh` and `sync-to-stick.sh` share it.
- Payload and ISO writes are atomic (sibling temporary file + `mv`), and existing payload debs are verified against APT checksum metadata or byte-compared before reuse. Details: [`docs/SETUP.md`](docs/SETUP.md) and the man pages.

## Manual pages

roff manual pages for the user-facing scripts, installed applications and an operational overview live in `man/`. `scripts/build-iso.sh` copies the whole `man/` directory into the ISO as `/preseed/man/` and verifies it byte-for-byte; provisioning installs the helper pages (`mint-driver-check(1)`, `mint-user-limit(1)`, `mint-first-steps(1)`, `mint-autoinstall(7)`) and the application launcher pages (`verdad(1)`, `freecad(1)`, `prusa-slicer(1)`, `calibre(1)`, `openrocket(1)`, `comaps(1)`) on the installed target under `/usr/share/man`, so `man mint-user-limit`, `man openrocket` and friends work offline. The build-host script pages are not installed on the target. From the repository root:

```bash
man -l man/edumintation.1
man -l man/build-iso.1
man -l man/refresh-payload.1
man -l man/sync-to-stick.1
man -l man/write-usb.1
man -l man/replicate-usb.1
man -l man/test-vm.1
man -l man/mint-driver-check.1
man -l man/mint-user-limit.1
man -l man/mint-first-steps.1
man -l man/mint-autoinstall.7
man -l man/verdad.1
man -l man/freecad.1
man -l man/prusa-slicer.1
man -l man/calibre.1
man -l man/openrocket.1
man -l man/comaps.1
```

`man -l` reads the file directly, so there is no installation step to view a page from the repository. Viewing requires `man-db` (the `man` command, usually installed; its formatter dependency `groff-base` is sufficient and the full `groff` package is not required). `scripts/<name>.sh --help` and `preseed/mint-driver-check.sh --help` print the same options at runtime.

## Other distributions

Not a drop-in for other distros yet. The automation relies on Linux Mint 22.x **Ubiquity** debconf preseeding (`partman/early_command`, `ubiquity/success_command`, `automatic-ubiquity`). Mint 23+ and LMDE use `live-installer`, which has no equivalent seed support; Ubuntu 24.04+ uses Subiquity's YAML `autoinstall`; Debian uses a different preseed flow. Porting would mean new early/success hooks and boot entries for that installer — the partitioning flow and `MINT_DATA` payload layout could be reused.

**Linux Mint 27 evaluation:** [`docs/mint27-evaluation.md`](docs/mint27-evaluation.md) — verified against the Mint 27 ISO: it ships `live-installer` with no unattended mode (upstream YAML answer-file support is unmerged and parked for Mint 28), so the current zero-touch flow does not run there. The report lists the package/source/ISO changes a future conversion needs and recommends staying on Mint 22.3 (supported until 2029) until Mint 28.

## Safety and trust model

- The installer **wipes the one disk you select**. The dialog requires explicit selection and erase confirmation, shows disk model/serial/WWN and refuses unknown-size or <8 GiB disks (8–16 GiB warns clearly that offline provisioning/cloning need more and requires confirmation), never auto-picks a disk, and excludes the live USB device from the list. Before any disk selection or erase, a read-only `MINT_DATA` preflight verifies the payload index, required app payloads and `ISO/*.iso` and aborts with an error dialog if anything is missing or corrupt. A final review screen (disk, hostname, full name, usernames) must be confirmed with **Start install** before partitioning; **Go back** returns to the editable details, and Cancel inside an edit form returns to review without cancelling the install.
- Provisioning never reboots on failure or stop: `ubiquity/reboot` is false, and success shows a **Remove the USB stick, then reboot** confirmation before rebooting explicitly. If provisioning exits non-zero, the seed wrapper writes `/run/mint-autoinstall/provision-failed` (0600), logs to console/syslog, shows an error dialog when a display exists, and blocks instead of returning to Ubiquity's success screen. Internal failures show Retry / Show log / Stop; unexpected early exits show an early-failure notice dialog.
- The local APT repo is marked `[trusted=yes]` because machines have no network and no keyring exchange; all build-host APT sources are HTTPS, and packages come from the Ubuntu/Mint archives and the PPAs at build time on your own machine. Review `config/packages.list` and `scripts/refresh-payload.sh` before building. Payload `Packages.gz` and `.deb` copies are written atomically; existing payload debs are verified against APT checksum metadata (or byte-compared with the APT cache) before reuse, mismatches are replaced, and superseded `--update-base` debs are deleted only after a validated new index is installed. Non-empty custom payload directories require a valid `.edumintation-payload` marker.
- The Inkscape and LibreOffice PPA keyrings/sources are installed on the target so online updates work later; the temporary local repo source is removed after provisioning and NOT left behind. Timekpr-nExT's PPA is build-time only.
- Files in `MINT_DATA/files/` are copied into the admin user's home. FAT32 cannot store permissions or symlinks, so symlinks anywhere in the payload or staged inputs are dereferenced (`rsync -L`/`cp -L` semantics) to regular files/directories with a warning listing the count and sample target paths when copying (broken links, symlink loops, and links or direct entries to special files such as FIFOs/devices/sockets are refused; dry-run and size checks follow symlinks). The ISO side is read-only.
- Permissions on the installed system (two accounts, `0700` admin home, read-only `/srv/shared`, quota, Timekpr-nExT, hidden launchers) deter casual misuse but are not a security sandbox; see [Honest limits](#honest-limits).
- `write-usb.sh` **destroys everything on the target device**, including any existing `MINT_DATA`, and preflights the payload/ISO first; `--no-copy` leaves `MINT_DATA` empty. `sync-to-stick.sh` mirrors with `rsync --delete`, so files removed from staging are removed from `MINT_DATA` (an empty staging directory is skipped); it changes nothing on `--dry-run`. `test-vm.sh clean`/`--fresh` delete VM disks and images, and `test-vm.sh start` refuses while any VM under `$SCRATCH` is running. `scripts/edumintation.sh` interactive actions (including `--no-tui`) require root and ask for confirmation (including typing `ERASE` before Write USB); only `status`/`doctor` run unprivileged. Real USB writes and syncs serialize on the cross-process USB lock, and device identity is re-verified before every destructive step.

## Status

Developed and smoke-tested against Linux Mint 22.3 Cinnamon (BIOS + UEFI boot, preseed dialogs, offline payload resolution). The full unattended provisioning pass inside a VM was not completed end-to-end, so **test in QEMU first** and treat the scripts as a solid starting point rather than a hardened fleet installer.

## License

MIT — see [LICENSE](LICENSE).
