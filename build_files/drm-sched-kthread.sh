#!/usr/bin/env bash
#
# drm-sched-kthread.sh -- bake the opt-in RT kthread_worker submission backend
# for drm-sched + amdgpu into the image. This is what gives the "sub:<ring>"
# SCHED_FIFO submit kthreads (amdgpu.submit_kthread=1) so GPU command submission
# survives RT userspace (VR: basalt at FIFO 80 + smooth submission). Replaces the
# fragile per-kernel `ostree admin unlock --hotfix` overlay that a kernel bump
# (7.1.2 -> 7.1.3) silently wiped -- vermagic-rejected modules + a demoted hotfix
# deployment left `amdgpu.submit_kthread` logged "unknown parameter ... ignored".
#
# GATED to the Fedora vanilla / vanilla-rt kernels: the three patches target THIS
# amdgpu + drm-scheduler source. The el10/hwe kernels are a different tree and the
# user boots vanilla-rt, so for every other flavor this is a no-op.
#
# Mechanism: rebuild gpu-sched.ko + amdgpu.ko from the matching mainline kernel.org
# source (the @kernel-vanilla/stable COPR kernel IS mainline stable; these driver
# dirs match the upstream tarball -- proven historically and re-verified per build
# by a fuzz=0/low patch apply + a vermagic + module-param check) with our patches,
# against the installed kernel-devel, then swap BOTH modules together (patch 1
# changes struct drm_gpu_scheduler layout, so a stock amdgpu.ko must never load
# against the patched gpu-sched.ko, and vice-versa).
#
# Runs AFTER kernel.sh (kernel-devel present at /usr/src/kernels/<kver>, writable
# at build time) and AFTER hid-tmff2.sh (we mutate the devel tree's headers, then
# restore them -- keep it last among the kmod steps so nothing else is affected).

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# --- flavor gate -------------------------------------------------------------
case "${KERNEL_FLAVOR:-}" in
    vanilla|vanilla-rt) ;;
    *)
        echo "=== drm-sched-kthread.sh: flavor '${KERNEL_FLAVOR:-unset}' is not vanilla*, skipping ==="
        exit 0
        ;;
esac

KVER="$(kver_full)"                       # e.g. 7.1.3-300.vanilla.fc44.x86_64+rt
KDIR="/usr/src/kernels/${KVER}"
MODDIR="/usr/lib/modules/${KVER}/kernel/drivers/gpu/drm"
PATCHDIR="${SCRIPT_DIR}/patches/drm-sched-kthread"

echo "=== drm-sched-kthread.sh: building submit_kthread backend against ${KVER} ==="
test -d "${KDIR}"    || { echo "FATAL: kernel-devel tree ${KDIR} missing"; exit 1; }
test -d "${MODDIR}"  || { echo "FATAL: module dir ${MODDIR} missing"; exit 1; }
test -f "${MODDIR}/scheduler/gpu-sched.ko.xz"  || { echo "FATAL: stock gpu-sched.ko.xz missing"; exit 1; }
test -f "${MODDIR}/amd/amdgpu/amdgpu.ko.xz"    || { echo "FATAL: stock amdgpu.ko.xz missing"; exit 1; }

# --- upstream mainline version -> kernel.org tarball -------------------------
# The mainline base is the VERSION component of the uname id (the part before the
# first '-'): 7.1.4-301.vanilla.fc44.x86_64+rt -> 7.1.4. Derived from KVER (not an
# `rpm -q` pipeline, which exits non-zero for the not-installed sibling package
# and, under `set -o pipefail`, would kill the script on the assignment).
# The kernel.org tarball for an x.y.0 release drops the trailing .0 (linux-7.1.tar.xz).
UVER="${KVER%%-*}"
[ -n "${UVER}" ] || { echo "FATAL: cannot derive upstream kernel version from '${KVER}'"; exit 1; }
MAJ="${UVER%%.*}"
case "${UVER}" in
    *.0) TARV="${UVER%.0}" ;;
    *)   TARV="${UVER}" ;;
esac
TARBALL="linux-${TARV}.tar.xz"
URL="https://cdn.kernel.org/pub/linux/kernel/v${MAJ}.x/${TARBALL}"

# --- build deps + toolchain alignment ----------------------------------------
# gcc/make/binutils are in the base; add the kmod-build bits. xz for the tarball +
# the module recompression, patch to apply, elfutils-libelf-devel for modpost.
dnf -y install --setopt=install_weak_deps=False \
    xz patch elfutils-libelf-devel

