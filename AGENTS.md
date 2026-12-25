# Agent notes — Edumintation autoinstaller

Unattended Linux Mint 22.3 (Ubiquity) USB installer: remastered ISO carrying
`preseed/`, plus an offline `MINT_DATA` payload (local APT repo + AppImages +
files) that provisions a restricted learner account.

Start here: `README.md` (Prerequisites → Install → Run → Verify; reference
sections below), `docs/SETUP.md` (full build, payload, staging, VM test),
`config/packages.list` (apt packages).

## Where things live

- `config/packages.list` — apt package names + build-host APT sources. Read
  **only** by `scripts/refresh-payload.sh` on the build host.
- `preseed/provision.sh` — runs on the target at install time; has a hardcoded
  `PKGS=(...)` array. Keep it in sync with `config/packages.list` (same names,
  same count; the comment at the top of `packages.list` states the count).
- `preseed/mint.seed`, `preseed/preinstall.sh`, `preseed/mint-driver-check.sh`,
  `preseed/provision.sh`, `preseed/success.sh` — baked into the ISO at
  `/preseed/`. Editing any of them requires rebuilding the ISO; the ISO copy is
  what boots. `preseed/success.sh` is mandatory for `scripts/build-iso.sh`.
- `payload/debs/` — local APT repo (`.deb` + `Packages.gz`), fetched by
  `scripts/refresh-payload.sh`. `payload/apps/`, `payload/files/` — AppImages
  and dropped files.
- `scripts/build-iso.sh`, `scripts/refresh-payload.sh`, `scripts/sync-to-stick.sh`,
  `scripts/write-usb.sh`, `scripts/test-vm.sh`.
- `staging/` — gitignored drop tree for `sync-to-stick.sh`; absent on a fresh
  clone (it may be a symlink to another tree). Owner build machine: it is a
  symlink into the NAS (`/home/tb-desktop/mnt/qnap-public/mint-autoinstall`)
  and is absent until that mount exists. `payload/` is local, not `staging/`.
- Stock ISO: not in the repository; place `linuxmint-22.3-cinnamon-64bit.iso`
  in the repo root or set `STOCK_ISO`. Owner build machine:
  `/home/tb-desktop/mnt/qnap-public/ISO/linuxmint-22.3-cinnamon-64bit.iso`.
  Built ISO: `out/linuxmint-22.3-autoinstall.iso`.

## Adding an apt package

1. Add it to `config/packages.list` (update the entry count in the header
   comment) and to `PKGS=(...)` in `preseed/provision.sh`.
2. Fetch it: `scripts/refresh-payload.sh --skip-apps --skip-files` (needs
   internet; rebuilds `payload/debs/Packages.gz`; updates other debs to
   current noble versions too). Omit the flags for a full payload refresh.
3. Rebuild the ISO (required because `provision.sh` lives in it):
   `scripts/build-iso.sh` (owner build machine:
   `STOCK_ISO=/home/tb-desktop/mnt/qnap-public/ISO/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh`).
4. Verify: `bash -n preseed/provision.sh`; `zcat payload/debs/Packages.gz | grep -A1 '^Package: <name>'`;
   extract `/preseed/provision.sh` from the new ISO with `xorriso -osirrox on`
   and `cmp` it against the working copy.
5. Existing sticks: `scripts/sync-to-stick.sh` covers payload changes; a
   preseed change also needs the new ISO written (`scripts/write-usb.sh`) or
   the stick must otherwise receive the updated `/preseed`.

## Command-line / binary programs (non-apt)

A new `staging/apps/<name>/` or `payload/apps/<name>/` directory is **not**
auto-installed: provisioning only installs apps that have an explicit
`install_*()` function (`verdad`, `freecad`, `prusaslicer`, `calibre`,
`openrocket`; `comaps` has its own path). Add a function and wire it into the
install flow and the required-app checks in `write-usb.sh`/`preinstall.sh`/
`edumintation.sh` (OpenRocket is required; CoMaps optional).

## Gotchas

- Offline only at install time — everything the target needs must be in
  `payload/`; no PPAs at install. Local repo is `[trusted=yes]`.
- SWORD modules are shared: `.sword` from `files/`/`shared/` ends up at
  `/srv/shared/.sword`, symlinked from both users' `~/.sword`; both
  `copy_user_files()` and `setup_shared_dir()` must keep working without root
  existence assumptions (provision handles absent `.sword`).
- CoMaps maps must preserve version directories (`261213/*.mwm`) plus
  `countries.txt`, stored once under `/srv/shared/.comaps`. Each account gets a
  real writable `~/.local/share/CoMaps` with a writable per-user
  `countries.txt` copy and real version subdirectories whose map files are
  symlinked individually into `/srv/shared/.comaps` (never symlink the version
  directory or `countries.txt`; CoMaps rewrites them). Maps are never copied
  per-user. The app payload (`apps/comaps/CoMaps`) is optional when a `comaps`
  .deb supplies `/usr/bin/CoMaps`. Verdad's study pads/tags/plans/index stay
  per-user in `~/.config/verdad`; only `~/.sword` modules are shared read-only.
- `refresh-payload.sh --payload DIR` only trusts dedicated directories: `/`, `$HOME`, repo-containing dirs and non-empty dirs without `.edumintation-payload` are refused (the checkout's `payload/` is whitelisted; new/empty dirs get the marker).
- TUI interactive Clone runs `run_tty` (direct terminal), not `run_logged`, so `replicate-usb.sh` sees a TTY for its chooser; its log holds only command/exit.
- `test-vm.sh` refuses start/--fresh if `df` on the work-dir parent lacks data image + `TARGET_RESERVE_GIB` (default 20) GiB per new target + 128 MiB; pid checks require qemu comm/exe and work path; dead `mint-vm-current` marker selects its work dir and `clean` clears it.
- `write-usb.sh` and `replicate-usb.sh` refuse layered block devices/holders (LVM/dm-crypt/MD RAID/multipath), even unmounted; repacked debs are validated against file list, md5sums and conffile hashes.
- Do not purge/skip payload downloads unless told; `payload/` is ~2.5 GiB
  (apparent) and the ISO ~3.1 GB.
- Check the package closure: a PPA package can pull upgrades/removals — run
  refresh and inspect the log for removals before trusting the list.
- `bash -n` every changed script; heredoc-generated scripts in `provision.sh`
  need their own `bash -n` after extraction.
- Also `bash -n` changed scripts and keep README (Prerequisites/Install/Run/
  Verify), `docs/SETUP.md`, and the matching `man/` page in sync when behavior
  or defaults change.
- Never start the test VM or write a USB stick without Thomas's go-ahead.
- Don't commit changes unless asked.
