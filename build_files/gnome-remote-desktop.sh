#!/usr/bin/env bash
#
# gnome-remote-desktop.sh -- rebuild gnome-remote-desktop from Fedora sources so
# its MAJOR matches the base image's GDM major. Kernel-independent, runs for all
# variants.
#
# THE BUG THIS FIXES
#   The bluefin-lts base pulls gdm/mutter/gnome-shell from the
#   jreilly1821/c10s-gnome-50 COPR (currently 50.x, and versionlock'd there) but
#   gnome-remote-desktop is NOT in that COPR -- it stays at whatever CentOS
#   AppStream ships (49.3). RDP "Remote Login" (the --system daemon) then breaks:
#   grd authenticates the RDP client itself and hands the connection to GDM to
#   spawn the session, and the handover D-Bus call mismatches across the major:
#
#     [DaemonSystem] Error while calling CreateRemoteDisplay on DisplayMananger:
#       GDBus.Error:org.freedesktop.DBus.Error.InvalidArgs: Type of message,
#       "(o)", does not match expected type "(a{sv})"
#     [DaemonSystem] Aborting handover, removing remote client with remote id ...
#     ERRINFO_CB_CONNECTION_CANCELLED [0x00010409]
#
#   grd 49 passes the remote id as an object path "(o)"; gdm 50 changed
#   CreateRemoteDisplay to take an options dict "(a{sv})". The client gets the
#   cancellation as ERRINFO_LOGOFF_BY_USER, i.e. the RDP window opens for a
#   fraction of a second and dies right after the capabilities exchange. NLA and
#   TLS are fine -- only the GDM handover is broken. Per-user "Desktop Sharing"
#   (screen-share mode) never calls CreateRemoteDisplay and is unaffected.
#
# WHAT IT DOES
#   Fedora already carries grd 50.x with a spec whose %%bcond turns RDP ON and VNC
#   OFF for rhel >= 10, and every BuildRequires it needs exists on el10
#   (appstream + crb + epel: freerdp3 3.28, glslc, spirv-tools, fdk-aac-free,
#   libva, opus, vulkan, tss2, libei, pipewire). So we fetch the newest Fedora
#   SRPM whose major matches the INSTALLED gdm, rebuild it here against el10
#   libraries with patches/grd-*.patch applied, and install it over the base's
#   grd.
#
#   Built as <ver>-<rel>.MARK.el<N> (see DIST_MARK) so `rpm -q` makes the
#   provenance obvious and a future genuine el<N> build of the same version sorts
#   BELOW ours rather than silently colliding with it.
#
# WHEN IT STOPS
#   Once grd's major catches up with gdm's (CentOS AppStream or the COPR ships a
#   matching grd) the skew is gone, but the rebuild continues as long as
#   patches/grd-*.patch exist, because they fix bugs upstream still has. Delete
#   the patches as upstream absorbs them; with none left and the majors equal,
#   delete the script and its Containerfile STEP. If the base ever gets AHEAD of
#   gdm, the rebuild is skipped (never a downgrade) with a loud warning that the
#   patches are not applied. It deliberately does NOT print the
#   "WORKAROUND-INACTIVE:" marker, because cleanup-dead-workarounds.yml only
#   knows how to cut a fenced block out of common.sh / kernel.sh -- it cannot
#   remove a whole script + Containerfile step, and would just re-flag a name it
#   can never delete on every weekly sweep.
#
# BUILD DEPS
#   Left installed, like zfs.sh / hid-tmff2.sh do -- this is a -dx (developer)
#   image and removing a builddep set by hand risks pulling out something a later
#   step needs. Installed with weak deps off to limit the drag.
#
# KNOBS
#   GRD_RPM_OUTDIR   if set, the built (non-debug) RPMs are also copied here.
#                    Used to lift the RPM out of a throwaway container so the
#                    same fix can be applied live with
#                    `rpm-ostree override replace ./gnome-remote-desktop-*.rpm`.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

echo "=== gnome-remote-desktop.sh: match grd's major to the base's GDM major ==="

KOJI_BASE="https://kojipkgs.fedoraproject.org/packages/gnome-remote-desktop"
# Fallback if Koji scraping fails (network hiccup / layout change). Kept as a
# PIN, not the primary path, so the step tracks Fedora on its own.
GRD_PIN_VER="50.2"
GRD_PIN_REL="1.fc44"
# Release marker -- our rebuild must be distinguishable from a real el<N> build.
DIST_MARK="napanto"