# The vanilla kernels are built with a newer gcc than the el10 base ships; align
# the host gcc major so the out-of-tree build doesn't trip -Werror=attributes
# (gcc-16 __counted_by). Shared with hid-tmff2.sh / zfs.sh. No-op if already ok.
ensure_kernel_gcc "${KVER}" || true

JOBS="$(build_jobs)"
WORK="$(mktemp -d)"
SRC="${WORK}/linux-${TARV}"

# --- fetch + extract only the driver dirs the patches touch ------------------
cd "${WORK}"
echo "--- fetching ${URL} ---"
curl -fL --retry 3 --retry-delay 2 -o "${TARBALL}" "${URL}" \
    || { echo "FATAL: cannot download ${URL}"; exit 1; }
tar -xf "${TARBALL}" \
    "linux-${TARV}/drivers/gpu/drm/scheduler" \
    "linux-${TARV}/drivers/gpu/drm/amd" \
    "linux-${TARV}/include/drm/gpu_scheduler.h" \
    || { echo "FATAL: tarball missing expected paths (version skew?)"; exit 1; }

# --- apply the three patches (FATAL on any reject) ---------------------------
# fuzz tolerated for line-offset drift across point releases; a real reject aborts
# the whole image build (red) rather than silently shipping a stock/half module.
cd "${SRC}"
for p in "${PATCHDIR}"/0001-*.patch "${PATCHDIR}"/0002-*.patch "${PATCHDIR}"/0003-*.patch; do
    echo "--- applying $(basename "${p}") ---"
    patch -p1 --fuzz=3 --no-backup-if-mismatch < "${p}" \
        || { echo "FATAL: $(basename "${p}") did not apply cleanly to ${TARV}"; exit 1; }
done
# Belt: no stray .rej survived a partial apply.
if find "${SRC}" -name '*.rej' | grep -q .; then
    echo "FATAL: reject files present after patching"; find "${SRC}" -name '*.rej'; exit 1
fi

# --- prep the kernel-devel (objtree) tree ------------------------------------
# 1) install the patched gpu_scheduler.h so BOTH modules see the new struct.
# 2) mirror the driver trace headers into the objtree at their in-tree relative
#    paths -- define_trace.h resolves TRACE_INCLUDE_PATH against objtree, and
#    kernel-devel ships no driver sources there (else: "gpu_scheduler_trace.h: No
#    such file or directory"). Back up whatever we overwrite so the shipped
#    kernel-devel is left pristine.
HDR="${KDIR}/include/drm/gpu_scheduler.h"
MIRRORED=()
restore_kdir() {
    [ -f "${WORK}/gpu_scheduler.h.orig" ] && install -m0644 "${WORK}/gpu_scheduler.h.orig" "${HDR}"
    for f in "${MIRRORED[@]:-}"; do [ -n "${f}" ] && rm -f "${f}"; done
}
trap 'restore_kdir' EXIT

cp -a "${HDR}" "${WORK}/gpu_scheduler.h.orig"
install -m0644 "${SRC}/include/drm/gpu_scheduler.h" "${HDR}"

while IFS= read -r h; do
    rel="${h#"${SRC}"/}"
    dst="${KDIR}/${rel}"
    [ -e "${dst}" ] || MIRRORED+=("${dst}")   # only remove ones we create
    install -D -m0644 "${h}" "${dst}"
done < <(find "${SRC}/drivers/gpu/drm/scheduler" "${SRC}/drivers/gpu/drm/amd" -name '*trace*.h')

# --- build: scheduler first (exports the symbol amdgpu imports), then amdgpu --
make -C "${KDIR}" M="${SRC}/drivers/gpu/drm/scheduler" modules "-j${JOBS}"
make -C "${KDIR}" M="${SRC}/drivers/gpu/drm/amd/amdgpu" \
     KBUILD_EXTRA_SYMBOLS="${SRC}/drivers/gpu/drm/scheduler/Module.symvers" \
     modules "-j${JOBS}"

GSKO="${SRC}/drivers/gpu/drm/scheduler/gpu-sched.ko"
AMKO="${SRC}/drivers/gpu/drm/amd/amdgpu/amdgpu.ko"
test -f "${GSKO}" || { echo "FATAL: gpu-sched.ko did not build"; exit 1; }
test -f "${AMKO}" || { echo "FATAL: amdgpu.ko did not build"; exit 1; }

