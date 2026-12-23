# Language support report — Spanish (and other locales)

**Date:** 2026-12-17
**Status:** research notes only — nothing implemented. The installer language
toggle idea is tabled (see end).
**Scope:** the current Edumintation offline payload (`config/packages.list`,
45 apt packages, `payload/debs` 1008 debs, `payload/apps` AppImages/tarball)
and preseed/provisioning files.

## How this was measured

- **Deb contents:** `dpkg-deb --fsys-tarfile <deb> | tar -t` on every relevant
  deb in `payload/debs/`, grepping for `locale/es*`, gettext `.mo`, Qt `.qm`,
  and translation directories.
- **AppImages:** copied to scratch, `chmod +x`, got the squashfs offset with
  `--appimage-offset`, then `unsquashfs -o <offset> -ll` on
  FreeCAD 26.3, PrusaSlicer 2.8.1 and Verdad 0.8.0.
- **Calibre:** listed the bundled tarball and its
  `resources/localization/locales.zip`.
- **Package availability/sizes:** the throwaway APT state created by
  `scripts/refresh-payload.sh` (`~/.cache/mint-autoinstall/mint-payload-apt`,
  noble + jammy fallback, `--no-install-recommends`), comparing against the
  package set in `payload/debs/Packages.gz`.
- **Not measured:** an installed target or VM, the Mint/Cinnamon base ISO
  packages, or runtime behavior after switching the system language. Package
  content proves catalogues exist; it does not prove the session picks them up.

## Current system locale configuration

- `preseed/mint.seed` lines 11–14: `debian-installer/locale string en_US`,
  keyboard `us`. Comments say "EDIT ME for your site". No language selection
  step exists in the installer.
- `preinstall.sh` and `provision.sh` both force `LANG=C.UTF-8` only so zenity
  dialogs do not fail on non-ASCII input; this is not the installed user's
  locale.
- `provision.sh` writes no locale/keyboard/language configuration on the target.
- The payload contains **no** `language-pack-*` packages, no
  `libreoffice-l10n-es`, no `krita-l10n`, and no Spanish spell/thesaurus packs.
  Spell data present: `hunspell-en-us` only.

## Apps that already carry Spanish translations (in current payload)

| App | Files found | Locale coverage in package |
|---|---|---|
| GCompris (`gcompris-qt-data`) | `usr/share/gcompris-qt/translations/gcompris_es.qm` | 42 `.qm` files |
| TuxMath (`tuxmath-data`) | `usr/share/locale/es/LC_MESSAGES/tuxmath.mo` | 40 gettext locales |
| Qalculate! (`qalculate-gtk`) | `usr/share/locale/es/LC_MESSAGES/qalculate-gtk.mo` | 10 locales |
| Solfege (`solfege`) | `usr/share/locale/es/LC_MESSAGES/solfege.mo` | 23 locales |
| Stellarium (`stellarium-data`) | `translations/stellarium/es.qm`, `stellarium-planetary-features/es.qm`, `stellarium-remotecontrol/es.qm`, `stellarium-scripts/es.qm` (+ `es_ES.qm` in the tex/pic dirs) | 71 `.qm` files |
| Kalzium (`kalzium-data`) | `usr/share/locale/es/LC_MESSAGES/kalzium.mo` | 71 locales |
| Step (`step`) | `step.mo`, `step_example_files.mo` | 56 locales |
| KBruch (`kbruch`) | `usr/share/locale/es/LC_MESSAGES/kbruch.mo` | 69 locales |
| KGeography (`kgeography-data`) | `usr/share/locale/es/LC_MESSAGES/kgeography.mo` | 68 locales |
| Dia (`dia-common`) | `usr/share/locale/es/LC_MESSAGES/dia.mo` | 68 locales |
| GIMP (`gimp-data`) | `usr/share/locale/es/LC_MESSAGES/gimp20*.mo` | 82 locales |
| Inkscape (`inkscape`) | `inkscape.mo` + `es_MX/` directory | 88 locales |
| Klavaro (`klavaro`) | `klavaro.mo` + Spanish `es.words`, `es.paragraphs` | 37 locales |
| GoldenDict-ng (`goldendict-ng`) | `locale/es_ES.qm`, `es_AR.qm`, `es_BO.qm`, `qt_extra_es.qm` | 45 `.qm` files |
| Recoll GUI (`recollgui`) | `recoll_es.qm` | 20 `.qm` files |
| Calibre (tarball) | `locales.zip` → `es/messages.mo` (1.64 MB) | included |
| PrusaSlicer 2.8.1 (AppImage) | `resources/localization/es/PrusaSlicer.mo` (641 KB) + `.po` | 24 localization dirs |
| FreeCAD 26.3 (AppImage) | Qt6 `qt*_es.qm` (13 files incl. `qtbase_es.qm`); `locale/es/LC_MESSAGES/AppRun.mo` | Qt/launcher only — **no `es` in FreeCAD's own catalogs found** (AddonManager ships 10 `.qm`: be, cs, de, el, fr, ko, pl, ru, sv, zh-CN; no FreeCAD core `.qm` in the squashfs) |
| Verdad 0.8.0 (AppImage) | `usr/share/sword/locales.d/es.conf`, `es-utf8.conf` | SWORD module locale data (Spanish Bible module metadata), **no UI catalogs found** — UI likely English-only |

