# Setup replicator (clone-my-setup USB) — design

Date: 2026-12-17
Status: revised after design review (2026-12-17); decisions locked, pending approval to build.

## Intent

A parent/admin who has a working Edumintation machine (machine 1) can run one
tool on it with a blank USB stick and end up with a new bootable installer
stick. Installing from that stick on a second machine (machine 2) produces a
clone of the **deployed version**: the stock Edumintation provisioning plus
every package/deb added on machine 1, the contents of machine 1's
`/srv/shared`, and (if the owner chooses) a user folder copied into the
admin's home. Everything runs offline. No build-host checkout, no original
install stick, and no network are needed at replication time: every installed
machine keeps the ISO, base payload and replicator it was installed from.

The clone reproduces the deployed version, not machine 1's later live state.
Deployed machines may be updated online; machine 1 and machine 2 are allowed
to differ in base-package versions after installation. Updates and removals
on machine 1 are reported, never copied.

## Decisions locked in review

| # | Decision |
|---|---|
| D1 | No machines exist yet; the first stick ships the replicator and the retention mechanism from day one. |
| D2 | Base packages stay in `MINT_DATA` (current model). The ISO stays stock-squashfs + `/preseed`; base packages are not baked into the ISO. |
| D3 | The build host stores the ISO **as a file inside `MINT_DATA`** (`MINT_DATA/ISO/<name>.iso`); `provision.sh` copies the ISO and full base payload to a root-owned dir on machine 1 (`/var/lib/edumintation`). |
| D4 | Replication uses machine 1's retained deployed artifact by default; `--iso`/`--payload` override. |
| D5 | Baseline = ISO `filesystem.manifest` minus `filesystem.manifest-remove`, unioned with the provisioned set (`PKGS` + `extra-packages.txt` closure resolved against the payload's `Packages.gz`) — not every deb in `debs/`. |
| D6 | Extras are cloned as debs. Driver/firmware packages are ordinary delta packages shown in a labelled "Hardware drivers/firmware" chooser group, selected by default. |
| D7 | No `tools/debs`. `dpkg-repack` + `libdpkg-perl` are in base Mint (verified in the ISO manifest, not in `manifest-remove`); `apt-clone` is not used. |
| D8 | An offline installability guard checks every candidate delta package against the deployed base; anything needing a newer base package version is marked unavailable. Base package upgrades are never silently carried. |
| D9 | Base-package version drift and removals on machine 1 are reported (counts + list), not cloned. Machine 1 and machine 2 may legitimately differ. |
| D10 | Definition of done: QEMU offline install on BIOS and UEFI plus a scripted comparison of packages, `/srv/shared`, restricted-learner write test, and no secrets in the payload. |
| D11 | Base freshness is a build-time payload feature: `refresh-payload.sh --update-base` adds newer repo versions of the base package set to the payload and records them in `base-updates.tsv`; `provision.sh` applies them offline. Kernel/boot-chain packages are excluded in v1. |

## Goals

- First stick (built now) establishes the deployed artifact on machine 1 at
  install time: ISO file, base payload and replicator retained on disk.
- One command on machine 1 writes a bootable hybrid USB (same ISO partitions +
  FAT32 `MINT_DATA` layout as `write-usb.sh`), using only machine 1's retained
  deployed artifact and a blank USB stick.
- Offline: never downloads packages or resolves deps online.
- Captures added packages as `.deb` files, indexes them into the local APT repo,
  and registers them in `extra-packages.txt` so `provision.sh` installs them.
- Captures `/srv/shared` to `MINT_DATA/shared/` and optional admin files to
  `MINT_DATA/files/` (which `provision.sh` copies into the admin home).
- Interactive chooser (whiptail/dialog checklist, like the iso-dumper TUI) so a
  user with a big added-package set can deselect before writing, with sizes and
  a free-space budget shown; driver/firmware packages grouped separately.
- `staging/` and the docs describe a `shared/` directory and where every payload
  directory lands on the installed machine.
- Plumbing gap fixed: `shared/` currently isn't carried through
  `refresh-payload.sh` / `write-usb.sh` (README and `sync-to-stick.sh` mention
  it; only `sync-to-stick.sh` handles it).
- Optional build-time base refresh: a payload built with `--update-base` carries
  newer repo versions of the base packages, so deployed machines start with
  recent versions (section 10).

## Non-goals

- Building or rebuilding the installer ISO or the base payload on machine 1.
  The ISO cannot be produced from an installed system (the live casper
  squashfs, live kernel/initrd and El Torito boot records are not on the target
  disk); it comes from the build host. Baking base packages into the ISO's
  squashfs is out of scope (D2).
- Online package download/dependency resolution.
- Copying credentials, `/etc`, hostname, `/home` of the restricted user or
  arbitrary `/opt` binaries (only debs + `/srv/shared` + opt-in files are cloned).
- Matching machine 1's online updates: base-package version upgrades and
  removals are not cloned in v1 (D9). M1 and M2 may differ.
- Other distros or installers.

## Approaches considered

- **A. One script on machine 1: `replicate-usb.sh`** — read the retained
  deployed artifact, capture delta from the running system (installed extras as
  debs, `/srv/shared`, optional files), assemble a payload tree, and write the
  new stick through `write-usb.sh`. Chosen.
- **B. Capture on machine 1, stitch on the build host** — a bundle USB plus a
  build-host step. Rejected: needs two machines and a checkout; not self-service.
- **C. Update the original installer stick in place** — no new stick, no ISO
  copy. Rejected: the request is to create a new stick from machine 1; it also
  gives no way to trim/add packages safely without touching the master stick.

## Design

### 1. The deployed version and the baseline

"The deployed version" is the state produced by one stick: the stock Mint 22.3
Cinnamon image from its ISO, plus the packages `provision.sh` installs from
that stick's `MINT_DATA/debs/` (`PKGS` and `extra-packages.txt` closure), plus
its apps, shared and files. It is captured once at install time on the
machine (section 3) and is the reference against which machine 1's *added*
software is computed.

The baseline needs no per-machine manifest. It is derived at replication time
from the retained deployed artifact:

1. The ISO's package list: `/casper/filesystem.manifest` (2,005 entries in the
   current ISO; each line is `<name>\t<version>`, not `Package:` stanzas),
   minus `/casper/filesystem.manifest-remove` (127 entries; live-only packages
   not present on an installed system). Read from `--iso` with xorriso.
