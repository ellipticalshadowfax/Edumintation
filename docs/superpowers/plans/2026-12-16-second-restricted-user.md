# Second Restricted User + Learning Distro Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Extend the Mint autoinstaller to provision two GUI accounts (admin at uid 1000 and a no-sudo restricted user), hide the admin home, serve a read-only shared folder, enforce a configurable ext4 quota via a GUI tool, install Timekpr-nExT, hide risky launchers for the restricted user, and install the approved educational packages plus an optional prebuilt CoMaps payload.

**Architecture:** All work stays inside the existing offline-installer pipeline: `preinstall.sh` collects the second account and writes `/run/mint-autoinstall/second-user`; `provision.sh` (running in the live environment against `/target`) creates the account, applies permissions/quota/launchers/Timekpr/CoMaps, and verifies them; `config/packages.list` + `refresh-payload.sh` stage packages; `sync-to-stick.sh` syncs `staging/shared/` and `staging/apps/comaps/` onto MINT_DATA.

**Tech Stack:** Bash, zenity, debconf, apt, chroot, ext4 user quota (`quota`/`setquota`/`quotacheck`/`repquota`), policykit (`pkexec`), Timekpr-nExT, CoMaps (prebuilt payload), QEMU VM test harness (`scripts/test-vm.sh`).

**Spec:** `docs/superpowers/specs/2026-12-16-second-restricted-user-design.md`

## Global Constraints

- Offline install: all packages come from `MINT_DATA/debs` local repo (`[trusted=yes]`), no network on target during install.
- Do not commit or push to git unless asked.
- Keep the restricted user out of `sudo`, `adm`, `lpadmin`, `sambashare`, `dialout`, `cdrom`; groups allowed: `users`, `shared`, `audio`, `video`, `plugdev`.
- Admin account = existing uid 1000 from Ubiquity; auto-login stays off; no root password, no root GUI login.
- Second username/password are prompted in `preinstall.sh` (username validated with the existing `valid_username`, must differ from admin) and passed via `/run/mint-autoinstall/second-user` (mode 0600).
- Shared dir: `MINT_DATA/shared/` -> `/srv/shared`, owner `admin:shared`, dirs 0750, files 0640 (0640 for copies; preserve exec bit as 0750). Symlinks `Shared -> /srv/shared` in both homes.
- Quota: default hard limit = free space at provisioning minus `RESERVED_FOR_ADMIN_KB=1048576` (1 GiB), inode hard limit = block_limit_kb/4; soft=hard; only restricted uid quota'd; config stored in `/etc/mint-user-limit.conf` as GB; adjustment tool `/usr/local/bin/mint-user-limit` (zenity GUI + `--set N` CLI), pkexec-launched, polkit rule restricted to `sudo` group.
- `timekpr-next` from `ppa:mjasnik/ppa` added as `[trusted=yes]` deb line in `config/packages.list` (build-time only; no target PPA source needed).
- Educational packages added to both `config/packages.list` and `PKGS[]` in `provision.sh`: `gcompris-qt tuxmath qalculate-gtk gnuplot stellarium krita kalzium step solfege`.
- CoMaps: provision expects prebuilt `MINT_DATA/apps/comaps/` containing executable `CoMaps`, `share/` data and `.mwm` world maps; if absent, log a warning and skip (do not fail provisioning) so the separate CoMaps build can land later.
- All existing provisioning behavior (idempotent retry, logging via `log()`, failure via `fail()`, `run_cmd`, chroot operations) must be preserved; new functions must be idempotent on retry.

## Review Focus

- Second-user credentials file missing/corrupt: provisioning must fail with a clear message rather than silently creating no restricted account (restricted account is mandatory).
- Restricted username equal to admin or colliding with an existing uid: validation in preinstall rejects equality; provision reuses an existing account on retry (idempotent) rather than failing on `useradd` EEXIST.
- Quota on a filesystem where `usrquota` cannot be enabled/quotacheck fails: provisioning must fail (visible zenity retry) instead of claiming success with an unenforced limit.
- Restricted user tries to write to `/srv/shared` or read `/home/<admin>`: both must fail after provisioning.
- Lowering the limit in `mint-user-limit` below current usage: tool warns/confirms and applies (existing files remain); it must not corrupt the config or pass negative/zero values to `setquota`.

