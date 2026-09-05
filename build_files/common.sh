#!/usr/bin/env bash
#
# common.sh -- the shared "additions" applied to EVERY variant, independent of
# which kernel kernel.sh installed. Runs AFTER kernel.sh, BEFORE hid-tmff2.sh.
#
# Contains, verbatim in behavior from the original single-image Containerfile:
#   * ### PACKAGES        -- smartcard driver (COPR), U2F PAM, wheel tools, the
#                            profiling/observability suite, wireshark, fuse2
#                            (fusermount, for libfuse2-linked AppImages),
#                            freerdp (the base ships only the libs -- this adds
#                            the wlfreerdp/xfreerdp CLIENTS) and xorg-x11-xauth
#                            (sshd has X11Forwarding on but no xauth to honour it).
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

# --- udev GROUP= targets that nothing creates persistently ------------------
# Several shipped udev rules chown device nodes to a GROUP= that only ever gets
# created by an rpm scriptlet -- and a scriptlet-created group does NOT survive
# into a deployed ostree /etc, because the 3-way /etc merge carries the previous
# deployment's group file forward. On the running system the groups are simply
# absent, so udev logs 122 "Unknown group 'X', ignoring" warnings per boot and
# silently drops every GROUP= assignment on those rules:
#
#   plugdev         107x  70-u2f.rules (harmless there -- every line also has
#                         TAG+="uaccess", so U2F/YubiKey worked regardless) and
#                         50-zsa.rules, which has SIX GROUP= lines and NO
#                         uaccess fallback -> flashing a ZSA keyboard silently
#                         required root.
#   pcscd            14x  92_pcscd_acsccid.rules from pcsc-lite-acsccid. pcscd
#                         runs as root (no User= in pcscd.service), so this one
#                         is device-node ownership only. The CIE ACR122U path
#                         is unaffected either way -- 99-cie-acr122u.rules uses
#                         TAG+="uaccess".
#   nintendo_switch   1x  10-switch.rules, also no uaccess fallback.
#
# sysusers.d is the correct layer: systemd-sysusers runs on every boot, so the
# groups appear on EXISTING deployments too, not just fresh installs. (Creating
# them at build time instead would write the image's /etc and hit exactly the
# merge problem described above.)
install -D -m0644 /dev/stdin /usr/lib/sysusers.d/udev-rule-groups.conf <<'EOF'
# Groups referenced by GROUP= in shipped udev rules; see build_files/common.sh.
g plugdev -
g pcscd -
g nintendo_switch -
EOF
systemd-sysusers --dry-run /usr/lib/sysusers.d/udev-rule-groups.conf \
    || { echo "FATAL: udev-rule-groups sysusers snippet is malformed"; exit 1; }

