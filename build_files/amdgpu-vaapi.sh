#!/usr/bin/env bash
#
# amdgpu-vaapi.sh -- install AMD's el<N> mesa VA driver so VAAPI works at all on
# this image. Kernel-independent, so it runs for every variant.
#
# WHY THIS IS NEEDED
#   el<N> ships NO VA driver whatsoever. appstream/crb/epel have no
#   mesa-va-drivers; negativo17 (epel-multimedia) ships mesa but not the VA
#   driver; RPM Fusion EL10 has no mesa packages at all; and the distro's own
#   /usr/lib64/libgallium-*.so is built WITHOUT the VA state tracker (it does not
#   export __vaDriverInit). So /usr/lib64/dri contains no *_drv_video.so and every
#   VAAPI consumer silently falls back to software.
#
#   For gnome-remote-desktop that means "[RDP] Did not initialize VAAPI" and
#   encoding through grd_rdp_sw_encoder_ca_encode_progressive_frame -- software
#   RemoteFX progressive, on the CPU -- while the RDP client is busy advertising
#   "H264 (AVC444): true, H264 (AVC420): true". grd only produces H.264 via VAAPI
#   or NVENC, so on an AMD box that capability goes unused.
#
#   The two obvious off-distro candidates do NOT work here, both verified:
#     * RPM Fusion's mesa-va-drivers-freeworld (fc<N>) is a real, self-contained
#       driver, but it is built against Fedora's glibc and needs GLIBC_2.43 --
#       el10 has 2.39, so it cannot load.
#     * AlmaLinux's mesa-va-drivers is three symlinks pointing at a libgallium
#       with no VA frontend at all, and wants libLLVM.so.21.1 besides.
#
#   AMD's own repo.radeon.com graphics stack IS built for el<N>: right glibc,
#   same mesa line as the distro, and it brings its own LLVM. Verified against an
#   RX 7900 XTX (navi31) before this went in -- vainfo reported VAEntrypointEncSlice
#   for H264 ConstrainedBaseline/Main/High, HEVC Main/Main10 and AV1 Profile0.
#
# HOW IT STAYS OUT OF THE SYSTEM MESA'S WAY
#   Everything installs under /opt/amdgpu; the distro's GL, Vulkan and gbm are
#   untouched (we deliberately do NOT install mesa-amdgpu-vulkan-drivers -- the
#   distro's RADV already works and grd initializes Vulkan fine). The package's
#   own %post symlinks ONLY the *_drv_video.so files into /usr/lib64/dri, so
#   libva finds them on its default search path: no LIBVA_DRIVERS_PATH needed,
#   and the benefit is system-wide rather than grd-specific.
#
# THE ONE FIXUP WE HAVE TO MAKE
#   AMD bakes no RPATH into libgallium and ships no ld.so.conf.d entry, so the
#   symlinked driver cannot find its libLLVM.so.22.1amdgpu. Putting
#   /opt/amdgpu/lib64 on the GLOBAL library path would let AMD's libdrm.so.2
#   shadow the system one for every process on the box, so instead we symlink
#   ONLY the LLVM into /usr/lib64. Its soname is AMD-specific (it ends in
#   "amdgpu"), so nothing else can ever resolve to it by accident, and the driver
#   satisfies everything else from the system libdrm. Verified: with just that
#   one symlink visible, the driver resolves cleanly.
#
# FOOTPRINT OUTSIDE /opt/amdgpu
#   Audited: exactly one packaged file, /lib/udev/rules.d/91-amdgpu-pro-modeset.rules,
#   which is `KERNEL=="controlD[0-9]*" ... MODE="0600"`. controlD* DRM nodes have
#   not been created since Linux 3.12, so on this kernel the rule matches nothing
#   and is inert. Left in place rather than deleted, so `rpm -V` stays clean.
#   Everything else we add is four symlinks: the three *_drv_video.so and the
#   AMD-sonamed LLVM.
#
# SELF-DISABLING
#   Skipped entirely if the distro ever starts shipping its own VA driver.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

echo "=== amdgpu-vaapi.sh: install AMD's mesa VA driver (el$(el_version)) ==="

EL="$(el_version)"
ARCH="$(arch)"
REPO_ID="amdgpu-graphics"
AMD_BASE="https://repo.radeon.com/graphics"

