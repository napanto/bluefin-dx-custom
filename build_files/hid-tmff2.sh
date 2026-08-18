#!/usr/bin/env bash
#
# hid-tmff2.sh -- build & install the out-of-tree hid-tmff2 (Thrustmaster T300RS
# force-feedback) kmod. Runs LAST (after kernel.sh + common.sh), so it builds
# against WHATEVER kernel kernel.sh left installed -- works for ALL variants.
#
# kernel.sh guarantees the matching kernel-devel is at /usr/src/kernels/<kver>.
# We derive <kver> from the installed kernel (never hardcoded), build only the
# FFB driver (hid-tmff-new.ko), verify its vermagic == the installed kernel
# (fail loudly otherwise) and that it carries the 044f:b66e alias, install it,
# depmod, and drop a modules-load.d + the deadzone udev rule from the clone.
#
# The other two Thrustmaster udev rules (wheel-perms, uaccess) are COPY'd by the
# Containerfile from files/udev/.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

KVER="$(kver_full)"
echo "=== hid-tmff2.sh: building against kernel ${KVER} ==="
test -d "/usr/src/kernels/${KVER}" \
    || { echo "FATAL: kernel-devel tree /usr/src/kernels/${KVER} missing"; exit 1; }

# Build deps (gcc/make already in base). git-core to clone, elfutils-libelf-devel
# for the module build. No weak deps.
dnf -y install --setopt=install_weak_deps=False git-core elfutils-libelf-devel

# Align the host gcc to the kernel's gcc major before building (see zfs.sh): the
# Fedora 7.0/fc44 (hwe) and vanilla mainline kernels are built with a newer gcc
# than the el10 base ships, and the out-of-tree module build trips
# -Werror=attributes (gcc-16 __counted_by) otherwise. No-op for el<N> kernels.
ensure_kernel_gcc "${KVER}" || true

WORK="$(mktemp -d)"; cd "${WORK}"
git clone --recurse-submodules --depth 1 \
    https://github.com/Kimplul/hid-tmff2.git
cd hid-tmff2

# Build ONLY the FFB driver (hid-tmff-new.ko); do NOT build the hid-tminit
# submodule (loading it would race the in-tree driver).
make -C . KDIR="/usr/src/kernels/${KVER}"
test -f hid-tmff-new.ko \
    || { echo "FATAL: hid-tmff-new.ko did not build"; exit 1; }

# Verify vermagic matches the installed kernel BEFORE installing.
VM="$(modinfo -F vermagic ./hid-tmff-new.ko | awk '{print $1}')"
test "${VM}" = "${KVER}" \
    || { echo "FATAL: hid-tmff-new.ko vermagic ${VM} != kernel ${KVER}"; exit 1; }
modinfo ./hid-tmff-new.ko | grep -qi 'B66E' \
    || { echo "FATAL: hid-tmff-new.ko missing the 044f:b66e alias"; exit 1; }

# Install ONLY hid-tmff-new.ko into the kernel's extra/ tree, depmod, and add a
# modules-load.d drop-in so it autoloads at boot.
install -D -m0644 ./hid-tmff-new.ko \
    "/usr/lib/modules/${KVER}/extra/hid-tmff2/hid-tmff-new.ko"
depmod "${KVER}"
printf '%s\n' 'hid-tmff-new' > /usr/lib/modules-load.d/hid-tmff2.conf

# Ship the deadzone/jscal rule straight from the clone.
# The deadzone rule used to live in the clone, but upstream deleted it
# (verified 2026-08-19: no udev/ directory and no *.rules anywhere in the tree),
# which broke every build with
#   install: cannot stat './udev/99-thrustmaster.rules': No such file or directory
# It is now vendored at files/udev/99-thrustmaster.rules and COPY'd by the
# Containerfile. Still prefer the clone's copy, so upstream wins automatically if
# it ever comes back.
if [ -f ./udev/99-thrustmaster.rules ]; then
    install -D -m0644 ./udev/99-thrustmaster.rules \
        /usr/lib/udev/rules.d/99-thrustmaster.rules
    echo "deadzone rule: taken from the clone (upstream ships it again)"
else
    test -f /usr/lib/udev/rules.d/99-thrustmaster.rules \
        || { echo "FATAL: upstream dropped the deadzone rule and no vendored copy was COPY'd in"; exit 1; }
    echo "deadzone rule: upstream no longer ships one; using the vendored copy"
fi

echo "hid-tmff2 OK: installed hid-tmff-new.ko (vermagic ${VM}) + udev rule"
cd /; rm -rf "${WORK}"
dnf clean all
echo "=== hid-tmff2.sh done ==="
