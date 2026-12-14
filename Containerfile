# syntax=docker/dockerfile:1
#
# Custom Bluefin DX bootc image for napanto -- ONE Containerfile, FIVE variants.
#
# A single, centralized set of "additions" (packages + observability tools +
# ntsync autoload + CIE/Thrustmaster udev rules + the dx developer overlay + a
# rebuilt OpenZFS + the hid-tmff2 FFB kmod + a from-source waypipe for remote
# Wayland apps) is applied to every variant via build_files/. The ONLY thing
# that differs per variant is the kernel handling, passed in as build args:
#
#   BASE_IMAGE      the Bluefin LTS base to build on: ghcr.io/ublue-os/bluefin:lts,
#                   CentOS Stream 10 with the CentOS kernel and GNOME 50. From
#                   2026-07 to 2026-12 this was projectbluefin/bluefin-lts; that
#                   repo was archived on 2026-10-24 (LTS stays in ublue-os) and its
#                   last image is of 2026-10-11. The base carries no developer
#                   tools; build_files/dx.sh adds them.
#                   NOTE: the workflow resolves the tag to an amd64 digest at build
#                   time (see build.yml "Resolve base").
#   KERNEL_FLAVOR   how build_files/kernel.sh treats the kernel + the
#                   kernel-coupled userspace (perf/kernel-tools/...).
#
#   Tag                | KERNEL_FLAVOR | ZFS_REQUIRE
#   -------------------|---------------|------------
#   :lts               | stock         | 1
#   :lts-rt            | rt-el10       | 0
#   :lts-hwe           | hwe           | 0
#   :lts-vanilla       | vanilla       | 0
#   :lts-vanilla-rt    | vanilla-rt    | 0
#
# ZFS_REQUIRE=1 turns a failed ZFS (re)build into a hard FATAL (variants we expect
# ZFS on); 0 feasibility-gates it (rt / vanilla-mainline kernels may legitimately
# have no supported OpenZFS or break PREEMPT_RT -> build stays green without zfs).
#
# Build, e.g.:
#   podman build \
#     --build-arg BASE_IMAGE=ghcr.io/ublue-os/bluefin:lts \
#     --build-arg KERNEL_FLAVOR=stock \
#     --build-arg ZFS_REQUIRE=1 \
#     -t ghcr.io/napanto/bluefin-dx-custom:lts .

ARG BASE_IMAGE=ghcr.io/ublue-os/bluefin:lts

# ============================================================================
# ### STAGE: waypipe-build -- compile waypipe, ship only the binary
# ============================================================================
# CentOS Stream <N> appstream is stuck on waypipe 0.8.6, which predates the
# 0.9 wire-protocol version negotiation and therefore CANNOT talk to a modern
# client -- and it fails SILENTLY (the remote command just runs with
# WAYLAND_DISPLAY unset, nothing logged). So we build a current one from source.
#
# It gets its own stage because the build needs the whole Rust toolchain plus
# clang-libs (which drags gcc-toolset-15-gcc-c++ into /opt) -- roughly a
# gigabyte of build-only packages that have no business in a desktop image. The
# final stage COPYs exactly one file out of here. Everything else is discarded.
#
# FROM ${BASE_IMAGE}, not a plain centos:stream10: the binary must link against
# the SAME glibc the final image runs (2.39 today), and the base is already
# pulled, so the stage costs no extra download. The version rule ("stay
# wire-compatible with the CLIENT's waypipe") lives in build_files/waypipe.sh --
# read it before bumping.
FROM ${BASE_IMAGE} AS waypipe-build
# All of build_files, not only waypipe.sh: the prebuilt key covers every script.
COPY build_files/ /tmp/build_files/
# The base ships an EMPTY /var; see the /var note in the final stage.
RUN install -d -m0700 /var/roothome && install -d -m1777 /var/tmp
RUN --mount=type=cache,target=/var/cache/dnf \
    chmod +x /tmp/build_files/waypipe.sh && /tmp/build_files/waypipe.sh