# AMD's "latest" symlink LAGS the numbered channels -- it resolved to mesa
# 26.0.0 / LLVM 20.1 while channel 26.13 carries 26.1.3 / LLVM 22.1 (the build
# actually validated on hardware). So walk the numbered channels high->low and
# take the first that has an el<N> tree for this arch, mirroring lib.sh's Koji
# scraping idiom. Falls back to "latest" only if the listing can't be read.
amd_latest_channel() {
    local c
    for c in $(curl -fsSL --retry 3 "${AMD_BASE}/" 2>/dev/null \
               | grep -oE '>[0-9]+\.[0-9]+/' | tr -d '>/' | sort -V | tac); do
        if curl -fsSL --retry 2 -o /dev/null \
             "${AMD_BASE}/${c}/el/${EL}/main/${ARCH}/repodata/repomd.xml" 2>/dev/null; then
            printf '%s' "${c}"; return 0
        fi
    done
    return 1
}

AMD_CHANNEL="$(amd_latest_channel || echo latest)"
echo "AMD graphics channel: ${AMD_CHANNEL}"
REPO_URL="${AMD_BASE}/${AMD_CHANNEL}/el/${EL}/main/${ARCH}/"
# Signs the graphics repo as well as ROCm; key id 9386B48A1A693C5C, checked
# against the packages' own RSA/SHA512 header signature.
REPO_KEY="https://repo.radeon.com/rocm/rocm.gpg.key"

# --- guard: has the distro caught up? ---------------------------------------
if ls /usr/lib64/dri/*_drv_video.so >/dev/null 2>&1; then
    echo "amdgpu-vaapi.sh: SKIP -- /usr/lib64/dri already has a VA driver; this step is now dead weight and can be deleted"
    echo "=== amdgpu-vaapi.sh done (skipped) ==="
    exit 0
fi

# --- repo (left DISABLED on the final image, like every other third party) ---
cat > "/etc/yum.repos.d/${REPO_ID}.repo" <<EOF
[${REPO_ID}]
name=AMD graphics (mesa VA driver) - el${EL}
baseurl=${REPO_URL}
enabled=0
gpgcheck=1
gpgkey=${REPO_KEY}
EOF

dnf -y --enablerepo="${REPO_ID}" install --setopt=install_weak_deps=False \
    mesa-amdgpu-va-drivers

# --- the LLVM symlink (see header) ------------------------------------------
AMD_LLVM="$(find /opt/amdgpu/lib64 -maxdepth 1 -name 'libLLVM.so.*amdgpu' | head -1)"
[ -n "${AMD_LLVM}" ] \
    || { echo "FATAL: AMD's libLLVM not found under /opt/amdgpu/lib64"; exit 1; }
ln -sfn "${AMD_LLVM}" "/usr/lib64/$(basename "${AMD_LLVM}")"

# --- the %post symlinks: verify, and create them if the scriptlet was skipped -
install -d -m0755 /usr/lib64/dri
for drv in /opt/amdgpu/lib64/dri/*_drv_video.so; do
    [ -e "/usr/lib64/dri/$(basename "${drv}")" ] \
        || ln -sfn "${drv}" "/usr/lib64/dri/$(basename "${drv}")"
done

# --- verify ------------------------------------------------------------------
test -e /usr/lib64/dri/radeonsi_drv_video.so \
    || { echo "FATAL: radeonsi_drv_video.so not visible on libva's default path"; exit 1; }
readlink -f /usr/lib64/dri/radeonsi_drv_video.so

# The driver must resolve with NOTHING extra on the library path -- that is the
# whole point of the single uniquely-sonamed LLVM symlink.
if ldd /usr/lib64/dri/radeonsi_drv_video.so 2>&1 | grep -q 'not found'; then
    echo "FATAL: unresolved libraries in the VA driver:"
    ldd /usr/lib64/dri/radeonsi_drv_video.so 2>&1 | grep 'not found'
    exit 1
fi

# And it must actually be a VA driver, not a stub (AlmaLinux's is a stub).
# grep -a, not nm: binutils is not guaranteed in every build stage and the
# symbol lives in .dynstr either way.
grep -qa '__vaDriverInit' "$(readlink -f /usr/lib64/dri/radeonsi_drv_video.so)" \
    || { echo "FATAL: no __vaDriverInit export -- this is not a working VA driver"; exit 1; }

echo "VAAPI OK: $(rpm -q mesa-amdgpu-va-drivers), driver resolves and exports __vaDriverInit"

dnf clean all
echo "=== amdgpu-vaapi.sh done ==="
