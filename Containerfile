# syntax=docker/dockerfile:1
#
# Custom Bluefin DX (lts-hwe) bootc image for napanto.
#
# Base = ghcr.io/ublue-os/bluefin-dx:lts-hwe
#   - userspace: CentOS Stream 10 (el10, dnf4 + dnf-plugins-core/COPR)
#   - kernel:    Fedora 43 HWE kernel (e.g. 6.19.14-101.fc43) grafted on top
#
# This image does two things:
#   1. Layers a fixed set of packages (see ### PACKAGES below).
#   2. Fixes a kernel/userspace version-skew bug (see ### BUG FIX below):
#      upstream leaves kernel-version-coupled tools (perf, kernel-tools, ...)
#      at the el10 6.12.0-228 baseline, mismatched with the fc43 kernel. We
#      swap them for the EXACT fc43 builds that match the running kernel.
#
# The kernel version is DERIVED at build time (never hardcoded), so every
# rebuild against an updated upstream base automatically tracks the new kernel.

FROM ghcr.io/ublue-os/bluefin-dx:lts-hwe

# ============================================================================
# ### /opt FIX (build-time)
# ============================================================================
# On this base /opt is a symlink to /var/opt (so it is writable at runtime).
# Some packages (e.g. bcc/clang -> gcc-toolset-15) extract files under
# /opt/rh/... at BUILD time, which fails through the symlink ("mkdir failed -
# File exists"). Replace /opt with a real directory so dnf can populate it.
# bootc re-applies the /var/opt arrangement on deploy, so this is build-only.
RUN if [ -L /opt ]; then rm -f /opt && mkdir -p /opt; fi

# ============================================================================
# ### PACKAGES  -- edit this block to change what gets layered into the image
# ============================================================================
# Notes:
#   * Base uses dnf4 ("dnf"), NOT dnf5. The COPR plugin ("dnf copr") is present.
#   * perf is intentionally NOT installed here -- the BUG FIX section below
#     installs the fc43 perf that matches the kernel. Do not add perf here or
#     you will get the mismatched el10 perf back.
#   * fido2-tools is intentionally NOT installed (moved to Homebrew).
RUN --mount=type=cache,target=/var/cache/dnf \
    set -euxo pipefail && \
    # --- COPR: ACS smartcard reader driver (CIE) ----------------------------
    # Enable the COPR only for this install, then disable so it does not end up
    # enabled on the final image.
    dnf -y copr enable acshk/acsccid && \
    dnf -y install --setopt=install_weak_deps=False \
        pcsc-lite-acsccid && \
    dnf -y copr disable acshk/acsccid && \
    # --- Regular packages ---------------------------------------------------
    dnf -y install --setopt=install_weak_deps=False \
        pam-u2f              `# Yubikey / U2F PAM module` \
        linuxconsoletools    `# Thrustmaster T300 wheel udev rules/tools` \
        \
        `# --- profiling / observability suite (perf handled in BUG FIX, NOT here) ---` \
        sysprof \
        bpftrace \
        bcc \
        bcc-tools \
        trace-cmd \
        numactl \
        sysstat              `# sar / iostat / mpstat / pidstat` \
        iproute              `# ip / ss / tc -- Fedora name for "iproute2"; already in base, explicit` \
        util-linux           `# lscpu / lsblk / dmesg / ...; already in base, explicit` \
        \
        `# --- native GUI apps that work poorly as flatpaks ---` \
        wireshark            `# Qt GUI + tshark/dumpcap; needs host raw-capture privs` \
        \
        `# gparted is NOT packaged for el10/EPEL10; using base gnome-disk-utility` \
        `# (Disks) for partitioning. kde-partitionmanager is the native GParted-` \
        `# equivalent in el10 appstream if a full editor is ever wanted.` \
        \
        `# libseccomp: likely already in base; uncomment if needed (Steam)` \
        `# libseccomp` \
    && \
    dnf clean all

