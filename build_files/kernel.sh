#!/usr/bin/env bash
#
# kernel.sh -- per-variant kernel + kernel-coupled-userspace handling.
#
# Runs FIRST in the build, before common.sh, zfs.sh and hid-tmff2.sh, so that by
# the time ZFS + the FFB kmod are built the FINAL kernel and its matching
# kernel-devel are already in place at /usr/src/kernels/<kver>.
#
# Dispatches on $KERNEL_FLAVOR (passed as ARG -> ENV from the Containerfile):
#
#   stock       the ORIGINAL CentOS Stream el<N> kernel (6.12.x on el10),
#               ENFORCED. The projectbluefin bases currently ship a FEDORA
#               ("coreos-stable") kernel in most tags while the maintainers
#               sort out their tag scheme (j0rge, 2026-07-18: "6.12 will stick
#               around, I just need to sort out some tag business"); stock
#               must not depend on which base tag carries which kernel. If the
#               base kernel is already el<N>: keep it untouched (the original
#               no-swap behavior; base kmod-zfs kept). Otherwise: erase the
#               Fedora kernel and install the plain CentOS `kernel` from the
#               el<N> repos; el kernel + el userspace match so NO perf swap
#               (el perf at the kernel's NEVRA); the base's kmod-zfs targeted
#               the erased Fedora kernel -> dropped, zfs.sh REBUILDS against
#               the el<N> kernel (stable OpenZFS supports 6.12).
#
#   hwe         SWAP the inherited upstream Fedora kernel for the CURRENT
#               LATEST-STABLE-Fedora kernel (fc<latest>, detected dynamically).
#               Erase the inherited kernel, install the fc<latest> kernel set +
#               -devel from Koji, and align perf/python3-perf/kernel-tools/
#               kernel-tools-libs/libperf/kernel-headers (+ the llvm-libs pin in
#               kernel_post) to that SAME fc<latest> NEVRA. versionlock, regen
#               initramfs. zfs is REBUILT from source by zfs.sh (the base's
#               kmod-zfs no longer matches the swapped kernel).
#
#   rt-el10     official CentOS Stream <N> kernel-rt (el<N>-versioned). Install
#               kernel-rt + -core + -modules* + -devel, erase the stock kernel,
#               versionlock. el<N> userspace still matches so NO perf swap. zfs
#               is REBUILT from source by zfs.sh against the RT kernel.
#
#   vanilla     latest @kernel-vanilla/stable `kernel` (e.g. 7.1.x.vanilla.fc44).
#               Erase base kernel, install vanilla kernel + -devel, and REALIGN
#               perf/kernel-tools/libperf/python3-perf/kernel-headers to that
#               same vanilla NEVRA (the COPR ships matching userspace). zfs is
#               REBUILT from source by zfs.sh (if a supporting OpenZFS ref exists).
#
#   vanilla-rt  same as vanilla but the COPR `kernel-rt`.
#
# ZFS policy: kernel.sh only DROPS the base's now-mismatched kmod-zfs for the
# kernel-swapped flavors (so build_files/zfs.sh can rebuild a matching one). The
# initramfs is regenerated WITH lvm/storage support for the new kernel (root is
# LVM, so it boots regardless). stock keeps the base kmod-zfs ONLY when it keeps
# the base kernel (el<N> base); when it swaps in the el kernel it drops+rebuilds.
#
# Never hardcodes a kernel/el/fedora version: el<N> comes from el_version(), the
# Fedora-latest release from latest_fedora(), the hwe kernel NEVRA from Koji,
# vanilla* from the COPR's latest, rt-el10 from the latest el<N> RT.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

FLAVOR="${KERNEL_FLAVOR:?KERNEL_FLAVOR must be set}"
ARCH="$(arch)"
EL="$(el_version)" || { echo "FATAL: cannot derive el version"; exit 1; }
STREAM="$(centos_stream_token)" || { echo "FATAL: cannot derive centos-stream token"; exit 1; }

echo "=== kernel.sh: flavor=${FLAVOR} arch=${ARCH} el=${EL} stream=${STREAM} ==="

