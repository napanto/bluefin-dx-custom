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
# ### MUTTER PIN -- TEMPORARY workaround for the mutter-49.4-6 GNOME-Shell crash
# ===========================================================================
# TEMPORARY WORKAROUND (remove once upstream ships a fixed mutter):
# The bluefin/el<N> base bumped mutter to 49.4-6.el<N>, which CRASHES GNOME Shell
# on startup -- gnome-shell -> meta_context_start in libmutter aborts via a fatal
# g_log, GDM then crash-loops to a blank screen. The KNOWN-GOOD version is
# 49.4-4.el<N>, which boots fine alongside the COPR gnome-shell-49.5-100.el<N>...
# already in this image. So we DOWNGRADE mutter (+ mutter-common and any other
# installed mutter-* subpackage that must version-match) back to 49.4-4.el<N> and
# versionlock it, so the FINAL image ships -4 no matter what -6 the base brought in.
#
# Do NOT touch gnome-shell -- it stays at 49.5-100..., which pairs fine with -4.
#
# A parallel research effort may supersede this with the proper upstream fix; this
# whole step should then be deleted.
#
# Source of 49.4-4: the enabled CentOS Stream <N> AppStream repo STILL CARRIES -4
# (it ships -3/-4/-6 concurrently), so a plain dnf install at the exact -4 NEVRA
# downgrades cleanly with full dep resolution -- no external repo needed. If a
# future AppStream compose ever drops -4, we FALL BACK to the exact -4 RPMs from
# the CentOS Stream build system (kojihub.stream.centos.org), downloaded + locally
# installed like the nicstat/llvm patterns. The el version is derived (never
# hardcoded el10).
MUTTER_GOOD="49.4-4.el${EL}"
echo "--- mutter pin: forcing mutter -> ${MUTTER_GOOD} (workaround for -6 GDM crash) ---"

# Enumerate the mutter-* subpackages ACTUALLY installed (the base ships just
# `mutter` + `mutter-common`; deriving the set keeps -common and any future
# version-matched subpackage in lockstep instead of hardcoding names).
mapfile -t MUTTER_PKGS < <(rpm -qa --qf '%{NAME}\n' 'mutter*' | sort -u)
[ "${#MUTTER_PKGS[@]}" -gt 0 ] \
    || { echo "FATAL: no mutter* packages installed -- base layout changed"; exit 1; }
echo "installed mutter subpackages: ${MUTTER_PKGS[*]}"

# Skip if the base already ships -4 (e.g. it got fixed upstream); otherwise pin.
if rpm -q --qf '%{VERSION}-%{RELEASE}\n' mutter | grep -qx "${MUTTER_GOOD}"; then
    echo "mutter already at ${MUTTER_GOOD}; nothing to downgrade"
else
    # Path A: pull -4 straight from the enabled repos (AppStream carries it).
    MUTTER_NEVRA=()
    for n in "${MUTTER_PKGS[@]}"; do MUTTER_NEVRA+=("${n}-${MUTTER_GOOD}"); done
    if ! dnf -y install --setopt=install_weak_deps=False --allowerasing "${MUTTER_NEVRA[@]}"; then
        # Path B (fallback): exact -4 RPMs from CentOS Stream Koji, local install.
        echo "WARN: enabled repos no longer carry mutter ${MUTTER_GOOD}; falling back to CentOS Stream Koji"
        KOJI_BASE="https://kojihub.stream.centos.org/kojifiles/packages/mutter/49.4/4.el${EL}"
        MUTTER_WORK="$(mktemp -d)"; cd "${MUTTER_WORK}"
        for n in "${MUTTER_PKGS[@]}"; do
            got=""
            for sub in "x86_64/${n}-${MUTTER_GOOD}.${ARCH}.rpm" "noarch/${n}-${MUTTER_GOOD}.noarch.rpm"; do
                f="$(basename "${sub}")"
                if curl -fsSL --retry 3 -o "${f}" "${KOJI_BASE}/${sub}" 2>/dev/null && [ -s "${f}" ]; then
                    got="${f}"; break
                fi
                rm -f "${f}"
            done
            [ -n "${got}" ] \
                || { echo "FATAL: cannot fetch ${n}-${MUTTER_GOOD} from Koji (${KOJI_BASE})"; exit 1; }
        done
        dnf -y install --setopt=install_weak_deps=False --allowerasing ./mutter*-${MUTTER_GOOD}.*.rpm \
            || rpm -Uvh --oldpackage --replacepkgs --replacefiles ./mutter*-${MUTTER_GOOD}.*.rpm \
            || { echo "FATAL: local install of mutter ${MUTTER_GOOD} RPMs failed"; exit 1; }
        cd /; rm -rf "${MUTTER_WORK}"
    fi
fi

# Assert EVERY installed mutter subpackage is now exactly -4 (fail loudly otherwise).
for n in "${MUTTER_PKGS[@]}"; do
    v="$(rpm -q --qf '%{VERSION}-%{RELEASE}' "${n}" 2>/dev/null || true)"
    test "${v}" = "${MUTTER_GOOD}" \
        || { echo "FATAL: ${n} is ${v}, expected ${MUTTER_GOOD} after pin"; exit 1; }
done

# Versionlock so a later dnf transaction in this build can't drag mutter back to -6.
if ensure_versionlock; then
    dnf versionlock add 'mutter' 'mutter-common' 'mutter-*' || true
fi
echo "mutter pin OK: all of [${MUTTER_PKGS[*]}] at ${MUTTER_GOOD}, versionlocked (TEMP workaround)"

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