# ============================================================================
# ### BUG FIX -- kernel/userspace version skew (perf & kernel-tools)
# ============================================================================
# To DISABLE this fix, comment out / delete this whole RUN step.
#
# Problem: upstream grafts an fc43 kernel onto an el10 base but leaves the
# kernel-version-coupled userspace tools at the el10 6.12.0-228 baseline:
#   perf (missing), python3-perf, kernel-tools, kernel-tools-libs, libperf,
#   kernel-headers -> all el10, mismatched with the fc43 kernel.
#
# Fix: derive KVER from the installed kernel-core, then install the EXACT
# matching fc43 builds. The version-locked RPMs (perf/python3-perf/kernel-tools
# /kernel-tools-libs/libperf) come from Fedora Koji at the precise NEVRA; the
# fc43 perf links libLLVM.so.21.1 with the LLVM_21.1 symbol set (which includes
# targets el10's LLVM omits, e.g. XCore), so we also pull the fc43 llvm-libs
# (+ llvm-filesystem) -- this is the ONE non-kernel pin and it does NOT trigger
# a glibc cascade (fc43 llvm-libs only needs <= GLIBC_2.38, el10 has 2.39).
#
# If the exact matching RPMs cannot be fetched, the build FAILS LOUDLY rather
# than silently shipping a mismatched perf.
#
# Decoupled tooling left ALONE on purpose:
#   * kernel-headers is its own SRPM (tracks linux headers, not the kernel
#     build); we still bump it to the current fc43 build for consistency.
#   * bpftool / libbpf / libtraceevent are their own SRPMs and el10 already
#     ships NEWER builds than fc43 -- replacing them would be a downgrade, so
#     we leave them. (Uncomment in the script below if you ever want fc43.)
RUN --mount=type=cache,target=/var/cache/dnf \
    set -euxo pipefail && \
    KVER="$(rpm -q --qf '%{VERSION}-%{RELEASE}' kernel-core)" && \
    KVER_V="$(rpm -q --qf '%{VERSION}' kernel-core)" && \
    KVER_R="$(rpm -q --qf '%{RELEASE}' kernel-core)" && \
    ARCH="$(rpm -E '%{_arch}')" && \
    echo "Bug-fix: aligning perf/kernel-tools to kernel NEVRA ${KVER} (${ARCH})" && \
    test "${KVER_R##*.}" = "fc43" || { echo "FATAL: kernel is not fc43 (${KVER}); review the bug-fix pin before continuing"; exit 1; } && \
    \
    WORK="$(mktemp -d)" && cd "${WORK}" && \
    KOJI="https://kojipkgs.fedoraproject.org/packages/kernel/${KVER_V}/${KVER_R}/${ARCH}" && \
    # --- Fetch the EXACT-NEVRA kernel-coupled RPMs from Koji -----------------
    for pkg in perf python3-perf kernel-tools kernel-tools-libs libperf; do \
        f="${pkg}-${KVER}.${ARCH}.rpm"; \
        echo "Fetching ${KOJI}/${f}"; \
        curl -fsSL --retry 3 -o "${f}" "${KOJI}/${f}" \
            || { echo "FATAL: cannot fetch ${pkg}-${KVER} from Koji (${KOJI}/${f})"; exit 1; }; \
        got="$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "${f}")"; \
        test "${got}" = "${KVER}" \
            || { echo "FATAL: ${pkg} NEVRA mismatch: got ${got}, want ${KVER}"; exit 1; }; \
    done && \
    \
    # --- Temporary fc43 repo (disabled by default) for the few fc43 helpers --
    # Used ONLY to download llvm-libs/llvm-filesystem/kernel-headers; kept
    # disabled during install so dnf never resolves the el10 base against fc43
    # (no glibc/python cascade).
    FED="https://dl.fedoraproject.org/pub/fedora/linux" && \
    printf '%s\n' \
      '[f43fix]' 'name=f43fix' "baseurl=${FED}/releases/43/Everything/${ARCH}/os/" 'enabled=0' 'gpgcheck=0' \
      '[f43fix-updates]' 'name=f43fix-updates' "baseurl=${FED}/updates/43/Everything/${ARCH}/" 'enabled=0' 'gpgcheck=0' \
      > /etc/yum.repos.d/_f43fix.repo && \
    dnf download -y --nogpgcheck --arch="${ARCH},noarch" \
        --disablerepo='*' --enablerepo='f43fix*' \
        llvm-libs llvm-filesystem kernel-headers \
        `# bpftool libbpf libtraceevent  # el10 ships newer; leave them` \
        || { echo "FATAL: cannot download fc43 llvm-libs/kernel-headers"; exit 1; } && \
    \
    # --- STEP 1: dnf-install the deps that resolve cleanly ------------------
    # libpfm comes from el10 (perf needs libpfm.so.4); fc43 llvm-libs replaces
    # the el10 llvm-libs (this is what makes the fc43 perf actually run).
    dnf -y install --setopt=install_weak_deps=False libpfm && \
    dnf -y install --setopt=install_weak_deps=False --allowerasing \
        ./llvm-libs-*.fc43.${ARCH}.rpm \
        ./llvm-filesystem-*.fc43.${ARCH}.rpm && \
    \
    # --- STEP 2: swap in the kernel-coupled fc43 RPMs -----------------------
    # rpm -Uvh --nodeps --force: these RPMs' only unmet "dep" on el10 is the
    # bogus virtual provide filesystem(unmerged-sbin-symlinks) (el10 is already
    # merged-usr, so it is physically satisfied); libpfm is already installed
    # above. --force lets kernel-headers move across the el10->fc43 line.
    rpm -Uvh --nodeps --force \
        ./perf-${KVER}.${ARCH}.rpm \
        ./python3-perf-${KVER}.${ARCH}.rpm \
        ./libperf-${KVER}.${ARCH}.rpm \
        ./kernel-tools-${KVER}.${ARCH}.rpm \
        ./kernel-tools-libs-${KVER}.${ARCH}.rpm \
        ./kernel-headers-*.fc43.${ARCH}.rpm && \
    \
    # --- Verify the swap actually took (fail loudly otherwise) --------------
    for p in perf python3-perf kernel-tools kernel-tools-libs libperf; do \
        v="$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$p")"; \
        test "${v}" = "${KVER}" \
            || { echo "FATAL: ${p} is ${v}, expected ${KVER} after fix"; exit 1; }; \
    done && \
    perf --version | grep -q "${KVER}" \
        || { echo "FATAL: 'perf --version' does not report ${KVER}"; exit 1; } && \
    echo "Bug-fix OK: perf/kernel-tools now match kernel ${KVER}" && \
    \
    # --- Cleanup ------------------------------------------------------------
    rm -f /etc/yum.repos.d/_f43fix.repo && \
    cd / && rm -rf "${WORK}" && \
    dnf clean all

