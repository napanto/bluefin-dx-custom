#!/usr/bin/env bash
#
# common.sh -- the shared "additions" applied to EVERY variant, independent of
# which kernel kernel.sh installed. Runs AFTER kernel.sh, BEFORE hid-tmff2.sh.
#
# Contains, verbatim in behavior from the original single-image Containerfile:
#   * ### PACKAGES        -- smartcard driver (COPR), U2F PAM, wheel tools, the
#                            profiling/observability suite, wireshark.
#   * ### REALTIME TOOLS  -- realtime-setup, tuna, tuned-profiles-realtime in
#                            EVERY tag (realtime-setup comes from the CentOS RT repo).
#   * ### EXTRA TOOLS     -- nicstat/tiptop pulled from Fedora 43 (not in el10/EPEL10).
#   * ### UDEV: CIE       -- the ACR122U rule is COPY'd by the Containerfile; this
#                            script just notes it (no action needed here).
#
# NOTE: perf is intentionally NOT installed here. kernel.sh owns the
# kernel-coupled userspace (perf/kernel-tools/...) so it matches the kernel.
# Adding perf here would re-introduce the mismatched el10 perf.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

ARCH="$(arch)"
EL="$(el_version)" || { echo "FATAL: cannot derive el version"; exit 1; }
STREAM="$(centos_stream_token)" || { echo "FATAL: cannot derive centos-stream token"; exit 1; }
echo "=== common.sh: layering shared additions (arch=${ARCH} el=${EL} stream=${STREAM}) ==="

# ===========================================================================
# ### PACKAGES
# ===========================================================================
# Base uses dnf4 ("dnf"), NOT dnf5. The COPR plugin ("dnf copr") is present.

# --- COPR: ACS smartcard reader driver (CIE) -------------------------------
# Enable only for this install, then disable so it does not end up enabled on
# the final image.
dnf -y copr enable acshk/acsccid
dnf -y install --setopt=install_weak_deps=False pcsc-lite-acsccid
dnf -y copr disable acshk/acsccid

# --- Regular packages ------------------------------------------------------
dnf -y install --setopt=install_weak_deps=False \
    pam-u2f \
    linuxconsoletools \
    sysprof \
    bpftrace \
    bcc \
    bcc-tools \
    trace-cmd \
    numactl \
    sysstat \
    iproute \
    util-linux \
    wireshark

