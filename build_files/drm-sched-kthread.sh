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
# SECOND gate (feasibility, like zfs.sh): if the series no longer applies/builds
# against the kernel of the day, the image ships STOCK modules and the build stays
# GREEN, emitting a greppable
#     DRM_SCHED_KTHREAD_STATUS flavor=<f> kernel=<k> result=skipped reason=<why>
# instead of failing. Rationale: a VR latency optimization must not block
# publishing an image that also carries unrelated fixes (it did, 2026-08-17, on
# the 7.1 -> 7.2 bump). Set DRM_SCHED_KTHREAD_REQUIRE=1 to restore hard failure.
# The gate stops once /usr is mutated -- see the marker further down.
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

# --- feasibility gate --------------------------------------------------------
# These three patches track a MOVING upstream target: drm/scheduler and amdgpu
# churn every release, so a kernel-line bump can leave them un-appliable through
# no fault of the image. That happened on 2026-08-17 when the vanilla COPR jumped
# 7.1 -> 7.2: patch 0001 was rejected, this script FATAL'd, and BOTH vanilla
# variants failed to publish -- so a latency optimization blocked the whole image,
# including unrelated fixes riding in the same build.
#
# Follow zfs.sh's precedent instead: a feature that genuinely cannot be built for
# this kernel is left ABSENT and the build stays green, rather than faked or fatal.
# The image then ships STOCK gpu-sched.ko + amdgpu.ko, and -- importantly -- the
# karg and modprobe.d drop-in are NOT written, so nothing references a backend
# that isn't there.
#
# This is deliberately NOT silent: the status line below is greppable in CI, and
# losing it is a real regression for VR (no "sub:<ring>" SCHED_FIFO submit
# kthreads). Set DRM_SCHED_KTHREAD_REQUIRE=1 to make it fatal again for variants
# where the feature is non-negotiable.
#
# The gate covers everything up to and including the pre-install verification.
# Past that point -- once modules are actually swapped in -- failures stay FATAL,
# because a half-swapped module set (patched gpu-sched.ko + stock amdgpu.ko, or a
# stale initramfs) is far worse than either consistent outcome.
DSK_REQUIRE="${DRM_SCHED_KTHREAD_REQUIRE:-0}"

dsk_status() { echo "DRM_SCHED_KTHREAD_STATUS flavor=${KERNEL_FLAVOR:-?} kernel=${KVER} $*"; }

dsk_giveup() {
    local why="${1:-unknown}"
    if [ -n "${KEY:-}" ] && [ "${PREBUILD:-0}" = 1 ]; then
        rm -rf "${OUT}"; mkdir -p "${OUT}"
        echo "${why}" > "${OUT}/giveup"
        prebuilt_finish gpu "${KEY}" "${OUT}"
    fi
    if [ "${DSK_REQUIRE}" = "1" ]; then
        dsk_status "result=failed reason=${why}"
        echo "FATAL: drm-sched-kthread is required (DRM_SCHED_KTHREAD_REQUIRE=1) but ${why}"
        exit 1
    fi
    dsk_status "result=skipped reason=${why}"
    echo "--- drm-sched-kthread.sh: leaving STOCK gpu-sched/amdgpu (feasibility gate): ${why} ---"
    echo "--- amdgpu.submit_kthread is NOT available in this image; VR submission"
    echo "    falls back to the stock ordered workqueue. Rebase the patches to fix. ---"
    # Never leave the extracted kernel tree behind -- it would land in the layer.
    cd / || true
    [ -n "${WORK:-}" ] && rm -rf "${WORK}"
    exit 0
}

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
enable_ccache

JOBS="$(build_jobs)"
WORK="$(build_workdir drm)"
SRC="${WORK}/linux-${TARV}"
# The build's three products: gpu-sched.ko, amdgpu.ko, gpu-sched.symvers.
OUT="${WORK}/out"
KEY="$(prebuilt_key gpu "${KVER}" "${TARV}")"
HDR="${KDIR}/include/drm/gpu_scheduler.h"
MIRRORED=()
restore_kdir() {
    [ -f "${WORK}/gpu_scheduler.h.orig" ] && install -m0644 "${WORK}/gpu_scheduler.h.orig" "${HDR}"
    for f in "${MIRRORED[@]:-}"; do [ -n "${f}" ] && rm -f "${f}"; done
    return 0   # with a prebuilt part there is nothing to restore
}

