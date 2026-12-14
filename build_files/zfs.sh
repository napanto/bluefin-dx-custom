#!/usr/bin/env bash
#
# zfs.sh -- make OpenZFS functional on EVERY variant by REBUILDING it (kmod +
# matching userspace) from source against whatever kernel kernel.sh installed.
#
# Runs AFTER kernel.sh + common.sh + kernel_post.sh, BEFORE hid-tmff2.sh, so the
# final kernel + its kernel-devel are at /usr/src/kernels/<kver> and the build
# deps (gcc/make/...) common.sh might want are present.
#
# Mirrors the hid-tmff2 source-build pattern:
#   * derive the kernel uname id (never hardcoded) from the installed kernel,
#   * pick an OpenZFS git ref that SUPPORTS that kernel (META Linux-Maximum),
#   * build kmod + userspace RPMs against /usr/src/kernels/<kver>,
#   * install them, verify zfs.ko vermagic == kernel, and that depmod resolves it.
#
# POLICY per flavor:
#   stock        if the base kernel was KEPT (el<N> base) its kmod-zfs still
#                matches -> KEEP it, do nothing here. If stock had to swap the
#                base's Fedora kernel for the CentOS el<N> one, kernel.sh
#                dropped the base kmod -> fall through and REBUILD against the
#                el kernel (stable OpenZFS supports 6.12).
#   hwe          kernel swapped to fc<latest> -> REBUILD against the new kernel.
#   rt-el10      kernel-rt -> REBUILD against the RT kernel (PREEMPT_RT may break
#                the build/load -- feasibility-gated, see ZFS_REQUIRE below).
#   vanilla(-rt) mainline kernel -> REBUILD if a supporting OpenZFS ref exists
#                (stable Linux-Maximum, else master); else feasibility-gate.
#
# FEASIBILITY GATE: if ZFS genuinely cannot be built for this variant's kernel
# (no OpenZFS ref supports it, or PREEMPT_RT breaks the GPL-symbol modpost), we
# do NOT fake it -- we leave zfs absent for THAT variant only and keep the build
# green, unless ZFS_REQUIRE=1 is set (then we FATAL). The default keeps the matrix
# green per the project's "feasibility-gate honestly" rule.
#
# Set ZFS_REQUIRE=1 in the environment to turn a failed ZFS build into a hard
# FATAL for a variant where you EXPECT it to work (used as a guard).

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

FLAVOR="${KERNEL_FLAVOR:?KERNEL_FLAVOR must be set}"
ARCH="$(arch)"
KVER="$(kver_full)"                          # uname id, e.g. 7.0.12-201.fc44.x86_64
KMM="$(printf '%s' "${KVER}" | grep -oE '^[0-9]+\.[0-9]+')"   # 7.0
ZFS_REQUIRE="${ZFS_REQUIRE:-0}"

echo "=== zfs.sh: flavor=${FLAVOR} kernel=${KVER} (maj.min=${KMM}) ==="

# Emit a one-line machine-readable status the CI verify step / logs can grep.
zfs_status() { echo "ZFS_STATUS flavor=${FLAVOR} kernel=${KVER} $*"; }

# Soft-fail helper: honor the feasibility gate. With ZFS_REQUIRE=1 this is FATAL.
zfs_giveup() {
    local why="$1"
    if [ -n "${KEY:-}" ] && [ "${PREBUILD:-0}" = 1 ]; then
        rm -rf /tmp/zfs-stage; mkdir -p /tmp/zfs-stage
        echo "${why}" > /tmp/zfs-stage/giveup
        prebuilt_finish zfs "${KEY}" /tmp/zfs-stage
    fi
    if [ "${ZFS_REQUIRE}" = "1" ]; then
        echo "FATAL: ZFS required but unavailable for ${FLAVOR} (${KVER}): ${why}"; exit 1
    fi
    zfs_status "result=skipped reason=${why}"
    echo "--- zfs.sh: leaving ZFS absent for ${FLAVOR} (feasibility gate): ${why} ---"
    dnf clean all || true
    exit 0
}