# Print the MAJOR version of an installed package, empty if not installed.
pkg_major() {
    rpm -q --qf '%{VERSION}\n' "$1" 2>/dev/null | head -1 | cut -d. -f1
}

GDM_MAJOR="$(pkg_major gdm)"
GRD_MAJOR="$(pkg_major gnome-remote-desktop)"

# --- guards ----------------------------------------------------------------
# No gdm or no grd => nothing to align (the base changed shape); skip loudly
# rather than build something nothing will use.
if [ -z "${GDM_MAJOR}" ] || [ -z "${GRD_MAJOR}" ]; then
    echo "gnome-remote-desktop.sh: SKIP -- gdm='${GDM_MAJOR:-absent}' grd='${GRD_MAJOR:-absent}' (one is not installed)"
    echo "=== gnome-remote-desktop.sh done (skipped) ==="
    exit 0
fi
case "${GDM_MAJOR}${GRD_MAJOR}" in
    *[!0-9]*) echo "FATAL: non-numeric major (gdm='${GDM_MAJOR}' grd='${GRD_MAJOR}')"; exit 1 ;;
esac

# The skew is grd BEHIND gdm. Equal majors = skew fixed upstream, but our
# patches/grd-*.patch still need carrying, so keep rebuilding. A base AHEAD of
# gdm is never downgraded -- then the patches are lost, and that must be loud.
if [ "${GRD_MAJOR}" -gt "${GDM_MAJOR}" ]; then
    echo "gnome-remote-desktop.sh: SKIP -- grd ${GRD_MAJOR} > gdm ${GDM_MAJOR}, not downgrading it"
    echo "WARNING: patches/grd-*.patch are NOT applied to this image's grd; check whether"
    echo "         upstream fixed what each header describes, then port or delete them"
    echo "=== gnome-remote-desktop.sh done (skipped) ==="
    exit 0
fi

if [ "${GRD_MAJOR}" -eq "${GDM_MAJOR}" ]; then
    echo "grd major ${GRD_MAJOR} matches gdm: no skew left, rebuilding ${GDM_MAJOR}.x only to carry patches/grd-*.patch"
else
    echo "grd major ${GRD_MAJOR} < gdm major ${GDM_MAJOR} -> rebuilding grd ${GDM_MAJOR}.x from Fedora sources"
fi