if prebuilt_restore gpu "${KEY}" "${OUT}"; then
    if [ -s "${OUT}/giveup" ]; then dsk_giveup "$(cat "${OUT}/giveup")"; fi
else

# --- fetch + extract only the driver dirs the patches touch ------------------
cd "${WORK}"
echo "--- fetching ${URL} ---"
# The COPR builds from the git tag, hours before kernel.org publishes the tarball
# (seen 2026-12-14 with 7.3.9). Fall back to the same tag from the stable git tree.
if ! curl -fL --retry 3 --retry-delay 2 -o "${TARBALL}" "${URL}"; then
    TARBALL="linux-${TARV}.tar.gz"
    URL="https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/snapshot/${TARBALL}"
    echo "--- tarball not published yet, fetching the git tag: ${URL} ---"
    curl -fL --retry 3 --retry-delay 2 -o "${TARBALL}" "${URL}" \
        || { echo "FATAL: cannot download ${URL}"; exit 1; }
fi
tar -xf "${TARBALL}" \
    "linux-${TARV}/drivers/gpu/drm/scheduler" \
    "linux-${TARV}/drivers/gpu/drm/amd" \
    "linux-${TARV}/include/drm/gpu_scheduler.h" \
    || { echo "FATAL: tarball missing expected paths (version skew?)"; exit 1; }

# --- apply the three patches (gated on any reject) ---------------------------
# fuzz tolerated for line-offset drift across point releases; a real reject means
# the series has rotted against this kernel -> feasibility gate (see dsk_giveup),
# NOT a silently stock/half module set.
cd "${SRC}"
for p in "${PATCHDIR}"/0001-*.patch "${PATCHDIR}"/0002-*.patch "${PATCHDIR}"/0003-*.patch; do
    echo "--- applying $(basename "${p}") ---"
    patch -p1 --fuzz=3 --no-backup-if-mismatch < "${p}" \
        || dsk_giveup "patch_rejected:$(basename "${p}"):${TARV}"
done
# --- amdgpu display fix for PREEMPT_RT (independent of the series above) ------
# On DCN 3.2 (RX 7900) the bandwidth validation frees memory inside the kernel's
# FPU section. On an RT kernel that free can sleep; the display maths then goes on
# in registers that belong to user programs, which corrupts them silently (garbled
# video, GPU hangs). Not fixed upstream as of 7.3.10. See the patch descriptions.
# Each patch is optional: once upstream has the fix it stops applying, and that must
# not cost us the submit backend. The status line is greppable in CI; if it says
# "skipped", check whether upstream fixed it, or boot with amdgpu.dcdebugmask=0x20000.
apply_optional() {  # <status tag> <directory under patches/>
    local p n
    for p in "${SCRIPT_DIR}/patches/$2"/000*.patch; do
        n="$(basename "${p}")"
        if patch -p1 --fuzz=0 --dry-run --force < "${p}" >/dev/null; then
            patch -p1 --fuzz=0 --no-backup-if-mismatch < "${p}"
            echo "$1 kernel=${KVER} patch=${n} result=applied"
        else
            echo "$1 kernel=${KVER} patch=${n} result=skipped reason=does_not_apply"
        fi
    done
}
apply_optional DC_FPU_RT_STATUS amdgpu-dc-fpu-rt
# --- amdgpu: video encoding from high priority contexts (optional as well) ----
# On VCN 4.0 (RX 7900) every encode submission of a HIGH priority context is
# refused with EINVAL. Not fixed upstream as of 7.4. See the patch description.
apply_optional VCN_PRIO_STATUS amdgpu-vcn-prio
# Belt: no stray .rej survived a partial apply.
if find "${SRC}" -name '*.rej' | grep -q .; then
    echo "reject files present after patching:"; find "${SRC}" -name '*.rej'
    dsk_giveup "patch_rejected:rej_files:${TARV}"
fi