# ============================================================================
# ### FINAL IMAGE
# ============================================================================
FROM ${BASE_IMAGE}

# KERNEL_FLAVOR: stock | hwe | rt-el10 | vanilla | vanilla-rt
ARG KERNEL_FLAVOR=stock
ENV KERNEL_FLAVOR=${KERNEL_FLAVOR}

# ============================================================================
# ### /opt FIX (build-time)
# ============================================================================
# On these bases /opt is a symlink to /var/opt (writable at runtime). Some
# packages (e.g. bcc/clang -> gcc-toolset-15) extract files under /opt/rh/... at
# BUILD time, which fails through the symlink. Replace /opt with a real dir so
# dnf can populate it; bootc re-applies /var/opt on deploy, so this is build-only.
RUN if [ -L /opt ]; then rm -f /opt && mkdir -p /opt; fi

# ### /var (build-time): the base ships it EMPTY, as a bootc image should. But
# /root is a link to /var/roothome and dracut works in /var/tmp, so without these
# two directories cargo, git and dracut fail during the build. On a host,
# systemd-tmpfiles creates them; the finalize step empties them again.
RUN install -d -m0700 /var/roothome && install -d -m1777 /var/tmp

# Bring in the centralized build scripts and the udev rules used by all variants.
COPY build_files/ /tmp/build_files/
COPY files/udev/99-thrustmaster-wheel-perms.rules /usr/lib/udev/rules.d/99-thrustmaster-wheel-perms.rules
COPY files/udev/99-thrustmaster-uaccess.rules     /usr/lib/udev/rules.d/99-thrustmaster-uaccess.rules
COPY files/udev/99-cie-acr122u.rules              /usr/lib/udev/rules.d/99-cie-acr122u.rules
COPY files/udev/70-vr-reverb-g2.rules             /usr/lib/udev/rules.d/70-vr-reverb-g2.rules
COPY files/udev/99-thrustmaster.rules             /usr/lib/udev/rules.d/99-thrustmaster.rules

# VR (HP Reverb G2 / Monado): the `ujust vr-setup` recipe (60-custom.just is the
# ublue-blessed auto-imported hook) and the vr-run/vr-start/vr-stop helpers.
# /usr/local is a symlink to runtime-writable /var/usrlocal on bootc, so these
# land in /usr/bin. (The 70-vr-reverb-g2.rules udev access rule is COPY'd above.)
COPY files/just/60-custom.just                    /usr/share/ublue-os/just/60-custom.just
COPY --chmod=0755 files/bin/vr-run                /usr/bin/vr-run
COPY --chmod=0755 files/bin/vr-start              /usr/bin/vr-start
COPY --chmod=0755 files/bin/vr-stop               /usr/bin/vr-stop

# ============================================================================
# STEP 1: KERNEL -- set the FINAL kernel + matching -devel + aligned userspace.
# Must run FIRST so common.sh and hid-tmff2.sh act on the final kernel.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    chmod +x /tmp/build_files/*.sh && /tmp/build_files/kernel.sh

# ============================================================================
# STEP 2: COMMON -- the shared additions (packages + extra tools + ntsync + CIE).
# Installs `schedtool` (the runtime dep of schedtoold below), among others.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/common.sh

# ============================================================================
# STEP 2a: DX OVERLAY -- replicate the discontinued upstream -dx layer (VS Code,
# docker-ce, libvirt/KVM + ublue workarounds, cockpit, podman/docker sockets).
# The base is the plain (non-dx) image; upstream's `ujust devmode` is
# runtime-only (groups/brew/Lima) and does NOT bake these packages in. The two
# dx system files (VS Code skel settings + the docker-group privileged-setup
# hook) are COPY'd here, verbatim from upstream's dx overrides.
# ============================================================================
COPY files/dx/Code-User-settings.json /etc/skel/.config/Code/User/settings.json
COPY --chmod=0755 files/dx/20-dx.sh   /usr/share/ublue-os/privileged-setup.hooks.d/20-dx.sh
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/dx.sh

