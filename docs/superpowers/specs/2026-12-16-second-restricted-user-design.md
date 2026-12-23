# Second restricted user account — design

Date: 2026-12-16
Status: draft, pending approval

## Intent

Each provisioned machine gets two accounts:

- **Admin** (the existing uid-1000 account created by Ubiquity, in `sudo`): full access to everything, including its own home.
- **Restricted user** (second account, uid 1001): normal desktop session, no sudo, no admin groups, cannot modify the system, cannot see the admin's home, and can read a shared data folder that is read-only for them.

"No chroot" was decided after review: a chroot is not a usable boundary for a GUI desktop (needs /proc, /dev, /tmp, X11, D-Bus and root to set up). This design is permission-based, not a sandbox.

## Decisions

1. **No root GUI login, but the admin is a normal GUI login account.** Mint's greeter blocks root and a root Cinnamon session breaks D-Bus/polkit/keyring/NetworkManager. The existing uid-1000 account is the full-privilege "admin" and logs in from the LightDM greeter like any normal desktop user (auto-login stays off). Both accounts appear in the greeter user list (parent/adult + restricted user), each gets its own Cinnamon session, and fast user switching stays enabled so the admin can log in while the restricted session is active. No passwords are shared between the two accounts.
2. **Restricted account is prompted at install** in the existing zenity identity form: second username (validated with `valid_username`, must differ from the admin username) plus password entered twice. Name it `user` or anything else; nothing is hard-coded.
3. **Credentials transport:** preinstall writes the second account's username and password to `/run/mint-autoinstall/second-user` (root-only, 0600; tmpfs, gone at reboot). provision.sh reads it from the live environment, same root filesystem as preinstall. Not stored in debconf.
4. **Account creation** (inside the target chroot, idempotent):
   - `groupadd shared` (if missing)
   - `useradd -m -s /bin/bash -g users -G shared,audio,video,plugdev <user>`; password set with `chpasswd`.
   - Explicitly NOT in `sudo`, `adm`, `lpadmin`, `sambashare`, `dialout`, `cdrom`.
   - Home `/home/<user>` mode `0700`.
5. **Admin home hidden:** `chmod 0700 /home/<admin>` after files are copied and chowned. World-readable files inside do not matter because the directory cannot be traversed.
6. **Shared read-only folder:**
   - New `MINT_DATA/shared/` directory on the stick (optional; missing = empty folder) is copied to `/srv/shared` on the target.
   - Owner `admin:shared`, dirs `2750` (setgid), files `0640` (scripts/desktop files `0750`). Admin can write as owner; restricted user is in group `shared`, so they can list/read/traverse but the directory has no group write bit and files are owned by admin — they cannot create, delete, rename or edit anything there.
   - Symlink `/home/<user>/Shared -> /srv/shared` and `/home/<admin>/Shared -> /srv/shared` (plus a Nemo bookmark for the restricted user) for discoverability.
7. **Verification inside provision.sh** (fail provisioning, show retry dialog, if any check fails):
   - restricted uid exists, is not in `sudo`/`adm`/`lpadmin`
   - admin home is `0700`, restricted home is `0700`
   - `runuser -u <user> -- touch /srv/shared/.ro-test` fails
   - file copied from `MINT_DATA/shared/` is readable by the restricted user
   - quota is active for the restricted uid (`repquota` shows the computed limit) and the admin can still write a test file
   - `timekpr.service` (or `timekprd.service`, whichever unit the package ships) enabled