# --- prep the kernel-devel (objtree) tree ------------------------------------
# 1) install the patched gpu_scheduler.h so BOTH modules see the new struct.
# 2) mirror the driver trace headers into the objtree at their in-tree relative
#    paths -- define_trace.h resolves TRACE_INCLUDE_PATH against objtree, and
#    kernel-devel ships no driver sources there (else: "gpu_scheduler_trace.h: No
#    such file or directory"). Back up whatever we overwrite so the shipped
#    kernel-devel is left pristine.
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
# A compile failure here means the patches APPLIED but no longer fit the tree
# (fuzz landed them somewhere subtly wrong, or upstream changed a signature they
# depend on). That is patch rot too, so it is gated the same way.
make -C "${KDIR}" M="${SRC}/drivers/gpu/drm/scheduler" modules "-j${JOBS}" \
    || dsk_giveup "module_build_failed:gpu-sched"
make -C "${KDIR}" M="${SRC}/drivers/gpu/drm/amd/amdgpu" \
     KBUILD_EXTRA_SYMBOLS="${SRC}/drivers/gpu/drm/scheduler/Module.symvers" \
     modules "-j${JOBS}" \
    || dsk_giveup "module_build_failed:amdgpu"

mkdir -p "${OUT}"
cp "${SRC}/drivers/gpu/drm/scheduler/gpu-sched.ko" "${SRC}/drivers/gpu/drm/amd/amdgpu/amdgpu.ko" "${OUT}/" \
    || dsk_giveup "module_missing"
cp "${SRC}/drivers/gpu/drm/scheduler/Module.symvers" "${OUT}/gpu-sched.symvers"
# Debug info is ~95% of amdgpu.ko and is dropped before shipping anyway (below).
strip --strip-debug "${OUT}/gpu-sched.ko" "${OUT}/amdgpu.ko"
prebuilt_finish gpu "${KEY}" "${OUT}"
fi

GSKO="${OUT}/gpu-sched.ko"
AMKO="${OUT}/amdgpu.ko"
test -f "${GSKO}" || dsk_giveup "module_missing:gpu-sched.ko"
test -f "${AMKO}" || dsk_giveup "module_missing:amdgpu.ko"

# --- verify BEFORE installing (vermagic + the new params actually landed) ----
# Still gated: nothing has been swapped into /usr yet, so giving up here leaves a
# perfectly consistent stock image.
for ko in "${GSKO}" "${AMKO}"; do
    vm="$(modinfo -F vermagic "${ko}" | awk '{print $1}')"
    test "${vm}" = "${KVER}" \
        || dsk_giveup "vermagic_mismatch:$(basename "${ko}"):${vm}"
done
modinfo "${AMKO}" | grep -qiE '^parm:[[:space:]]*submit_kthread' \
    || dsk_giveup "verify_failed:amdgpu_no_submit_kthread_param"
modinfo "${GSKO}" | grep -qiE '^parm:[[:space:]]*kthread_cpus' \
    || dsk_giveup "verify_failed:gpu-sched_no_kthread_cpus_param"
# Also true for a prebuilt module, where the patch step above did not run here.
if grep -qa 'DC FPU section lost by a sleep' "${AMKO}"; then
    echo "DC_FPU_RT_STATUS kernel=${KVER} module=fixed"
else
    echo "DC_FPU_RT_STATUS kernel=${KVER} module=NOT_fixed"
fi
grep -q drm_sched_kthread_apply_cpus "${OUT}/gpu-sched.symvers" \
    || dsk_giveup "verify_failed:missing_drm_sched_kthread_apply_cpus_export"

# ---------------------------------------------------------------------------
# PAST THIS LINE the gate no longer applies: we are about to mutate /usr, and a
# half-swapped module set or a stale initramfs must fail the build loudly.
# ---------------------------------------------------------------------------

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
# Keeps the in-image initramfs consistent with the swapped /usr modules
# regardless of load order.
regen_initramfs "${KVER}"

# Restore the devel tree pristine WHILE ${WORK} (the header backup) still exists,
# then disable the trap and clean up. (On any earlier failure the trap fires with
# ${WORK} intact.)
restore_kdir
trap - EXIT
cd /
rm -rf "${WORK}"
dnf clean all

dsk_status "result=built"
echo "=== drm-sched-kthread.sh done: gpu-sched.ko + amdgpu.ko swapped (vermagic ${KVER}), karg + modprobe.d installed ==="