# ============================================================================
# STEP 2b: SCHEDTOOLD -- build the kernel-independent userspace schedtoold daemon
# from source (binary -> /usr/local/bin, unit -> /usr/lib/systemd/system DISABLED,
# example config -> /usr/share/schedtoold). Runs for ALL variants; placed after
# common.sh because schedtoold shells out to the `schedtool` it installs.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/schedtoold.sh

# ============================================================================
# STEP 2c: HPLIP PLUG-IN -- install HP's proprietary SANE scan backends so the
# `hpaio` backend works for plugin-gated devices (the Color LaserJet M181fw).
# Without it hpaio dies in plug-in init with a misleading "Error during device
# I/O" before ever contacting the printer. Kernel-independent, so it runs for
# every variant; placed after common.sh purely to keep the userspace steps
# together. sane-airscan (in the base) remains the primary scan path -- this
# only adds Lineart + the 100dpi step. See the script header for the full why.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/hplip-plugin.sh

# ============================================================================
# STEP 2d: GNOME REMOTE DESKTOP -- rebuild grd from Fedora sources so its MAJOR
# matches the base's GDM. The base takes gdm/mutter/gnome-shell from the
# c10s-gnome-50 COPR (and versionlocks them there) but leaves
# gnome-remote-desktop on whatever CentOS AppStream ships (49.3), and the RDP
# "Remote Login" handover breaks across that major: grd 49 calls GDM's
# CreateRemoteDisplay passing the remote id as an object path "(o)" while gdm 50
# expects an options dict "a{sv}", so GDM refuses, grd aborts the handover, and
# EVERY RDP login dies right after the capabilities exchange (the client reports
# the cancellation as ERRINFO_LOGOFF_BY_USER). Also applies
# build_files/patches/grd-*.patch (late RDP scale; Remote Login sessions that
# never re-attach after the --system daemon restarts), so it keeps rebuilding
# after grd's major catches up with gdm's until upstream has those fixes.
# Kernel-independent. Full story in the script header.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/gnome-remote-desktop.sh

# ============================================================================
# STEP 2e: AMD VAAPI -- el<N> ships NO VA driver at all (appstream/crb/epel,
# negativo17 and RPM Fusion EL10 have none, and the distro's own libgallium is
# built without the VA state tracker), so /usr/lib64/dri has no *_drv_video.so
# and every VAAPI consumer silently falls back to software. gnome-remote-desktop
# in particular logs "Did not initialize VAAPI" and encodes RemoteFX progressive
# on the CPU while the client is advertising H264 AVC444. AMD's repo.radeon.com
# stack is built FOR el<N> (right glibc, own LLVM) and installs under
# /opt/amdgpu, leaving the system mesa alone. Kernel-independent; benefits every
# VAAPI consumer, not just RDP. See the script header for why the Fedora
# freeworld and AlmaLinux packages cannot work here.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/amdgpu-vaapi.sh

# ============================================================================
# STEP 2f: GNOME ROUNDED BLUR -- build the `gi://Blur` helper library
# (kancko/gnome-rounded-blur) that Blur my Shell needs for ROUNDED dynamic blur.
# The extension is in the base but the library is not packaged for el<N> (its
# COPR is fedora-44/rawhide only), and because it links mutter's clutter+cogl it
# is valid ONLY for the mutter it was compiled against -- upstream tells you to
# reinstall it by hand after every mutter update. Building it HERE, after the
# base's GNOME 50 COPR packages are pinned, makes that automatic: each nightly
# ships a library built against its own mutter. Packaged as an RPM so rpm owns
# the files and the ELF dep on libmutter-clutter-<API>.so.0 turns a future
# mutter-major skew into a loud error instead of a silent "gi://Blur not found".
# Kernel-independent; placed with the other userspace steps.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/gnome-rounded-blur.sh