# --- verify BEFORE installing (vermagic + the new params actually landed) ----
for ko in "${GSKO}" "${AMKO}"; do
    vm="$(modinfo -F vermagic "${ko}" | awk '{print $1}')"
    test "${vm}" = "${KVER}" \
        || { echo "FATAL: $(basename "${ko}") vermagic ${vm} != ${KVER}"; exit 1; }
done
modinfo "${AMKO}" | grep -qiE '^parm:[[:space:]]*submit_kthread' \
    || { echo "FATAL: built amdgpu.ko has no submit_kthread param (patch 2 misapplied)"; exit 1; }
modinfo "${GSKO}" | grep -qiE '^parm:[[:space:]]*kthread_cpus' \
    || { echo "FATAL: built gpu-sched.ko has no kthread_cpus param (patch 3 misapplied)"; exit 1; }
grep -q drm_sched_kthread_apply_cpus "${SRC}/drivers/gpu/drm/scheduler/Module.symvers" \
    || { echo "FATAL: gpu-sched.ko does not export drm_sched_kthread_apply_cpus"; exit 1; }

# --- strip + recompress EXACTLY like the stock rpm modules -------------------
# Stock Fedora modules are .ko.xz with --check=crc32; plain `xz -9` defaults to
# CRC64, which the kernel's in-module decompressor REJECTS -> amdgpu silently
# fails to load -> boot lands on simpledrm. (Hard-won; do not "simplify" this.)
strip --strip-debug "${GSKO}" "${AMKO}"
xz --check=crc32 --lzma2=dict=1MiB -f "${GSKO}" "${AMKO}"

install -m0644 "${GSKO}.xz" "${MODDIR}/scheduler/gpu-sched.ko.xz"
install -m0644 "${AMKO}.xz" "${MODDIR}/amd/amdgpu/amdgpu.ko.xz"
depmod "${KVER}"

# --- karg + kthread affinity, only for these (vanilla*) images ---------------
# karg via bootc kargs.d so it's part of the image (survives every update); the
# module ignores it harmlessly if somehow loaded stock. modprobe.d sets the
# boot-time CPU affinity for the GPU kthreads (patch 3); NUMA node 0 = the box's
# housekeeping cores (matches the isolcpus/nohz_full split). Userspace can still
# retune both (vr-latency-tune chrt's the sub:* threads above basalt).
install -D -m0644 /dev/stdin /usr/lib/bootc/kargs.d/50-drm-sched-kthread.toml <<'EOF'
# Enable the opt-in RT kthread_worker submission backend baked into amdgpu.
# gfx + compute rings get "sub:<ring>" SCHED_FIFO submit kthreads.
kargs = ["amdgpu.submit_kthread=1"]
match-architectures = ["x86_64"]
EOF

install -D -m0644 /dev/stdin /usr/lib/modprobe.d/gpu-kthread-cpus.conf <<'EOF'
# Boot-time CPU affinity for all GPU kthreads (gpu_sched.kthread_cpus, patch 3).
# 0-7,16-23 = GPU NUMA node 0 housekeeping cores (mirrors irqaffinity/isolcpus).
options gpu_sched kthread_cpus=0-7,16-23
EOF

# --- refresh the initramfs so any early-loaded copy is the patched one -------
# Same args as kernel.sh's regen_initramfs (lvm/storage, portable) -- inlined
# because that helper lives in kernel.sh, not lib.sh. Keeps the in-image
# initramfs consistent with the swapped /usr modules regardless of load order.
echo "--- regenerating initramfs for ${KVER} (lvm/storage) ---"
dracut --force --no-hostonly --add "lvm dm" --kver "${KVER}" \
    "/usr/lib/modules/${KVER}/initramfs.img" \
    || { echo "FATAL: dracut failed for ${KVER}"; exit 1; }
test -s "/usr/lib/modules/${KVER}/initramfs.img" \
    || { echo "FATAL: initramfs.img not produced for ${KVER}"; exit 1; }

# Restore the devel tree pristine WHILE ${WORK} (the header backup) still exists,
# then disable the trap and clean up. (On any earlier failure the trap fires with
# ${WORK} intact.)
restore_kdir
trap - EXIT
cd /
rm -rf "${WORK}"
dnf clean all

echo "=== drm-sched-kthread.sh done: gpu-sched.ko + amdgpu.ko swapped (vermagic ${KVER}), karg + modprobe.d installed ==="
