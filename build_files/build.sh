#!/bin/bash
set -euo pipefail

# 0. Drop in everything from system_files/ (skel configs, ocr-region, .justfile,
#    Terra repo + GPG key) — also includes the merged ghcr.io/ublue-os/brew files
#    from the Containerfile ctx stage (etc/profile.d/brew.sh,
#    usr/share/homebrew.tar.zst, brew-setup.service + update/upgrade timers)
# /usr/local is a broken symlink to ../var/usrlocal in the base (Fedora's
# opt/usrlocal layout, owned by the `filesystem` package). The /var/usrlocal
# subvolume is created at install time, so the symlink target is absent in the
# build container. system_files ships a real usr/local/bin tree (ocr-region),
# so replace the broken symlink with a real directory first — otherwise cp -avf
# aborts with "cannot overwrite non-directory". This matches the newer
# rpm-ostree model of committing content directly under /usr/local (see the
# rpm-ostree-0-integration-opt-usrlocal tmpfiles dropin comment).
if [ -L /usr/local ] && [ ! -e /usr/local ]; then
  rm -f /usr/local
  mkdir -p /usr/local
fi
cp -avf "/ctx/system_files"/. /

### ujust recipe wiring — check-anticheat
# The master justfile /usr/share/ublue-os/justfile is owned by the ublue-os-just
# package (silverblue base) and imports its recipes by EXPLICIT path, so a recipe
# dropped in via system_files (96-verdant-anticheat.just) is never loaded unless
# it is imported here. Append the import — this is exactly what Bazzite does in
# its 12-finalize.sh ("Add justfile imports"). The guard keeps a re-run of
# build.sh idempotent (a fresh build container never needs it, but it is cheap).
if ! grep -q '96-verdant-anticheat.just' /usr/share/ublue-os/justfile; then
  echo 'import "/usr/share/ublue-os/just/96-verdant-anticheat.just"' >> /usr/share/ublue-os/justfile
fi