2. The provisioned set: `PKGS` from `provision.sh` plus every name in the base
   payload's `extra-packages.txt`, with their dependency closure resolved
   names from the payload's `Packages.gz` (a deb present in `debs/` but not
   installed by provisioning does not count — a stale deb must not mask a real
   delta).

Union of the two = baseline package names, with a baseline version map: the
ISO manifest version for each name, overridden by the payload `Packages.gz`
version where the payload supplies a newer version of a package that
provisioning installs/upgrades; when `base-updates.tsv` is present (section 10)
the versions it records are the authoritative overrides. Delta = installed
package names on machine 1
(`dpkg-query`) not in the baseline name set.

Base-package drift (D9): for each baseline package, compare machine 1's
installed version with the baseline version map, and note baseline packages
not installed on machine 1 (removed). Report the counts and the list; do not
copy upgrades or removals. The replica targets the deployed version; online
updates on machine 1 or machine 2 are expected and allowed.

### 2. Capturing added packages offline

- Candidate `.deb` sources: `/var/cache/apt/archives`, plus every `--deb-dir DIR`
  and `--deb FILE` the user supplies. `provision.sh` clears the cache at
  provision time, so debs there afterwards were installed later; custom debs
  built or fetched on machine 1 should be passed with `--deb-dir`/`--deb`.