# --- pick the newest Fedora build of the WANTED major ----------------------
# Scans kojipkgs version dirs matching "<major>.*" high->low and takes the
# highest .fc<N> release dir under the first one that has any. Mirrors
# lib.sh's koji_latest_fedora_kernel_vr() idiom.
koji_latest_grd_vr() {
    local major="$1" v r
    for v in $(curl -fsSL --retry 3 "${KOJI_BASE}/" 2>/dev/null \
               | grep -oE 'href="'"${major}"'\.[^"]*/"' | sed 's/href="//; s|/"||' | sort -V | tac); do
        r="$(curl -fsSL --retry 2 "${KOJI_BASE}/${v}/" 2>/dev/null \
             | grep -oiE 'href="[^"]*\.fc[0-9]+/"' | sed 's/href="//; s|/"||' | sort -V | tail -1)"
        if [ -n "${r}" ]; then printf '%s %s\n' "${v}" "${r}"; return 0; fi
    done
    return 1
}

if read -r GRD_VER GRD_REL < <(koji_latest_grd_vr "${GDM_MAJOR}"); then
    echo "Koji: newest gnome-remote-desktop ${GDM_MAJOR}.x is ${GRD_VER}-${GRD_REL}"
else
    GRD_VER="${GRD_PIN_VER}"; GRD_REL="${GRD_PIN_REL}"
    echo "WARNING: Koji scrape failed; falling back to the pin ${GRD_VER}-${GRD_REL}"
    # The pin is only valid for the major it was written against.
    [ "${GRD_VER%%.*}" = "${GDM_MAJOR}" ] \
        || { echo "FATAL: pin ${GRD_VER} is not a ${GDM_MAJOR}.x build and Koji is unreachable"; exit 1; }
fi

EL="$(el_version)"
SRPM="gnome-remote-desktop-${GRD_VER}-${GRD_REL}.src.rpm"

WORK="$(build_workdir grd)"; cd "${WORK}"
curl -fsSL --retry 3 -O "${KOJI_BASE}/${GRD_VER}/${GRD_REL}/src/${SRPM}"
rpm -qp --qf 'fetched %{NAME}-%{VERSION}-%{RELEASE}\n' "${SRPM}" \
    || { echo "FATAL: ${SRPM} is not a readable source RPM"; exit 1; }

# --- build deps ------------------------------------------------------------
# rpm-build is already in the base; builddep comes from dnf-plugins-core (also
# in the base). Everything else the spec asks for resolves from
# appstream/crb/epel + the GNOME COPR (meson).
dnf -y install --setopt=install_weak_deps=False rpm-build

# The base ships libfdk-aac (from epel-multimedia), which OBSOLETES fdk-aac-free.
# The spec's `BuildRequires: pkgconfig(fdk-aac)` would otherwise resolve to CRB's
# fdk-aac-free-devel, whose fdk-aac-free dependency is then uninstallable, and
# that takes the WHOLE builddep transaction down -- it is not a skippable
# sub-dependency:
#   package fdk-aac-free-devel-2.0.0-15.el10 from crb requires
#   fdk-aac-free(x86-64) = 2.0.0-15.el10, but none of the providers can be
#   installed / installed package libfdk-aac-1:2.0.3-2.el10 obsoletes it
# So satisfy that capability up front from the SAME package family the base
# already installed, and builddep stops reaching for the CRB one. (Missed
# initially because a plain CentOS Stream 10 test container has no libfdk-aac,
# so the conflict only appears on the real base.)
if rpm -q libfdk-aac >/dev/null 2>&1 && ! rpm -q libfdk-aac-devel >/dev/null 2>&1; then
    echo "base has libfdk-aac (obsoletes fdk-aac-free) -> installing libfdk-aac-devel for pkgconfig(fdk-aac)"
    dnf -y install --setopt=install_weak_deps=False \
        --enablerepo='epel-multimedia' libfdk-aac-devel
fi
rpm -q --whatprovides 'pkgconfig(fdk-aac)' >/dev/null 2>&1 \
    || echo "NOTE: pkgconfig(fdk-aac) not satisfied yet; letting builddep resolve it"

# The base locks gnutls, so its -devel must have the same version (see lib.sh).
install_locked_devel gnutls gnutls-devel

dnf -y builddep --setopt=install_weak_deps=False "${SRPM}"

# --- unpack, patch, repack --------------------------------------------------
# We cannot use `rpmbuild --rebuild` any more: the sources need our patches
# applied before the build. Unpack the SRPM, patch the tree, repack the tarball
# under its original name so the spec still finds it, then build the spec.
#
# THE PATCHES (patches/grd-*.patch, applied in name order; each header says what
# it fixes and what to check before dropping it):
#
# grd-0001-rebuild-virtual-monitor-on-scale-change: mutter latches a virtual
# monitor's preferred scale only while BUILDING it, so a scale that arrives later
# -- which is exactly what happens with a client that sends no monitor
# definitions (MonitorCount=0), where the real DPI only comes over the Display
# Control channel after the monitor already exists -- is silently dropped and the
# session stays at 100%. grd already rebuilds on a layout change; the patch makes
# it treat a scale change the same way. Verified on hardware: session comes up at
# 2.0 with no client-side /scale-desktop.
#
# grd-0002-reattach-handover-after-system-daemon-restart: when the --system
# daemon restarts, an existing Remote Login session's handover daemon can fail to
# re-attach ("[DaemonHandover] Could not get session id"), and from then on every
# login to that session is accepted on the greeter and dropped straight back to
# it. Hit on the workstation 2026-10-26 after a nightly restart.
TOP="${WORK}/rpmbuild"
JOBS="$(build_jobs)"

rpm2cpio "${SRPM}" | cpio -idm --quiet
TARBALL="$(ls gnome-remote-desktop-*.tar.xz)"
SRCDIR="${TARBALL%.tar.xz}"
tar xf "${TARBALL}"

GRD_PATCHES=("${SCRIPT_DIR}"/patches/grd-*.patch)
[ -f "${GRD_PATCHES[0]}" ] || { echo "FATAL: no patches/grd-*.patch found"; exit 1; }
for GRD_PATCH in "${GRD_PATCHES[@]}"; do
    if ! patch -p1 -d "${SRCDIR}" < "${GRD_PATCH}"; then
        echo "FATAL: $(basename "${GRD_PATCH}") no longer applies to gnome-remote-desktop ${GRD_VER}."
        echo "       Refresh it against the new sources, or delete it if upstream fixed what"
        echo "       its header describes."
        exit 1
    fi
done

# Repack under the SAME name so Source0 still resolves.
rm -f "${TARBALL}"
tar cJf "${TARBALL}" "${SRCDIR}"

install -d "${TOP}/SOURCES" "${TOP}/SPECS"
cp "${TARBALL}" "${TOP}/SOURCES/"
# the spec's own Patch0 (gnutls-anontls.patch) and any other packaged sources
for f in *.patch; do
    case "$(basename "${f}")" in grd-[0-9]*.patch) continue ;; esac
    cp "${f}" "${TOP}/SOURCES/" 2>/dev/null || true