# ===========================================================================
# ### VR / XR (HP Reverb G2 + Monado runtime deps)
# ===========================================================================
# Host-side graphics plumbing for the LVRA Monado + xrizer + WayVR stack (the
# fast-moving runtime -- Envision/Monado/WayVR/motoc -- stays in user space via
# Homebrew, see the `ujust vr-setup` recipe). Only el10-available packages that
# are NOT already in the bluefin-dx base are listed here:
#   vulkan-tools             -- vulkaninfo/vkcube: confirm the RADV ICD + headset.
#   vulkan-validation-layers -- debug a misbehaving OpenXR/Vulkan render path.
#   hwloc                    -- lstopo: read NUMA/PCIe topology to pin the
#                               compositor (pairs with vr-run's numactl logic).
#   openxr                   -- the host OpenXR *loader* (libopenxr_loader.so.1),
#                               so NATIVE OpenXR apps can run on the HOST (not just
#                               inside the vr distrobox) and reach the box's Monado
#                               via the registered active_runtime. NOTE: this does
#                               NOT fix the Flatpak-Steam/Proton VR-game tiling --
#                               that is a separate cross-Mesa dmabuf-modifier issue
#                               (game's Flatpak Mesa 26.x vs box Mesa 25.3) still
#                               unsolved; the host loader only helped host-side
#                               hello_xr render correctly.
#   openxr-devel             -- ships the UNVERSIONED dev symlink
#                               /usr/lib64/libopenxr_loader.so -> .so.1. xrizer
#                               dlopen()s the bare name "libopenxr_loader.so"
#                               (NOT the .so.1 SONAME), so the runtime `openxr`
#                               pkg alone is not enough: without this symlink it
#                               panics "Failed to load OpenXR loader" and every
#                               OpenVR game (Half-Life: Alyx via Proton, etc.)
#                               dies at VR_Init. The header/pkgconfig files it
#                               also drags in are harmless dead weight.
#
# Already provided by the base, so do NOT re-add: mesa-vulkan-drivers (RADV ICD),
# numactl, pipewire-utils, pciutils, usbutils, mesa-dri-drivers, util-linux,
# kernel-tools, jq, git, curl, wget, unzip and wireplumber.
#
# DELIBERATELY OMITTED -- this is el10 / CentOS Stream 10, NOT Fedora, so several
# Fedora "VR/gaming" staples are both unpackaged here AND irrelevant to the
# Monado headset render path:
#   * gamemode, mangohud, gamescope -- NOT in the el10 repos, and they are
#     flatscreen-gaming QoL (CPU governor tweaks / FPS overlay / nested Wayland
#     compositor). None of them sit on the Monado headset render path.
#   * evtest, libva-utils           -- NOT in el10; diagnostics only.
#   * mesa-va-drivers, mesa-vdpau-drivers -- NOT in el10; these are video-DECODE
#     acceleration (VA-API/VDPAU), unrelated to the VR render path.
#   * SDL2                          -- already satisfied by sdl2-compat in the
#     base; layering the real SDL2 would conflict.
#   * flatpak-spawn                 -- NOT a host RPM; it ships inside the
#     flatpak runtimes, so there is nothing to install on the host.
#   * joystick                      -- superseded on el<N> by linuxconsoletools
#     (installed above), which OBSOLETES joystick < 1.2.16-1 and already ships
#     jstest/jscal/evdev-joystick/fftest. Adding it would conflict for no gain.
dnf -y install --setopt=install_weak_deps=False \
    openxr \
    openxr-devel \
    vulkan-tools \
    vulkan-validation-layers \
    hwloc

# ===========================================================================
# ### REALTIME TOOLS: realtime-setup, tuna (ALL variants)
# ===========================================================================
# Ship realtime-setup + tuna in EVERY tag (not just the RT kernels). `tuna` is in
# the el<N> baseos repo, but `realtime-setup` (+ tuned-profiles-realtime) lives
# only in the CentOS Stream <N> RT repo -- enable it just for this install (the RT
# kernels already pull these transitively; installing here is idempotent for them
# and adds them to the stock/hwe/vanilla tags). This does NOT drag in the RT
# kernel. The repo URL follows the base's el version (<N>-stream), never hardcoded.
cat > /etc/yum.repos.d/_centos-rt-tools.repo <<EOF
[centos-rt-tools]
name=CentOS Stream ${EL} - RT (tools)
baseurl=https://mirror.stream.centos.org/${STREAM}/RT/${ARCH}/os/
enabled=0
gpgcheck=0
EOF
dnf -y install --setopt=install_weak_deps=False --enablerepo='centos-rt-tools' \
    realtime-setup tuna tuned-profiles-realtime \
    || { echo "FATAL: cannot install realtime-setup/tuna/tuned-profiles-realtime"; exit 1; }
command -v tuna >/dev/null \
    || { echo "FATAL: tuna not on PATH after install"; exit 1; }
rpm -q realtime-setup tuned-profiles-realtime >/dev/null \
    || { echo "FATAL: realtime-setup/tuned-profiles-realtime not installed"; exit 1; }
rm -f /etc/yum.repos.d/_centos-rt-tools.repo

# realtime-setup ships /etc/security/limits.d/realtime.conf granting the @realtime
# group rtprio 99 / memlock unlimited / nice -20, but NO sysusers entry to create
# that group -- so out of the box the group is missing and those limits are dead
# (only rtkit gets a sysusers entry). Ship the sysusers entry so 'realtime' exists
# on every deploy; users join it (e.g. via `ujust vr-setup`) to actually get
# realtime scheduling -- Monado needs it for smooth VR frametimes / reprojection.
cat > /usr/lib/sysusers.d/20-realtime-group.conf <<'RTEOF'
# Create the 'realtime' group so realtime-setup's @realtime limits apply.
g realtime -
RTEOF
test -f /usr/lib/sysusers.d/20-realtime-group.conf \
    || { echo "FATAL: failed to write realtime-group sysusers entry"; exit 1; }