# ---------------------------------------------------------------------------
# stock: keep the base's matching kmod-zfs. Just verify it's present + loadable.
# ---------------------------------------------------------------------------
if [ "${FLAVOR}" = "stock" ]; then
    echo "--- stock: keep base kmod-zfs if it matches ${KVER}, else rebuild ---"
    if rpm -q kmod-zfs >/dev/null 2>&1 && rpm -q zfs >/dev/null 2>&1; then
        # The base kmod targets the base kernel; confirm a zfs.ko exists for it.
        if find "/usr/lib/modules/${KVER}" -name 'zfs.ko*' 2>/dev/null | grep -q .; then
            zfs_status "result=kept source=base-kmod version=$(rpm -q --qf '%{VERSION}' kmod-zfs 2>/dev/null)"
            echo "stock OK: base kmod-zfs present for ${KVER}"
            exit 0
        fi
        echo "WARN: base kmod-zfs installed but no zfs.ko under /usr/lib/modules/${KVER}; rebuilding"
    else
        # Expected when kernel.sh swapped the base's Fedora kernel for the el
        # one (it drop_zfs'd the fc-built kmod); rebuild against ${KVER}.
        echo "--- no (matching) base kmod-zfs for ${KVER}; rebuilding from source ---"
    fi
    # fall through to a source rebuild.
fi

# ---------------------------------------------------------------------------
# All kernel-swapped flavors (+ stock fallback): rebuild OpenZFS from source.
# ---------------------------------------------------------------------------

# Pick the OpenZFS ref that supports this kernel (stable if possible, else master,
# else give up cleanly).
rc=0; ZREF="$(openzfs_ref_for_kernel "${KMM}")" || rc=$?
case "${rc}" in
    0) ;;
    1) zfs_giveup "no_openzfs_ref_supports_kernel_${KMM}" ;;
    *) echo "FATAL: cannot find out which OpenZFS supports ${KMM}; not shipping an image without ZFS over that"
       exit 1 ;;
esac
echo "--- building OpenZFS ${ZREF} against /usr/src/kernels/${KVER} ---"

test -d "/usr/src/kernels/${KVER}" \
    || zfs_giveup "missing_kernel_devel_tree_${KVER}"

# Build deps. CRB + EPEL are already enabled on the bluefin base; zlib-ng-compat
# -devel is the modern replacement for zlib-devel on el<N>/Fedora. Install what's
# available (some names differ across el/Fedora) -- the configure step will FATAL
# loudly if a hard dep is truly missing.
dnf -y install --setopt=install_weak_deps=False \
    gcc make autoconf automake libtool rpm-build kernel-rpm-macros \
    libtirpc-devel libblkid-devel libuuid-devel systemd-devel openssl-devel \
    libaio-devel libattr-devel libffi-devel libunwind-devel \
    pam-devel libcurl-devel \
    python3 python3-devel ncompress git-core dwarves \
    || { echo "FATAL: cannot install OpenZFS build deps"; zfs_giveup "build_deps_unavailable"; }
# zlib dev: prefer zlib-ng-compat-devel (el10/F), fall back to zlib-devel.
dnf -y install --setopt=install_weak_deps=False zlib-ng-compat-devel \
    || dnf -y install --setopt=install_weak_deps=False zlib-devel \
    || { echo "FATAL: no zlib dev package"; zfs_giveup "zlib_devel_unavailable"; }

# CRITICAL: out-of-tree module builds need a gcc that understands the attributes
# the kernel was built with. Fedora 7.0/fc44 kernels are built with gcc 16; the
# el10 base's default gcc is 14, which doesn't know the gcc-15+ __counted_by()
# attribute the headers use -- and scripts/Makefile.build builds modules with
# -Werror=attributes, so gcc 14 HARD-FAILS ("'counted_by' attribute directive
# ignored"), making the OpenZFS config test compile fail ("CONFIG_MODULES ... no").
# ensure_kernel_gcc activates gcc-toolset-15 (a self-contained newer gcc for el<N>,
# no glibc cascade) via PATH when the kernel needs a newer gcc. No-op on el<N>
# kernels (built with the el gcc already present).
ensure_kernel_gcc "${KVER}" || true
enable_ccache

