#!/usr/bin/env bash
#
# common.sh -- the shared "additions" applied to EVERY variant, independent of
# which kernel kernel.sh installed. Runs AFTER kernel.sh, BEFORE hid-tmff2.sh.
#
# Contains, verbatim in behavior from the original single-image Containerfile:
#   * ### PACKAGES        -- smartcard driver (COPR), U2F PAM, wheel tools, the
#                            profiling/observability suite, wireshark.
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

# --- Regular packages ------------------------------------------------------
dnf -y install --setopt=install_weak_deps=False \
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
#   * inert on el<N> 6.12.x kernels (stock :lts, rt :lts-rt) -- they lack
#     CONFIG_NTSYNC (verified absent, not backported), so the module won't exist
#     and /dev/ntsync won't appear. The package installs fine but does nothing.
#   * functional on :lts-hwe (now latest-Fedora 7.0.x, CONFIG_NTSYNC=m),
#     :lts-vanilla and :lts-vanilla-rt (mainline >= 6.14).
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

dnf clean all
echo "=== common.sh done ==="