# The @realtime group above only covers pam_limits (PAM login sessions). The
# graphical/terminal session is run by systemd --user, which IGNORES pam_limits
# and uses its own DefaultLimit*. So interactive processes (e.g. podman creating
# the `vr` distrobox with --ulimit rtprio, which Monado needs for RT scheduling)
# stay capped at 0 unless we ALSO raise the systemd RT limits. Set them on both
# the system manager (so user@.service inherits the headroom) and the user
# manager (so the user's session processes actually get it).
mkdir -p /usr/lib/systemd/system.conf.d /usr/lib/systemd/user.conf.d
cat > /usr/lib/systemd/system.conf.d/20-realtime.conf <<'RTEOF'
[Manager]
DefaultLimitRTPRIO=99
DefaultLimitMEMLOCK=infinity
RTEOF
cat > /usr/lib/systemd/user.conf.d/20-realtime.conf <<'RTEOF'
[Manager]
DefaultLimitRTPRIO=99
DefaultLimitMEMLOCK=infinity
RTEOF

# ===========================================================================
# ### EXTRA TOOLS (Fedora-only): nicstat, tiptop, schedtool
# ===========================================================================
# Not packaged for el<N>/EPEL<N>, but exist in Fedora (latest stable, detected
# dynamically) with el<N>-satisfiable runtime deps. Download the fc<latest> RPMs
# from a DISABLED Fedora repo and install them; deps resolve from the el<N> base
# (no Fedora cascade). Fail loudly if a dep can't be satisfied.
#
# schedtool (1.3.0, glibc-only CLI) is a normal Fedora package with no el<N>/EPEL
# build; it lands at /usr/bin (correct -- do NOT relocate). It is ALSO the runtime
# dependency of schedtoold (schedtoold.sh), which shells out to `schedtool`.
FREL="$(latest_fedora)" || { echo "FATAL: cannot detect latest stable Fedora release"; exit 1; }
echo "--- extra tools from Fedora ${FREL} ---"
write_fedora_repo fxextra "${FREL}"
EXTRA_WORK="$(mktemp -d)"; cd "${EXTRA_WORK}"
dnf download -y --nogpgcheck --arch="${ARCH},noarch" \
    --disablerepo='*' --enablerepo='fxextra*' nicstat tiptop schedtool \
    || { echo "FATAL: cannot download nicstat/tiptop/schedtool from Fedora ${FREL}"; exit 1; }
dnf -y install --setopt=install_weak_deps=False ./nicstat-*.rpm ./tiptop-*.rpm ./schedtool-*.rpm
command -v nicstat >/dev/null && command -v tiptop >/dev/null && command -v schedtool >/dev/null \
    || { echo "FATAL: nicstat/tiptop/schedtool not on PATH after install"; exit 1; }
rm -f /etc/yum.repos.d/_fxextra.repo
cd /; rm -rf "${EXTRA_WORK}"