### F45 base repos -> /etc/yum.repos.d/ (for bib's DNF4 manifest depsolve)
# Fedora 45 moved the base repo definitions OUT of /etc/yum.repos.d/ and into
# /usr/share/dnf5/repos.d/ (a DNF5-only location; /etc/yum.repos.d/ is now an
# empty dir provided by the fedora-repos package). DNF5 reads both dirs, but
# DNF4 — what bootc-image-builder's osbuild-depsolve-dnf uses for the manifest
# depsolve — reads only /etc/yum.repos.d/. With no base repo there, the depsolve
# fails with "No match for argument" on every base package (glibc, systemd, ...).
# Copy the official DNF5 base repo files into /etc/yum.repos.d/ so the manifest
# depsolve can resolve the base packages. DNF5 dedupes the now-duplicate repo IDs
# across the two dirs (verified: `dnf5 repo list` still shows one fedora/updates,
# and `dnf5 repoquery glibc systemd` still resolves), so the image's own dnf5 is
# unaffected. (gpgcheck stays 1; a depsolve only reads metadata — repo_gpgcheck=0
# — so package-signature GPG never fires during manifest generation.)
install -d /etc/yum.repos.d
cp -n /usr/share/dnf5/repos.d/*.repo /etc/yum.repos.d/ 2>/dev/null || true

### Packages (Fedora + RPMfusion; LumineCapture from COPR — see below)
# ghostty is NOT here — it's Terra-only and ships from the pinned vendored
# set (see the Umbriel/Noctalia/pinned block below), so it can't be installed
# from the live repos once terra.repo is disabled in the image.
# genisoimage (isoinfo) + xorriso are the ISO branding tooling: `just build-iso`
# ends by running build_files/brand-iso.sh, which rewrites the volume label,
# grub.cfgs, and ESP partition of the BIB ISO. A fresh Verdant install lacks
# them (first build on a new machine died in brand-iso with "could not read
# volume label"), so they're baked in to make `just build-iso` work out of the
# box on any Verdant machine. (mtools + ImageMagick are already in the base.)
# sbsigntools ships sbverify, which the check-anticheat ujust recipe (see
# system_files/usr/share/ublue-os/just/96-verdant-anticheat.just) uses to verify
# the kernel's signature and to analyze enrolled MOK keys. The silverblue-main
# base doesn't ship it, so it's added here.
dnf5 -y install \
  btop just \
  gedit \
  nvim gcc make \
  grim slurp tesseract wl-clipboard libnotify \
  git-lfs \
  fastfetch \
  genisoimage xorriso \
  sbsigntools

### Tailscale — official stable repo (uBlue pattern: Aurora ships the same repo)
# Fedora's tailscale RPM lags, so install from pkgs.tailscale.com. The repo
# file is baked in via system_files/usr/share/dnf5/repos.d/tailscale.repo
# with enabled=0 (Aurora's pattern): bib's DNF4 manifest depsolve (build-iso)
# cannot import GPG keys non-interactively, so a repo_gpgcheck=1 repo left
# enabled by default would break the manifest step — dnf5 here enables it
# explicitly instead. The daemon is enabled at boot — the package ships
# tailscaled.service unenabled.
dnf5 -y --enablerepo=tailscale-stable install tailscale
systemctl enable tailscaled.service

### git-lfs — LFS filters system-wide (Verdant's own build process)
# The Verdant repo stores its pinned vendored_rpms/*.rpm via git-lfs
# (.gitattributes), and `just build` fails loudly if those are unfetched LFS
# pointers. Baking the binary + `git lfs install --system` (writes the smudge/
# clean filters into /etc/gitconfig, which the /etc subvolume carries to the
# installed system) makes every user able to `git clone` + `git lfs pull` +
# `just build` out of the box — no per-user `sudo dnf install git-lfs &&
# git lfs install` step.
git lfs install --system

### NTP — enable systemd-timesyncd (the uBlue base ships it UNENABLED)
# The timesyncd binary is in the base (merged into systemd-udev in Fedora 44 —
# there is no standalone systemd-timesyncd package), but the service is not
# enabled. Without an NTP client running, an offline install leaves the system
# clock unsynced and nothing corrects it once the machine goes online — TLS
# cert validation against Flathub/Bazaar then fails on the bad timestamp.
# Enabling it makes the clock sync itself the moment a network is up.
systemctl enable systemd-timesyncd.service

### Input Remapper — per-device keyboard/mouse remapping (evdev-based, works under Wayland)
# Fedora repo (input-remapper 2.2.x, noarch — service + GTK GUI in one package).
# The package ships input-remapper.service UNENABLED (uBlue's system-preset
# disables everything by default — verified: `systemctl preset` leaves it
# disabled), so enable it explicitly: the unit is Type=dbus,
# WantedBy=default.target, and comes up at boot on the installed system.
# No `--now` here — there is no running systemd in the build container; the
# enablement symlink IS the persistent part and the service starts on first
# boot. Remapping profiles live per-user in ~/.config/input-remapper/.
dnf5 -y install input-remapper
systemctl enable input-remapper.service

### Umbriel + Noctalia + greeter stack (PINNED — vendored RPMs from `just pin-deps`)
# Installed from the local pinned set ONLY; the live Terra repo is never
# consulted, so the Terra layer is exactly what pins.toml says it is. The
# sha256 gate below fails the build if any vendored file doesn't match.
# We install the RPMs by file path (not a repo): dnf5 resolves their
# dependency graph against the already-installed base, so every non-Terra
# dependency must already be satisfied by the base image (it is — pin-deps
# computed the download set inside a container based on this same pinned
# base). This one command installs the whole vendored closure (umbriel,
# noctalia, the greeter, ghostty, luciole, and their not-in-base dependencies).
( cd /ctx/vendored_rpms && sha256sum --check --strict ../pins.sha256 )
dnf5 -y install --disablerepo='*' /ctx/vendored_rpms/*.rpm

### Umbriel system config — /etc/xdg/umbriel (documented system lookup layer)
# Canonical config tree: /usr/share/verdant/configs/ (VERSION = managed-set
# version, bumped in the same commit as any managed-file change). Umbriel's
# config lookup is first-existing-file-wins: ~/.config/umbriel/config.toml,
# then $XDG_CONFIG_DIRS/umbriel/config.toml (= /etc/xdg/umbriel/), then the
# Terra package's /usr/share/umbriel/config.toml. New users have no user
# config, so this system config applies — and it updates automatically on
# `bootc upgrade` (the /etc subvolume carries it). Users who want an editable
# per-user copy run `just customize-umbriel` (shadows this layer).
# /usr/share/umbriel is Terra-package-owned (overwritten on package updates)
# — never put Verdant config there. [include] resolves relative to the
# including file, so noctalia.toml (palette include) travels with the dir.
install -d /etc/xdg/umbriel
install -m 644 \
  /usr/share/verdant/configs/umbriel/config.toml \
  /usr/share/verdant/configs/umbriel/noctalia.toml \
  /etc/xdg/umbriel/

### Noctalia — canonical tree -> skel locations (skel is a generated artifact)
# The canonical tree /usr/share/verdant/configs/noctalia/ is the single source
# of truth in the repo; the skel copies below are what new users get in
# $HOME. Noctalia has no system lookup layer for settings.toml (it's
# GUI-owned and per-user), so the skel stays the delivery mechanism.
# Noctalia-owned runtime state (state.toml, .setup-complete,
# community-templates/, community-palettes/) stays in the repo's skel and is
# never managed or upgraded.
install -d /etc/skel/.local/state/noctalia \
          /etc/skel/.config/noctalia/palettes \
          /etc/skel/.local/share/noctalia/plugins/keymap
install -m 644 \
  /usr/share/verdant/configs/noctalia/settings.toml \
  /etc/skel/.local/state/noctalia/
install -m 644 \
  /usr/share/verdant/configs/noctalia/palettes/VerdantBrutalistTheme.json \
  /etc/skel/.config/noctalia/palettes/
cp -f /usr/share/verdant/configs/noctalia/plugins/keymap/* \
      /etc/skel/.local/share/noctalia/plugins/keymap/

### Noctalia Greeter (greetd) — replace GDM as the login screen
# greetd (Fedora, not in the silverblue base) + noctalia-greeter (Terra) were
# both installed from the pinned set above (same vendored closure); this block
# only wires greetd up to the Noctalia greeter session.

# Point greetd at the Noctalia greeter session wrapper (NOT the noctalia-greeter binary)
mkdir -p /etc/greetd
cat > /etc/greetd/config.toml <<'EOF'
[terminal]
vt = 1

[default_session]
command = "/usr/bin/noctalia-greeter-session"
user = "greetd"
EOF

# Cut GDM over to greetd (Silverblue's default display manager is gdm).
# systemctl enable/disable are filesystem ops and work in the build container.
systemctl disable gdm
systemctl enable greetd

# Plymouth -> greeter DRM handoff race: greetd is After=plymouth-quit-wait,
# but `plymouth --wait` can return before plymouthd has actually released the
# display's DRM master. The Noctalia greeter attempts /dev/dri/card0 only
# once — if plymouthd still holds it, the open fails with EBUSY, the greeter
# exits, and the seat sits on a blank screen until someone reboots (seen on
# the 2026.11.22 build: ~50s blank screen, the boot itself was otherwise
# fine). Vendor drop-in makes greetd wait up to 10s for plymouthd to exit
# before starting the greeter; if plymouth is absent (splash disabled) the
# loop exits immediately, so this is a no-op elsewhere.
install -d /usr/lib/systemd/system/greetd.service.d
cat > /usr/libexec/greetd-plymouth-drain.sh <<'EOF'
#!/bin/sh
for i in $(seq 20); do pgrep -x plymouthd >/dev/null 2>&1 || break; sleep 0.5; done
EOF
chmod 755 /usr/libexec/greetd-plymouth-drain.sh
cat > /usr/lib/systemd/system/greetd.service.d/plymouth-drain.conf <<'EOF'
[Service]
ExecStartPre=/usr/libexec/greetd-plymouth-drain.sh
EOF

### Branding — Verdant (os-release + Noctalia Greeter)
# os-release NAME/PRETTY_NAME drive three things: the installer welcome screen
# and GRUB menu (bootc-image-builder bakes this into .buildstamp at ISO build
# time) and the installed system's release strings. ID=fedora stays — repos
# and tooling key off it, not NAME.
# Both copies need it: /etc/os-release feeds the ISO .buildstamp, but the
# installed system reads /usr/lib/os-release — that's where the GRUB menu
# title (grub-mkconfig_lib) and the default hostname (systemd's
# DEFAULT_HOSTNAME) actually come from. Patching only /etc/os-release is why
# the laptop showed "Fedora" in GRUB and @fedora in the prompt.
# The bootc import path that creates the deployed ostree commit (ostree-ext
# ImageImporter::import) writes NO `version` commit metadata — only the
# container-image-manifest/config keys. Ostree's BLS title formula is
# PRETTY_NAME + version + "(ostree:N)", with version appended only when the
# commit carries it, so menu entries show a bare "Verdant (ostree:0)". There is
# no osbuild `os_version` equivalent on this path, so the build date goes into
# PRETTY_NAME instead — the title formula skips version when it is already
# contained in PRETTY_NAME, so this renders "Verdant 2026.11.10 (ostree:0)".
BUILD_DATE="$(date +%Y.%m.%d)"
for osrel in /etc/os-release /usr/lib/os-release; do
  sed -i -E \
    -e 's/^NAME=.*/NAME="Verdant"/' \
    -e "s/^PRETTY_NAME=.*/PRETTY_NAME=\"Verdant ${BUILD_DATE}\"/" \
    -e 's/^DEFAULT_HOSTNAME=.*/DEFAULT_HOSTNAME=verdant/' \
    "$osrel"