Caveat: the KDE apps' translations live inside their own `-data` packages
here (Ubuntu's `language-pack-kde-es` is only an empty meta package depending
on `language-pack-es`). `gnuplot` has only fr/ja Qt `.qm` files and no
Spanish. Package catalogues only take effect when the user's session locale is
Spanish; a catalogue present is not proof that every screen is translated.

## Apps with no Spanish / English-only by design

| Package | Finding |
|---|---|
| `wordnet`, `wordnet-base`, `goldendict-wordnet` | English lexical database; no locale files; data itself is English |
| `dict`, `dictd`, `dict-gcide` | `dict-gcide` is an English dictionary (GCIDE); no locale `.mo` files in the packages |
| `gnuplot`, `gnuplot-data`, `gnuplot-qt` | `gnuplot-data` only has `qtgnuplot_fr.qm` and `qtgnuplot_ja.qm`; no `es` |
| `mc` | no locale/`.mo` files in the deb (no translations in package) |
| Verdad (AppImage) | no `.qm`/`.mo` UI catalogs (SWORD `es` locale data is not UI) |

## Missing from the payload — what full Spanish support needs

Measured against the payload with apt simulation, `--no-install-recommends`:

| Package | Download | Installed |
|---|---|---|
| `language-pack-es` | 0.00 MiB (meta) | 0.0 MiB |
| `language-pack-es-base` | 2.87 MiB | 12.6 MiB |
| `language-pack-gnome-es` | 0.00 MiB (meta) | 0.0 MiB |
| `language-pack-gnome-es-base` | 2.22 MiB | 10.1 MiB |
| `libreoffice-l10n-es` | 0.97 MiB | 4.3 MiB |
| `libreoffice-help-common` | 4.59 MiB | 15.1 MiB |
| `libreoffice-help-es` | 2.57 MiB | 33.7 MiB |
| `krita-l10n` | 3.50 MiB | 23.4 MiB |
| `hunspell-es` | 0.45 MiB | 2.0 MiB |
| `mythes-es` | 0.58 MiB | 3.5 MiB |
| `hyphen-es` | 0.05 MiB | 0.4 MiB |
| **Total (11 debs)** | **17.80 MiB** | **105.1 MiB** |

- The apt closure also names `locales` and `libc-bin`, but those are base-ISO
  packages already installed on the target (not payload additions).
- **LibreOffice:** `libreoffice-l10n-es` is absent. `libreoffice-common` /
  `libreoffice-core` have no Spanish UI `.mo` (only ScriptForge `es.po` and
  number-format `es.sor`). UI stays English until `libreoffice-l10n-es` is added.
- **Krita:** `krita`/`krita-data` carry no `es` catalogs; `krita-l10n` is the
  separate translation package.
- **Spelling/hyphenation/thesaurus:** only `hunspell-en-us` is in the payload.
- **Desktop/base UI (Cinnamon, Nemo, Mint tools):** cannot be verified from the
  payload — their translations come from the ISO's base packages / GTK/Cinnamon
  language packs. `language-pack-gnome-es*` plus `language-pack-es*` is the
  Ubuntu mechanism, but whether the Mint base already includes Mint-specific
  translations needs a check against the ISO filesystem or an installed VM.
- Locale data: `locales` (es_ES.UTF-8) is standard on the base image; the
  installed system still has to set `LANG`/`LANGUAGE` and the user/session
  language to Spanish.

## Tabled: installer language toggle (not specified, not approved)

Idea: a language choice in the installer flow. Where it would hook in:

- `preinstall.sh` runs zenity dialogs first (disk, erase confirm, machine
  details). A radio dialog at the start could pick English / Español and write
  `/run/mint-autoinstall/language` alongside `/run/mint-autoinstall/second-user`.
- `provision.sh` runs later on the target, reads that file, and would select
  Spanish packages (`PKGS` additions), generate/select `es_ES.UTF-8`, set
  `/etc/default/locale` / user session language, and optionally keyboard layout.
- Open questions recorded: should the installer's own dialogs translate to
  Spanish as well (many zenity and failure-loop strings in `preinstall.sh` /
  `provision.sh`), should Spanish packages be installed only when chosen or
  always for later switching, and should the keyboard layout change with the
  language. No code or package list was changed for this idea.
