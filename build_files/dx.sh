#!/usr/bin/env bash
#
# dx.sh -- the developer layer: check what the base brings, add what it lacks.
#
# The base is ghcr.io/ublue-os/bluefin-dx:lts, which already has VS Code, docker-ce,
# libvirt/KVM, cockpit, the podman/docker sockets and the docker-group hook. From
# 2026-07 to 2026-12 upstream published no -dx LTS image and this script installed
# all of that on the plain base. If the -dx image ever disappears again, take that
# version back from the git history and set BASE_IMAGE to ghcr.io/ublue-os/bluefin:lts.

set -euxo pipefail

echo "=== dx.sh: developer layer ==="

# The base is up to a week old; take the current docker and VS Code. Both repos are in
# the base, disabled.
dnf -y --enablerepo docker-ce-stable upgrade \
    docker-ce docker-ce-cli docker-ce-rootless-extras containerd.io \
    docker-buildx-plugin docker-compose-plugin
dnf -y --enablerepo packages.microsoft.com_yumrepos_vscode --nogpgcheck upgrade code

# The one package of ours upstream does not ship: the `docker model` command.
dnf -y --enablerepo docker-ce-stable install docker-model-plugin

rpm -q code docker-ce docker-model-plugin docker-compose-plugin docker-buildx-plugin \
       libvirt libvirt-daemon-kvm libvirt-nss virt-install \
       cockpit-bridge cockpit-machines cockpit-podman ublue-os-libvirt-workarounds \
    || { echo "FATAL: the base lacks developer packages (is it still the -dx image?)"; exit 1; }
for s in docker podman; do
    [ "$(systemctl is-enabled "${s}.socket")" = enabled ] \
        || { echo "FATAL: ${s}.socket not enabled"; exit 1; }
done
for f in /etc/skel/.config/Code/User/settings.json \
         /usr/share/ublue-os/privileged-setup.hooks.d/20-dx.sh; do
    test -s "${f}" || { echo "FATAL: ${f} missing from the base"; exit 1; }
done

dnf clean all
echo "=== dx.sh done ==="
