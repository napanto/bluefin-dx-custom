#!/usr/bin/env bash
#
# strongswan.sh -- rebuild the repos' strongSwan with patches/strongswan-*.patch
# and install it together with charon-nm, so NetworkManager can drive the Scuola
# FortiGate VPN. Kernel-independent, runs for all variants.
#
# THE PROBLEM
#   The VPN is a FortiGate IPsec IKEv2 gateway (no SSL-VPN, so
#   openconnect/openfortivpn cannot speak it). The gateway authenticates itself
#   with a group pre-shared key, then authenticates the user with EAP-TTLS whose
#   inner method is PAP (FortiClient `eap_method=2`): the users live in LDAP,
#   which needs the cleartext password for its bind. The gateway also offers
#   EAP-MSCHAPv2 and EAP-GTC first, and both always fail for those users. Stock
#   strongSwan cannot do it, in two places:
#     - its EAP-TTLS client only answers tunneled EAP methods, never PAP;
#     - charon-nm (the NetworkManager backend) pairs a client authenticating
#       with EAP only with a gateway authenticating with a certificate, routes
#       through its own table 210 ahead of the main table, and always tells NM
#       "never default".
#
# WHAT IT DOES
#   Fetches the source RPM of the strongswan the enabled repos offer (EPEL),
#   adds patches/strongswan-*.patch to its spec as extra Patch tags (the spec
#   gpg-verifies the upstream tarball in %prep, so the tarball cannot be patched
#   and repacked the way gnome-remote-desktop.sh does), rebuilds it as
#   <ver>-<rel>.napanto.el<N> and installs strongswan + strongswan-charon-nm:
#
#   strongswan-0001: EAP-TTLS client PAP phase 2, enabled per daemon with
#                    <daemon>.plugins.eap-ttls.phase2_pap = yes
#   strongswan-0002: charon-nm vpn.data server-auth=psk (+ secret "psk"),
#                    eap-method=<type>, aaa-identity=<id>
#   strongswan-0003: with charon-nm.plugins.kernel-netlink.install_routes_xfrmi
#                    = no, NM routes via the XFRM interface in the main table per
#                    the profile's IP settings, so the LAN and other VPNs stay
#                    reachable under a full tunnel and the VPN DNS becomes the
#                    default resolver
#
#   The Containerfile then adds NM's service file for charon-nm (EPEL has no
#   NetworkManager-strongswan; the GNOME editor and auth dialog are not needed
#   for a profile that stores its secrets) and the charon-nm settings that turn
#   0001 and 0003 on. The profile itself, with the group PSK and the user's
#   password, is host state and never part of the image (see README).
#
#   Verified end to end against the real gateway on 2026-10-30, and offline
#   against a strongSwan responder + FreeRADIUS EAP-TTLS/PAP (right password,
#   wrong password, untrusted certificate: no PAP is sent before the TLS chain
#   verified).
#
# --nocheck: upstream's unit suite takes ~10 min and covers none of the patched
# code. The build deps stay installed, like zfs.sh / grd do.
#
# WHEN IT STOPS
#   When upstream strongSwan can do TTLS/PAP and a PSK gateway with an EAP
#   client in charon-nm (or the FortiGate VPN changes). A patch that no longer
#   applies fails the build with what to check.
#
# KNOBS
#   STRONGSWAN_RPM_OUTDIR  if set, the built (non-debug) RPMs are also copied
#                          here, to apply the same build live on an already
#                          deployed host with `rpm-ostree install`.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

echo "=== strongswan.sh: strongSwan with EAP-TTLS/PAP + charon-nm gateway PSK ==="

# Release marker -- our rebuild must be distinguishable from the repo's build.
DIST_MARK="napanto"

SS_PATCHES=("${SCRIPT_DIR}"/patches/strongswan-*.patch)
[ -f "${SS_PATCHES[0]}" ] || { echo "FATAL: no patches/strongswan-*.patch found"; exit 1; }

EL="$(el_version)"
JOBS="$(build_jobs)"
WORK="$(build_workdir strongswan)"; cd "${WORK}"
TOP="${WORK}/rpmbuild"
install -d "${TOP}/SOURCES" "${TOP}/SPECS"

# --- fetch + unpack the SRPM --------------------------------------------------
dnf -y install --setopt=install_weak_deps=False rpm-build dnf-plugins-core
dnf -y download --source strongswan
SRPM="$(ls strongswan-*.src.rpm | head -1)"
[ -n "${SRPM}" ] || { echo "FATAL: no strongswan source RPM in the enabled repos (EPEL dropped it?)"; exit 1; }
rpm -qp --qf 'fetched %{NAME}-%{VERSION}-%{RELEASE}\n' "${SRPM}"
SS_VER="$(rpm -qp --qf '%{VERSION}' "${SRPM}")"
( cd "${TOP}/SOURCES" && rpm2cpio "${WORK}/${SRPM}" | cpio -idm --quiet )
mv "${TOP}/SOURCES/strongswan.spec" "${TOP}/SPECS/"
SPEC="${TOP}/SPECS/strongswan.spec"

