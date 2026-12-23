# Evaluation: converting the autoinstaller to Linux Mint 27

**Date:** 2026-12-23
**Status:** research only — no code changed. Mint 27 is **not viable** for
this zero-touch setup yet; stay on Linux Mint 22.3 (supported until 2029)
until Mint 28, which is when upstream expects unattended install support.

## How this was measured

- Stock `linuxmint-27-cinnamon-64bit.iso` (Linux Mint 27 "Adrien", release
  amd64 20261214, 3,322,363,904 bytes) from
  <https://mirrors.seas.harvard.edu/linuxmint/stable/27/>; sha256 checked
  against the release `sha256sum.txt`
  (`ec7a7bf20016d2fcc571f3ab677a153086d190c2a956fd15d85e822f48aabbec`).
- Extracted with `xorriso` (El Torito, `.disk/info`,
  `/casper/filesystem.manifest` and `-remove`, `/isolinux/live.cfg`,
  `/boot/grub/grub.cfg`), `unmkinitramfs` on `/casper/initrd.lz`, and
  `unsquashfs` on `/casper/filesystem.squashfs` for
  `/usr/lib/live-installer`, `etc/apt`, `etc/lightdm`, `usr/bin/zenity`.
- Ubuntu `resolute` archive `main`/`universe` `Packages.gz` cross-checked
  against `config/packages.list`; PPA series and binary publication checked
  through the Launchpad API / PPA dists; solidcraft repo `Release`/index checked.
- `https://github.com/linuxmint/live-installer` cloned (master) and
  inspected; PR #180 state checked through the GitHub API.
- **Not measured:** a Mint 27 QEMU install, the payload rebuild for
  `resolute`, or runtime behavior of AppImages/CoMaps on the Mint 27 base.
- Mint 27 facts confirmed from the release announcement/notes: released
  2026-12-18, Ubuntu 26.04 LTS (`resolute`) base, kernel 7.0, LTS to 2031,
  Cinnamon 6.8, `live-installer` replaces Ubiquity.

## Blocker: Mint 27 has no unattended installer

