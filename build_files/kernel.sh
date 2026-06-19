#!/usr/bin/env bash
#
# kernel.sh -- per-variant kernel + kernel-coupled-userspace handling.
#
# Runs FIRST in the build, before common.sh and hid-tmff2.sh, so that by the
# time the FFB kmod is built the FINAL kernel and its matching kernel-devel are
# already in place at /usr/src/kernels/<kver>.
#
# Dispatches on $KERNEL_FLAVOR (passed as ARG -> ENV from the Containerfile):
#
#   stock       el10 base kernel, untouched. el10 kernel + el10 userspace
#               already match, so the perf/kernel-tools swap is SKIPPED.
#               (base ships kmod-zfs matching this kernel -> zfs kept.)
#
#   hwe         the existing fc43 HWE bug-fix: swap the el10 6.12.0-228
#               perf/python3-perf/kernel-tools/kernel-tools-libs/libperf for the
#               EXACT fc43 NEVRA matching the grafted HWE kernel (from Koji) +
#               pin fc43 llvm-libs/llvm-filesystem + bump kernel-headers.
#               (base ships kmod-zfs matching this kernel -> zfs kept.)
#
#   rt-el10     official CentOS Stream 10 kernel-rt (el10-versioned). Install
#               kernel-rt + -core + -modules* + -devel, erase the stock kernel,
#               versionlock. el10 userspace still matches (el10 kernel version)
#               so NO perf/kernel-tools swap. zfs DROPPED (kmod-zfs won't match).
#
#   vanilla     latest @kernel-vanilla/stable `kernel` (e.g. 7.1.0-*.vanilla.fc43).
#               Erase base kernel, install vanilla kernel + -devel, and REALIGN
#               perf/kernel-tools/libperf/python3-perf/kernel-headers to that
#               same vanilla NEVRA (the COPR ships matching userspace). This
#               REPLACES the fc43 bug-fix. zfs DROPPED.
#
#   vanilla-rt  same as vanilla but the COPR `kernel-rt`. zfs DROPPED.
#
# ZFS policy: for any flavor that SWAPS the kernel (rt-el10/vanilla/vanilla-rt)
# the base's kmod-zfs no longer matches, so we remove the zfs packages (root is
# LVM, boots fine) and regenerate the initramfs WITH lvm/storage support for the
# new kernel. stock/hwe keep zfs (their kernel matches the base kmod-zfs).
#
# Never hardcodes a kernel version: hwe derives the exact fc43 NEVRA, vanilla*
# target the COPR's latest (it auto-prunes), rt-el10 takes the latest el10 RT.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

FLAVOR="${KERNEL_FLAVOR:?KERNEL_FLAVOR must be set}"
ARCH="$(arch)"

echo "=== kernel.sh: flavor=${FLAVOR} arch=${ARCH} ==="