---

### Task 1: Preinstall collects the restricted account

**Files:**
- Modify: `preseed/preinstall.sh` (identity form + new helper + `main()`)

**Interfaces:**
- Produces: `/run/mint-autoinstall/second-user` (dir 0700, file 0600) with two lines: username, password. Existing `/tmp/preinstall.log` logging preserved.
- `collect_identity()` sets `TARGET_SECOND_USERNAME`, `TARGET_SECOND_SECRET1`, `TARGET_SECOND_SECRET2` alongside existing vars.

- [ ] **Step 1: Add form fields and validation**

In `collect_identity()`, add two `--add-entry`/`--add-password` pairs? Required fields: "Restricted username", "Restricted secret", "Confirm restricted secret". Read them into `second_username`, `second_pw1`, `second_pw2`. Validate:
  - `valid_username "$second_username"`
  - `[ "$second_username" != "$username" ]`
  - `[ -n "$second_pw1" ]`, no CR/LF, equals `second_pw2`.
  Add errors to the existing `errors=()` array with messages matching the style of the current validation messages. Append guidance text to the form `--text`: restricted account has no admin rights, read-only shared folder.

- [ ] **Step 2: Write credentials file**

Add function `write_second_user_file()`:
```bash
write_second_user_file() {
    local dir=/run/mint-autoinstall
    mkdir -p "$dir" && chmod 0700 "$dir" || return 1
    umask 077
    printf '%s\n%s\n' "$TARGET_SECOND_USERNAME" "$TARGET_SECRET2" > "$dir/second-user" || return 1
    chmod 0600 "$dir/second-user"
}
```
Note: use `TARGET_SECOND_SECRET1`/the collected password variable consistently; call it from `main()` after `collect_identity` validation and BEFORE `write_debconf_values` verification (or right after successful `write_debconf_values`); if it fails, `abort_install "Failed to write second user credentials"`. Also remove/clear stale file at start of `main()` (`rm -f /run/mint-autoinstall/second-user`)? Only if preinstall runs; safe to clear before prompting? Keep: remove stale file at start so a failed re-run can't leave old creds.

- [ ] **Step 3: Syntax/behavior check**

Run: `bash -n preseed/preinstall.sh` — expect exit 0. Also grep for new vars. In QEMU (`scripts/test-vm.sh start ...`), drive the form and confirm `/run/mint-autoinstall/second-user` exists with mode 600 (inspect via live session or provision log later).

### Task 2: Packages + Timekpr + CoMaps install

**Files:**
- Modify: `config/packages.list`
- Modify: `preseed/provision.sh` (`PKGS[]`, new `enable_timekpr_service()`, new `install_comaps()`)

**Interfaces:**
- Produces: `enable_timekpr_service()` analogous to `enable_dictd_service()` (enable `timekprd`, fail with message if unit not found).
- Produces: `install_comaps()` reading `$DATA_MNT/apps/comaps/CoMaps`; installs `/opt/comaps/`, wrapper `/usr/local/bin/comaps`, desktop entry, world/regional maps, and copies maps into `$TARGET/home/$TARGET_USER/.local/share/CoMaps/` and into restricted home (if restricted user exists at call time — call order: after `create_restricted_user`).

- [ ] **Step 1: Update config/packages.list**