done

# Noctalia Greeter: static admin config (wins over Noctalia Sync — the sync UI
# lives in Noctalia Shell, so a static toml is the reliable route for a
# locked-in login screen). Verdant palette (dark variant of the skel
# VerdantBrutalistTheme.json), star-trails wallpaper, Umbriel as the default
# session, Noctalia logo hidden (we're Verdant, not Noctalia).
install -d /usr/share/verdant
install -m 644 /etc/skel/Pictures/Wallpapers/star-trails-dark.png /usr/share/verdant/wallpaper.png
mkdir -p /var/lib/noctalia-greeter
cat > /var/lib/noctalia-greeter/greeter.toml <<'EOF'
[session]
default = "Umbriel"

[appearance]
scheme = "Synced"
theme_mode = "dark"
hide_logo = true
power_buttons_position = "bottom-right"

[appearance.palette]
primary = "#9CAF88"
on_primary = "#24231F"
secondary = "#9DB8A6"
on_secondary = "#24231F"
tertiary = "#C97B54"
on_tertiary = "#24231F"
error = "#C75146"
on_error = "#F5F2E9"
surface = "#24231F"
on_surface = "#E8E4D9"
surface_variant = "#3A3931"
on_surface_variant = "#B8B2A0"
outline = "#6E6A5C"
shadow = "#1B1A16"
hover = "#403F35"
on_hover = "#E8E4D9"

