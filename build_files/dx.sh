#!/usr/bin/env bash
#
# dx.sh -- replicate the Bluefin "dx" developer overlay on the new
# projectbluefin bases.
#
# WHY THIS EXISTS: with the ublue-os -> projectbluefin org migration the -dx
# images were DISCONTINUED. The published ghcr.io/projectbluefin/bluefin-lts*
# images are all built with ENABLE_DX=0; upstream's replacement is the *runtime*
# `ujust devmode` (user groups + brew tools + Lima), which does NOT bake
# docker-ce / VS Code / libvirt / cockpit into the image. Our old bases
# (ghcr.io/ublue-os/bluefin-dx:lts*) DID bake them in, and this machine uses
# them -- so we replicate the dx build-time overlay here, mirroring upstream's
# build_scripts/overrides/dx/{00-packages.sh,20-services.sh} (identical in the
# old ublue-os and new projectbluefin repos as of 2026-07).
#
# Runs AFTER common.sh, BEFORE kernel_post.sh (the fc llvm-libs swap must stay
# the LAST package operation; nothing here needs llvm).
#
# REMOVAL TRIGGER: drop this script if upstream ever republishes dx images and
# the Containerfile goes back to a -dx base.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

ARCH="$(arch)"
echo "=== dx.sh: replicating the dx developer overlay (arch=${ARCH}) ==="

# --- VS Code (Microsoft repo; left DISABLED on the final image) --------------
dnf config-manager --add-repo "https://packages.microsoft.com/yumrepos/vscode"
dnf config-manager --set-disabled packages.microsoft.com_yumrepos_vscode
dnf -y --enablerepo packages.microsoft.com_yumrepos_vscode --nogpgcheck install code

# --- Docker CE (docker.com repo; left DISABLED on the final image) -----------
dnf config-manager --add-repo "https://download.docker.com/linux/centos/docker-ce.repo"
dnf config-manager --set-disabled docker-ce-stable
dnf -y --enablerepo docker-ce-stable install \
    docker-ce \
    docker-ce-cli \
    docker-model-plugin \
    containerd.io \
    docker-buildx-plugin \
    docker-compose-plugin

# --- libvirt / KVM stack (base repos) ----------------------------------------
dnf -y install libvirt libvirt-daemon-kvm libvirt-nss virt-install

# --- ublue-os-libvirt-workarounds (ublue-os/packages COPR) -------------------
# The package is a dep-free noarch; upstream's own dx script installs the
# FEDORA-chroot build onto the el10 base (their pinned
# .../results/ublue-os/packages/fedora-44-x86_64/... URL). The COPR lists an
# epel-<N> chroot on the project, but its repo is EMPTY (verified 2026-07-17:
# no build dirs, 1kB repomd) -- the package only actually lands in the fedora
# chroots. So: try chroots in order epel-<el> (in case it starts publishing
# there) then fedora-<latest>, enabling the COPR only for the install and
# disabling it after (leave-disabled policy). No version is ever hardcoded.
WA_PKG='ublue-os-libvirt-workarounds'
FREL="$(latest_fedora)" || { echo "FATAL: cannot detect latest stable Fedora release"; exit 1; }
wa_installed=""
# NOTE: not `dnf copr enable` -- its repo file uses fedora-$releasever-$basearch,
# and el10's $releasever=10 resolves to the nonexistent fedora-10 chroot (the
# same pitfall kernel.sh sed-fixes for the vanilla COPR). Write the repo file
# with the EXPLICIT chroot instead, mirroring lib.sh's write_fedora_repo pattern.
for chroot in "epel-$(el_version)-${ARCH}" "fedora-${FREL}-${ARCH}" "fedora-$((FREL - 1))-${ARCH}"; do
    cat > /etc/yum.repos.d/_ublue-packages.repo <<EOF
[ublue-packages]
name=ublue-os/packages COPR (${chroot})
baseurl=https://download.copr.fedorainfracloud.org/results/ublue-os/packages/${chroot}/
enabled=0
gpgcheck=0
EOF
    # --refresh: the repo id is IDENTICAL across chroot attempts, so without it
    # dnf would reuse the previous (possibly empty) chroot's cached metadata.
    if dnf -q --refresh --disablerepo='*' --enablerepo='ublue-packages' \
           list --available "${WA_PKG}" >/dev/null 2>&1; then
        dnf -y install --setopt=install_weak_deps=False \
            --enablerepo='ublue-packages' "${WA_PKG}" && wa_installed=1
    fi
    [ -n "${wa_installed}" ] && break
    echo "${WA_PKG} not available in COPR chroot ${chroot}; trying next"
done
rm -f /etc/yum.repos.d/_ublue-packages.repo
[ -n "${wa_installed}" ] \
    || { echo "FATAL: cannot install ${WA_PKG} from any ublue-os/packages COPR chroot"; exit 1; }

# --- Cockpit (the dx set) ----------------------------------------------------
dnf -y --setopt=install_weak_deps=False install \
    cockpit-bridge \
    cockpit-machines \
    cockpit-networkmanager \
    cockpit-ostree \
    cockpit-podman \
    cockpit-selinux \
    cockpit-storaged \
    cockpit-system

# --- Services (upstream dx 20-services.sh) -----------------------------------
systemctl enable podman.socket
systemctl enable docker.socket

# --- Verify ------------------------------------------------------------------
rpm -q code docker-ce libvirt-daemon-kvm cockpit-bridge ublue-os-libvirt-workarounds >/dev/null \
    || { echo "FATAL: dx overlay packages missing after install"; exit 1; }
test -L /etc/systemd/system/sockets.target.wants/docker.socket \
    || { echo "FATAL: docker.socket not enabled"; exit 1; }

dnf clean all || true
echo "=== dx.sh done ==="