Add package lines: `quota`, `timekpr-next`, `gcompris-qt`, `tuxmath`, `qalculate-gtk`, `gnuplot`, `stellarium`, `krita`, `kalzium`, `step`, `solfege`. Add source line:
`deb [trusted=yes arch=amd64] https://ppa.launchpadcontent.net/mjasnik/ppa/ubuntu noble main`
Also add Qt6 runtime deps for CoMaps: `libqt6core6t64`, `libqt6gui6t64`, `libqt6widgets6t64`, `libqt6network6t64`, `libqt6dbus6t64`, `libqt6xml6t64`, `libqt6printsupport6t64`, `libqt6opengl6t64`, `libqt6openglwidgets6t64`, `libqt6svg6`, `libqt6positioning6`, `libqt6positioning6-plugins`, `qt6-qpa-plugins`, `qt6-image-formats-plugins`, `geoclue-2.0`.

- [ ] **Step 2: Update PKGS array in provision.sh**

Mirror the same package names (without the deb line) in `PKGS=(...)` at `preseed/provision.sh:31`.

- [ ] **Step 3: Add enable_timekpr_service()**

Copy the structure of `enable_dictd_service()` for unit `timekprd.service` / `timekprd` (check `systemctl enable timekprd`, fallback symlink in `/etc/systemd/system/multi-user.target.wants/`). Fail if unit not present in target.

- [ ] **Step 4: Add install_comaps()**