[appearance.wallpaper]
path = "/usr/share/verdant/wallpaper.png"
fill_mode = "crop"
fill_color = "#1B1A16"
EOF
chown -R greetd:greetd /var/lib/noctalia-greeter

### Firewall — custom 'verdant' zone (public-style, no SSH), default zone
# Fedora's default FedoraWorkstation zone opens SSH and every port >1024, and
# even the stock 'public' zone allows ssh. Ship a custom zone = public minus
# ssh, and make it the default. openssh-server stays installed but disabled;
# ~/.config/verdant/ssh.just (wrapper: `just ssh <enable|disable|status>`)
# flips SSH on/off in the default zone.
mkdir -p /etc/firewalld/zones
cat > /etc/firewalld/zones/verdant.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<zone>
  <short>Verdant</short>
  <description>Verdant default: public-style zone with SSH removed. Enable SSH with: just ssh enable</description>
  <service name="mdns"/>
  <service name="dhcpv6-client"/>
  <forward/>
</zone>
EOF
sed -i 's/^DefaultZone=.*/DefaultZone=verdant/' /etc/firewalld/firewalld.conf

### Homebrew — enable first-boot setup + auto-update/upgrade timers
# The brew image ships these + a system-preset, but bootc install does NOT
# apply presets, so enable explicitly. (Bazzite/Bluefin only enable brew-setup;
# we also enable the update/upgrade timers for automatic Homebrew maintenance.)
systemctl enable brew-setup.service brew-update.timer brew-upgrade.timer

### Remove the GNOME login session (minimal: shell, session, gdm) + app store
# Keep nautilus (file manager) + gedit (editor) + the GNOME *libraries*
# (gnome-keyring, gnome-desktop3/4, gnome-menus) that Noctalia/GTK still need.
# dnf also auto-drops the now-orphaned gnome-initial-setup (the first-boot
# "welcome center") and gnome-browser-connector. The `systemctl disable gdm`
# above already ran while gdm was present; removing the package is the clean cut.
# gnome-software (the "Software" app store) goes too: nothing in the image
# requires it (verified: 1-package removal, 12 MiB freed), and flatpak app
# management stays covered by the Bazaar + Warehouse flatpaks below.
# firefox goes too (firefox-langpacks rides along): Zen (the flatpak installed
# below) is the default browser, so the 294 MiB RPM is dead weight — verified
# in the pinned base: 2-package removal, 342 MiB freed, nothing else requires it.
dnf5 -y remove \
  gnome-shell gnome-shell-common \
  gnome-shell-extension-apps-menu gnome-shell-extension-background-logo gnome-shell-extension-common gnome-shell-extension-launch-new-instance gnome-shell-extension-places-menu gnome-shell-extension-window-list \
  gnome-session gnome-session-wayland-session gnome-classic-session \
  gdm \
  gnome-software \
  firefox firefox-langpacks