KEY="$(prebuilt_key zfs "${KVER}" "${ZREF}")"
if prebuilt_restore zfs "${KEY}" /tmp/zfs-stage; then
    if [ -s /tmp/zfs-stage/giveup ]; then
        why="$(cat /tmp/zfs-stage/giveup)"; rm -rf /tmp/zfs-stage
        zfs_giveup "${why}"
    fi
    # Same files `make install` would put there. The directory links of a merged
    # /usr must stay links, and existing directories keep their mode.
    tar -C /tmp/zfs-stage -cf - . \
        | tar -C / --keep-directory-symlink --no-overwrite-dir -xf - \
        || { echo "FATAL: cannot install the prebuilt ZFS"; exit 1; }
    rm -rf /tmp/zfs-stage
    ldconfig
else
# Work in a scratch dir (cleaned up at the end).
WORK="$(build_workdir zfs)"; cd "${WORK}"

# Shallow-clone the chosen OpenZFS ref. For a tag this is one commit; for master
# we take the tip (Linux-Maximum already checked to cover this kernel).
git clone --depth 1 --branch "${ZREF}" https://github.com/openzfs/zfs.git \
    || git clone --depth 1 https://github.com/openzfs/zfs.git
cd zfs

# Build the kmod + matching userspace DIRECTLY (./configure && make && make
# install) -- NOT the `make rpm-kmod` RPM path. rpmbuild spawns a clean %build
# environment that does NOT inherit our gcc-toolset PATH, so its inner configure
# picks the el<N> system gcc again and fails ("C compiler cannot create
# executables"/-Werror=attributes). A direct make honors the gcc-toolset gcc we
# put on PATH via ensure_kernel_gcc, exactly like the hid-tmff2 source build does.
#
# We point configure at the EXACT kernel-devel so the resulting zfs.ko vermagic
# matches ${KVER}, and install userspace under /usr (sbindir=/usr/sbin etc.) so
# the zfs/zpool CLIs land on PATH. Passing --with-linux makes configure build
# BOTH the userspace and the kernel module (config=all, the default here).
# AUTOPOINT=true: on the Bluefin LTS base, autoreconf sees OpenZFS's bundled
# config/gettext.m4 stub (AM_GNU_GETTEXT) and runs autopoint, which FATALs on
# the missing AM_GNU_GETTEXT_VERSION ("Missing version" -- first hit 2026-07-17
# on :lts-rt after the base migration; the old ublue-os dx base didn't trigger
# it). ZFS has no translations, so neutralize autopoint instead of feeding it
# gettext metadata. Feasibility-gated like configure below.
AUTOPOINT=true ./autogen.sh \
    || { echo "autogen failed (autotools env changed?)"; zfs_giveup "openzfs_autogen_failed"; }
./configure \
    --prefix=/usr --sbindir=/usr/sbin --libdir=/usr/lib64 \
    --with-mounthelperdir=/usr/sbin --with-udevdir=/usr/lib/udev \
    --with-systemdunitdir=/usr/lib/systemd/system \
    --with-linux="/usr/src/kernels/${KVER}" \
    --with-linux-obj="/usr/src/kernels/${KVER}" \
    || { echo "configure failed (kernel ${KVER} likely unsupported by ${ZREF})"; zfs_giveup "openzfs_configure_failed"; }

# Build everything (userspace libs/CLIs + the kernel module). If modpost hits the
# PREEMPT_RT GPL-only-symbol wall (rt kernels), it blows up here -> feasibility gate.
if ! make -j"$(build_jobs)" 2>&1 | tee /tmp/zfs-build.log; then
    if grep -qiE 'GPL-incompatible|GPL-only symbol' /tmp/zfs-build.log; then
        zfs_giveup "preempt_rt_gpl_symbol_wall"
    fi
    zfs_giveup "openzfs_make_failed"