# ---------------------------------------------------------------------------
# Shared helper: drop zfs for kernel-swapped variants.
# The base ships kmod-zfs built against ITS kernel; once we swap the kernel that
# kmod can't load. Root is LVM so removing zfs is safe. We also remove the zfs
# userland/dracut bits so the initramfs doesn't try to pull zfs in.
# ---------------------------------------------------------------------------
drop_zfs() {
    echo "--- dropping zfs (kernel swapped; base kmod-zfs no longer matches) ---"
    local zfs_pkgs
    zfs_pkgs="$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | grep -E '^(kmod-zfs|zfs|libzfs|libzpool|libnvpair|libuutil|python3-pyzfs|zfs-dracut)' || true)"
    if [ -n "${zfs_pkgs}" ]; then
        # shellcheck disable=SC2086
        rpm -e --nodeps ${zfs_pkgs} || dnf -y remove ${zfs_pkgs} || true
    fi
    # Drop any zfs dracut module config so initramfs regen below skips zfs.
    rm -f /usr/lib/dracut/dracut.conf.d/*zfs* /etc/dracut.conf.d/*zfs* 2>/dev/null || true
    echo "--- zfs removed ---"
}

# ---------------------------------------------------------------------------
# Shared helper: regenerate the initramfs for a swapped kernel WITH lvm support.
# bootc/ostree systems boot from an initramfs; when we replace the kernel we
# must build a matching one. Force lvm + the usual storage dracut modules so an
# LVM root comes up.
# ---------------------------------------------------------------------------
regen_initramfs() {
    local kver="$1"
    echo "--- regenerating initramfs for ${kver} (lvm/storage) ---"
    test -d "/usr/lib/modules/${kver}" \
        || { echo "FATAL: /usr/lib/modules/${kver} missing; cannot build initramfs"; exit 1; }
    # --no-hostonly so the image is portable; pull in lvm + the dm/storage stack.
    dracut --force --no-hostonly \
        --add "lvm dm" \
        --kver "${kver}" \
        "/usr/lib/modules/${kver}/initramfs.img" \
        || { echo "FATAL: dracut failed for ${kver}"; exit 1; }
    test -s "/usr/lib/modules/${kver}/initramfs.img" \
        || { echo "FATAL: initramfs.img not produced for ${kver}"; exit 1; }
    echo "--- initramfs OK for ${kver} ---"
}

# ===========================================================================
# FLAVOR: stock -- el10 base kernel, no swap.
# ===========================================================================
flavor_stock() {
    echo "--- flavor stock: el10 kernel; install matching el10 userspace; no swap ---"
    local kver
    kver="$(kver_vr)"
    # Sanity: this base really is el10 (the swap MUST stay skipped here).
    case "${kver}" in
        *.el10*) : ;;
        *) echo "FATAL: stock expects an el10 kernel, got ${kver}"; exit 1 ;;
    esac
    # Install the el10 perf/kernel-tools/... at the kernel's EXACT NEVRA (the base
    # ships the kernel but not perf). el10 perf links the el10 llvm already in the
    # base, so it runs as-is -- NO fc43 swap (that is the whole point of stock).
    dnf -y install --setopt=install_weak_deps=False \
        "perf-${kver}" "python3-perf-${kver}" \
        "kernel-tools-${kver}" "kernel-tools-libs-${kver}" "libperf-${kver}" \
        "kernel-headers-${kver}" \
        || dnf -y install --setopt=install_weak_deps=False \
             perf python3-perf kernel-tools kernel-tools-libs libperf kernel-headers
    # Make sure kernel-devel for the running kernel is present so hid-tmff2 can
    # build against it (the base does not always layer it in).
    if [ ! -d "/usr/src/kernels/$(kver_full)" ]; then
        dnf -y install --setopt=install_weak_deps=False "kernel-devel-${kver}" \
            || dnf -y install --setopt=install_weak_deps=False kernel-devel
    fi
    test -d "/usr/src/kernels/$(kver_full)" \
        || { echo "FATAL: kernel-devel tree for $(kver_full) missing"; exit 1; }
    echo "stock OK: kernel ${kver}, el10 perf installed (no swap), zfs kept"
}

# ===========================================================================
# FLAVOR: hwe -- the existing fc43 bug-fix, behavior-identical to the old image.
# ===========================================================================
flavor_hwe() {
    echo "--- flavor hwe: fc43 perf/kernel-tools bug-fix ---"
    local KVER KVER_V KVER_R WORK KOJI FED got v f KH_RPM KH_V
    KVER="$(rpm -q --qf '%{VERSION}-%{RELEASE}' kernel-core)"
    KVER_V="$(rpm -q --qf '%{VERSION}' kernel-core)"
    KVER_R="$(rpm -q --qf '%{RELEASE}' kernel-core)"
    echo "Bug-fix: aligning perf/kernel-tools to kernel NEVRA ${KVER} (${ARCH})"
    test "${KVER_R##*.}" = "fc43" \
        || { echo "FATAL: kernel is not fc43 (${KVER}); review the bug-fix pin before continuing"; exit 1; }

    WORK="$(mktemp -d)"; cd "${WORK}"
    KOJI="https://kojipkgs.fedoraproject.org/packages/kernel/${KVER_V}/${KVER_R}/${ARCH}"
    # Fetch the EXACT-NEVRA kernel-coupled RPMs from Koji.
    for pkg in perf python3-perf kernel-tools kernel-tools-libs libperf; do
        f="${pkg}-${KVER}.${ARCH}.rpm"
        echo "Fetching ${KOJI}/${f}"
        curl -fsSL --retry 3 -o "${f}" "${KOJI}/${f}" \
            || { echo "FATAL: cannot fetch ${pkg}-${KVER} from Koji (${KOJI}/${f})"; exit 1; }
        got="$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "${f}")"
        test "${got}" = "${KVER}" \
            || { echo "FATAL: ${pkg} NEVRA mismatch: got ${got}, want ${KVER}"; exit 1; }
    done

    # kernel-headers: pin to the kernel's VERSION LINE (e.g. 6.19.x), fetched
    # from Koji. It is a separate SRPM not present at the kernel's NEVRA path, and
    # the fc43 release/updates repos only carry GA + latest-update (which may be a
    # DIFFERENT line, e.g. 7.0.x) -- so we must NOT 'dnf download' the latest.
    KH_RPM="$(fetch_kernel_pinned_headers_fc43 "${KVER_V}")" \
        || { echo "FATAL: cannot fetch kernel-pinned kernel-headers"; exit 1; }

    # libpfm is the only resolvable dep perf needs (perf needs libpfm.so.4).
    dnf -y install --setopt=install_weak_deps=False libpfm

    # --force-swap the kernel-coupled fc43 RPMs + the pinned kernel-headers.
    # Their only unmet el10 "dep" is the cosmetic filesystem(unmerged-sbin-symlinks)
    # (el10 is merged-usr, so physically satisfied); --force lets kernel-headers
    # move across the el10->fc43 line.
    #
    # NOTE: the fc43 llvm-libs swap (which makes perf actually RUN -- it links
    # libLLVM.so.21.1 with the LLVM_21.1 XCore symbols el10 omits) is DEFERRED to
    # kernel_post.sh, which runs AFTER common.sh. common.sh installs bcc, which
    # drags in el10 clang-libs + llvm-libs; doing the llvm swap last (erasing the
    # el10 clang-libs) is exactly how the original single-image build behaved.
    # perf is installed-but-not-runnable until then; nothing invokes it meanwhile.
    rpm -Uvh --nodeps --force \
        ./perf-${KVER}.${ARCH}.rpm \
        ./python3-perf-${KVER}.${ARCH}.rpm \
        ./libperf-${KVER}.${ARCH}.rpm \
        ./kernel-tools-${KVER}.${ARCH}.rpm \
        ./kernel-tools-libs-${KVER}.${ARCH}.rpm \
        "./${KH_RPM}"

    # Verify the kernel-coupled NEVRA swap took (fail loudly otherwise).
    for p in perf python3-perf kernel-tools kernel-tools-libs libperf; do
        v="$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$p")"
        test "${v}" = "${KVER}" \
            || { echo "FATAL: ${p} is ${v}, expected ${KVER} after fix"; exit 1; }
    done
    # kernel-headers must be on the kernel's version line (e.g. 6.19.x), NOT ahead.
    KH_V="$(rpm -q --qf '%{VERSION}' kernel-headers)"
    test "$(printf '%s' "${KH_V}" | cut -d. -f1-2)" = "$(printf '%s' "${KVER_V}" | cut -d. -f1-2)" \
        || { echo "FATAL: kernel-headers ${KH_V} not on kernel line ${KVER_V}"; exit 1; }
    echo "hwe NEVRA swap OK: perf/kernel-tools=${KVER}, kernel-headers pinned to ${KH_V} (llvm swap deferred to kernel_post)"

    cd /; rm -rf "${WORK}"

    # kernel-devel for the HWE kernel must exist for hid-tmff2.
    test -d "/usr/src/kernels/$(kver_full)" \
        || { echo "FATAL: kernel-devel tree for $(kver_full) missing"; exit 1; }
    echo "hwe OK: kernel ${KVER}, fc43 perf/kernel-tools/headers aligned, zfs kept"
}

# ===========================================================================
# FLAVOR: rt-el10 -- official CentOS Stream 10 kernel-rt.
# ===========================================================================
flavor_rt_el10() {
    echo "--- flavor rt-el10: CentOS Stream 10 kernel-rt ---"
    # CentOS Stream 10 ships the RT kernel in its own RT/ repo. The base image
    # may not have it enabled; add it (gpgcheck off -- same trust model as the
    # rest of this image's external pulls).
    local MIRROR
    MIRROR="https://mirror.stream.centos.org/10-stream/RT/${ARCH}/os/"
    cat > /etc/yum.repos.d/_centos-rt.repo <<EOF
[centos-rt]
name=CentOS Stream 10 - RT
baseurl=${MIRROR}
enabled=1
gpgcheck=0
EOF

    # Confirm the repo actually offers kernel-rt before touching the stock kernel.
    dnf -y --disablerepo='*' --enablerepo='centos-rt' list available kernel-rt \
        || { echo "FATAL: CentOS Stream 10 kernel-rt not available at ${MIRROR}"; exit 1; }

    # Install the RT kernel set, erasing the stock kernel in the same transaction.
    dnf -y install --setopt=install_weak_deps=False --allowerasing \
        --enablerepo='centos-rt' \
        kernel-rt kernel-rt-core kernel-rt-modules kernel-rt-modules-core \
        kernel-rt-modules-extra kernel-rt-devel

    # Erase the stock kernel packages (base ships plain `kernel`); RT replaces it.
    # Use rpm -e --nodeps, NOT `dnf remove`: dnf's dependency resolver
    # cascade-removes kernel-rt as a "dependent package" (shared module/meta deps
    # between the stock and RT kernel trees), which would undo the install above.
    # rpm -e --nodeps drops ONLY the named stock packages. Also drop kernel-uki-virt
    # (a stock-kernel UKI that dnf would otherwise pull into the cascade).
    local stock_kernel
    stock_kernel="$(rpm -qa --qf '%{NAME}\n' | grep -E '^kernel(-core|-modules|-modules-core|-modules-extra|-devel|-devel-matched|-uki-virt)?$' | grep -vE 'kernel-rt' || true)"
    if [ -n "${stock_kernel}" ]; then
        # shellcheck disable=SC2086
        rpm -e --nodeps ${stock_kernel} || true
    fi

    # Derive the RT kernel id now that it's the only kernel.
    local RTKVER RTKVER_FULL
    RTKVER="$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' kernel-rt-core | head -1)"
    # The RT kernel's uname carries a "+rt" suffix not encoded in rpm V-R.ARCH;
    # kver_full() reads the real dir name from /usr/lib/modules (e.g.
    # 6.12.0-233.el10.x86_64+rt). Use THAT for the devel tree + initramfs + kmod.
    RTKVER_FULL="$(kver_full)"
    echo "RT kernel: ${RTKVER_FULL} (rpm V-R: ${RTKVER})"
    case "${RTKVER}" in
        *.el10*) : ;;
        *) echo "FATAL: rt-el10 expects an el10 kernel-rt, got ${RTKVER}"; exit 1 ;;
    esac

    # el10 kernel-rt is el10-versioned, so el10 userspace perf/kernel-tools match
    # -- NO fc43 swap. Install the el10 perf at the RT kernel's NEVRA (the regular
    # `perf` SRPM is the same 6.12.0-NNN line as kernel-rt). el10 perf links the
    # el10 llvm already present, so it runs as-is. Fall back to whatever el10 perf
    # resolves if the exact NEVRA isn't carried.
    dnf -y install --setopt=install_weak_deps=False --enablerepo='centos-rt' \
        "perf-${RTKVER}" "python3-perf-${RTKVER}" \
        "kernel-tools-${RTKVER}" "kernel-tools-libs-${RTKVER}" "libperf-${RTKVER}" \
        "kernel-headers-${RTKVER}" \
        || dnf -y install --setopt=install_weak_deps=False \
             perf python3-perf kernel-tools kernel-tools-libs libperf kernel-headers

    # versionlock the RT kernel so nothing drifts it.
    if ensure_versionlock; then
        dnf versionlock add 'kernel-rt*' || true
    fi

    # devel tree for hid-tmff2.
    test -d "/usr/src/kernels/${RTKVER_FULL}" \
        || { echo "FATAL: kernel-rt-devel tree /usr/src/kernels/${RTKVER_FULL} missing"; exit 1; }

    drop_zfs
    regen_initramfs "${RTKVER_FULL}"
    rm -f /etc/yum.repos.d/_centos-rt.repo
    echo "rt-el10 OK: kernel-rt ${RTKVER}, el10 userspace matched, zfs dropped"
}

# ===========================================================================
# FLAVOR: vanilla / vanilla-rt -- @kernel-vanilla/stable COPR.
# Shared body; $1 = "kernel" (vanilla) or "kernel-rt" (vanilla-rt).
# ===========================================================================
flavor_vanilla_common() {
    local KPKG="$1"   # kernel | kernel-rt
    echo "--- flavor vanilla (${KPKG}): @kernel-vanilla/stable ---"

    # Enable the vanilla COPR. The base is el10 userspace, but this COPR only
    # builds for fedora-* chroots (no centos-stream-10), so `dnf copr enable`
    # WITHOUT a chroot just prints the chroot list and writes nothing. We pin the
    # explicit fedora-43-x86_64 chroot, then rewrite $releasever in the baseurl
    # (el10's $releasever is "10" -> fedora-10-... which 404s) to a literal 43.
    local CHROOT VREPO
    CHROOT="fedora-43-${ARCH}"
    dnf -y copr enable '@kernel-vanilla/stable' "${CHROOT}" \
        || { echo "FATAL: cannot enable @kernel-vanilla/stable (${CHROOT})"; exit 1; }
    VREPO="$(ls /etc/yum.repos.d/_copr*group_kernel-vanilla*stable*.repo 2>/dev/null | head -1)"
    [ -n "${VREPO}" ] || { echo "FATAL: vanilla COPR repo file not written"; exit 1; }
    sed -i "s|fedora-\$releasever-|fedora-43-|g" "${VREPO}"

    # The vanilla kernel-rt package requires `realtime-setup` (+ pulls tuna), which
    # only the CentOS Stream 10 RT repo provides -- enable it for the rt case so
    # the kernel install resolves that runtime dep.
    if [ "${KPKG}" = "kernel-rt" ]; then
        cat > /etc/yum.repos.d/_centos-rt.repo <<EOF
[centos-rt]
name=CentOS Stream 10 - RT
baseurl=https://mirror.stream.centos.org/10-stream/RT/${ARCH}/os/
enabled=1
gpgcheck=0
EOF
    fi

    # Resolve the COPR's latest NEVR for the chosen kernel package (auto-pruned
    # to ~the latest build, so "latest" is the only viable target -- never pinned).
    local VKVER
    VKVER="$(dnf -q repoquery --qf '%{VERSION}-%{RELEASE}\n' "${KPKG}-core" 2>/dev/null \
                | grep -i vanilla | sort -V | tail -1)"
    [ -n "${VKVER}" ] || { echo "FATAL: cannot resolve a vanilla ${KPKG} version from the COPR"; exit 1; }
    echo "vanilla target: ${KPKG} ${VKVER}"
    case "${VKVER}" in
        *vanilla*) : ;;
        *) echo "FATAL: resolved ${VKVER} is not a *.vanilla.* build"; exit 1 ;;
    esac

    # Download ALL vanilla RPMs to local files. We must NOT `dnf install
    # kernel-core-<ver>` straight from the COPR: the el10 base sets
    # installonlypkgs='' in dnf.conf, which makes dnf reject installing a new
    # kernel NEVR ("filtered out by exclude filtering") even though the package is
    # in the metadata. `dnf download` + local install sidesteps that filter.
    local WORK
    WORK="$(mktemp -d)"; cd "${WORK}"
    dnf download -y --setopt=install_weak_deps=False \
        "${KPKG}-${VKVER}" "${KPKG}-core-${VKVER}" \
        "${KPKG}-modules-${VKVER}" "${KPKG}-modules-core-${VKVER}" \
        "${KPKG}-modules-extra-${VKVER}" "${KPKG}-devel-${VKVER}" \
        "perf-${VKVER}" "python3-perf-${VKVER}" \
        "kernel-tools-${VKVER}" "kernel-tools-libs-${VKVER}" \
        "libperf-${VKVER}" "kernel-headers-${VKVER}" \
        || { echo "FATAL: cannot download vanilla ${KPKG} ${VKVER} RPMs"; exit 1; }

    # Erase the stock el10 kernel packages FIRST (so the local kernel install has
    # no NEVR collision). Match by .el10 release, exclude vanilla. rpm -e --nodeps
    # (NOT dnf remove) so dnf's resolver can't cascade-remove anything else.
    local stock_kernel
    stock_kernel="$(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' \
        | grep -E '^kernel(-core|-modules|-modules-core|-modules-extra|-devel|-devel-matched|-uki-virt)?-[0-9]' \
        | grep -vi vanilla | grep '\.el10' || true)"
    if [ -n "${stock_kernel}" ]; then
        # shellcheck disable=SC2086
        rpm -e --nodeps ${stock_kernel} || true
    fi

    # Install the vanilla KERNEL set via dnf from local files (clean deps).
    dnf -y install --setopt=install_weak_deps=False --allowerasing \
        ./${KPKG}-${VKVER}.${ARCH}.rpm \
        ./${KPKG}-core-${VKVER}.${ARCH}.rpm \
        ./${KPKG}-modules-${VKVER}.${ARCH}.rpm \
        ./${KPKG}-modules-core-${VKVER}.${ARCH}.rpm \
        ./${KPKG}-modules-extra-${VKVER}.${ARCH}.rpm \
        ./${KPKG}-devel-${VKVER}.${ARCH}.rpm \
        || { echo "FATAL: vanilla kernel install failed"; exit 1; }

    # Resolvable runtime deps the fc43-built vanilla perf needs, ALL satisfiable
    # from el10 (no fc43 python/cascade): libpfm.so.4 (libpfm),
    # libpython3.14.so.1.0 (el10 python3.14-libs -- parallel-installs alongside the
    # system 3.12, no cascade), libcapstone.so.5 (capstone). The remaining dep,
    # libLLVM.so.21.1(LLVM_21.1), is swapped to fc43 in kernel_post.sh.
    dnf -y install --setopt=install_weak_deps=False libpfm python3.14-libs capstone

    # Realign the kernel-coupled userspace to the vanilla NEVR via rpm -Uvh
    # --nodeps --force: like the fc43 hwe RPMs, the vanilla kernel-tools carry the
    # cosmetic filesystem(unmerged-sbin-symlinks) provide that el10 (merged-usr)
    # satisfies physically but not virtually.
    rpm -Uvh --nodeps --force \
        ./perf-${VKVER}.${ARCH}.rpm \
        ./python3-perf-${VKVER}.${ARCH}.rpm \
        ./libperf-${VKVER}.${ARCH}.rpm \
        ./kernel-tools-${VKVER}.${ARCH}.rpm \
        ./kernel-tools-libs-${VKVER}.${ARCH}.rpm \
        ./kernel-headers-${VKVER}.${ARCH}.rpm \
        || { echo "FATAL: vanilla userspace realign failed"; exit 1; }

    cd /; rm -rf "${WORK}"

    # Derive the now-installed vanilla kernel id (kver_full reads the real dir
    # name; vanilla has no uname suffix but rt may, so be robust).
    local VKVER_FULL
    VKVER_FULL="$(kver_full)"
    echo "vanilla kernel installed: ${VKVER_FULL}"

    # Verify userspace realignment NEVRA (the runtime 'perf --version' check is
    # deferred to kernel_post.sh: vanilla perf links libLLVM.so.21.1(LLVM_21.1)
    # and needs the fc43 llvm-libs -- which, like hwe, must be swapped in LAST,
    # after common.sh installs bcc/el10-llvm).
    local p v
    for p in perf python3-perf kernel-tools kernel-tools-libs libperf; do
        v="$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$p" 2>/dev/null || true)"
        test "${v}" = "${VKVER}" \
            || { echo "FATAL: ${p} is ${v}, expected ${VKVER} (vanilla realign)"; exit 1; }
    done

    # versionlock so nothing drifts the floating set within this build.
    if ensure_versionlock; then
        dnf versionlock add "${KPKG}*" 'perf' 'python3-perf' 'kernel-tools*' 'libperf' 'kernel-headers' || true
    fi

    # devel tree for hid-tmff2.
    test -d "/usr/src/kernels/${VKVER_FULL}" \
        || { echo "FATAL: ${KPKG}-devel tree /usr/src/kernels/${VKVER_FULL} missing"; exit 1; }

    drop_zfs
    regen_initramfs "${VKVER_FULL}"

    dnf -y copr disable '@kernel-vanilla/stable' || true
    rm -f /etc/yum.repos.d/_centos-rt.repo
    echo "vanilla(${KPKG}) OK: ${VKVER}, userspace realigned to vanilla, zfs dropped"
}

# ===========================================================================
# Dispatch
# ===========================================================================
case "${FLAVOR}" in
    stock)       flavor_stock ;;
    hwe)         flavor_hwe ;;
    rt-el10)     flavor_rt_el10 ;;
    vanilla)     flavor_vanilla_common kernel ;;
    vanilla-rt)  flavor_vanilla_common kernel-rt ;;
    *) echo "FATAL: unknown KERNEL_FLAVOR='${FLAVOR}'"; exit 1 ;;
esac

# Final cleanup (caller also lints later).
dnf clean all || true
echo "=== kernel.sh done (flavor=${FLAVOR}, kernel=$(kver_full)) ==="