Behavior:
- If `$DATA_MNT/apps/comaps/CoMaps` is not an executable file: `log "WARNING: CoMaps payload not present; skipping CoMaps install"` and `return 0`.
- Copy the comaps payload tree to `$TARGET/opt/comaps/` via `cp -a`.
- Write wrapper `/usr/local/bin/comaps` (mode 0755) execing `/opt/comaps/CoMaps` with args; pass `-data_path`? Per AUR note, default user data path works; world maps installed in `/opt/comaps/share/comaps/data` and also copied to user data dirs listed below. Wrapper:
```sh
#!/bin/sh
exec /opt/comaps/CoMaps "$@"
```
- Desktop file `/usr/share/applications/comaps.desktop`: Name=CoMaps, Exec=/usr/local/bin/comaps %U, Icon=comaps, Categories=Education;Science;Geology;Geography;, Terminal=false.
- Map preload: for each user dir (`$TARGET/home/$TARGET_USER/.local/share/CoMaps` and restricted user's dir if defined), copy `*.mwm` files from `$DATA_MNT/apps/comaps/maps/` (if that dir exists) or from payload data dir; chown admin maps to 1000:1000, restricted maps to the restricted uid:gid.
- Verify `/usr/local/bin/comaps` executable and `/opt/comaps/CoMaps` exists; fail otherwise.

- [ ] **Step 5: Syntax check**

Run: `bash -n preseed/provision.sh` — expect exit 0. After payload refresh, verify `timekpr-next` and all new packages resolve in `payload/debs` (`grep -c '^Package: timekpr-next$' payload/debs/Packages` etc.) when network available.

### Task 3: Restricted account, admin home perms, shared dir

**Files:**
- Modify: `preseed/provision.sh` (new globals `RESTRICTED_USER=""`, `RESTRICTED_UID=""`, new functions `read_second_user()`, `create_restricted_user()`, `setup_shared_dir()`)

**Interfaces:**
- Consumes: `/run/mint-autoinstall/second-user` from Task 1.
- Produces: globals `RESTRICTED_USER`, `RESTRICTED_UID`; `/home/$TARGET_USER` mode 0700; `/srv/shared` owner `1000:shared` mode 0750; symlinks in both homes.

- [ ] **Step 1: Add read_second_user()**

Reads first two lines from `/run/mint-autoinstall/second-user` into `RESTRICTED_USER`/`_SECRET`. Fail with clear message if file missing/unreadable/empty/invalid username (`^[a-z][-a-z0-9_]*$`, length ≤32) or equal to `$TARGET_USER`. Also reject names listed in preinstall's reserved blocklist (`root`, `daemon`, etc. — mirror that list).

- [ ] **Step 2: Add create_restricted_user()**

Inside target chroot:
- `groupadd -f shared`
- If `chroot "$TARGET" id -u "$RESTRICTED_USER"` fails: `useradd -m -s /bin/bash -g users -G shared,audio,video,plugdev "$RESTRICTED_USER"`; else reuse existing account (idempotent) with `usermod -g users -a -G shared,audio,video,plugdev`.
- Set password: `printf '%s:%s\n' "$RESTRICTED_USER" "$RESTRICTED_SECRET" | chroot "$TARGET" chpasswd`.
- Set home mode: `chmod 0700 "$TARGET/home/$RESTRICTED_USER"`; chown to uid:gid from target passwd.
- Explicit guard verification: if `chroot "$TARGET" id -nG "$RESTRICTED_USER"` contains `sudo|adm|lpadmin|sambashare|dialout|cdrom`, remove via `gpasswd -d` and re-verify; fail if still present.
- Verify uid != 1000 and not `root`.
- Set `RESTRICTED_UID` from `chroot "$TARGET" id -u "$RESTRICTED_USER"`.
- Delete `/run/mint-autoinstall/second-user` after successful creation? Keep for retry idempotency (password re-applied on retry); clean up on overall success in `cleanup_env()` only when provisioning succeeded? Simpler: leave in `/run` (tmpfs, gone at reboot); do not delete.

- [ ] **Step 3: Admin home hardening**

After `copy_user_files()`: `chmod 0700 "$TARGET/home/$TARGET_USER"` and `chown 1000:1000`. Add in `attempt()` before/with restricted user creation; verify mode `stat -c %a` == 700.

- [ ] **Step 4: Add setup_shared_dir()**

- `mkdir -p "$TARGET/srv/shared"` and remove symlink if exists at `$TARGET/srv/shared` (ensure real dir).
- If `$DATA_MNT/shared` exists: `cp -a "$DATA_MNT/shared/." "$TARGET/srv/shared/"`.
- Permissions: `chown -R 1000:shared "$TARGET/srv/shared"`; `find "$TARGET/srv/shared" -type d -exec chmod 0750 {} +`; `find "$TARGET/srv/shared" -type f -exec chmod 0640 {} +`; then re-apply +x on files that had exec bit? FAT32 loses modes; rule: files ending `.sh` or any with exec? Keep simple per spec: files 0640, then `find ... -type f -perm /111` meaningless after cp (FAT32 shows 755 from mount? mounted `fmask` default 000 → all 755? Actually vfat mounted with uid=0,gid=0,umask default 022 → files 755, dirs 755). After chmod, explicitly `chmod 0750` on files with `.sh` suffix? Spec says "files 0640 (executables 0750)". Implement: `find ... -type f \( -name '*.sh' -o -name '*.py' -o -name '*.desktop' \) -exec chmod 0750 {} +` then others 0640? Order: first all files 0640, then exec candidates 0750. This is a decision; keep documented in code comment.
- Symlinks: `ln -sfn /srv/shared "$TARGET/home/$TARGET_USER/Shared"` (owned 1000:1000) and same in restricted home (owned restricted uid:gid).
- Nemo bookmark for restricted user: create `$TARGET/home/$RESTRICTED_USER/.config/gtk-3.0/bookmarks` line `file:///srv/shared Shared` (append if missing, chown restricted).
- Verify: `stat -c '%U %G %a' "$TARGET/srv/shared"` = `1000 shared 750`; test file write denial done in Task 5 verification via `runuser`.

### Task 4: ext4 quota + mint-user-limit GUI tool

**Files:**
- Modify: `preseed/provision.sh` (new `setup_user_quota()`, `install_user_limit_tool()`)

**Interfaces:**
- Consumes: `RESTRICTED_USER`, `RESTRICTED_UID` from Task 3.
- Produces: `/etc/mint-user-limit.conf` (`USER=<name>\nLIMIT_GB=<N>`), active quota for restricted uid, `/usr/local/bin/mint-user-limit`, `/usr/local/bin/mint-user-limit-apply` (root helper), desktop entry `/usr/share/applications/mint-user-limit.desktop`, polkit rule `/etc/polkit-1/rules.d/60-mint-user-limit.rules`.

- [ ] **Step 1: setup_user_quota() — enable accounting and set limit**

Sequence (validated in VM):
1. Add `usrquota` to `/` line in `$TARGET/etc/fstab` if not present (parse with awk, preserve other options; skip if already there; fail if no `/` line found).
2. Rebind/rescan: run `chroot "$TARGET" quotaon -u` after ensuring quota files exist. Practical implementation: from live env, `mount -o remount,usrquota /target` (or in chroot `chroot "$TARGET" mount -o remount,usrquota /` if mount namespace allows; prefer live remount on `$TARGET`), then `quotacheck -cum "$TARGET"` (make sure quota files are created on target fs; `-c` create, `-m` no-mount, `-u` user, `-f`? `quotacheck -cumf "$TARGET"`), then `chroot "$TARGET" quotaon -u` (or `quotaon -u "$TARGET"` from live) . Use `run_cmd` and fail with clear message on any step.
3. Compute `avail_kb`: `df -Pk "$TARGET" | awk 'NR==2 {print $4}'` (available KB for non-root; note df on /target includes reserved blocks excluded). `limit_kb = avail_kb - 1048576`; if ≤ 0 fail "not enough disk space to reserve 1 GiB". `inode_limit = limit_kb / 4`.
4. Write config file using integer GB: `limit_gb=$(( limit_kb / 1048576 ))` (floor; min 1). Store exact KB too? Config plain: `USER=<name>`, `LIMIT_GB=<n>`. Apply with `setquota -u "$RESTRICTED_USER" "$limit_kb" "$limit_kb" "$inode_limit" "$inode_limit" "$TARGET"` (setquota accepts mount point path arg; works against mounted target).
   On retry: recompute and re-apply? Spec says recompute and re-apply; BUT if admin already changed limit via tool after install? Provision only runs at install; retry mid-install before admin exists, fine. If config file already exists from prior attempt, still recompute (spec).
5. Verify with `repquota -u "$TARGET" | grep "^$RESTRICTED_USER "` or `quota -u "$RESTRICTED_USER" -f "$TARGET"` reports the limit; fail if not.

- [ ] **Step 2: mint-user-limit-apply root helper**

`/usr/local/bin/mint-user-limit-apply` (mode 0755, root-owned): reads `/etc/mint-user-limit.conf`, optional arg `--set <GB>`, validates integer 1..`avail_gb` (fail otherwise), writes config atomically (temp + mv), runs `setquota -u "$USER"` with KB=GB*1048576 and inode=KB/4 on `/`, echoes new limit. Only acts if called by root and caller in group `sudo`? Root caller check plus polkit gate on the GUI entry; helper validates target user is not in sudo group.

- [ ] **Step 3: mint-user-limit GUI**

`/usr/local/bin/mint-user-limit` (mode 0755): if arg `--set` → exec `pkexec /usr/local/bin/mint-user-limit-apply --set "$2"`? For console maybe helper direct as root. GUI path: zenity --forms/--entry showing usage from `quota -u "$USER" -w -f /` or `repquota` parsed in GB, current limit from config; accepts new max GB; validates integer ≥1; if new limit < current usage show `zenity --question` confirm; then `pkexec /usr/local/bin/mint-user-limit-apply --set "$val"`; on success zenity --info with new limit, on failure zenity --error. Keep script robust under `set -u`.

- [ ] **Step 4: Desktop entry + polkit rule**

`/usr/share/applications/mint-user-limit.desktop`: Name=Set User Storage Limit, Exec=/usr/local/bin/mint-user-limit, Icon=drive-harddisk, Terminal=false, Categories=System;Settings; — ensure only admin can apply via pkexec (restricted user will fail auth). Polkit rule `/etc/polkit-1/rules.d/60-mint-user-limit.rules`: for action `org.freedesktop.policykit.exec` (pkexec uses it), allow only users in group `sudo` when program path is `/usr/local/bin/mint-user-limit-apply`? pkexec authorization: custom rule matching `action.id == "org.freedesktop.policykit.exec"` and `subject.isInGroup("sudo")` and `action.lookup("program") == "/usr/local/bin/mint-user-limit-apply"` → `polkit.Result.AUTH_ADMIN_KEEP` else `polkit.Result.NOT_AUTHORIZED`. Verify polkit rule syntax with `polkit-pkla-compat`? Just syntax check in VM.

- [ ] **Step 5: Syntax check**

`bash -n` on provision.sh, and extract scripts via `sh -n`/`bash -n` after writing to temp in test (scripts generated as heredocs inside provision still need quoting care with `'EOF'`). Validate no unexpanded variables in heredocs.

### Task 5: Hidden launchers + wiring + verification in attempt()

**Files:**
- Modify: `preseed/provision.sh` (`hide_launchers()`, verification function `verify_restricted_setup()`, `attempt()` wiring)

**Interfaces:**
- Consumes: all functions from Tasks 1–4.
- Produces: ordered `attempt()` call sequence and failure behavior via `fail`.

- [ ] **Step 1: hide_launchers()**

In `$TARGET/home/$RESTRICTED_USER/.local/share/applications/`, create `Hidden=true` overrides (copy original desktop file if exists in target, set `Hidden=true`, else write minimal `[Desktop Entry]\nType=Application\nName=...\nHidden=true\nExec=false`) for desktop-file basenames: `mintinstall.desktop` (Software Manager), `mintupdate.desktop` (Update Manager), `gnome-disks.desktop` (Disks), `gparted.desktop` (GParted), `users-admin.desktop` (Users and Groups), `timekpr-next-superuser.desktop` or whichever SU admin desktop file name timekpr installs (discover under `$TARGET/usr/share/applications/*timekpr*`, skip the normal client indicator entry). Log which ones were created. Chown dir/files to restricted uid:gid.

- [ ] **Step 2: verify_restricted_setup()**

Assertions (fail with specific message on first violation):
- `chroot "$TARGET" id -u "$RESTRICTED_USER"` succeeds, != 1000.
- `chroot "$TARGET" id -nG "$RESTRICTED_USER"` does not match `(^| )(sudo|adm|lpadmin|sambashare|dialout|cdrom)( |$)`.
- `stat -c %a "$TARGET/home/$TARGET_USER"` == `700`; same for restricted home.
- `runuser -u "$RESTRICTED_USER" -- touch "$TARGET/srv/shared/.ro-test"` must fail (non-zero) and file must not exist; remove if somehow created then fail.
- A sample file: find first regular file in `$TARGET/srv/shared` (if any); `runuser -u "$RESTRICTED_USER" -- test -r <file>` must succeed.
- Admin writable: `runuser -u "$TARGET_USER" -- sh -c "touch '$TARGET/srv/shared/.admin-test' && rm -f '$TARGET/srv/shared/.admin-test'"` succeeds.
- Quota active: `setquota`/`repquota` shows limit > 0 for restricted; admin test file create succeeds.
- `test -x "$TARGET/usr/local/bin/mint-user-limit"`, config exists, desktop entry exists.
- `test -L "$TARGET/etc/systemd/system/multi-user.target.wants/timekprd.service"` or equivalent enabled check.
Log each PASS.

- [ ] **Step 3: Wire attempt()**

Order in `attempt()`:
1. binds, mount_mint_data, find_target_user, create admin home, `copy_user_files()`
2. `read_second_user || return 1`
3. `create_restricted_user || return 1`
4. `chmod 0700 admin home`
5. `setup_shared_dir || return 1`
6. packages: `apt_local_stage || return 1` (installs quota/timekpr/edu/Qt6 runtime)
7. `enable_dictd_service || return 1`; `enable_timekpr_service || return 1`
8. `setup_user_quota || return 1`; `install_user_limit_tool || return 1`
9. `hide_launchers || return 1`
10. existing app installers; `install_comaps || return 1`; `install_driver_check`, `install_ppa_config`
11. `verify_restricted_setup || return 1`

Note ordering rationale: restricted user must exist before quota, launcher hiding, comaps map copy, and Timekpr unit check occurs after apt; quota after apt so baseline usage is known (spec). `configure_recoll_defaults` uses `$TARGET_USER` and must run after admin home exists (keep where it is, fine).

- [ ] **Step 4: Syntax check**

`bash -n preseed/provision.sh` — exit 0.

### Task 6: Stick sync, docs

**Files:**
- Modify: `scripts/sync-to-stick.sh`
- Modify: `README.md`, `docs/SETUP.md`

- [ ] **Step 1: sync-to-stick.sh shared/ sync**

After section 1 (`files/`), add section for `staging/shared`:
- `mkdir -p "$STAGING/shared"`; if non-empty (or dry-run): log `syncing shared/ -> $MOUNT/shared/`, `rsync "${RSYNC_OPTS[@]}" --delete "$STAGING/shared/" "$MOUNT/shared/"`.
- Update header comment layout list with `staging/shared/** -> $MNT/shared/**`.
- Apps section already handles `staging/apps/comaps/**` generically.

- [ ] **Step 2: README.md + docs/SETUP.md updates**

Add concise documentation covering: two accounts (admin uid 1000, restricted no-sudo), `MINT_DATA/shared/` -> `/srv/shared` read-only for restricted user, quota + limit tool ("Set User Storage Limit" desktop/menu entry; `/usr/local/bin/mint-user-limit --set N` as root), Timekpr-nExT control panel (`(SU) Timekpr-nExT Control Panel`), hidden launchers, educational apps added to the package list, CoMaps optional payload at `MINT_DATA/apps/comaps/` (built separately; missing => skipped with warning), and the stated limits (not a security sandbox, physical access bypasses permissions, DNS content filtering out of scope). Update the applications section in README to mention the new education set and remove any contradiction.

- [ ] **Step 3: Syntax check + dry-run**

Run `bash -n scripts/sync-to-stick.sh`; run `scripts/sync-to-stick.sh --help` and a `--dry-run` against a temp MINT_DATA dir fixture in `/tmp` (create `debs/`, `files/`, `shared/` with a test file, use `--mount /tmp/mint-data-test --dry-run`; expect formatted log lines including `shared/`).

### Task 7: End-to-end verification in QEMU

**Files:** none (validation; uses `scripts/test-vm.sh`)

- [ ] **Step 1: Build/test flow on build host**

- `bash -n` all changed shell scripts (`preseed/preinstall.sh`, `preseed/provision.sh`, `scripts/sync-to-stick.sh`).
- If network available: `scripts/refresh-payload.sh --skip-apps --skip-files` (may take time; validates new packages resolve and `timekpr-next` from PPA is present in `payload/debs/Packages`).
- In QEMU per `docs/SETUP.md`: `scripts/test-vm.sh start --mode bios --fresh --data-size 3G`; complete the installer form with admin + restricted usernames; verify provisioning succeeds and log shows PASS lines for all `verify_restricted_setup` checks.

- [ ] **Step 2: Post-install checks in VM**

- Greeter lists both accounts; restricted login works; admin login works (auto-login off).
- In restricted session: `ls /home/<admin>` fails; `ls /srv/shared` works; `touch /srv/shared/x` fails; `sudo -l` fails; `id` shows no sudo/adm; `quota -u` shows limit; `Set User Storage Limit` launches and pkexec auth as admin changes limit; Timekpr control panel launches as admin; hidden launchers absent from restricted menu; educational apps launch (gcompris-qt, tuxmath, qalculate-gtk with gnuplot plotting, stellarium, krita, kalzium, step, solfege).
- Report results and remaining gaps (CoMaps pending separate build).
