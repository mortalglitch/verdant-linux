# Verdant Linux

![Verdant Linux](logo/verdant_1.png)

A custom [bootc](https://containers.github.io/bootc/) image: immutable
**Fedora Silverblue 45** rebased into the **Umbriel** Wayland compositor with
the **Noctalia** shell, greetd + noctalia-greeter replacing GDM, and a fully
pinned desktop stack. Ships as two variants: standard (`:45`) and NVIDIA open
driver (`:45-nvidia`).

## What's inside

**Pinned desktop stack (the Terra layer)** — `umbriel-nightly`,
`noctalia-nightly`, `noctalia-greeter`, `ghostty`, `luciole-nightly` (file
manager), and `greetd` are installed from a vendored, sha256-verified RPM set
(see [Pinned dependencies](#pinned-dependencies)). The live Terra repo is
disabled inside the image, so the desktop layer is exactly what `pins.toml`
says it is — builds are reproducible and rollbacks are a revert of the pin
commit.

**Preinstalled:**

- Neovim + LazyVim (plugins pre-synced at build time, versions locked by
  `lazy-lock.json`, Noctalia-matched colorscheme)
- Zen browser (Flatpak) as the default browser — the Firefox RPM is removed
- Flatpak + Flathub with Bazaar (app store), DistroShelf, Flatseal, Warehouse,
  Gearlever, and Loupe
- Homebrew, baked in via the Bluefin pattern (first-boot setup + automatic
  update/upgrade timers)
- Tailscale (official stable repo, daemon enabled at boot)
- input-remapper (per-device keyboard/mouse remapping, enabled at boot)
- Screenshots: LumineCapture (`Super+Print`), `ocr-region` OCR-to-clipboard
  (`Mod+Ctrl+Print`), plus grim/slurp/tesseract/wl-clipboard
- btop, fastfetch, gedit, just, git-lfs with system-wide filters (so you can
  clone and build this repo out of the box), and Distrobox (from the base)

**Slimmed down:** GNOME Shell, the GNOME session, gdm, GNOME Software, and
Firefox are all removed — the image is shell + compositor + session only.

## Config management

Verdant ships a managed config tree at `/usr/share/verdant/configs/` (version
bumped per change set):

- **Umbriel** config lives system-wide in `/etc/xdg/umbriel/` and updates
  automatically with `bootc upgrade`. Run `just customize-umbriel` for an
  editable per-user copy that shadows it.
- **Noctalia** settings, the Verdant palette, and the keymap plugin are
  delivered to new users from the skel; existing users get them via
  `just upgrade-configs`.
- Per-user recipes (`just` in your home): `check-configs` (are updates
  available?), `upgrade-configs` (3-way merges — your local changes survive),
  `restore-umbriel` / `restore-noctalia` / `restore-config` (back up broken
  files, then restore pristine copies), `starship` and `brew` (on-demand
  installs).
- `ujust check-anticheat` verifies Easy Anti-Cheat Linux v2 requirements
  (Fortnite and other EAC v2 games) and can apply/revert the needed kernel
  arguments.

Security defaults: firewalld's default zone is a custom `verdant` zone
(public-style, SSH removed); `openssh-server` is installed but disabled —
enable it with `just ssh enable`. `systemd-timesyncd` is enabled so offline
installs self-correct the clock on first network.

## Pinned dependencies

`pins.toml` + `pins.sha256` + `vendored_rpms/` (stored via git-lfs) freeze the
base image digest and every RPM in the Terra closure.

```bash
just pin-deps        # regenerate the pin (downloads inside the pinned base)
just pin-deps latest # adopt the newest silverblue tag as the new base
```

`just build` feeds the pinned base digest into the Containerfile, and
`build.sh` verifies `pins.sha256` before installing from the vendored set. The
diff of `pins.toml` between pin commits is the desktop changelog.

## Quick start

```bash
git lfs pull         # vendored_rpms/ are LFS objects — required before building
just build           # container image -> localhost/verdant-linux:45
just build-nvidia    # NVIDIA variant    -> localhost/verdant-linux:45-nvidia
just build-iso       # installable ISO   -> output/bootiso/install.iso
just run-vm-iso      # try it in a VM first (noVNC at http://localhost:8006)
```

First build takes ~30–60 min (base image pull, LazyVim sync, Flatpak downloads,
and the ISO build are the slow parts).

## Installing

Write `output/bootiso/install.iso` to a USB stick and boot it. The ISO install
records the GHCR image as the update source, so `bootc upgrade` works from day
one. (VM/disk test artifacts intentionally stay on `localhost/` refs.)

## Updates

CI builds on every push to `main` and weekly (Sundays), pushing to
`ghcr.io/mortalglitch/verdant-linux` with date-indexed tags (`45-YYYYMMDD.N`,
`45-nvidia-YYYYMMDD.N`), a cosign signature (public key: `cosign.pub`), and an
attached SPDX SBOM. Each published build opens a GitHub Release whose changelog
is diffed from the previous build's SBOM.

Update a running system with:

```bash
bootc upgrade
# NVIDIA variant:
bootc switch ghcr.io/mortalglitch/verdant-linux:45-nvidia
```

## Repo layout

- **Justfile** — build recipes (from [ublue-os/image-template](https://github.com/ublue-os/image-template))
- **Containerfile / Containerfile.nvidia / build_files/** — image definition and build-time setup
- **system_files/** — files baked into the image: skel dotfiles, the managed config tree, ujust recipes, ocr-region
- **pins.toml / pins.sha256 / vendored_rpms/** — the pinned dependency layer (git-lfs)
- **disk_config/** — bootc-image-builder disk configs
- **.github/workflows/build.yml** — CI (matrix build for both variants, sign, SBOM, release)