# ===========================================================================
# ### NTSYNC AUTOLOAD (ALL variants): /dev/ntsync for Wine/Proton
# ===========================================================================
# Install Fedora's `ntsync-autoload` (noarch) -- it ships a single file,
# /usr/lib/modules-load.d/ntsync.conf containing "ntsync", which autoloads the
# in-kernel ntsync driver at boot so /dev/ntsync appears for Wine/Proton.
#
# Source: it is a real Fedora package (the Fedora 44 NTSYNC change), noarch with
# NO runtime deps, so it installs cleanly on ANY base regardless of el version.
# We pull it from the same DISABLED Fedora repo pattern as the extra tools.
#
# CAVEAT (documented): the ntsync KERNEL DRIVER was mainlined in Linux 6.14. So:
#   * inert on the el<N> 6.12.x RT kernel (:lts-rt) -- it lacks CONFIG_NTSYNC
#     (verified absent, not backported), so the module won't exist and
#     /dev/ntsync won't appear. The package installs fine but does nothing.
#   * functional on :lts (the base's Fedora coreos-stable kernel since the
#     projectbluefin migration), :lts-hwe (latest-Fedora, CONFIG_NTSYNC=m),
#     :lts-vanilla and :lts-vanilla-rt (mainline >= 6.14).
# We install it EVERYWHERE so every variant is ready the moment its kernel
# supports ntsync; it is harmless where inert.
write_fedora_repo fxntsync "${FREL}"
NT_WORK="$(mktemp -d)"; cd "${NT_WORK}"
dnf download -y --nogpgcheck --arch=noarch \
    --disablerepo='*' --enablerepo='fxntsync*' ntsync-autoload \
    || { echo "FATAL: cannot download ntsync-autoload from Fedora ${FREL}"; exit 1; }
# noarch, zero deps -> install the local RPM directly.
dnf -y install --setopt=install_weak_deps=False ./ntsync-autoload-*.noarch.rpm \
    || rpm -Uvh --nodeps ./ntsync-autoload-*.noarch.rpm \
    || { echo "FATAL: cannot install ntsync-autoload"; exit 1; }
test -f /usr/lib/modules-load.d/ntsync.conf \
    || { echo "FATAL: ntsync-autoload did not ship /usr/lib/modules-load.d/ntsync.conf"; exit 1; }
grep -qx ntsync /usr/lib/modules-load.d/ntsync.conf \
    || { echo "FATAL: ntsync.conf does not request the ntsync module"; exit 1; }
rm -f /etc/yum.repos.d/_fxntsync.repo
cd /; rm -rf "${NT_WORK}"
echo "ntsync-autoload installed (inert on kernels < 6.14: el<N> 6.12 stock/rt)"

# ===========================================================================
# ### UDEV: CIE ACR122U smart-card reader
# ===========================================================================
# 99-cie-acr122u.rules is COPY'd into /usr/lib/udev/rules.d by the Containerfile
# (image-owned, NOT /etc), pairing with pcsc-lite-acsccid above. Nothing to do
# here; just assert it landed.
test -f /usr/lib/udev/rules.d/99-cie-acr122u.rules \
    || { echo "FATAL: 99-cie-acr122u.rules not present (Containerfile COPY missing)"; exit 1; }

# WORKAROUND-BEGIN: motd-fix
# ===========================================================================
# ### MOTD FIX -- repair the base's broken ublue-motd -> umotd migration
# ===========================================================================
# WORKAROUND for a half-finished migration in the base (ublue-os bluefin-dx, via
# projectbluefin/common) from the old `ublue-motd` to the new `umotd`. The base
# ships /etc/profile.d/umotd.sh as the single UNCONDITIONAL line `umotd`, so it
# ignores ~/.config/no-show-user-motd -- `ujust toggle-user-motd` (which only
# touches that file) can no longer silence the user-motd, and it prints on every
# shell. The base ALSO still ships the old /etc/profile.d/ublue-motd.sh (+
# /usr/bin/ublue-motd) even though /usr/share/ublue-os/motd/ (which ublue-motd
# sources, e.g. env.sh) was deleted, so the old hook errors if it ever runs.
#
# We operate on /etc (the image ships these files): (1) gate umotd.sh on the
# toggle file, and (2) remove the dead old hook.
#
# REMOVAL TRIGGER: drop this whole block once the base ships the WORKING native
# umotd toggle. The real upstream fix (projectbluefin/common) (a) ships
# /etc/umotd/config.json so `umotd toggle` works (issue #654, fixed 2026-06-13),
# (b) repointed the `toggle-user-motd` just recipe at `umotd toggle`, and (c)
# removed the dead /etc/profile.d/ublue-motd.sh hook. NOTE the fixed base KEEPS
# umotd.sh as the bare single line `umotd` (the umotd binary self-gates on its own
# config), so "umotd.sh no longer bare" is NOT an upstream-resolved signal and must
# not be used here. Our gating + rm are only needed while the base is still in the
# OLD broken state, and become redundant once the native toggle works.
# Decide whether this fix is still needed by inspecting the BASE state (common.sh
# runs after the base files are in place). The workaround is INACTIVE (upstream
# resolved, safe to delete) iff BOTH hold:
#   1. /etc/umotd/config.json EXISTS (=> `umotd toggle` works natively), AND
#   2. the dead old hook /etc/profile.d/ublue-motd.sh no longer exists.
# If either fails (config.json missing OR ublue-motd.sh still present) the base is
# still in the old/partly-broken state, so we stay ACTIVE and apply the fix.
# When inactive we print the marker and do nothing; a cleanup job greps the marker
# to delete this whole fenced block. Otherwise we apply the existing fix. Either
# path is idempotent.
if [ -e /etc/umotd/config.json ] && [ ! -e /etc/profile.d/ublue-motd.sh ]; then
    echo "WORKAROUND-INACTIVE: motd-fix (/etc/umotd/config.json present and ublue-motd.sh gone; upstream umotd toggle works, this block is safe to delete)"