- Repacking: `dpkg-repack` rebuilds reinstallable `.deb`s from the installed
  files of any selected delta package whose original `.deb` cannot be found.
  It carries machine 1's current conffiles, which is correct for a clone.
  `dpkg-repack` and `libdpkg-perl` are already in the base Mint image (present
  in `filesystem.manifest`, absent from `manifest-remove`), so every installed
  machine has them; nothing is shipped in `MINT_DATA/tools/debs/`. The
  replicator checks for `dpkg-repack` at startup and stops with a clear message
  if it was removed. `apt-clone` is not used; `dpkg-query` reads state directly.
- Chooser UI is `whiptail`/`dialog`; repo index is `dpkg-scanpackages`; USB
  writing is the existing `write-usb.sh`. The new script is only orchestration.
- A `.deb` is matched to a package by its `Package` field (`dpkg-deb -f`);
  architecture must be `amd64` or `all`; skip foreign arch with a warning. When
  several versions of the same package are found, prefer the exact `Version`
  installed on machine 1. If only another version exists, its row is marked
  `version differs (have X, installed Y)` and it is only selected with that
  warning visible; the replicator never silently substitutes a different
  version.
- A delta package whose `.deb` cannot be found is listed as *unavailable* in the
  chooser and cannot be selected; the user is told where to put its `.deb`.
- Dependency closure and installability guard (D8): compute offline from
  machine 1's own `/var/lib/dpkg/status` (`dpkg-query`; note apt lists are
  wiped by provisioning, but `dpkg-query`/`apt-cache depends` read the status
  file and work). Build a synthetic target universe = the deployed baseline
  version map + the control data (`Depends`/`PreDepends`/`Provides`/`Breaks`/
  `Conflicts`/`Replaces`) of the selected delta debs. For every selected
  package, resolve `Depends`/`PreDepends` with version constraints and
  alternatives against that universe:
  - a dependency not in the baseline is added automatically as a delta when
    its deb is available (recursively);
  - a dependency whose required version is newer than the deployed baseline's
    version, or a `Breaks`/`Conflicts` with a baseline package, makes the
    package **unavailable** with the missing/conflicting dependency named.
  The guard never upgrades a baseline package: the new stick must be
  installable against the deployed base exactly as it is.
- Selected debs are copied to `<payload>/debs/`; their package names are written
  to `<payload>/extra-packages.txt` as a sorted, de-duplicated **union** with
  any entries the base payload's `extra-packages.txt` already lists (so
  drop-in packages baked into the base deployment are not lost);
  `Packages.gz` is rebuilt offline with `dpkg-scanpackages -m . /dev/null |
  gzip -9n` after all debs are present and verified with `gzip -t`.
- Driver/firmware packages (D6): delta packages identified as kernel
  drivers/firmware (by control fields/section and name patterns such as
  `nvidia*`, `firmware*`, `*-microcode`, `linux-image*`, `linux-modules*`,
  `linux-headers*`, `*-dkms`) are shown in a separate labelled chooser group,
  selected by default, so the admin can see and deselect hardware-specific
  items. They are cloned and installed as ordinary delta debs; no special
  provisioning path.
- Payload overlay rules when assembling the new stick's tree:
  - `debs/` — base payload debs first, then selected delta debs (extra; base
    debs are never removed).
  - `apps/` — copied from the base payload unchanged.
  - `shared/` — **replaced** by machine 1's `/srv/shared` contents when present
    (a clone of current shared data, including deletions); base payload
    `shared/` is used only with `--no-shared` or when `/srv/shared` is missing.
  - `files/` — not carried over from the base payload by default; written only
    from `--files` (empty `files/` otherwise), so the new admin home gets the
    chosen folder rather than stale deployment files. Manual drop-in on
    `MINT_DATA/files/` still works.

### 3. The retained deployed artifact on every installed machine

`write-usb.sh` writes the stick's `MINT_DATA` with:

- `ISO/<iso-name>.iso` — a plain copy of the written installer ISO (3.09 GB;
  fits FAT32, file limit 4 GB). Copy comes from `--iso`, not from a duplicate
  in `payload/`.