# ============================================================================
# STEP 2g: UUPD FLATPAK WRAPPER -- uupd's Flatpak module is disabled and its
# work done by /usr/libexec/uupd-flatpak-wrapper, because the stock module ends
# nights in "Some System Updates Failed" for three reasons that are not broken
# updates: (1) it maps logind's UIDs back to names with a cgo-less os/user that
# reads only /etc/passwd, so GDM 50's dynamic systemd-userdb greeter fails the
# lookup (adding it to /etc/passwd does NOT work: GDM then allocates the next
# suffixed name); (2) a vendor rolling a remote BACK (GeForceNOW, 2026-10) makes
# flatpak refuse the downgrade, and --noninteractive aborts the whole system
# transaction on that first error, leaving every ref behind it un-updated;
# (3) the per-user step lacks --user and re-tries system refs it may not deploy.
# The wrapper updates only users `getent -s files passwd` resolves, follows a
# rollback down to the remote's head for FOLLOW_ROLLBACKS remotes (GeForceNOW) or
# holds the ref for that run with `flatpak mask` elsewhere, then goes again, and
# passes --user. Kernel-independent and always applied. Full story in the script
# header.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/uupd-flatpak.sh

# ============================================================================
# STEP 2h: WAYPIPE -- take the binary built in the waypipe-build stage above.
# ============================================================================
# Wayland's "ssh -X": the client runs `waypipe ssh <host> <app>` and the remote
# app's surfaces come back over the ssh channel. It only works if BOTH ends
# speak a compatible wire protocol, and the el<N> package (0.8.6) does not --
# see the stage header and build_files/waypipe.sh for the full why.
#
# The verification below runs against the FINAL image on purpose: a glibc or
# soname skew between the build stage and the runtime is exactly the class of
# breakage a COPY --from can introduce, and `ldd` is where it shows up. lz4 and
# zstd are linked (and in the base); libgbm is dlopen()ed via bindgen's
# --dynamic-loading, so it must NOT appear here.
COPY --from=waypipe-build /usr/bin/waypipe /usr/bin/waypipe
RUN set -eux; \
    test -x /usr/bin/waypipe; \
    if ldd /usr/bin/waypipe | grep -q 'not found'; then \
        echo "FATAL: /usr/bin/waypipe has unresolved shared libraries in the final image"; \
        ldd /usr/bin/waypipe; exit 1; \
    fi; \
    /usr/bin/waypipe --version

# ============================================================================
# STEP 2i: STRONGSWAN -- rebuild the repos' (EPEL's) strongSwan with
# build_files/patches/strongswan-*.patch and install it + charon-nm, so
# NetworkManager can drive a FortiGate IKEv2 VPN: a gateway
# that authenticates itself with a group PSK and the user with EAP-TTLS/PAP
# (FortiClient eap_method=2, LDAP users). Stock strongSwan has no TTLS inner
# PAP, and its charon-nm can neither pair an EAP client with a PSK gateway nor
# leave routing to NM. The two files below register charon-nm with NM (EPEL has
# no NetworkManager-strongswan) and switch the patched behaviour on for
# charon-nm. The profile with the secrets is host state, never in the image.
# Kernel-independent. Full story in the script header.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/strongswan.sh
COPY files/nm/nm-strongswan-service.name        /usr/lib/NetworkManager/VPN/nm-strongswan-service.name
COPY files/strongswan/charon-nm-fortigate.conf   /etc/strongswan/strongswan.d/charon-nm-fortigate.conf

# ============================================================================
# STEP 3: KERNEL POST -- per-flavor fix-ups that must run AFTER common.sh.
# (hwe/vanilla*: give the Fedora perf its own private Fedora libLLVM so it actually
#  runs; the system llvm-libs, and with it Mesa and bcc, stays el<N>. No-op for
#  stock/rt-el10, which use the el<N> perf + el<N> llvm.)
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/kernel_post.sh