# --- add our patches as Patch1NN tags ------------------------------------------
# %autosetup -p1 applies every Patch tag in number order, so ours (100+) go
# after the spec's own. Insert them after its last PatchN line.
grep -q '^%autosetup .*-p1' "${SPEC}" \
    || { echo "FATAL: strongswan.spec no longer uses '%autosetup -p1'; add the patches another way"; exit 1; }
grep -q '^Patch[0-9]*:' "${SPEC}" \
    || { echo "FATAL: strongswan.spec has no PatchN tag to anchor ours after"; exit 1; }
N=100
for P in "${SS_PATCHES[@]}"; do
    cp "${P}" "${TOP}/SOURCES/"
    echo "Patch${N}: $(basename "${P}")"
    N=$((N + 1))
done > "${WORK}/patch-tags"
LAST="$(grep -n '^Patch[0-9]*:' "${SPEC}" | tail -1 | cut -d: -f1)"
sed -i "${LAST}r ${WORK}/patch-tags" "${SPEC}"
grep -n '^Patch[0-9]*:' "${SPEC}"

# Dry-run the patches against the pristine tree first, so a patch that stopped
# applying fails with a readable message instead of deep inside %prep.
tar xf "${TOP}/SOURCES/strongswan-${SS_VER}.tar.bz2" -C "${WORK}"
for P in "${SS_PATCHES[@]}"; do
    if ! patch -p1 -d "${WORK}/strongswan-${SS_VER}" < "${P}"; then
        echo "FATAL: $(basename "${P}") no longer applies to strongswan ${SS_VER}."
        echo "       Refresh it against the new sources, or delete it if upstream gained"
        echo "       what its header describes."
        exit 1
    fi
done
rm -rf "${WORK}/strongswan-${SS_VER}"

# --- build -----------------------------------------------------------------------
dnf -y builddep --setopt=install_weak_deps=False "${SPEC}"
enable_ccache
# The build deps above are installed either way, so the image has the same packages
# with or without a prebuilt RPM.
KEY="$(prebuilt_key strongswan "${SRPM}")"
if ! prebuilt_restore strongswan "${KEY}" "${TOP}/RPMS"; then
rpmbuild \
    --nocheck \
    --define "_topdir ${TOP}" \
    --define "dist .${DIST_MARK}.el${EL}" \
    --define "_smp_build_ncpus ${JOBS}" \
    -bb "${SPEC}"
fi

RPMS=()
for name in strongswan strongswan-charon-nm; do
    f="$(find "${TOP}/RPMS" -type f -name "${name}-${SS_VER}-*.rpm" \
         ! -name '*debuginfo*' ! -name '*debugsource*' | head -1)"
    [ -n "${f}" ] || { echo "FATAL: no ${name} RPM produced under ${TOP}/RPMS"; exit 1; }
    RPMS+=("${f}")
done
echo "built: ${RPMS[*]}"
prebuilt_finish strongswan "${KEY}" "${TOP}/RPMS"

if [ -n "${STRONGSWAN_RPM_OUTDIR:-}" ]; then
    install -d -m0755 "${STRONGSWAN_RPM_OUTDIR}"
    cp -v "${RPMS[@]}" "${STRONGSWAN_RPM_OUTDIR}/"
fi

dnf -y install --setopt=install_weak_deps=False "${RPMS[@]}"

# --- verify ----------------------------------------------------------------------
for name in strongswan strongswan-charon-nm; do
    rpm -q --qf '%{RELEASE}\n' "${name}" | grep -q "\.${DIST_MARK}\." \
        || { echo "FATAL: installed ${name} is $(rpm -q "${name}"), not our .${DIST_MARK}. build"; exit 1; }
done
TTLS=/usr/lib64/strongswan/plugins/libstrongswan-eap-ttls.so
CNM=/usr/libexec/strongswan/charon-nm
for f in "${TTLS}" "${CNM}" /usr/sbin/swanctl \
         /usr/share/dbus-1/system.d/nm-strongswan-service.conf; do
    test -e "${f}" || { echo "FATAL: ${f} missing after install"; exit 1; }
done
# one string each patch adds to the binaries it touches
grep -qa 'plugins.eap-ttls.phase2_pap' "${TTLS}" \
    || { echo "FATAL: ${TTLS} lacks phase2_pap (strongswan-0001 not built in)"; exit 1; }
grep -qa 'server-auth' "${CNM}" \
    || { echo "FATAL: ${CNM} lacks server-auth (strongswan-0002 not built in)"; exit 1; }
grep -qa '%s.plugins.kernel-netlink.install_routes_xfrmi' "${CNM}" \
    || { echo "FATAL: ${CNM} lacks the NM routing switch (strongswan-0003 not built in)"; exit 1; }
for f in "${TTLS}" "${CNM}"; do
    if ldd "${f}" | grep -q 'not found'; then
        echo "FATAL: ${f} has unresolved shared libraries"; ldd "${f}"; exit 1
    fi
done
# loads libstrongswan/libcharon without needing a running daemon
# (`swanctl --version` would try to reach one)
/usr/libexec/strongswan/charon --version
swanctl --help >/dev/null

rpm -q strongswan strongswan-charon-nm
cd /; rm -rf "${WORK}"
dnf clean all
echo "=== strongswan.sh done ==="