### Preinstall LazyVim plugins into the skel (headless sync; lazy-lock.json pins versions)
export HOME=/etc/skel
nvim --headless "+Lazy! sync" +qa

### Flatpak + Bazaar + DistroShelf (Flathub)
# DistroShelf = GUI for Distrobox "pet containers" (distrobox itself ships
# in the Silverblue base). /etc/distrobox/distrobox.ini (system_files) holds
# the declarative box list; the skel keyfile preselects Ghostty as the
# terminal it spawns into.
# Flathub fetches are network-dependent and transiently time out in CI
# (curl [28] on a .commitmeta / object fetch). Retry each app with backoff so
# one flaky fetch does not fail the whole image build; a hard failure after
# every retry still fails the build (set -e), as it should.
flatpak_install() {
  local app="$1" tries=5 i
  for i in $(seq 1 "$tries"); do
    flatpak install -y --system flathub "$app" && return 0
    echo ">> flatpak $app failed (attempt ${i}/${tries}); retrying in $((i * 15))s..."
    sleep $((i * 15))
  done
  echo ">> flatpak $app failed after ${tries} attempts" >&2
  return 1
}
flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak_install org.gnome.Loupe            # image viewer (crop/rotate/flip, EXIF/metadata)
flatpak_install app.zen_browser.zen         # default browser (Firefox RPM removed above; /etc/xdg/mimeapps.list points http(s) here)
flatpak_install io.github.kolunmi.Bazaar
flatpak_install com.ranfdev.DistroShelf
flatpak_install com.github.tchx84.Flatseal    # flatpak permission manager
flatpak_install io.github.flattool.Warehouse  # flatpak remote/override manager
flatpak_install it.mijorus.gearlever          # AppImage manager

### LumineCapture — screenshot/annotation tool (bound to Super+Print in the Verdant umbriel config)
# wlr-screencopy backend (same protocol as grim) — no portal needed.
# COPR: enable -> install -> disable (uBlue convention: COPRs left disabled in the image).
cat > /etc/yum.repos.d/lumine-capture.copr.repo <<'EOF'
[copr:copr.fedorainfracloud.org:netflate:lumine-capture]
name=Copr repo for lumine-capture owned by netflate
baseurl=https://download.copr.fedorainfracloud.org/results/netflate/lumine-capture/fedora-$releasever-$basearch/
type=rpm-md
skip_if_unavailable=True
gpgcheck=1
gpgkey=https://download.copr.fedorainfracloud.org/results/netflate/lumine-capture/pubkey.gpg
repo_gpgcheck=0
enabled=1
enabled_metadata=1
EOF
dnf5 -y install lumine-capture
# Leave the COPR disabled in the image (re-enable: dnf5 config-manager --set-enabled copr:copr.fedorainfracloud.org:netflate:lumine-capture)
sed -i 's/^enabled=1/enabled=0/' /etc/yum.repos.d/lumine-capture.copr.repo