done
cp gnome-remote-desktop.spec "${TOP}/SPECS/"
enable_ccache

KEY="$(prebuilt_key grd "${SRPM}")"
if ! prebuilt_restore grd "${KEY}" "${TOP}/RPMS"; then
rpmbuild \
    --define "_topdir ${TOP}" \
    --define "dist .${DIST_MARK}.el${EL}" \
    --define "_smp_build_ncpus ${JOBS}" \
    -bb "${TOP}/SPECS/gnome-remote-desktop.spec"
fi

GRD_RPM="$(find "${TOP}/RPMS" -type f -name "gnome-remote-desktop-${GRD_VER}-*.rpm" \
           ! -name '*debuginfo*' ! -name '*debugsource*' | head -1)"
[ -n "${GRD_RPM}" ] \
    || { echo "FATAL: no gnome-remote-desktop RPM produced under ${TOP}/RPMS"; exit 1; }
echo "built: ${GRD_RPM}"
prebuilt_finish grd "${KEY}" "${TOP}/RPMS"

# Hand the artifact out (used to apply the same fix live on an already-deployed
# host via `rpm-ostree override replace`).
if [ -n "${GRD_RPM_OUTDIR:-}" ]; then
    install -d -m0755 "${GRD_RPM_OUTDIR}"
    find "${TOP}/RPMS" -type f -name '*.rpm' \
        ! -name '*debuginfo*' ! -name '*debugsource*' \
        -exec cp -v {} "${GRD_RPM_OUTDIR}/" \;
fi

# --- install over the base's grd -------------------------------------------
dnf -y install --setopt=install_weak_deps=False "${GRD_RPM}"

# --- verify ----------------------------------------------------------------
NEW_MAJOR="$(pkg_major gnome-remote-desktop)"
[ "${NEW_MAJOR}" = "${GDM_MAJOR}" ] \
    || { echo "FATAL: grd is ${NEW_MAJOR}.x after install, expected ${GDM_MAJOR}.x"; exit 1; }
# With equal majors the base's own grd can sort at or above our build, and then
# `dnf install` above is a no-op that leaves the patches out without an error.
rpm -q --qf '%{RELEASE}\n' gnome-remote-desktop | grep -q "\.${DIST_MARK}\." \
    || { echo "FATAL: installed grd is $(rpm -q gnome-remote-desktop), not our .${DIST_MARK}. patched build"; exit 1; }

for f in /usr/libexec/gnome-remote-desktop-daemon \
         /usr/bin/grdctl \
         /usr/lib/systemd/system/gnome-remote-desktop.service \
         /usr/lib/systemd/user/gnome-remote-desktop-handover.service; do
    test -e "${f}" || { echo "FATAL: ${f} missing after install"; exit 1; }
done

# The handover path we are fixing lives in the daemon; make sure the binary we
# just installed actually runs (catches a build that linked against something
# absent at runtime).
grdctl --help >/dev/null \
    || { echo "FATAL: installed grdctl does not run"; exit 1; }
ldd /usr/libexec/gnome-remote-desktop-daemon | grep -q 'not found' \
    && { echo "FATAL: gnome-remote-desktop-daemon has unresolved shared libraries"; exit 1; }

rpm -q gnome-remote-desktop
echo "gnome-remote-desktop OK: ${GRD_VER} installed, major now matches gdm ${GDM_MAJOR}"

cd /; rm -rf "${WORK}"
dnf clean all
echo "=== gnome-remote-desktop.sh done ==="