# Assert we did not miss one: every GROUP= referenced by the shipped rules must
# either already exist in this image or be declared above. This is the general
# guard -- it catches the next package that lands a rule naming a group nobody
# creates, instead of us rediscovering it from journal spam months later.
missing=""
while read -r g; do
    [ -n "${g}" ] || continue
    if getent group "${g}" >/dev/null 2>&1; then continue; fi
    if grep -qE "^g[[:space:]]+${g}([[:space:]]|\$)" /usr/lib/sysusers.d/*.conf; then continue; fi
    missing="${missing} ${g}"
done < <(grep -rhoE 'GROUP[+:]?="[^"]+"' /usr/lib/udev/rules.d/ 2>/dev/null \
             | sed -E 's/.*="([^"]+)"/\1/' | sort -u)
[ -z "${missing}" ] \
    || { echo "FATAL: udev rules reference groups nothing creates:${missing}"; exit 1; }
echo "udev GROUP= targets all resolvable"

# --- Regular packages ------------------------------------------------------
# fuse (2.x) ships the setuid /usr/bin/fusermount. The base carries only fuse3
# (fusermount3) plus the fuse-libs runtime, but type-2 AppImages built with the
# old AppImageKit runtime link libfuse2 and exec "fusermount" by name -- without
# it every such AppImage (Tuta Mail, Chataigne, ...) dies with "fuse: failed to
# exec fusermount: No such file or directory / Cannot mount AppImage". It
# coexists with fuse3; both fusermount and fusermount3 are installed.
#
# freerdp ships the RDP CLIENTS. The base pulls in freerdp-libs + libwinpr only
# (as a dependency of gnome-remote-desktop), so there is no client binary at all
# until this package is added. It provides:
#     /usr/bin/wlfreerdp   NATIVE Wayland client  <- the one to use here
#     /usr/bin/xfreerdp    X11 client (runs via XWayland)
#     /usr/bin/winpr-hash, winpr-makecert
#
# NOTE for anyone looking for `sdl-freerdp`: it does NOT exist on el<N> and this
# is deliberate upstream, not an oversight in this image. The CentOS/RHEL spec
# gates the SDL client behind a RHEL check:
#     %{!?rhel:%global _with_sdl_client 1}     # freerdp.spec, c10s
# so Fedora ships /usr/bin/sdl-freerdp and RHEL/CentOS ship only the X11 and
# Wayland clients. Getting it would mean rebuilding the SRPM with
# `--with sdl_client` (its BuildRequires -- pkgconfig(sdl2), pkgconfig(SDL2_ttf)
# -- ARE satisfiable on el<N>, but pulling SDL2-devel drags in real SDL2 2.28.5,
# which Conflicts with the base's sdl2-compat). wlfreerdp is a native Wayland
# client, so it needs no SDL video-driver detour to begin with.
#
# There are no weak deps to turn on (freerdp Recommends/Suggests nothing); the
# optional features are all compile-time. The el<N> build already has ON: ALSA,
# PulseAudio, CUPS printing, USB redirection (libusb), smartcard (PCSC/PKCS11),
# Kerberos, clipboard file transfer (FUSE), Cairo, JPEG, and the Opus/GSM/LAME/
# FDK-AAC audio codecs -- i.e. everything that matters for a desktop session.
# OFF in the RHEL build (bcond-gated, would need that same SRPM rebuild):
# FFmpeg/swscale, OpenH264, OpenCL, soxr, uriparser and the AAD WebView popup.
# H.264 decode is the only user-visible one, and it costs little here: RemoteFX
# and the planar/interleaved codecs remain, so /gfx:RFX gives a fast session.
#
# xorg-x11-xauth ships /usr/bin/xauth, the ONLY thing sshd needs to set up X11
# forwarding. The base enables X11Forwarding in sshd_config but ships no xauth,
# and sshd does not warn about that at startup -- it fails per session, at
# connect time: the client prints "X11 forwarding request failed on channel 0",
# DISPLAY is left unset in the remote environment, and every remote X client
# then dies with "cannot open display". 35 kB, no interesting dependencies, and
# it is the difference between `ssh -Y workstation <x11-app>` working and not.
# (Wayland clients take the waypipe path instead -- STEP 2h in the Containerfile.)
dnf -y install --setopt=install_weak_deps=False \
    fuse \
    freerdp \
    xorg-x11-xauth \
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

# fuse2 is the whole point of the AppImage fix -- fail loudly if a future base
# starts obsoleting it in favor of fuse3 instead of silently shipping without.
[ -u /usr/bin/fusermount ] \
    || { echo "FATAL: /usr/bin/fusermount missing or not setuid after installing fuse"; exit 1; }

# sshd resolves xauth through XAuthLocation, which defaults to the compile-time
# path -- so a package that ever moved the binary would silently take X11
# forwarding down again. Assert the binary is where sshd will look for it.
command -v xauth >/dev/null \
    || { echo "FATAL: xauth not on PATH after installing xorg-x11-xauth"; exit 1; }
[ -x /usr/bin/xauth ] \
    || { echo "FATAL: /usr/bin/xauth missing -- sshd's default XAuthLocation points there, X11 forwarding would fail per session"; exit 1; }

# The NATIVE Wayland client is the whole point of adding freerdp on this desktop
# -- fail loudly rather than silently shipping an X11-only RDP client if a future
# el<N> build ever drops -DWITH_WAYLAND=ON.
[ -x /usr/bin/wlfreerdp ] \
    || { echo "FATAL: /usr/bin/wlfreerdp missing after installing freerdp (WITH_WAYLAND off?)"; exit 1; }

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
#   * inert on the el<N> 6.12.x kernels (:lts -- stock enforces the CentOS
#     6.12 kernel -- and :lts-rt) -- they lack CONFIG_NTSYNC (verified absent,
#     not backported), so the module won't exist and /dev/ntsync won't appear.
#     The package installs fine but does nothing.
#   * functional on :lts-hwe (latest-Fedora, CONFIG_NTSYNC=m), :lts-vanilla
#     and :lts-vanilla-rt (mainline >= 6.14).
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

# ===========================================================================
# ### POLKIT: drop the legacy .pkla compat shim
# ===========================================================================
# polkit-pkla-compat exists solely to evaluate legacy .pkla files under
# /etc/polkit-1 and /var/lib/polkit-1. This image ships none, and no package
# depends on it (`rpm -q --whatrequires` is empty). What it DOES do is run
# pkla-check-authorization on every admin-rule evaluation, which resolves the
# caller's uid to a name -- and gdm-greeter is a systemd DynamicUser with no
# passwd entry, so each check fails:
#   pkla-check-authorization: Invalid user `60578': No UNIX user with name 60578
# That is 83 error-level journal lines on a normal boot (270 on a slow one),
# and it is the single largest source of errors in the log.
#
# Dropping the shim removes the noise without changing authorization: modern JS
# rules in /usr/share/polkit-1/rules.d and /etc/polkit-1/rules.d are evaluated
# by polkitd itself. Guarded, because the day something DOES ship a .pkla the
# right move is to keep the shim rather than silently ignore that policy.
if find /etc/polkit-1 /var/lib/polkit-1 -name '*.pkla' 2>/dev/null | grep -q .; then
    echo "WARNING: .pkla files present -- keeping polkit-pkla-compat:"
    find /etc/polkit-1 /var/lib/polkit-1 -name '*.pkla' 2>/dev/null
elif rpm -q polkit-pkla-compat >/dev/null 2>&1; then
    dnf -y remove polkit-pkla-compat
    rpm -q polkit >/dev/null 2>&1 \
        || { echo "FATAL: removing polkit-pkla-compat also removed polkit"; exit 1; }
    test -x /usr/bin/pkexec \
        || { echo "FATAL: pkexec gone after removing polkit-pkla-compat"; exit 1; }
    echo "polkit-pkla-compat removed (no .pkla files in this image)"
else
    echo "polkit-pkla-compat not installed; nothing to do"
fi

# WORKAROUND-BEGIN: rechunker-ordering-cycle
# ===========================================================================
# ### SYSTEMD: break the rechunker-group-fix.service boot ordering cycle
# ===========================================================================
# (Section header kept INSIDE the fence so the automated dead-workaround sweep
# removes it together with the code -- see cleanup-dead-workarounds.yml.)
#
# The base bakes in /usr/lib/systemd/system/rechunker-group-fix.service (not
# rpm-owned -- written by the upstream image build) declaring BOTH:
#     After=local-fs.target
#     Before=systemd-sysusers.service
# Those two are mutually unsatisfiable on any host where local-fs.target really
# needs udev -- i.e. wherever /var, /boot/efi, ... are SEPARATE filesystems in
# /etc/fstab instead of living inside the deployment. The graph then closes:
#
#   rechunker-group-fix -> local-fs.target -> local-fs-pre.target
#       -> systemd-udevd -> systemd-sysusers -> rechunker-group-fix
#
# (systemd-udevd.service is itself After=systemd-sysusers.service.) systemd
# resolves a cycle by deleting AN ARBITRARY job from it, so which unit loses is
# a per-boot dice roll. Harmless victims (the rechunker unit itself,
# systemd-sysusers, boot-efi.mount) boot fine; when it picks local-fs-pre.target
# udev never settles -- five device units each burn a 90s timeout and /var stays
# read-only, so the machine sits with kernel messages and NO systemd output and
# looks hung. Hit live 2026-08-16 on the workstation (:lts-vanilla-rt, separate /var and
# /boot/efi LVs): three such boots in one evening, while the very same
# deployment had run 8 days straight beforehand. Nothing kernel-related --
# rolling back to the previous deployment only re-rolls the dice.
#
# Fix: delete the Before= edge. Safe, because the unit invokes `systemd-sysusers`
# itself as its own third ExecStart -- it does not need to precede
# systemd-sysusers.service, it just repairs /etc/gshadow slightly later in boot.
# After=local-fs.target is KEPT: the unit's final ExecStart
# (systemd-tmpfiles --create --remove --boot) needs /var mounted and writable.
#
# Patched in /usr rather than shipped as an /etc drop-in for two reasons: an
# image /etc write would hit the same 3-way merge problem described in the udev
# GROUP= section above, AND a drop-in physically cannot express this -- Before=
# and After= are among the few systemd list settings that an empty assignment
# does NOT reset, so the ordering has to be edited in the unit file itself.
# (Verified: a `[Unit]\nBefore=` drop-in leaves the edge intact.)
#
# Self-disabling: if upstream drops the unit or stops declaring both edges, the
# inactive marker is printed and this block can go.
RGF_UNIT=/usr/lib/systemd/system/rechunker-group-fix.service
if [ ! -f "${RGF_UNIT}" ]; then
    echo "WORKAROUND-INACTIVE: rechunker-ordering-cycle (unit no longer present in the base; block safe to delete)"
elif ! grep -qx 'Before=systemd-sysusers.service' "${RGF_UNIT}" \
        || ! grep -qx 'After=local-fs.target' "${RGF_UNIT}"; then
    echo "WORKAROUND-INACTIVE: rechunker-ordering-cycle (unit no longer declares both conflicting edges; block safe to delete)"
else
    RGF_LINES="$(wc -l < "${RGF_UNIT}")"
    RGF_EXECS="$(grep -c '^ExecStart=' "${RGF_UNIT}")"
    sed -i '/^Before=systemd-sysusers\.service$/d' "${RGF_UNIT}"

    # Assert the edit did exactly one thing and nothing else.
    [ "$(wc -l < "${RGF_UNIT}")" -eq "$((RGF_LINES - 1))" ] \
        || { echo "FATAL: expected exactly one line removed from ${RGF_UNIT}"; exit 1; }
    [ "$(grep -c '^ExecStart=' "${RGF_UNIT}")" -eq "${RGF_EXECS}" ] \
        || { echo "FATAL: sed clobbered ExecStart lines in ${RGF_UNIT}"; exit 1; }
    ! grep -qx 'Before=systemd-sysusers.service' "${RGF_UNIT}" \
        || { echo "FATAL: Before=systemd-sysusers.service still present in ${RGF_UNIT}"; exit 1; }
    grep -qx 'After=local-fs.target' "${RGF_UNIT}" \
        || { echo "FATAL: After=local-fs.target vanished from ${RGF_UNIT}; its tmpfiles call needs /var"; exit 1; }
    echo "rechunker-group-fix.service: dropped Before=systemd-sysusers.service (boot ordering cycle)"
fi
# WORKAROUND-END: rechunker-ordering-cycle

dnf clean all
echo "=== common.sh done ==="