- `debs/`, `apps/`, `files/`, `shared/`, `extra-packages.txt` — the payload.
- `tools/replicate-usb.sh`, `tools/write-usb.sh` — copied from `write-usb.sh`'s
  own `$SCRIPT_DIR` (so it works both from a checkout's `scripts/` and from a
  stick's `MINT_DATA/tools/`).

`provision.sh` (during install, after the package stages) copies the deployed
artifact to the target disk:

- `TARGET/var/lib/edumintation/iso/` ← `MINT_DATA/ISO/*.iso`
- `TARGET/var/lib/edumintation/payload/` ← full base payload excluding `ISO/`
  (`debs/`, `apps/`, `files/`, `shared/`, `extra-packages.txt`)
- `TARGET/var/lib/edumintation/tools/` ← `MINT_DATA/tools/`
- `TARGET/var/lib/edumintation/fingerprint.sha256` ← checksums of the ISO,
  `debs/Packages.gz`, `extra-packages.txt`, and a file inventory so the
  replicator verifies the retained copy is intact (the copy is treated as
  read-only golden artifact).

The copy is owned `root:root`, mode `0700` (the restricted learner cannot read
the ISO/payload). Before copying, `provision.sh` checks free space on `/target`
for ISO + payload + 512 MiB margin and fails provisioning with a clear disk
message if short; a missing `MINT_DATA/ISO/` is an error (the first stick must
carry it; `write-usb.sh` always writes it). After install the machine is
self-contained: the replicator runs as
`sudo /var/lib/edumintation/tools/replicate-usb.sh` with defaults pointing at
the retained artifact, and needs neither the original stick nor a build host.
Every stick written by the replicator repeats this contract on the next
machine.

Stick sizing: measured payload is ~2.3 GiB (~2.45 GB), so ISO partition ~2.9 GiB + `MINT_DATA` (ISO file ~3.1 GB + payload ~2.3 GiB) + 128 MiB margin gives a computed minimum of ~8.8 GB (~8.2 GiB) with the full payload; a 16 GB stick is the practical recommendation. The chooser and `write-usb.sh` pre-flight refuse a target too small for ISO + payload + 128 MiB.

### 4. Inputs and interface

- `--iso PATH` — default `/var/lib/edumintation/iso/linuxmint-22.3-autoinstall.iso`
  (the retained deployed ISO); overridable to a checkout's `out/` ISO.
- `--payload DIR` — default `/var/lib/edumintation/payload`; overridable to
  `./payload` or a mounted source stick's `MINT_DATA`.
- Root via `pkexec` (or run whole under sudo) for partitioning, `mkfs.vfat`,
  mounting and `write-usb.sh`; otherwise plain user.
- Flags: `--device /dev/sdX`, `--deb-dir DIR` (repeatable), `--deb FILE`
  (repeatable), `--files DIR` (repeatable), `--no-shared`, `--no-tui`,
  `--packages-file FILE`, `--all-packages`, `--yes`, `--keep-work`, `-h/--help`.

### 5. Contents and the chooser

Replicator runs interactively (falls back to plain prompts when whiptail/dialog
or a TTY is unavailable; unattended flags above).

Chooser (whiptail/dialog `--checklist`, plus a separate driver/firmware group):

```
Extra packages found on this machine (not in the base install)
  [x] blender           245 MB  3D creation suite
  [x] gimp-plugin-x      12 MB
  [ ] kicad            1.1 GB  ...
Hardware drivers/firmware (installed on this machine)
  [x] nvidia-driver-550 480 MB  NVIDIA driver
Space: ISO 3.1 GB + base payload 2.3 GB + selected 1.6 GB +
       shared 0.4 GB + files 0.0 GB  <= stick 16 GB
```

- Each row: name, deb size in MB, one-line description; the sample numbers
  above are illustrative — the chooser computes all sizes from the actual ISO,
  payload, `/srv/shared`, and chosen files. A legend shows the selected count
  and running total. Deselecting a package whose dep is still selected is
  prevented (or the dep is marked selected and explained). Sticks too small
  for ISO + base payload + shared + files + 128 MiB margin are refused before
  any write.
- `/srv/shared` is always copied (`--no-shared` to skip); it is a complete clone
  by requirement.
- `files/`: not copied by default. Prompt "Copy a folder into the admin home?"
  plus repeatable `--files DIR` for unattended use; copies the *contents* of
  DIR into `<payload>/files/` (which `provision.sh` copies into the admin
  home); symlinks are allowed and dereferenced to regular files/directories
  with a visible warning listing the count and sample target paths (broken
  symlinks, symlink loops, and links or direct entries to special files are
  refused) alongside a warning listing dotfiles like `.ssh`, `.gnupg`. Dry-run
  and size checks follow symlinks. The user can still drop files onto `MINT_DATA/files/` by hand later.

### 6. Writing the stick

1. Verify the retained artifact against `fingerprint.sha256`; refuse on
   mismatch.
2. Build a temporary payload tree in the scratch dir: base payload → `shared/`
   from `/srv/shared` → opt-in `files/` → delta debs + `extra-packages.txt` +
   rebuilt `Packages.gz`.
3. Pre-flight checks: `--iso` exists and is a file, payload tree complete,
   `Packages.gz` valid, target device is a whole USB disk that is not the root
   disk and not mounted, and device size >= ISO + payload + 128 MiB. These
   mirror `write-usb.sh`'s existing safety checks.
4. Invoke `write-usb.sh --device /dev/sdX --iso PATH --payload TREE --yes` so
   partition layout, hybrid ISO writing, `ISO/` and `MINT_DATA` creation
   (FAT32 label), tools copy and payload copy stay in one place.
5. Remove the temporary tree after verifying the write finished (or leave it
   with `--keep-work` for debugging).

### 7. Staging and documentation changes

- `README.md` staging/payload section becomes an explicit "what goes where"
  table: `staging/files/` → admin home; `staging/shared/` → `/srv/shared`
  (read-only for the restricted learner); `staging/debs/` → local APT repo
  (`extra-packages.txt`); `staging/apps/<app>/` → `/opt/...` app payloads;
  and the same table for `MINT_DATA` plus the retained
  `/var/lib/edumintation/` copy and `MINT_DATA/ISO/` and `MINT_DATA/tools/`.
- Quick start already creates `staging/shared`; confirm it exists and document it
  in `docs/SETUP.md`.
- `refresh-payload.sh` creates and preserves `<payload>/shared/` (copies from
  `staging/shared` if a staging tree is present, else leaves it empty). It does
  not need to place the ISO in `payload/`; `write-usb.sh` does that.
- `refresh-payload.sh --update-base` (section 10) additionally downloads newer
  base-package versions into `<payload>/debs/` and writes `<payload>/base-updates.tsv`.
- `write-usb.sh` creates `shared/` and `ISO/` in `MINT_DATA`, copies `--iso`
  into `MINT_DATA/ISO/`, and copies `replicate-usb.sh` + `write-usb.sh` into
  `MINT_DATA/tools/` from its own `$SCRIPT_DIR` (never mutating the caller's
  payload tree).
- `test-vm.sh` places the ISO file into the QEMU `MINT_DATA` image (and sizes
  the image for it) so provisioning exercises the retention path in QEMU.
- README gains a "Cloning a machine" section: the first stick is built as
  today; after install machine 1 carries `/var/lib/edumintation/`; on machine 1
  insert a blank 16 GB+ USB and run
  `sudo /var/lib/edumintation/tools/replicate-usb.sh --device /dev/sdX`; then
  use the new stick on machine 2 exactly like any Edumintation stick. The new
  stick's `MINT_DATA/tools/` carries the replicator onward, and machine 2's
  install repeats the retention contract.
- Add `man/replicate-usb.1` consistent with the existing man pages.
- `docs/SETUP.md` gains the retention and cloning workflow and stick-size note.

### 8. New/changed scripts

- **New `scripts/replicate-usb.sh`** — retained-artifact verification, baseline
  derivation (ISO `/casper/filesystem.manifest` minus `manifest-remove` +
  provisioned closure from payload `Packages.gz`), drift report, deb discovery,
  driver/firmware grouping, offline dependency closure + installability guard,
  chooser, payload assembly, pre-flight checks, calls `write-usb.sh`. Flags as
  in section 4.
- **Changed `scripts/refresh-payload.sh`** — ensure `<payload>/shared/` exists
  and carries `staging/shared` when present; add `--update-base` (section 10)
  downloading newer base-package versions and writing `base-updates.tsv`.
- **Changed `scripts/write-usb.sh`** — create `shared/` and `ISO/`; copy `--iso`
  into `MINT_DATA/ISO/`; copy `replicate-usb.sh` and `write-usb.sh` from
  `$SCRIPT_DIR` into `MINT_DATA/tools/`.
- **Changed `preseed/provision.sh`** — apply `base-updates.tsv` upgrades from the
  local repo after `PKGS`+extras; copy ISO + base payload + tools into
  `/var/lib/edumintation/{iso,payload,tools}` (root `0700`), write
  `fingerprint.sha256` (including `base-updates.tsv`), with disk-space check and
  clear failure messages.
- **Changed `scripts/test-vm.sh`** — copy the ISO into the QEMU `MINT_DATA`
  image and account for its size.
- **Docs** — README staging table + cloning section + requirements/size;
  `docs/SETUP.md`; `man/replicate-usb.1`.

### 9. Definition of done

A replicated stick is done when, on a clean QEMU/KVM run offline:

- it installs unattended on **both BIOS and UEFI** with no network;
- the installed package name/version set matches the deployed baseline plus the
  selected delta packages (scripted comparison), with no unavailable package
  force-installed;
- `/srv/shared` tree hash on machine 2 equals machine 1's `/srv/shared` hash;
- the restricted learner cannot write to `/srv/shared` (existing provisioning
  pass checks still run);
- `extra-packages.txt` contains only the deployed base's union + selected
  package names, and the payload contains no `/home/admin` files, `/etc`,
  credentials, or unselected debs;
- the new stick carries `ISO/`, `tools/` and `payload`, and a second
  replication run from machine 2 succeeds (replicator carried onward);
- a failed/interrupted `write-usb.sh` run is recoverable by re-running the
  replicator;
- base-package drift on machine 1 is reported (count + list) and does not alter
  the cloned base;
- when the stick was built with `--update-base`, the installed base package
  versions equal the `base-updates.tsv` versions for included packages,
  kernel/boot-chain packages remain at ISO versions, and the replicator's
  baseline/guard uses those versions;
- test evidence (QEMU screenshots/logs, comparison output) is recorded.

### 10. Build-time base freshness (base-upgrade set)

Optional build-host feature so a stick ships recent repo versions instead of
only the Linux Mint ISO's frozen ones (measured on the 22.3 build host: 667 of
2,003 base packages had newer candidates, ~831 MB of `.deb`s). The ISO squashfs
is never modified (D2); freshness arrives through the payload.