fi

# Install userspace + the kernel module. `make install` installs both: the
# userspace under --prefix, and the kmod under $(prefix)/lib/modules/${KVER}/extra
# (i.e. /usr/lib/modules/${KVER}/extra/, since prefix=/usr).
if [ "${PREBUILD:-0}" = 1 ]; then
    make install DESTDIR=/tmp/zfs-stage || zfs_giveup "zfs_make_install_failed"
    prebuilt_finish zfs "${KEY}" /tmp/zfs-stage
fi
# DONT_DELETE_MODULES_FILES: with DESTDIR set, OpenZFS assumes it is filling a
# package root and deletes every modules.* file of the kernel. depmod (below) brings
# most of them back, but not modules.builtin, modules.order and the like, and then
# modprobe calls every built-in module "not found" (images of 2026-10..11 had this).
make install DESTDIR=/ DONT_DELETE_MODULES_FILES=1 \
    || { echo "FATAL: 'make install' failed"; zfs_giveup "zfs_make_install_failed"; }

cd /; rm -rf "${WORK}"
fi

# Drop build-only cruft `make install` leaves behind: static libs (.a) and
# libtool archives (.la) for the zfs libs -- not needed at runtime on the image.
rm -f /usr/lib64/libzfs*.a /usr/lib64/libzfs*.la \
      /usr/lib64/libzpool*.a /usr/lib64/libzpool*.la \
      /usr/lib64/libnvpair*.a /usr/lib64/libnvpair*.la \
      /usr/lib64/libuutil*.a /usr/lib64/libuutil*.la \
      /usr/lib64/libzfsbootenv*.a /usr/lib64/libzfsbootenv*.la 2>/dev/null || true

# --- Verify: zfs.ko exists for THIS kernel, vermagic matches, depmod resolves. ---
ZKO="$(find "/usr/lib/modules/${KVER}" -name 'zfs.ko*' 2>/dev/null | head -1)"
[ -n "${ZKO}" ] || zfs_giveup "zfs.ko_not_installed_for_${KVER}"

VM="$(modinfo -F vermagic "${ZKO}" | awk '{print $1}')"
test "${VM}" = "${KVER}" \
    || { echo "FATAL: zfs.ko vermagic ${VM} != kernel ${KVER}"; zfs_giveup "vermagic_mismatch_${VM}"; }

# depmod so `modprobe zfs` would resolve at boot, then assert it WOULD resolve:
# --show-depends prints the full insmod chain for ${KVER} without touching the
# running kernel (we're in a container), and fails if zfs or any dep is missing
# from modules.dep. That is exactly the "would modprobe resolve at boot" check.
depmod "${KVER}"
modprobe --set-version "${KVER}" --show-depends zfs \
    || { echo "FATAL: 'modprobe zfs' would not resolve for ${KVER}"; zfs_giveup "modprobe_unresolved"; }

# Userspace sanity: the zfs CLI is present and reports the built version. We
# installed via `make install` (not RPM), so derive the version from `zfs version`
# (falls back to the ZREF tag) rather than `rpm -q zfs`.
command -v zfs >/dev/null \
    || { echo "FATAL: zfs userspace CLI missing after install"; zfs_giveup "zfs_cli_missing"; }
# NB: `zfs version` exits non-zero in a container (no /dev/zfs) and grep may not
# match; with set -e + pipefail a failing command-substitution assignment would
# abort the script -- so force the assignment to always succeed (|| true), then
# fall back to the ZREF tag.
ZVER="$( { zfs version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1; } || true)"
[ -n "${ZVER}" ] || ZVER="${ZREF#zfs-}"

zfs_status "result=built source=${ZREF} version=${ZVER} vermagic=${VM}"
echo "zfs.sh OK: OpenZFS ${ZREF} (v${ZVER}) built for ${KVER}, vermagic matches, modprobe resolves"
dnf clean all || true
echo "=== zfs.sh done (flavor=${FLAVOR}) ==="
