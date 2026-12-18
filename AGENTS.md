# Agent notes — Edumintation autoinstaller

Unattended Linux Mint 22.3 (Ubiquity) USB installer: remastered ISO carrying
`preseed/`, plus an offline `MINT_DATA` payload (local APT repo + AppImages +
files) that provisions a restricted learner account.

Start here: `README.md` (overview, quick start), `docs/SETUP.md` (full build,
payload, staging, VM test), `config/packages.list` (apt packages).

## Where things live

- `config/packages.list` — apt package names + build-host APT sources. Read
  **only** by `scripts/refresh-payload.sh` on the build host.
- `preseed/provision.sh` — runs on the target at install time; has a hardcoded
  `PKGS=(...)` array. Keep it in sync with `config/packages.list` (same names,
  same count; the comment at the top of `packages.list` states the count).
- `preseed/mint.seed`, `preseed/preinstall.sh`, `preseed/mint-driver-check.sh`,
  `preseed/provision.sh` — baked into the ISO at `/preseed/`. Editing any of
  them requires rebuilding the ISO; the ISO copy is what boots.
- `payload/debs/` — local APT repo (`.deb` + `Packages.gz`), fetched by
  `scripts/refresh-payload.sh`. `payload/apps/`, `payload/files/` — AppImages
  and dropped files.
- `scripts/build-iso.sh`, `scripts/refresh-payload.sh`, `scripts/sync-to-stick.sh`,
  `scripts/write-usb.sh`, `scripts/test-vm.sh`.
- `staging/` — gitignored drop tree for `sync-to-stick.sh`; on this box it is a
  symlink into the NAS (`/home/tb-desktop/mnt/qnap-public/mint-autoinstall`)
  and is absent until that mount exists. `payload/` is local, not `staging/`.
- Stock ISO on this box: `/home/tb-desktop/mnt/qnap-public/ISO/linuxmint-22.3-cinnamon-64bit.iso`.
  Built ISO: `out/linuxmint-22.3-autoinstall.iso`.

## Adding an apt package

1. Add it to `config/packages.list` (update the entry count in the header
   comment) and to `PKGS=(...)` in `preseed/provision.sh`.
2. Fetch it: `scripts/refresh-payload.sh --skip-apps --skip-files` (needs
   internet; rebuilds `payload/debs/Packages.gz`; updates other debs to
   current noble versions too). Omit the flags for a full payload refresh.
3. Rebuild the ISO (required because `provision.sh` lives in it):
   `STOCK_ISO=/home/tb-desktop/mnt/qnap-public/ISO/linuxmint-22.3-cinnamon-64bit.iso scripts/build-iso.sh`
4. Verify: `bash -n preseed/provision.sh`; `zcat payload/debs/Packages.gz | grep -A1 '^Package: <name>'`;
   extract `/preseed/provision.sh` from the new ISO with `xorriso -osirrox on`
   and `cmp` it against the working copy.
5. Existing sticks: `scripts/sync-to-stick.sh` covers payload changes; a
   preseed change also needs the new ISO written (`scripts/write-usb.sh`) or
   the stick must otherwise receive the updated `/preseed`.

## Command-line / binary programs (non-apt)

A new `staging/apps/<name>/` or `payload/apps/<name>/` directory is **not**
auto-installed: provisioning only installs apps that have an explicit
`install_*()` function (`verdad`, `freecad`, `prusaslicer`, `calibre`;
`comaps` has its own path). Add a function and wire it into the install flow.

## Gotchas

- Offline only at install time — everything the target needs must be in
  `payload/`; no PPAs at install. Local repo is `[trusted=yes]`.
- Do not purge/skip payload downloads unless told; `payload/` is ~1.7 GB and
  the ISO ~3.1 GB.
- Check the package closure: a PPA package can pull upgrades/removals — run
  refresh and inspect the log for removals before trusting the list.
- `bash -n` every changed script; heredoc-generated scripts in `provision.sh`
  need their own `bash -n` after extraction.
- Never start the test VM or write a USB stick without Thomas's go-ahead.
- Don't commit changes unless asked.