# ============================================================================
# STEP 4: ZFS -- rebuild OpenZFS (kmod + matching userspace) from source against
# the now-final kernel-devel, so ZFS works on the kernel-swapped variants too.
# stock keeps the base kmod-zfs (kernel untouched). Feasibility-gated: if ZFS
# genuinely can't build for a variant's kernel it is left absent (build stays
# green) rather than faked -- unless ZFS_REQUIRE=1 (set per-variant in CI for the
# variants we expect to work).
# ============================================================================
ARG ZFS_REQUIRE=0
ENV ZFS_REQUIRE=${ZFS_REQUIRE}
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/zfs.sh

# ============================================================================
# STEP 5: hid-tmff2 -- build the FFB kmod against the now-final kernel-devel.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/hid-tmff2.sh

# ============================================================================
# STEP 6: drm-sched kthread submission backend (vanilla* only) -- rebuild
# gpu-sched.ko + amdgpu.ko with the opt-in RT `amdgpu.submit_kthread` patches so
# GPU submission runs on SCHED_FIFO "sub:<ring>" kthreads (VR latency). No-op for
# stock/hwe/rt-el10. Must run AFTER hid-tmff2 -- it transiently patches the
# kernel-devel headers (restored on exit), so keep it last among kmod steps.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/drm-sched-kthread.sh

# ============================================================================
# ### FINALIZE
# ============================================================================
# Tidy build-time logs/caches (quiets the bootc-lint var-log warning) and drop
# the build scripts, then validate the final image.
RUN rm -rf /tmp/build_files && \
    rm -f /var/log/dnf*.log /var/log/hawkey.log /var/log/dnf.librepo.log 2>/dev/null; \
    rm -rf /var/cache/dnf /var/lib/dnf/repos /var/lib/dnf/history.sqlite* 2>/dev/null; \
    true

# An image must ship an EMPTY machine-id, or every machine installed from it gets
# the same one. The base fills it by accident since lts.20261203 (ublue-os/
# bluefin-lts#2341), and any systemd update in our own steps would do it too.
RUN : > /etc/machine-id

# /var belongs to the host: bootc copies the image's /var only on a first install
# and never updates it, so nothing there can be relied on (bootc lint warns too).
# /var/tmp itself stays: systemd-oomd starts before systemd-tmpfiles on a first boot
# and fails without it.
RUN rm -rf /var/roothome && find /var/tmp -mindepth 1 -delete

RUN bootc container lint

# ============================================================================
# ### OCI LABELS
# ============================================================================
# MUST be last: labels are inherited from the base unless we override them, and
# `bootc status` renders "Version: <image.version> (<image.created>)" from these.
# Without this block both come straight from the base image,
# so `bootc status` reported the BASE's build stamp (e.g. "10 (2026-06-29...)")
# for an image actually built 2026-08-18, and image.revision pointed at
# upstream's commit rather than ours -- useless for answering "does the running
# image contain fix X?". The real build time was only visible in the manifest's
# own Created field (skopeo inspect), never in bootc status.
#
# Defaults keep a plain `podman build` (no --build-arg) working and make an
# unstamped local build obvious rather than silently claiming to be a release.
ARG BUILD_DATE=1970-01-01T00:00:00Z
ARG IMAGE_VERSION=dev
ARG SOURCE_COMMIT=unknown
# Which upstream base this image was built on. Read back by the NEXT build's
# base-regression guard (build.yml, "Resolve base"): upstream re-points
# stable/lts/10 non-monotonically, and without this we silently walked a month
# backwards on 2026-08-18. Not an OCI standard key, hence the dev.napanto prefix.
ARG BASE_CREATED=unknown
ARG BASE_REF=unknown
LABEL dev.napanto.base.created="${BASE_CREATED}" \
      dev.napanto.base.ref="${BASE_REF}"
LABEL org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${SOURCE_COMMIT}" \
      org.opencontainers.image.source="https://github.com/napanto/bluefin-dx-custom" \
      org.opencontainers.image.description="Custom Bluefin DX bootc image (${KERNEL_FLAVOR} kernel flavor)"