| Finding | Evidence |
|---|---|
| Mint 27 ships **live-installer 2026.12.14.1**, not Ubiquity | `/casper/filesystem.manifest`; `live-installer` is in `filesystem.manifest-remove`; `ubiquity` is absent from the ISO; Mint 27 "What's new" says Live Installer replaces Ubiquity |
| Shipped installer has no unattended mode | Extracted `/usr/lib/live-installer/*.py` reads only `--oem-mode`, `--expert-mode`, `--oem-config`, and the `oem-mode` kernel arg. No answer-file/preseed path |
| Upstream auto-install PR #180 is unmerged and parked | `linuxmint/live-installer` PR #180 "Automated (unattended) installation from a YAML answer file": open, not merged ("parked for 28", 2026-11-11). Adds `live-installer.auto=` and a YAML answer file |
| PR #180 would need ISO changes anyway | Requires `python3-pydantic` (not on the Mint 27 ISO) and `python3-yaml`; it has no OEM parity, no interactive early disk/user chooser, hashed passwords only, and `late_commands` instead of `success_command` |
| Boot entries are `live`, `compat`, `oem` only | `/isolinux/live.cfg` and `/boot/grub/grub.cfg`; no `automatic-ubiquity` entry |
| `preseed/mint.seed` is inert on Mint 27 | Initrd still contains casper `24preseed` (loads `file=`/`preseed/file=` into live debconf and runs casper's `preseed/early_command`), but no component consumes `partman/*`, `passwd/*` or `ubiquity/*`; **`partman/early_command` never runs**, so `preseed/preinstall.sh` never executes |
| Provisioning hook is gone | No `ubiquity/success_command`; `preseed/success.sh` and the provisioning entry point need a new execution point |

This breaks the whole zero-touch path: `preseed/mint.seed` (76 lines),
`preseed/preinstall.sh` (1,406 lines: disk chooser, credential forms,
placeholder guards), `preseed/success.sh` (38 lines) and the
`automatic-ubiquity` boot entries all have no Mint 27 counterpart.

## Other changes required for Mint 27

| Area | Impact (Ubuntu 26.04 `resolute` base) |
|---|---|
| **Package names (15 dead)** | `libpoppler-cpp0t64` → `libpoppler-cpp3` (comment `libpoppler134` → `libpoppler156`); `libqt6gui6t64`, `libqt6widgets6t64`, `libqt6network6t64`, `libqt6dbus6t64`, `libqt6xml6t64`, `libqt6printsupport6t64`, `libqt6opengl6t64`, `libqt6openglwidgets6t64` drop the `t64` suffix (`libqt6core6t64` keeps it; `libqt6svg6`/`libqt6positioning6` unchanged). `solidcraft` is an external repo (still available, 0.70.0, glibc ≥ 2.35). Update both `config/packages.list` and `PKGS=(...)` in `preseed/provision.sh`, including the entry-count comment |
| **APT sources** | Mint 27 uses deb822 `etc/apt/sources.list.d/official-package-repositories.sources`: Mint `adrien` + `resolute`, `resolute-updates`, `resolute-backports`, `resolute-security`. The current list only has `noble`/`noble-updates`; security-fixed base versions (e.g. `poppler-utils 26.01.0-2ubuntu0.3`, `libreoffice-gnome/gtk3 26.2.7.3`) are newer than the plain archive, so add `resolute`, `resolute-updates` and `resolute-security` and revisit the jammy fallback pin |
| **PPAs** | All three publish for `resolute`: `inkscape.dev/stable`, `libreoffice/ppa` (26.8.3.1), `mjasnik/ppa` (`timekpr-next 0.5.11` amd64) |
| **Payload** | Current payload is noble-built (`libpython3.12`, `libicu74`, `libreoffice …~24.04.1`); Mint 27 base is Python 3.14 / ICU 78. Full `refresh-payload.sh` rebuild needed, then the offline closure and "0 to remove" simulation against the Mint 27 manifest (present: 2,032 entries, 122 removed) |
| **ISO remaster** | Layout is unchanged (BIOS+UEFI El Torito, isolinux/grub, `/casper/vmlinuz`, `/casper/initrd.lz`, `filesystem.manifest[-remove]`), so the `xorriso` flow survives. Needs version strings updated across `scripts/*.sh`, docs and `man/`; removal of the `automatic-ubiquity file=…` boot patching and the `write-usb.sh` autoinstall-entry validation; stock-entry check string; installed-filesystem baseline is 8,608,288,768 B (vs 8,354,459,648 B on 22.3); ISO is 3.32 GB |
| **Provisioning script** | 48-entry `PKGS` sync holds today; `find_target_user` reads debconf `passwd/username` (Ubiquity-only) and needs its `/etc/passwd` fallback audited; `disable_ubiquity_reboot` becomes a no-op; LightDM paths and default X11 Cinnamon session (`user-session=cinnamon`) still exist; `zenity` 4.2.1 (GTK4) still ships alongside Mint's `xenity 3.44` (dialog behavior differs); ext4 quota, dictd and timekpr-next remain available |
| **Apps** | AppImages need a Mint 27 runtime test. The CoMaps application binary is not in the current payload tree; if shipped as a Qt6-linked binary or deb it must be rebuilt/tested against Qt 6.10 on resolute |
| **Replicator** | Retained `/var/lib/edumintation` artifacts and `base-updates.tsv` are keyed to the 22.3/noble base. Replicating a 22.3 deployment onto Mint 27 would mix 22.3 debs into a 27 target; version-gate or block cross-version replication. Existing 22.3 sticks and installed machines stay on 22.3 |

## Options and recommendation

1. **Stay on Mint 22.3 until Mint 28 (recommended).** Mint 22.3 is an LTS
   supported until 2029 and the current installer stack works; upstream
   auto-install support is parked for Mint 28. Cost: none now.
2. **Mint 27 with manual/OEM install plus adapted provisioning (roughly
   2–4 days).** Install interactively with live-installer (or in OEM mode),
   run provisioning against the installed system, replace the preinstall
   dialogs and seed with the GUI wizard plus a new credential-capture path,
   refresh the package list/payload and update ISO checks. Loses zero-touch
   installation and the disk-safety chooser.
3. **Fork `live-installer` with PR #180 (roughly 1–2 weeks plus fork
   maintenance).** Rebuild the squashfs with `python3-pydantic`, replace the
   preseed/preinstall UX with generated YAML answer files (no interactive
   disk chooser, hashed passwords only, no OEM parity), and port the
   provisioning hook to `late_commands`. The PR was only tested on the Mint
   27 beta with the tree added, and the work is likely discarded when Mint
   28 merges upstream. Not recommended.

**Bottom line:** conversion is blocked on installer automation, not on
packages. Re-evaluate when `linuxmint/live-installer` PR #180 lands
(target Mint 28), or if Mint 27 hardware/kernel 7.0 support becomes
mandatory, choose option 2 and accept a manual install step.