# ============================================================================
# ### KERNEL MODULE: hid-tmff2 (Thrustmaster T300RS force feedback)
# ============================================================================
# Adds the out-of-tree hid-tmff2 FFB driver (product: hid-tmff-new.ko, registers
# a HID driver named "tmff2"; lsmod shows hid_tmff_new) so the T300RS gets force
# feedback. This replaces a host-side hack that self-compiled the module into
# /var and insmod'd it with a chcon dance -- shipping it in the image lets it
# autoload cleanly with the right SELinux context.
#
# Architecture: we KEEP the in-tree hid_thrustmaster driver (it performs the
# 044f:b65d -> b66e game-mode init handshake) and only ADD hid-tmff-new to drive
# FFB on the resulting b66e game-mode device. We do NOT blacklist anything, and
# we deliberately do NOT build/install the hid-tminit submodule (loading it would
# race the in-tree driver).
#
# Built from source against the in-image kernel-devel, NOT via akmods: the el10
# base lacks the akmods/kmodtool/rpmbuild toolchain, and a prebuilt kmod would
# need an exact vermagic match to the grafted fc43 HWE kernel. Compiling here
# against /usr/src/kernels/$KVER guarantees the vermagic matches every rebuild.
#
# The udev rules below ship in /usr/lib/udev/rules.d (image-owned, NOT /etc):
#   * 99-thrustmaster.rules            -- deadzone/jscal (from the clone; needs
#                                         linuxconsoletools, layered in PACKAGES)
#   * 99-thrustmaster-wheel-perms.rules-- Oversteer perms (chmod 666 the tmff2
#                                         sysfs tuning attrs; from files/udev)
#   * 99-thrustmaster-uaccess.rules    -- hidraw uaccess for Proton/Steam Input
#                                         (from files/udev)
COPY files/udev/99-thrustmaster-wheel-perms.rules /usr/lib/udev/rules.d/99-thrustmaster-wheel-perms.rules
COPY files/udev/99-thrustmaster-uaccess.rules     /usr/lib/udev/rules.d/99-thrustmaster-uaccess.rules
RUN --mount=type=cache,target=/var/cache/dnf \
    set -euxo pipefail && \
    KVER="$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}' kernel-core)" && \
    echo "Building hid-tmff2 against kernel ${KVER}" && \
    test -d "/usr/src/kernels/${KVER}" \
        || { echo "FATAL: kernel-devel tree /usr/src/kernels/${KVER} missing"; exit 1; } && \
    # Build deps (gcc/make are already in the base). git-core to clone,
    # elfutils-libelf-devel for the module build. No weak deps.
    dnf -y install --setopt=install_weak_deps=False git-core elfutils-libelf-devel && \
    \
    WORK="$(mktemp -d)" && cd "${WORK}" && \
    git clone --recurse-submodules --depth 1 \
        https://github.com/Kimplul/hid-tmff2.git && \
    cd hid-tmff2 && \
    # Build ONLY the FFB driver (hid-tmff-new.ko); do NOT touch the hid-tminit
    # submodule modules.
    make -C . KDIR="/usr/src/kernels/${KVER}" && \
    test -f hid-tmff-new.ko \
        || { echo "FATAL: hid-tmff-new.ko did not build"; exit 1; } && \
    \
    # Verify the module's vermagic matches the kernel before installing.
    VM="$(modinfo -F vermagic ./hid-tmff-new.ko | awk '{print $1}')" && \
    test "${VM}" = "${KVER}" \
        || { echo "FATAL: hid-tmff-new.ko vermagic ${VM} != kernel ${KVER}"; exit 1; } && \
    modinfo ./hid-tmff-new.ko | grep -qi 'B66E' \
        || { echo "FATAL: hid-tmff-new.ko missing the 044f:b66e alias"; exit 1; } && \
    \
    # Install ONLY hid-tmff-new.ko into the kernel's extra/ tree, run depmod so
    # it resolves, and add a modules-load.d drop-in so it loads at boot and is
    # ready to claim the b66e game-mode device.
    install -D -m0644 ./hid-tmff-new.ko \
        "/usr/lib/modules/${KVER}/extra/hid-tmff2/hid-tmff-new.ko" && \
    depmod "${KVER}" && \
    printf '%s\n' 'hid-tmff-new' > /usr/lib/modules-load.d/hid-tmff2.conf && \
    \
    # Ship the deadzone/jscal rule straight from the clone.
    install -D -m0644 ./udev/99-thrustmaster.rules \
        /usr/lib/udev/rules.d/99-thrustmaster.rules && \
    \
    echo "hid-tmff2 OK: installed hid-tmff-new.ko (vermagic ${VM}) + 3 udev rules" && \
    cd / && rm -rf "${WORK}" && \
    dnf clean all