else
    echo "--- motd fix: gating umotd.sh on no-show-user-motd, dropping dead ublue-motd.sh (workaround for base ublue-motd -> umotd migration) ---"
    # 1. Gate umotd.sh -- ONLY rewrite the bare unconditional `umotd` line; if the
    #    file is missing, or already gated (ours or an upstream fix), this matches
    #    nothing and is a no-op.
    if [ -e /etc/profile.d/umotd.sh ]; then
        # $HOME must stay literal in the rewritten line (expanded at shell login,
        # not at build time), and \& must stay literal for sed -- so single-quote it.
        # shellcheck disable=SC2016
        sed -i 's|^umotd$|[ ! -e "$HOME"/.config/no-show-user-motd ] \&\& umotd|' /etc/profile.d/umotd.sh
    fi
    # 2. Remove the broken leftover old hook (no-op if already gone).
    rm -f /etc/profile.d/ublue-motd.sh
fi
# WORKAROUND-END: motd-fix

# WORKAROUND-BEGIN: strip-lts-migration-units
# ===========================================================================
# ### STRIP the upstream auto-migration units (ublue-os -> projectbluefin)
# ===========================================================================
# Upstream ships bluefin-lts-migration.{service,timer} (+ /usr/bin/
# bluefin-lts-migration) in the LEGACY ghcr.io/ublue-os weekly builds to
# auto-`bootc switch` machines to ghcr.io/projectbluefin/bluefin-lts:stable.
# The script fails closed on our ghcr.io/napanto/* refs (it only migrates
# ghcr.io/ublue-os/* deployments), so it could never hijack this image's
# deployments -- but it WOULD retry+log a failure every day. Our bases are now
# projectbluefin (which shouldn't carry the units at all), so this is a
# defensive no-op that keeps the image clean if any base ever ships them.
# REMOVAL TRIGGER: delete once upstream drops the migration units everywhere
# (they are transition-period tooling; this block then logs "not present").
if ls /usr/lib/systemd/system/bluefin-lts-migration.* >/dev/null 2>&1 \
   || [ -e /usr/bin/bluefin-lts-migration ]; then
    echo "--- stripping upstream bluefin-lts-migration units (not applicable to this image) ---"
    systemctl disable bluefin-lts-migration.timer bluefin-lts-migration.service 2>/dev/null || true
    rm -f /usr/lib/systemd/system/bluefin-lts-migration.service \
          /usr/lib/systemd/system/bluefin-lts-migration.timer \
          /usr/lib/systemd/system/*/bluefin-lts-migration.* \
          /usr/bin/bluefin-lts-migration
else
    echo "WORKAROUND-INACTIVE: strip-lts-migration-units (no migration units in base)"
fi
# WORKAROUND-END: strip-lts-migration-units

dnf clean all
echo "=== common.sh done ==="