# ---------------------------------------------------------------------------
# Shared helper: drop the base's now-mismatched kmod-zfs for kernel-swapped
# variants, so build_files/zfs.sh can install a freshly-built matching one.
# The base ships kmod-zfs built against ITS kernel; once we swap the kernel that
# kmod can't load. Root is LVM so removing it is safe. We also remove the zfs
# userland so zfs.sh installs a self-consistent matching set (kmod + userspace).
# ---------------------------------------------------------------------------
drop_zfs() {
    echo "--- dropping base kmod-zfs (kernel swapped; will be rebuilt by zfs.sh) ---"
    local zfs_pkgs
    zfs_pkgs="$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | grep -E '^(kmod-zfs|zfs|libzfs|libzpool|libnvpair|libuutil|python3-pyzfs|zfs-dracut)' || true)"
    if [ -n "${zfs_pkgs}" ]; then
        # shellcheck disable=SC2086
        rpm -e --nodeps ${zfs_pkgs} || dnf -y remove ${zfs_pkgs} || true
    fi
    # Drop any zfs dracut module config so initramfs regen below skips zfs.
    rm -f /usr/lib/dracut/dracut.conf.d/*zfs* /etc/dracut.conf.d/*zfs* 2>/dev/null || true
    echo "--- base zfs removed (rebuild deferred to zfs.sh) ---"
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
# FLAVOR: stock -- the ORIGINAL CentOS el<N> kernel, enforced.
#
# Upstream (projectbluefin) currently ships a Fedora "coreos-stable" kernel in
# most bluefin-lts tags while the tag scheme is being reorganized (maintainer,
# 2026-07-18: 6.12 stays -- "it's our only guaranteed ZFS" -- pending "tag
# business"). stock must therefore not trust the base tag's kernel:
#   * base kernel already el<N>  -> keep untouched (original no-swap behavior;
#     el perf at the kernel's NEVRA; base kmod-zfs kept).
#   * base kernel is anything else (fc coreos-stable) -> erase it and install
#     the latest plain CentOS el<N> `kernel` from the base's own repos. el
#     userspace matches, so NO Fedora perf/llvm swap. The base's kmod-zfs was
#     built for the erased kernel -> drop_zfs + initramfs regen; zfs.sh then
#     REBUILDS OpenZFS against the el kernel (stable OpenZFS supports 6.12).
# ===========================================================================
flavor_stock() {
    local kver
    kver="$(kver_vr)"

    case "${kver}" in
    *.el${EL}*)
        # --- base already ships the el<N> kernel: the original no-swap path ---
        echo "--- flavor stock: el${EL} base kernel ${kver}; matching el userspace; no swap ---"
        dnf -y install --setopt=install_weak_deps=False \
            "perf-${kver}" "python3-perf-${kver}" \
            "kernel-tools-${kver}" "kernel-tools-libs-${kver}" "libperf-${kver}" \
            "kernel-headers-${kver}" \
            || dnf -y install --setopt=install_weak_deps=False \
                 perf python3-perf kernel-tools kernel-tools-libs libperf kernel-headers
        if [ ! -d "/usr/src/kernels/$(kver_full)" ]; then
            dnf -y install --setopt=install_weak_deps=False "kernel-devel-${kver}" \
                || dnf -y install --setopt=install_weak_deps=False kernel-devel
        fi
        test -d "/usr/src/kernels/$(kver_full)" \
            || { echo "FATAL: kernel-devel tree for $(kver_full) missing"; exit 1; }
        echo "stock OK: el${EL} base kernel ${kver} kept (no swap), base zfs kept"
        return 0
        ;;
    esac

    # --- base ships a non-el kernel (Fedora coreos-stable): swap to CentOS ---
    echo "--- flavor stock: base kernel ${kver} is not el${EL}; installing the CentOS el${EL} kernel ---"

    # Resolve the latest el<N> kernel V-R offered by the base's own repos
    # (baseos carries `kernel`). Never hardcoded.
    local ELVR
    ELVR="$(dnf -q repoquery --qf '%{VERSION}-%{RELEASE}\n' kernel-core 2>/dev/null \
            | grep "\.el${EL}" | sort -V | tail -1)"
    [ -n "${ELVR}" ] || { echo "FATAL: cannot resolve an el${EL} kernel-core from the base repos"; exit 1; }
    echo "target CentOS kernel: ${ELVR}"

    # Download the el kernel set to local files first. Like the vanilla flavor,
    # we must NOT install straight from the repo: the base sets
    # installonlypkgs='' in dnf.conf, which makes dnf reject a new kernel NEVR
    # ("filtered out by exclude filtering"). Local files sidestep the filter.
    local WORK
    WORK="$(mktemp -d)"; cd "${WORK}"
    dnf download -y --setopt=install_weak_deps=False \
        "kernel-${ELVR}" "kernel-core-${ELVR}" \
        "kernel-modules-${ELVR}" "kernel-modules-core-${ELVR}" \
        "kernel-modules-extra-${ELVR}" "kernel-devel-${ELVR}" \
        || { echo "FATAL: cannot download el${EL} kernel ${ELVR} RPMs"; exit 1; }
    # devel-matched is nice-to-have; not all composes carry it.
    dnf download -y "kernel-devel-matched-${ELVR}" 2>/dev/null || true

    # Erase the inherited (Fedora) kernel packages -- rpm -e --nodeps so dnf's
    # resolver can't cascade. Matches whatever non-el kernel the base shipped,
    # incl. kernel-uki-virt.
    local old_kernel
    old_kernel="$(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' \
        | grep -E '^kernel(-core|-modules|-modules-core|-modules-extra|-devel|-devel-matched|-uki-virt)?-[0-9]' \
        | grep -v "\.el${EL}" || true)"
    if [ -n "${old_kernel}" ]; then
        echo "erasing inherited kernel pkgs:"; printf '  %s\n' ${old_kernel}
        # shellcheck disable=SC2086
        rpm -e --nodeps ${old_kernel} || true
    fi

    # Install the el kernel set from the local files (clean deps).
    dnf -y install --setopt=install_weak_deps=False --allowerasing ./kernel*.rpm \
        || { echo "FATAL: el${EL} kernel install failed"; exit 1; }
    cd /; rm -rf "${WORK}"

    # el<N> perf/kernel-tools at the kernel's EXACT NEVRA (same-line SRPM), with
    # an unversioned fallback if the compose has drifted. el perf links the el
    # llvm already in the base -- NO Fedora swap (kernel_post skips stock).
    dnf -y install --setopt=install_weak_deps=False \
        "perf-${ELVR}" "python3-perf-${ELVR}" \
        "kernel-tools-${ELVR}" "kernel-tools-libs-${ELVR}" "libperf-${ELVR}" \
        "kernel-headers-${ELVR}" \
        || dnf -y install --setopt=install_weak_deps=False \
             perf python3-perf kernel-tools kernel-tools-libs libperf kernel-headers

    # versionlock so nothing drifts the swapped kernel within this build.
    if ensure_versionlock; then
        dnf versionlock add 'kernel' 'kernel-core' 'kernel-modules*' 'kernel-devel*' \
            'perf' 'python3-perf' 'kernel-tools*' 'libperf' 'kernel-headers' || true
    fi

    # Sanity: the installed kernel is the el<N> one, and its devel tree exists
    # for the zfs/hid-tmff2 source builds.
    local KFULL
    KFULL="$(kver_full)"
    case "${KFULL}" in
        *.el${EL}*) : ;;
        *) echo "FATAL: stock expected an el${EL} kernel after swap, got ${KFULL}"; exit 1 ;;
    esac
    test -d "/usr/src/kernels/${KFULL}" \
        || { echo "FATAL: kernel-devel tree /usr/src/kernels/${KFULL} missing"; exit 1; }

    # The base's kmod-zfs targeted the erased Fedora kernel; drop it (zfs.sh
    # rebuilds against the el kernel) and regenerate the initramfs.
    drop_zfs
    regen_initramfs "${KFULL}"
    echo "stock OK: CentOS el${EL} kernel ${ELVR} installed (base kernel ${kver} erased), el userspace matched, zfs to be rebuilt"
}

# ===========================================================================
# FLAVOR: hwe -- SWAP the inherited upstream HWE kernel for the CURRENT
# latest-stable Fedora kernel (fc<latest>), and align the kernel-coupled
# userspace to that same fc<latest> NEVRA.
#
# The projectbluefin bluefin-lts base grafts a Fedora ("coreos-stable") kernel
# onto the el<N> userspace, but pins it to whatever release/build upstream
# validated (which can lag the newest Fedora GA and its kernel line). hwe wants
# the LATEST stable Fedora kernel, detected dynamically -- never hardcoded. So
# we replace the kernel: erase the inherited Fedora kernel, install the
# fc<latest> kernel set + -devel from Koji, versionlock, and regenerate the
# initramfs. (When the base kernel already IS the latest there's nothing to
# erase-swap in practice, but the same path keeps the userspace aligned.)
# ===========================================================================
flavor_hwe() {
    local FREL OLD_KVER NEW_V NEW_R NEW_KVER WORK KOJI got v f KH_RPM KH_V NEW_FULL
    FREL="$(latest_fedora)" || { echo "FATAL: cannot detect latest stable Fedora release"; exit 1; }
    echo "--- flavor hwe: swap inherited HWE kernel -> latest Fedora (fc${FREL}) ---"

    OLD_KVER="$(rpm -q --qf '%{VERSION}-%{RELEASE}' kernel-core 2>/dev/null || true)"
    echo "inherited HWE kernel: ${OLD_KVER}"

    # Resolve the highest fc<latest> kernel NEVRA on Koji (e.g. "7.0.12 201.fc44").
    local NEW_VR
    NEW_VR="$(koji_latest_fedora_kernel_vr "${FREL}")" \
        || { echo "FATAL: cannot resolve latest fc${FREL} kernel from Koji"; exit 1; }
    NEW_V="${NEW_VR%% *}"; NEW_R="${NEW_VR##* }"
    [ -n "${NEW_V}" ] && [ -n "${NEW_R}" ] && [ "${NEW_V}" != "${NEW_R}" ] \
        || { echo "FATAL: bad kernel V-R from Koji: '${NEW_VR}'"; exit 1; }
    NEW_KVER="${NEW_V}-${NEW_R}"
    test "${NEW_R##*.}" = "fc${FREL}" \
        || { echo "FATAL: resolved kernel ${NEW_KVER} is not tagged fc${FREL}"; exit 1; }
    echo "target latest-Fedora kernel: ${NEW_KVER} (${ARCH})"

    # If we already happen to be on the target (unlikely -- upstream pins older),
    # there's nothing to swap; but still proceed through the userspace align path.
    WORK="$(mktemp -d)"; cd "${WORK}"
    KOJI="https://kojipkgs.fedoraproject.org/packages/kernel/${NEW_V}/${NEW_R}/${ARCH}"

    # Fetch the fc<latest> KERNEL set + the kernel-coupled userspace at the EXACT
    # NEVRA from Koji. kernel-devel-matched/modules-extra-matched are pulled too so
    # the devel + module trees are complete for the source kmod builds (zfs, FFB).
    local KPKGS="kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra kernel-devel kernel-devel-matched"
    local UPKGS="perf python3-perf kernel-tools kernel-tools-libs libperf"
    for pkg in ${KPKGS} ${UPKGS}; do
        f="${pkg}-${NEW_KVER}.${ARCH}.rpm"
        echo "Fetching ${KOJI}/${f}"
        curl -fsSL --retry 3 -o "${f}" "${KOJI}/${f}" \
            || { echo "FATAL: cannot fetch ${pkg}-${NEW_KVER} from Koji (${KOJI}/${f})"; exit 1; }
        got="$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "${f}")"
        test "${got}" = "${NEW_KVER}" \
            || { echo "FATAL: ${pkg} NEVRA mismatch: got ${got}, want ${NEW_KVER}"; exit 1; }
    done

    # kernel-headers: pin to the kernel's VERSION LINE (e.g. 7.0.x) on fc<latest>.
    KH_RPM="$(fetch_kernel_pinned_headers "${NEW_V}" "${FREL}")" \
        || { echo "FATAL: cannot fetch kernel-pinned kernel-headers"; exit 1; }

    # libpfm is the only resolvable dep perf needs (perf needs libpfm.so.4).
    dnf -y install --setopt=install_weak_deps=False libpfm

    # ERASE the inherited Fedora kernel packages so the fc<latest> set installs
    # cleanly with no NEVR collision. Match any Fedora-tagged kernel pkg (.fcNN),
    # exclude the target NEVRA. rpm -e --nodeps so dnf's resolver can't cascade.
    local old_kernel
    old_kernel="$(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' \
        | grep -E '^kernel(-core|-modules|-modules-core|-modules-extra|-devel|-devel-matched|-uki-virt)?-[0-9]' \
        | grep -E '\.fc[0-9]+' | grep -v -- "-${NEW_KVER}\." || true)"
    if [ -n "${old_kernel}" ]; then
        echo "erasing inherited Fedora kernel pkgs:"; printf '  %s\n' ${old_kernel}
        # shellcheck disable=SC2086
        rpm -e --nodeps ${old_kernel} || true
    fi

    # Install the fc<latest> KERNEL set via dnf from local files (clean deps).
    # --allowerasing so any straggler from the old kernel gets cleared.
    # shellcheck disable=SC2086
    dnf -y install --setopt=install_weak_deps=False --allowerasing \
        $(for p in ${KPKGS}; do printf './%s-%s.%s.rpm ' "$p" "${NEW_KVER}" "${ARCH}"; done) \
        || { echo "FATAL: fc${FREL} kernel install failed"; exit 1; }

    # --force-swap the kernel-coupled fc<latest> RPMs + the pinned kernel-headers.
    # Their only unmet el<N> "dep" is the cosmetic filesystem(unmerged-sbin-symlinks)
    # (el<N> is merged-usr, so physically satisfied); --force lets kernel-headers
    # move across the el->fc line.
    #
    # NOTE: the fc<latest> llvm-libs swap (which makes perf actually RUN -- it links
    # the Fedora libLLVM symbol set el<N> omits) is DEFERRED to kernel_post.sh,
    # which runs AFTER common.sh installs bcc/el<N>-llvm. perf is installed-but-not
    # -runnable until then; nothing invokes it meanwhile.
    rpm -Uvh --nodeps --force \
        ./perf-${NEW_KVER}.${ARCH}.rpm \
        ./python3-perf-${NEW_KVER}.${ARCH}.rpm \
        ./libperf-${NEW_KVER}.${ARCH}.rpm \
        ./kernel-tools-${NEW_KVER}.${ARCH}.rpm \
        ./kernel-tools-libs-${NEW_KVER}.${ARCH}.rpm \
        "./${KH_RPM}"

    # Verify the kernel-coupled NEVRA swap took (fail loudly otherwise).
    for p in perf python3-perf kernel-tools kernel-tools-libs libperf; do
        v="$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$p")"
        test "${v}" = "${NEW_KVER}" \
            || { echo "FATAL: ${p} is ${v}, expected ${NEW_KVER} after swap"; exit 1; }
    done
    # kernel-headers must NOT be ahead of the kernel's version line. Same line is
    # ideal; an OLDER line is acceptable (a new kernel line lands on fc<rel> days
    # before its kernel-headers build -- fetch_kernel_pinned_headers then falls
    # back to the newest older fc<rel> line, matching what Fedora itself ships).
    KH_V="$(rpm -q --qf '%{VERSION}' kernel-headers)"
    test "$(ver_cmp "$(printf '%s' "${KH_V}" | cut -d. -f1-2)" "$(printf '%s' "${NEW_V}" | cut -d. -f1-2)")" != "1" \
        || { echo "FATAL: kernel-headers ${KH_V} is AHEAD of kernel line ${NEW_V}"; exit 1; }
    echo "hwe swap OK: kernel ${NEW_KVER}, perf/kernel-tools=${NEW_KVER}, kernel-headers=${KH_V} (llvm swap deferred to kernel_post)"

    cd /; rm -rf "${WORK}"

    # The new kernel is now the only one; derive its uname-style id.
    NEW_FULL="$(kver_full)"
    echo "hwe kernel installed: ${NEW_FULL}"

    # versionlock so nothing drifts the swapped kernel within this build.
    if ensure_versionlock; then
        dnf versionlock add 'kernel' 'kernel-core' 'kernel-modules*' 'kernel-devel*' \
            'perf' 'python3-perf' 'kernel-tools*' 'libperf' 'kernel-headers' || true
    fi

    # kernel-devel for the new kernel must exist for zfs.sh + hid-tmff2.
    test -d "/usr/src/kernels/${NEW_FULL}" \
        || { echo "FATAL: kernel-devel tree /usr/src/kernels/${NEW_FULL} missing"; exit 1; }

    # The base's kmod-zfs was built for the OLD (inherited) Fedora kernel; drop it
    # and regenerate the initramfs for the new kernel. zfs.sh rebuilds a matching
    # zfs against ${NEW_FULL} afterwards.
    drop_zfs
    regen_initramfs "${NEW_FULL}"
    echo "hwe OK: kernel ${NEW_KVER}, fc${FREL} perf/kernel-tools/headers aligned, zfs to be rebuilt"
}

# ===========================================================================
# FLAVOR: rt-el10 -- official CentOS Stream 10 kernel-rt.
# ===========================================================================
flavor_rt_el10() {
    echo "--- flavor rt-el10: CentOS Stream ${EL} kernel-rt ---"
    # CentOS Stream <N> ships the RT kernel in its own RT/ repo. The base image
    # may not have it enabled; add it (gpgcheck off -- same trust model as the
    # rest of this image's external pulls). URL follows the base's el version.
    local MIRROR
    MIRROR="https://mirror.stream.centos.org/${STREAM}/RT/${ARCH}/os/"
    cat > /etc/yum.repos.d/_centos-rt.repo <<EOF
[centos-rt]
name=CentOS Stream ${EL} - RT
baseurl=${MIRROR}
enabled=1
gpgcheck=0
EOF

    # Confirm the repo actually offers kernel-rt before touching the stock kernel.
    dnf -y --disablerepo='*' --enablerepo='centos-rt' list available kernel-rt \
        || { echo "FATAL: CentOS Stream ${EL} kernel-rt not available at ${MIRROR}"; exit 1; }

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
    # The RT kernel's uname carries a "+rt" suffix that rpm's V-R.ARCH does NOT
    # encode, and kernel-rt-devel ships its tree at /usr/src/kernels/<V-R>.ARCH+rt
    # (and modules at /usr/lib/modules/<V-R>.ARCH+rt) -- NOT the bare V-R.ARCH. So
    # we MUST derive the real "+rt" uname and use it for the devel-tree check, the
    # initramfs regen, and the downstream zfs/hid-tmff2 kmod builds.
    #
    # Derive it authoritatively from the dir the kernel-rt module packages own (they
    # list it under /lib/modules OR /usr/lib/modules depending on packaging), prefer
    # the +suffix uname, and require it to actually exist on disk. kver_full() does
    # exactly this; we ALSO sanity-cross-check it carries the +rt suffix here so a
    # future packaging change that drops the suffix fails loudly instead of silently
    # building against the wrong tree.
    RTKVER_FULL="$(kver_full)"
    test -d "/usr/lib/modules/${RTKVER_FULL}" \
        || { echo "FATAL: kernel-rt module dir /usr/lib/modules/${RTKVER_FULL} missing"; exit 1; }
    case "${RTKVER_FULL}" in
        *+rt) : ;;
        *) echo "FATAL: rt-el10 expected a '+rt' uname for the kernel-rt module dir, got '${RTKVER_FULL}' (kernel-rt packaging changed?)"; exit 1 ;;
    esac
    echo "RT kernel: ${RTKVER_FULL} (rpm V-R: ${RTKVER})"
    case "${RTKVER}" in
        *.el${EL}*) : ;;
        *) echo "FATAL: rt-el10 expects an el${EL} kernel-rt, got ${RTKVER}"; exit 1 ;;
    esac

    # el<N> kernel-rt is el<N>-versioned, so el<N> userspace perf/kernel-tools match
    # -- NO Fedora swap. Install the el<N> perf at the RT kernel's NEVRA (the regular
    # `perf` SRPM is the same line as kernel-rt). el<N> perf links the el<N> llvm
    # already present, so it runs as-is. Fall back to whatever el<N> perf resolves
    # if the exact NEVRA isn't carried.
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
    echo "rt-el10 OK: kernel-rt ${RTKVER}, el${EL} userspace matched, zfs to be rebuilt"
}

# ===========================================================================
# FLAVOR: vanilla / vanilla-rt -- @kernel-vanilla/stable COPR.
# Shared body; $1 = "kernel" (vanilla) or "kernel-rt" (vanilla-rt).
# ===========================================================================
flavor_vanilla_common() {
    local KPKG="$1"   # kernel | kernel-rt
    echo "--- flavor vanilla (${KPKG}): @kernel-vanilla/stable ---"

    # Enable the vanilla COPR. The base is el<N> userspace, but this COPR only
    # builds for fedora-* chroots (no centos-stream-N), so `dnf copr enable`
    # WITHOUT a chroot just prints the chroot list and writes nothing. We pin the
    # explicit fedora-<latest>-<arch> chroot (detected, never hardcoded), then
    # rewrite $releasever in the baseurl (el<N>'s $releasever is "N" ->
    # fedora-N-... which 404s) to the detected Fedora release.
    local FREL CHROOT VREPO
    FREL="$(latest_fedora)" || { echo "FATAL: cannot detect latest stable Fedora release"; exit 1; }
    CHROOT="fedora-${FREL}-${ARCH}"
    # The COPR may lag the freshest Fedora GA by a day; if the chroot enable can't
    # find packages later, the repoquery below FATALs -- but try latest first, then
    # step down once, so a brand-new GA doesn't break the build.
    dnf -y copr enable '@kernel-vanilla/stable' "${CHROOT}" \
        || dnf -y copr enable '@kernel-vanilla/stable' "fedora-$((FREL - 1))-${ARCH}" \
        || { echo "FATAL: cannot enable @kernel-vanilla/stable (${CHROOT})"; exit 1; }
    VREPO="$(ls /etc/yum.repos.d/_copr*group_kernel-vanilla*stable*.repo 2>/dev/null | head -1)"
    [ -n "${VREPO}" ] || { echo "FATAL: vanilla COPR repo file not written"; exit 1; }
    sed -i "s|fedora-\$releasever-|fedora-${FREL}-|g" "${VREPO}"

    # The vanilla kernel-rt package requires `realtime-setup` (+ pulls tuna), which
    # only the CentOS Stream <N> RT repo provides -- enable it for the rt case so
    # the kernel install resolves that runtime dep.
    if [ "${KPKG}" = "kernel-rt" ]; then
        cat > /etc/yum.repos.d/_centos-rt.repo <<EOF
[centos-rt]
name=CentOS Stream ${EL} - RT
baseurl=https://mirror.stream.centos.org/${STREAM}/RT/${ARCH}/os/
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

    # Erase the base kernel packages FIRST (so the local kernel install has no
    # NEVR collision). The projectbluefin base ships a FEDORA (.fcNN) kernel --
    # the old ublue-os base shipped .el<N> -- so match ANY non-vanilla dist tag
    # rather than assuming .el. rpm -e --nodeps (NOT dnf remove) so dnf's
    # resolver can't cascade-remove anything else.
    local stock_kernel
    stock_kernel="$(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' \
        | grep -E '^kernel(-core|-modules|-modules-core|-modules-extra|-devel|-devel-matched|-uki-virt)?-[0-9]' \
        | grep -vi vanilla | grep -E "\.(el${EL}|fc[0-9]+)" || true)"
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

    # Resolvable runtime deps the Fedora-built vanilla perf needs, ALL satisfiable
    # from el<N> (no Fedora python/cascade): libpfm.so.4 (libpfm), libcapstone.so.5
    # (capstone), and libpython3.N.so.1.0 -- the python minor perf was built
    # against (parallel-installs alongside the system python, no cascade). We
    # DERIVE the python minor from perf's own ELF NEEDED so it tracks whatever the
    # current Fedora ships (3.14, 3.15, ...) instead of hardcoding it. The
    # remaining dep, the Fedora libLLVM symbol set, is swapped in kernel_post.sh.
    local PYSO PYPKG
    PYSO="$(rpm -qp --requires "./perf-${VKVER}.${ARCH}.rpm" 2>/dev/null \
            | grep -oE 'libpython3\.[0-9]+\.so' | head -1)"
    if [ -n "${PYSO}" ]; then
        # libpython3.14.so -> python3.14-libs
        PYPKG="python$(printf '%s' "${PYSO}" | grep -oE '3\.[0-9]+')-libs"
    else
        PYPKG=""
    fi
    # shellcheck disable=SC2086
    dnf -y install --setopt=install_weak_deps=False libpfm capstone ${PYPKG} \
        || dnf -y install --setopt=install_weak_deps=False libpfm capstone || true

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
    echo "vanilla(${KPKG}) OK: ${VKVER}, userspace realigned to vanilla, zfs to be rebuilt"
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

# WORKAROUND-BEGIN: vanilla-modprobe-path
# The vanilla COPR kernels are built for Fedora >= 42's merged-sbin layout:
# CONFIG_MODPROBE_PATH="/usr/bin/modprobe". This base's el<N> userspace ships
# modprobe ONLY at /usr/sbin/modprobe, so every KERNEL-initiated module autoload
# (request_module(): fs-* on mount, netfilter, crypto, ...) execs a nonexistent
# path and silently fails. First casualty is boot itself: the initramfs can't
# autoload xfs.ko for the LVM/XFS root -> "unknown filesystem type 'xfs'" ->
# dracut emergency shell with an EMPTY journal (/var never mounts). udev-loaded
# modules (nvme, gpu, ...) are unaffected -- libkmod bypasses the usermode
# helper -- which is what makes the failure so selective and hard to diagnose.
# Hit live 2026-07-04 on :lts-vanilla-rt (kernel-rt 7.1.2-355.vanilla.fc44).
#
# Fix: point the kernel.modprobe usermode-helper path at the real modprobe via
# a baked-in karg -- sysctl.* kargs are applied by the kernel BEFORE the
# initramfs runs, so this covers early boot too. bootc applies
# /usr/lib/bootc/kargs.d on install/switch/upgrade. Both paths are DERIVED,
# never assumed: the broken one from the installed kernel's own config, the
# real one from the image. Self-disabling: once the kernel-configured path
# exists in this userspace (el goes merged-sbin, or the COPR config changes),
# the karg is skipped and the inactive marker printed.
case "${FLAVOR}" in
vanilla|vanilla-rt)
    KVER_FINAL="$(kver_full)"
    MODPROBE_CFG="$(sed -nE 's/^CONFIG_MODPROBE_PATH="([^"]+)"$/\1/p' \
        "/usr/lib/modules/${KVER_FINAL}/config" 2>/dev/null || true)"
    if [ -n "${MODPROBE_CFG}" ] && [ ! -x "${MODPROBE_CFG}" ]; then
        MODPROBE_REAL="$(command -v modprobe)" \
            || { echo "FATAL: kernel wants ${MODPROBE_CFG} but the image has no modprobe at all"; exit 1; }
        mkdir -p /usr/lib/bootc/kargs.d
        cat > /usr/lib/bootc/kargs.d/50-vanilla-modprobe-path.toml <<EOF
# The vanilla kernel's CONFIG_MODPROBE_PATH (${MODPROBE_CFG}) does not exist on
# the el${EL} userspace; without this karg kernel-initiated module autoload
# silently fails and boot dies at "unknown filesystem type 'xfs'".
# Generated by build_files/kernel.sh (vanilla-modprobe-path).
kargs = ["sysctl.kernel.modprobe=${MODPROBE_REAL}"]
EOF
        echo "modprobe-path karg baked: sysctl.kernel.modprobe=${MODPROBE_REAL} (kernel config wants ${MODPROBE_CFG})"
    else
        echo "WORKAROUND-INACTIVE: vanilla-modprobe-path (CONFIG_MODPROBE_PATH='${MODPROBE_CFG:-unset}' resolves in this userspace; karg skipped, block safe to delete)"
    fi
    ;;
esac
# WORKAROUND-END: vanilla-modprobe-path

# Final cleanup (caller also lints later).
dnf clean all || true
echo "=== kernel.sh done (flavor=${FLAVOR}, kernel=$(kver_full)) ==="