# ============================================================================
# ### UDEV: CIE ACR122U smart-card reader
# ============================================================================
# Ships the ACS ACR122U (072f:2200) udev rule in /usr/lib (image-owned, NOT
# /etc): disables USB autosuspend (the reader wedges pcscd/CCID on resume) and
# grants the local user uaccess so cie-usbreset can recover it without root.
# Pairs with pcsc-lite-acsccid layered in PACKAGES.
COPY files/udev/99-cie-acr122u.rules /usr/lib/udev/rules.d/99-cie-acr122u.rules

# ============================================================================
# ### EXTRA TOOLS (Fedora-only): nicstat, tiptop
# ============================================================================
# nicstat and tiptop are NOT packaged for el10/EPEL10, but exist in Fedora 43
# (nicstat-1.95, tiptop-2.3.2) with el10-satisfiable runtime deps (glibc,
# libncurses.so.6, libpfm). Download the fc43 RPMs and install them, resolving
# deps from the el10 base (the fc43 repo stays disabled during install, so no
# fc43 dep cascade). Fails loudly if a dep can't be satisfied.
# NOTE: like the BUG FIX, this depends on Fedora keeping these builds available.
RUN --mount=type=cache,target=/var/cache/dnf \
    set -euxo pipefail && \
    ARCH="$(rpm -E '%{_arch}')" && \
    FED="https://dl.fedoraproject.org/pub/fedora/linux" && \
    printf '%s\n' \
      '[f43extra]' 'name=f43extra' "baseurl=${FED}/releases/43/Everything/${ARCH}/os/" 'enabled=0' 'gpgcheck=0' \
      '[f43extra-updates]' 'name=f43extra-updates' "baseurl=${FED}/updates/43/Everything/${ARCH}/" 'enabled=0' 'gpgcheck=0' \
      > /etc/yum.repos.d/_f43extra.repo && \
    WORK="$(mktemp -d)" && cd "${WORK}" && \
    dnf download -y --nogpgcheck --arch="${ARCH},noarch" \
        --disablerepo='*' --enablerepo='f43extra*' nicstat tiptop \
        || { echo "FATAL: cannot download nicstat/tiptop from Fedora 43"; exit 1; } && \
    # Install the fc43 binaries; deps resolve from the el10 base (f43extra stays
    # disabled), so there is no fc43 cascade.
    dnf -y install --setopt=install_weak_deps=False ./nicstat-*.rpm ./tiptop-*.rpm && \
    command -v nicstat >/dev/null && command -v tiptop >/dev/null \
        || { echo "FATAL: nicstat/tiptop not on PATH after install"; exit 1; } && \
    rm -f /etc/yum.repos.d/_f43extra.repo && \
    cd / && rm -rf "${WORK}" && \
    dnf clean all

# ============================================================================
# ### FINALIZE
# ============================================================================
# Tidy up build-time logs so they don't ship in the image (quiets the
# bootc-lint var-log warning), then validate the final image.
RUN rm -f /var/log/dnf*.log /var/log/hawkey.log /var/log/dnf.librepo.log 2>/dev/null; \
    rm -rf /var/cache/dnf /var/lib/dnf/repos /var/lib/dnf/history.sqlite* 2>/dev/null; \
    true

# Validate the final image (bootc container lint). Available in ublue bases.
RUN bootc container lint