- `refresh-payload.sh --update-base`: after its APT update, resolve the
  candidate version for every package in the ISO `filesystem.manifest` minus
  `manifest-remove`. For each with candidate > manifest version, download its
  deb (plus any new dependencies) into `payload/debs/`, and write
  `payload/base-updates.tsv` — sorted `name<TAB>version<TAB>sha256` lines.
  Superseded older copies of the same package may be dropped from `debs/` so
  `Packages.gz` indexes one version.
- Kernel/boot-chain exclusion (v1): skip `linux-image*`, `linux-modules*`,
  `linux-headers*`, `linux-generic*`, `grub*`, `shim*`; upgrading those needs
  initramfs/grub work and QEMU proof, and is a later flag. `linux-firmware`
  (file payload) is allowed.
- `provision.sh`: after `PKGS` + extras install, if `MINT_DATA/base-updates.tsv`
  exists, `apt-get install --no-remove` the listed names from the local repo
  (apt upgrades them in place), verify each is installed at the recorded
  version, log and abort on any proposed removal.
- Retained artifact: `MINT_DATA/base-updates.tsv` is copied into
  `/var/lib/edumintation/payload/` and included in `fingerprint.sha256`.
- Baseline/guard: the baseline version map uses the `base-updates.tsv` versions
  as overrides (section 1), so the guard and drift report reflect the versions
  the stick actually deploys.