### ── NVIDIA Open driver (Verdant:45-nvidia variant only) ─────────────────────
# Runs only when the Containerfile bind-mounted the akmods image's /rpms into
# /tmp/akmods-rpms (Containerfile.nvidia). The standard Verdant:45 build never
# creates that directory, so this whole block is a no-op there — one build.sh
# serves both variants.
#
# Flow (per the uBlue image-template README "Adding NVIDIA drivers"):
#   1. nvidia-install.sh — installs the nvidia-open driver, the kernel-pinned
#      kmod, and the addons (CDI/persistenced/supergfxctl), sets up multilib +
#      SELinux, and patches the dracut config. Needs network (pulls a few
#      packages). IMAGE_NAME=silverblue opts in to supergfxctl (GPU switching).
#   2. dracut --force    — rebuild the initramfs so the nvidia module is present
#      on the next boot (the README's one extra step).
#   3. nouveau ICD + libnvidia-ml symlink + kargs — NVIDIA-on-Wayland setup that
#      nvidia-install.sh does not do (blacklist nouveau, enable nvidia modeset).
if [[ -d /tmp/akmods-rpms ]]; then
  echo ">> installing NVIDIA Open driver + kernel module (from akmods)..."
  # --- mesa multilib sync ------------------------------------------------
  # The pinned base's x86_64 mesa can LAG the live Fedora repos: the base is
  # frozen at pin time, but nvidia-install.sh pulls its i686 mesa multilib
  # deps (mesa-dri-drivers.i686, mesa-vulkan-drivers.i686, ...) at the LIVE
  # version. When the live mesa is newer, the i686 install file-conflicts with
  # the older x86_64 on arch-independent files (/usr/share/drirc.d/*.conf,
  # /usr/share/licenses/mesa-vulkan-drivers/...) and the dnf transaction
  # aborts. Upgrade the x86_64 mesa stack to the live version first so both
  # arches match. Fresh unpinned bases (Aurora/Bluefin) never hit this because
  # their x86_64 mesa already tracks the live repos.
  dnf5 -y upgrade mesa-dri-drivers mesa-vulkan-drivers mesa-filesystem \
      mesa-libEGL mesa-libGL mesa-libgbm
  # -----------------------------------------------------------------------

  # Installs the nvidia-open driver, the kernel-pinned kmod, and the addons
  # (CDI/persistenced/supergfxctl), sets up multilib + SELinux, and patches the
  # dracut config. IMAGE_NAME=silverblue opts in to supergfxctl (GPU switching).
  # Needs network (pulls a few packages). AKMODNV_PATH defaults to /tmp/akmods-rpms.
  IMAGE_NAME=silverblue /tmp/akmods-rpms/ublue-os/nvidia-install.sh

  # --- zstd sync -----------------------------------------------------------
  # nvidia-install.sh's dnf transaction installs live-repo packages, and the
  # live F45 repo can carry a NEWER libzstd than the pinned base (base is
  # frozen at pin time: 1.5.7, live repo moved to 1.6.0 on 2026-11-23+). dnf
  # only upgrades packages in the transaction, so the zstd CLI stays at the
  # base's frozen version and then refuses to run ("incorrect library version
  # (expecting : 1.5.7 ; actual : 1.6.0)") — dracut's initramfs compression
  # dies on it. Sync the zstd pair to the live version before dracut. Same
  # base-vs-live drift class as the mesa sync above. A full `dnf5 upgrade` is
  # NOT an option: it would move kernel-core off the version the akmods kmod
  # is built against.
  dnf5 -y upgrade zstd libzstd
  # -----------------------------------------------------------------------

  # Rebuild the initramfs so the nvidia module is present on the next boot —
  # the README's one extra step. --no-hostonly so it works on any hardware (not
  # just the build container), --add ostree for the bootc/ostree boot path,
  # --reproducible + DRACUT_NO_XATTR=1 for stable, diffable builds.
  KERNEL_VERSION="$(rpm -q --queryformat='%{VERSION}-%{RELEASE}.%{ARCH}' kernel-core)"
  export DRACUT_NO_XATTR=1
  dracut --no-hostonly --kver "$KERNEL_VERSION" --reproducible --add ostree \
      -f "/usr/lib/modules/$KERNEL_VERSION/initramfs.img"
  chmod 0600 "/usr/lib/modules/$KERNEL_VERSION/initramfs.img"

  # Drop the nouveau Vulkan ICD so the nvidia ICD is the one picked, and link
  # libnvidia-ml for CUDA toolkits (standard uBlue post-install).
  rm -f /usr/share/vulkan/icd.d/nouveau_icd.*.json
  ln -sf libnvidia-ml.so.1 /usr/lib64/libnvidia-ml.so

  # NVIDIA-on-Wayland kernel args: blacklist nouveau, enable nvidia DRM modeset,
  # and stop the simpledrm platform driver from grabbing the GPU. Applied via
  # the bootc kargs drop-in so `bootc upgrade` keeps them.
  mkdir -p /usr/lib/bootc/kargs.d
  cat > /usr/lib/bootc/kargs.d/00-nvidia.toml <<'EOF'
kargs = ["rd.driver.blacklist=nouveau", "modprobe.blacklist=nouveau", "nvidia-drm.modeset=1", "initcall_blacklist=simpledrm_platform_driver_init"]
EOF

  echo ">> NVIDIA driver + kmod + initramfs + kargs installed."
fi

# Final cache clean (runs for both variants; also clears the nvidia dnf cache).
dnf5 clean all
