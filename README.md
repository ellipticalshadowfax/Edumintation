# Linux Mint 22.3 Unattended USB Autoinstaller

Build one USB stick that boots Linux Mint 22.3 Cinnamon and installs it unattended on UEFI or BIOS machines, completely offline, with a chosen set of applications, removals, and user files already in place at first boot.

## What it does

1. Boots a remastered Linux Mint 22.3 ISO (stock squashfs, kernel and initrd untouched; only boot entries and `/preseed` are added) into Ubiquity's automatic mode.
2. Before partitioning, shows a safety dialog listing internal disks (the installer USB is excluded), marks disks that are not empty, and requires an explicit choice and erase confirmation. Cancel aborts without touching any disk.
3. Prompts for the machine's hostname, full name, username, and password (twice). No auto-login. If an Ethernet/Wi-Fi adapter has no kernel driver bound, a non-blocking warning recommends connecting a network after install.
4. Partitions the selected disk (single atomic partition) and installs Mint with debconf answers from the preseed; no further interaction.
5. Runs an offline provisioning hook that reads a second FAT32 partition (`MINT_DATA`) on the same stick: installs apps from a local APT repository, purges Thunderbird, installs AppImages and user files, leaves the Inkscape and LibreOffice PPAs configured for future online updates, and logs everything to `/var/log/mint-autoinstall.log`.
6. Rebooting gives a configured machine. No network is needed during install.

```
BIOS/UEFI boot (remastered Mint 22.3 ISO, /preseed)
        │
        ▼
  preinstall.sh  ── disk chooser + erase confirm + NIC warning + user form
        │
        ▼
  Ubiquity automatic install ──► /target
        │  ubiquity/success_command
        ▼
  provision.sh (offline from MINT_DATA)
        ├── debs/      local APT repo → packages, Thunderbird removal
        ├── apps/      Verdad, FreeCAD, PrusaSlicer, Calibre
        └── files/     mirrored into the new user's home
```

## Applications in the default configuration

Package list lives in [`config/packages.list`](config/packages.list): Inkscape (stable PPA), LibreOffice (PPA), GIMP, klavaro, mc, dict + dictd + dict-gcide, GoldenDict-ng + WordNet (GUI dictionary), NetworkManager OpenVPN plugin, and Recoll (full-text document search). App payloads fetched by `scripts/refresh-payload.sh`: FreeCAD (latest stable AppImage), PrusaSlicer 2.8.1 (official AppImage), Calibre (official offline tarball), and Verdad (AppImage from its release zip). Thunderbird is purged. Edit the list for your own setup (also update the `PKGS` array in `preseed/provision.sh`).

## Requirements

- Build host: Linux (developed on Mint 22.3 / Ubuntu 24.04 base), `bash`, `xorriso`, `python3`, `curl`, `unzip`, `dpkg-dev`/`dpkg-scanpackages`, `rsync`, `util-linux`. For VM tests: `qemu-system-x86_64`, KVM, OVMF firmware.
- Stock ISO: `linuxmint-22.3-cinnamon-64bit.iso` (Ubuntu 24.04 "noble" base, Ubiquity installer).
- USB stick: 8 GB minimum for the ISO alone; a 16 GB+ stick leaves room for `MINT_DATA`. The writer creates the data partition from the remaining space.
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
#    put files in staging/files, debs in staging/debs, apps in staging/apps/<app>/
#    mount MINT_DATA, then:
scripts/sync-to-stick.sh
```

## Other distributions

Not a drop-in for other distros yet. The automation relies on Linux Mint 22.x **Ubiquity** debconf preseeding (`partman/early_command`, `ubiquity/success_command`, `automatic-ubiquity`). Mint 23 and LMDE use `live-installer`, which has no equivalent seed support; Ubuntu 24.04+ uses Subiquity's YAML `autoinstall`; Debian uses a different preseed flow. Porting would mean new early/success hooks and boot entries for that installer — the partitioning flow and `MINT_DATA` payload layout could be reused.

## Safety and trust model

- The installer **wipes the one disk you select**; the dialog requires confirmation and never auto-picks a disk, and the live USB device is excluded from the list.
- The local APT repo is marked `[trusted=yes]` because machines have no network and no keyring exchange; packages come from the Ubuntu/Mint archives and the two PPAs at build time on your own machine. Review `config/packages.list` and `scripts/refresh-payload.sh` before building.
- The Inkscape and LibreOffice PPA keyrings/sources are installed on the target so online updates work later; the temporary local repo source is removed after provisioning and NOT left behind.
- Files in `MINT_DATA/files/` are copied into the new user's home. FAT32 cannot store permissions or symlinks; the ISO side is read-only.

## Status

Developed and smoke-tested against Linux Mint 22.3 Cinnamon (BIOS + UEFI boot, preseed dialogs, offline payload resolution). The full unattended provisioning pass inside a VM was not completed end-to-end, so **test in QEMU first** and treat the scripts as a solid starting point rather than a hardened fleet installer.

## License

MIT — see [LICENSE](LICENSE).