- Size/budget: compute the set and its size at build time; include it in the
  chooser/stick size budget (16 GB stick remains the practical recommendation
  for the current ~0.8 GB worst case; the writer enforces the computed
  minimum).

### 11. What's left to the builder

Implementation choices: whiptail vs dialog selection mechanics, temp directory
layout, xorriso invocation details for reading the manifest and
`manifest-remove`, exact driver/firmware classification heuristic, wording of
the drift report, exact `--update-base` package-selection/exclusion mechanics,
and how much of the dumper's TUI styling to borrow (plain prompts must still
work when whiptail/dialog is missing).

### 12. As built (2026-12-17 implementation notes)

- `provision.sh` also writes `/var/lib/edumintation/baseline-packages.tsv`:
  the exact installed `Package<TAB>Version` state of the target after all
  package installs, base updates and app stages (`#` comments allowed). The
  replicator prefers this exact baseline when present; otherwise it falls back
  to the section 1 derivation (ISO manifest minus `manifest-remove` plus the
  payload `Packages.gz` closure, with `base-updates.tsv` version overrides).
  `baseline-packages.tsv` is listed in `fingerprint.sha256`.
- `write-usb.sh` copies `ISO/<name>.iso` and `tools/{write-usb.sh,replicate-usb.sh}`
  from its own `$SCRIPT_DIR` into `MINT_DATA`; `test-vm.sh` mirrors that in the
  QEMU `MINT_DATA` image so provisioning tests the retention path.