8. **Idempotent retry:** if the restricted account already exists on retry, re-apply password, groups, home mode and shared-dir permissions instead of failing.
9. **Disk-fill protection: ext4 user quota on the restricted uid with an admin-configurable maximum, adjusted through a GUI tool.** A fixed maximum ("User may use up to N GB") is easier to explain and reason about than a reserve computed from free space, and is what ext4 quota natively does.
   - Default max computed at provisioning, after all payload installs: `default_limit_kb = avail_kb_at_install - RESERVED_FOR_ADMIN_KB` (1024 MiB cushion so the install itself stays sane; documented as a one-time install-time calculation, not a runtime reservation). Written to `/etc/mint-user-limit.conf` as a plain GB value.
   - Inode quota set too (e.g. `inode_limit = blocks_limit_kb / 4`), so millions of empty files cannot exhaust inodes.
   - `quota` package installed offline (added to `config/packages.list`; payload refreshed so `quota` and its deps are in the local APT repo). `usrquota` added to `/` mount options in `/etc/fstab`; quota accounting initialized (`quotacheck`) and enabled on `/target` during provisioning (sequence validated in the QEMU test).
   - Enforcement via `setquota -u <user> <soft_kb> <hard_kb> <isoft> <ihard>` (soft = hard, no grace window; only uid `<user>` is quota'd, admin and other uids unaffected).
   - **Adjustment tool: `/usr/local/bin/mint-user-limit`** — a small zenity GUI (plus `--set N` for console) that shows the restricted user's current usage and limit in GB, accepts a new max in GB, validates it (not below current usage without confirmation, not beyond free space), rewrites `/etc/mint-user-limit.conf` and applies `setquota` immediately. Launched from a desktop/menu entry as `pkexec /usr/local/bin/mint-user-limit`; a polkit rule restricts changing the limit to members of the `sudo` group, so the restricted user cannot touch it. Default `pkexec` asks for the admin password — no terminal needed.
   - Idempotent on retry: limit recomputed and re-applied.
   - Caveat documented: quota covers the root ext4 filesystem only; later root-owned system growth can consume free space regardless of the user's limit; tmpfs/RAM not covered.
10. **Parental controls GUI: Timekpr-nExT** (Linux Mint Cinnamon compatible; admin app + tray indicator + root daemon):
   - `timekpr-next` from `ppa:mjasnik/ppa` (noble build, 0.5.11); PPA added as a `[trusted=yes]` deb line in `config/packages.list` and fetched into the offline repo by `refresh-payload.sh` like the Inkscape/LibreOffice PPAs.
   - Enabled in the target (`systemctl enable timekpr.service`, or `timekprd.service` if that is the unit shipped, same pattern as dictd; prefers `timekpr.service`). No limits are seeded — the admin configures daily windows/allowances and PlayTime limits for the restricted account from the "(SU) Timekpr-nExT Control Panel" GUI. The restricted user cannot change them (daemon runs as root; admin app needs auth).
   - PlayTime covers time-boxing specific apps (browser, games); it kills the process when the quota is spent. It is a time/quota tool, not a content filter or hard allowlist.
11. **Terminal stays available, unsandboxed.** The restricted user gets the ordinary terminal as their own unprivileged shell (system-modifying commands still fail, admin home still unreadable). No bubblewrap wrapper around the terminal.
12. **Launchers hidden for the restricted user (cosmetic; no sudo anyway):** per-user `Hidden=true` overrides in `~/.local/share/applications/` for Software Manager, Update Manager, Disks, GParted (if present), Users and Groups, and all timekpr admin launchers (`timekpr-admin*.desktop`, including both `timekpr-admin.desktop` and `timekpr-admin-su.desktop` when present). Terminal, browsers, and educational/office apps stay visible. `mc` stays. Flatpak is not added to the packages list; no Flathub remote is configured, so user-scope flatpak installs are not available.
13. **Educational software (noble repos, offline payload):** add `gcompris-qt`, `tuxmath`, `qalculate-gtk`, `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, `kbruch`, `dia` to `config/packages.list` (their -data packages and library deps resolve automatically in the local APT repo). Approx payload cost: gcompris ~49 MB, tuxmath ~13 MB, qalculate-gtk ~4 MB, gnuplot ~1–2 MB, krita ~91 MB, stellarium ~303 MB, kalzium ~44 MB, step ~17 MB, solfege ~28 MB, kbruch ~11 MB, dia ~7 MB (KDE apps share libraries, so incremental cost is lower than the sum). TuxMath's bundled lessons ("Math Command Training Academy", 50+ progressive lessons) are the built-in lesson curriculum; GCompris is activity/tutorial-based, not a lesson sequence. Not included: `wxmaxima`, `kalgebra`, `kig`, `speedcrunch`, `tuxpaint`, `tuxtype`, `kturtle`, `kgeography`, `thonny`, `parley`, `kwordquiz`, `musescore3`, `lmms`, `colobot`, `cantor`, `rocs`, `yorick`, `melting`, and the stale repo `anki`/`geogebra` packages. Marble is not used.
14. **CoMaps (offline maps and navigation) — built from source, not from the repos or Flatpak:** CoMaps (current community fork of Organic Maps) is the chosen map app: offline vector maps, search, pins/bookmarks, GPX/KML import/export, car/bike/walk routing and voice guidance. A separate build compiles a pinned CoMaps release on Mint 22.3/noble (`qt6-base-dev`, `qt6-svg-dev`, `qt6-positioning-dev`, `libicu-dev`, `libfreetype-dev`, `libharfbuzz-dev`, X11 devs, `cmake`, `ninja-build`, `optipng`, `jq`, `python3-venv`; Qt 6.4.2 meets the ≥6.4.0 requirement) and its result is placed manually under `staging/apps/comaps/` (or `MINT_DATA/apps/comaps/`/`payload/apps/comaps/`) with `World.mwm`/`WorldCoasts.mwm` pinned to the app's data date and any preloaded regional `.mwm` maps; `refresh-payload.sh` does not build or fetch CoMaps; there is no dedicated CoMaps build helper in this repository. `provision.sh` installs the executable payload to `/opt/comaps` with a `/usr/local/bin/comaps` wrapper, `.desktop` entry and required Qt6 runtime/geoclue packages (a locally built `comaps` `.deb` in `staging/debs/` can supply `/usr/bin/CoMaps` instead). Maps from `apps/comaps/maps/` preserve version subdirectories (for example `261213/*.mwm`) and `countries.txt`, are stored once at `/srv/shared/.comaps/`; each account gets a real writable `~/.local/share/CoMaps/` with its own `countries.txt` copy and real version directories containing per-file symlinks to those shared `.mwm` maps (CoMaps keeps bookmarks, tracks and map updates in that writable directory, so the version directory and `countries.txt` are not symlinks). This is driven by manual staging/payload sync, not the installer.

## Touched files

- `preseed/preinstall.sh` — second username + password fields, validation, write `/run/mint-autoinstall/second-user`.
- `preseed/provision.sh` — `create_restricted_user`, `setup_shared_dir`, `setup_user_quota`, `hide_launchers`, `setup_timekpr`, verification, wiring in `attempt()`.
- `config/packages.list` — add `quota`, `timekpr-next`, `gcompris-qt`, `tuxmath`, `qalculate-gtk`, `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`, and the `ppa:mjasnik/ppa` deb line.
- `scripts/refresh-payload.sh` — no structural change needed beyond the package list + `ppa:mjasnik/ppa` source; re-run to pull `quota`, `timekpr-next`, and the new educational packages with their deps into the offline repo.
- New files installed by provision.sh (heredocs or files under `preseed/`): `/usr/local/bin/mint-user-limit`, desktop entries, polkit rule, `/etc/mint-user-limit.conf` default, per-user `Hidden=true` overrides.
- `scripts/sync-to-stick.sh` — sync `staging/shared/` -> `$MNT/shared/` (optional).
- `README.md`, `docs/SETUP.md` — document the two accounts, `MINT_DATA/shared/`, the storage-limit tool, Timekpr-nExT, the educational packages, and the limits.

## Non-goals / limits (documented)

- Not a security sandbox: the restricted user can still run installed apps, read world-readable files, use the network, and mount USB storage via udisks. No AppArmor, bubblewrap, kiosk lockdown, or chroot.
- Browser content filtering (web restrictions) is not covered by any desktop tool here — that belongs at DNS/router level.
- No root password is set and no root GUI login is enabled; admin privileges come from `sudo` on the admin account.
- Both accounts are ordinary greeter logins; nothing in the greeter is hidden from the restricted user other than the admin's password.
- No forced password change on first login.
- Quota covers only the root ext4 filesystem and uid `<user>`; a tmpfs `/tmp` or `/dev/shm` still lets them consume RAM (no per-user slice memory limit in this change). Printer/admin setup and Samba shares are out of scope.