- Retained `tools/*.sh` are made executable after copy because FAT32 carries no
  POSIX execute bit.
- `refresh-payload.sh --update-base` takes an `--iso PATH` (env `ISO`) for the
  ISO manifest, writes `payload/base-updates.tsv` (`name<TAB>version<TAB>sha256`),
  drops superseded same-package debs after a validated index rebuild, and
  excludes the kernel/boot-chain patterns listed in section 10.
- Current safety hardening (2026-12-21): `write-usb.sh` and real
  `sync-to-stick.sh` runs serialize on a cross-process directory `flock` on
  `/run/lock` (`EDUMINTATION_USB_LOCK_DIR` override; legacy
  `EDUMINTATION_USB_LOCK` accepted; `/tmp` fallback if `/run/lock` is missing;
  the replicator delegates to `write-usb.sh`). Device identity (canonical path, major:minor, model, serial,
  WWN/by-id, size) is captured and re-verified after prompts/wait and before
  every destructive step; the replicator confirmation shows model/serial/size
  and revalidates before calling `write-usb.sh`. Symlinks in `/srv/shared`,
  `payload/shared`, `--files` dirs, `--deb`/`--deb-dir` sources, app inputs and
  staged payload inputs are allowed and dereferenced (`rsync -L`/`cp -L`
  semantics) to regular files/directories with a visible warning listing the
  count and sample target paths; broken links, symlink loops, and links or
  direct entries to special files (FIFOs/devices/sockets) are refused, and
  dry-run/size checks follow symlinks. Repacked debs
  additionally require control maintainer scripts/triggers/shlibs byte-identical
  to `/var/lib/dpkg/info/<pkg>.<script>` and symlink targets matching installed
  links and confined to system prefixes.
