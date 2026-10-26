#!/usr/bin/env bash
#
# gnome-rounded-blur.sh -- build & install the `gnome-rounded-blur` helper
# library (kancko/gnome-rounded-blur) that Blur my Shell needs for ROUNDED
# dynamic blur. Kernel-independent, runs for all variants.
#
# WHY THIS EXISTS
#   Blur my Shell (`blur-my-shell@aunetx`, shipped in the base under
#   /usr/share/gnome-shell/extensions) dropped its in-extension corner handling
#   for dynamic blur and now looks for an external GI library at runtime:
#
#     const BlurModule = await import_in_shell_only('gi://Blur');
#
#   That is `Blur-1.0.typelib` + `libblur-effect-1.0.so`, i.e. a standalone copy
#   of gnome-shell's ShellBlurEffect with a corner mask and its own GIR
#   namespace. Without it the extension still runs but its preferences page
#   shows the "gnome-rounded-blur not found" notice and dynamic blur keeps the
#   square-corner artifacts. Upstream's install guide
#   (blur-my-shell/scripts/GUIDE.md) points Fedora users at COPR
#   `aneagle/gnome-rounded-blur` -- but that COPR builds ONLY for
#   fedora-44/rawhide (verified: no epel-10 chroot), and an fc44 binary is
#   useless here anyway, see below. So we build it ourselves.
#
# WHY IT MUST BE REBUILT ON EVERY IMAGE BUILD
#   The library links straight against libmutter (it is a copy of a gnome-shell
#   internal effect), so it is bound to the EXACT mutter it was compiled with --
#   upstream's own installer says to re-run it "everytime GNOME Shell / mutter is
#   updated". Building it here, after the base's mutter is pinned, makes that
#   automatic: every nightly image carries a library built against the very
#   mutter that image ships. Nothing to re-run on the host.
#
#   The base takes mutter from the jreilly1821/c10s-gnome-50 COPR (currently
#   50.0, providing pkgconfig(libmutter-18)); `mutter-devel` of the SAME EVR is
#   in that COPR too, which is what we build against.
#
# WHAT IT PRODUCES
#   A real RPM, `gnome-rounded-blur-<ver>-1.mutter<MAJ>.napanto.el<N>`, installed
#   with dnf -- not a loose `meson install` into /usr. Three reasons:
#     * rpm owns the files, so `rpm -q`/`rpm -V` work and the mutter major it
#       was built for is visible in the release string;
#     * rpm's automatic ELF dependency generator adds the
#       `libmutter-clutter-18.so.0()(64bit)` / `libmutter-cogl-18.so.0()(64bit)`
#       requirements for us (the effect links mutter's clutter+cogl, not
#       libmutter itself), so a mutter major bump that we somehow failed to
#       rebuild against becomes a loud dependency error instead of a silent
#       runtime "gi://Blur not found";
#     * the same RPM can be lifted out of a throwaway container and applied to a
#       running host with `rpm-ostree install -A ./gnome-rounded-blur-*.rpm`
#       (see GRB_RPM_OUTDIR) instead of waiting for the next image.
#
#   Single package on purpose (headers + .so symlink + .pc ride along): this is a
#   -dx image, and a one-file artifact keeps the live `rpm-ostree install -A`
#   path to a single RPM.
#
# API VERSION DERIVATION (never hardcoded)
#   Upstream's meson.build used to pin `mutter_api_version = '18'` /
#   `libmutter-18` (mutter 50); since v1.0.2 it guesses the name from
#   `pkg-config --list-all`, which picks libmutter-test-<N> on this base (see
#   the rewrite below). Either way we read the API version off the
#   `libmutter-<N>.pc` that mutter-devel actually installed and rewrite
#   meson.build to it. That also covers mutter 51, which names its pkg-config
#   files after the release (libmutter-51) instead of the ABI number.
#
# BUILD DEPS
#   Left installed, like zfs.sh / hid-tmff2.sh / gnome-remote-desktop.sh do --
#   this is a developer image and hand-removing a builddep set risks pulling out
#   something a later step needs. Installed with weak deps off.
#
# KNOBS
#   GRB_RPM_OUTDIR   if set, the built (non-debug) RPM is also copied here. Used
#                    to lift the RPM out of a throwaway container so the same
#                    library can be applied live with
#                    `rpm-ostree install -A ./gnome-rounded-blur-*.rpm`.
#   GRB_TAG          override the upstream git tag (default: newest `v*` tag,
#                    falling back to the pin below).

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

echo "=== gnome-rounded-blur.sh: build the gi://Blur library against this image's mutter ==="

GRB_REPO="https://github.com/kancko/gnome-rounded-blur"
# Fallback if the GitHub tag query fails (network hiccup / API rate limit). Kept
# as a PIN, not the primary path, so the step tracks upstream on its own.
GRB_PIN_TAG="v1.0.2"
# Release marker -- our build must be distinguishable from a distro one.
DIST_MARK="napanto"

# --- guards ----------------------------------------------------------------
# No mutter => not a GNOME image; nothing to build against. Skip loudly rather
# than fail the whole image.
MUTTER_EVR="$(rpm -q --qf '%{EVR}\n' mutter 2>/dev/null | head -1)"
if [ -z "${MUTTER_EVR}" ] || [ "${MUTTER_EVR#package }" != "${MUTTER_EVR}" ]; then
    echo "gnome-rounded-blur.sh: SKIP -- mutter is not installed (not a GNOME base)"
    echo "=== gnome-rounded-blur.sh done (skipped) ==="
    exit 0
fi
MUTTER_MAJOR="$(rpm -q --qf '%{VERSION}\n' mutter | head -1 | cut -d. -f1)"
case "${MUTTER_MAJOR}" in
    ''|*[!0-9]*) echo "FATAL: non-numeric mutter major ('${MUTTER_MAJOR}')"; exit 1 ;;
esac

# Informational only -- the library is useful the moment Blur my Shell is
# enabled, and the base has shipped that extension for a while, but we do NOT
# gate on it (the library is a generic gi://Blur provider).
if [ -d /usr/share/gnome-shell/extensions/blur-my-shell@aunetx ]; then
    echo "Blur my Shell is present in the base -> gi://Blur will be picked up on next login"
else
    echo "NOTE: blur-my-shell@aunetx not found in the base; installing the library anyway"
fi

EL="$(el_version)"

# --- build deps ------------------------------------------------------------
# mutter-devel MUST be the SAME EVR as the installed mutter: the COPR carries
# several majors at once and dnf would happily pick a newer one, which would
# build a library against headers/pkgconfig that do not match the mutter this
# image actually ships.
dnf -y install --setopt=install_weak_deps=False \
    git-core rpm-build gcc meson ninja-build \
    glib2-devel gobject-introspection-devel \
    "mutter-devel-${MUTTER_EVR}"

rpm -q "mutter-devel-${MUTTER_EVR}" >/dev/null 2>&1 \
    || { echo "FATAL: mutter-devel-${MUTTER_EVR} did not install (COPR out of sync with the base's mutter?)"; exit 1; }

# --- derive the mutter API version from the installed pkgconfig ------------
# mutter 50 -> libmutter-18.pc, 51 -> libmutter-19.pc, ... Read it, don't guess.
MUTTER_API="$(ls /usr/lib64/pkgconfig/libmutter-*.pc 2>/dev/null \
              | sed -nE 's|.*/libmutter-([0-9]+)\.pc$|\1|p' | sort -n | tail -1)"
case "${MUTTER_API}" in
    ''|*[!0-9]*) echo "FATAL: cannot derive the mutter API version from /usr/lib64/pkgconfig/libmutter-*.pc"; exit 1 ;;
esac
echo "mutter ${MUTTER_EVR} (major ${MUTTER_MAJOR}) exposes API version ${MUTTER_API}"

# --- pick the upstream tag -------------------------------------------------
github_latest_tag() {
    curl -fsSL --retry 3 'https://api.github.com/repos/kancko/gnome-rounded-blur/tags' 2>/dev/null \
        | python3 -c '
import sys, json, re
try:
    tags = json.load(sys.stdin)
except Exception:
    sys.exit(1)
cands = [t["name"] for t in tags if re.fullmatch(r"v\d+(\.\d+)*", t.get("name", ""))]
cands.sort(key=lambda t: [int(x) for x in re.findall(r"\d+", t)])
print(cands[-1] if cands else "")
' 2>/dev/null
}

if [ -n "${GRB_TAG:-}" ]; then
    echo "GRB_TAG override in effect: ${GRB_TAG}"
else
    GRB_TAG="$(github_latest_tag || true)"
    if [ -z "${GRB_TAG}" ]; then
        GRB_TAG="${GRB_PIN_TAG}"
        echo "WARNING: GitHub tag query failed; falling back to the pin ${GRB_TAG}"
    else
        echo "GitHub: newest gnome-rounded-blur tag is ${GRB_TAG}"
    fi
fi
GRB_VER="${GRB_TAG#v}"

# --- fetch + adapt ---------------------------------------------------------
WORK="$(mktemp -d)"; cd "${WORK}"
SRCDIR="gnome-rounded-blur-${GRB_VER}"
git clone --depth 1 --branch "${GRB_TAG}" "${GRB_REPO}" "${SRCDIR}"
rm -rf "${SRCDIR}/.git"

# Point meson at THIS image's mutter API. Upstream has had two layouts:
#   <= v1.0.1  hardcodes one API: `mutter_api_version = '18'` and, separately,
#              `dependency('libmutter-18')`;
#   >= v1.0.2  detects it: walks `pkg-config --list-all`, keeps the LAST name
#              starting with `libmutter-`, then `mutter_api_version =
#              libmutter_pc.split(...)` and `dependency(libmutter_pc)`.
# That detection is WRONG here: mutter-devel also ships libmutter-test-<N>.pc,
# and on el10 with mutter-devel 50.0-4 it is listed after libmutter-18, so
# upstream would pick "test-18" (checked 2026-10-26). Its clutter/cogl deps are
# `required: false`, so that would not even fail loudly. Both layouts get the
# same treatment: whatever the right-hand side of `mutter_api_version =` is
# becomes our derived API, and the libmutter dependency is rebuilt from it.
# Upstream also floors the version at whatever mutter it was written for --
# relax that floor to the mutter we actually have so an image on an
# older-but-supported mutter still builds.
sed -i -E \
    -e "s/^mutter_api_version = .*/mutter_api_version = '${MUTTER_API}'/" \
    -e "s/mutter_req = '>= [0-9.]+'/mutter_req = '>= ${MUTTER_MAJOR}.0'/" \
    -e "s/dependency\(('libmutter-[0-9]+'|libmutter_pc)\)/dependency('libmutter-' + mutter_api_version)/" \
    "${SRCDIR}/meson.build"
grep -q "mutter_api_version = '${MUTTER_API}'" "${SRCDIR}/meson.build" \
    || { echo "FATAL: could not rewrite mutter_api_version in meson.build (upstream layout changed)"; exit 1; }
grep -q "dependency('libmutter-' + mutter_api_version)" "${SRCDIR}/meson.build" \
    || { echo "FATAL: could not rewrite the libmutter dependency in meson.build (upstream layout changed)"; exit 1; }
# Any other dependency() still fed by upstream's detection (say, a future
# `dependency(libmutter_pc, version: ...)`) would bypass the pin above.
if grep -nE "dependency\([^)]*libmutter_pc" "${SRCDIR}/meson.build"; then
    echo "FATAL: meson.build still has an unpinned libmutter dependency (upstream layout changed)"; exit 1
fi

tar czf "${SRCDIR}.tar.gz" "${SRCDIR}"

# --- build the RPM ----------------------------------------------------------
TOP="${WORK}/rpmbuild"
mkdir -p "${TOP}"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}
cp "${SRCDIR}.tar.gz" "${TOP}/SOURCES/"

# The release string carries the mutter major it was built against, so a
# mismatch is obvious from `rpm -q` alone.
GRB_REL="1.mutter${MUTTER_MAJOR}.${DIST_MARK}.el${EL}"
# rpm insists the %changelog date match the weekday; generate it, never type it.
GRB_CHANGELOG_DATE="$(LC_ALL=C date -u +'%a %b %d %Y')"

cat > "${TOP}/SPECS/gnome-rounded-blur.spec" <<EOF
# Built by bluefin-dx-custom/build_files/gnome-rounded-blur.sh against
# mutter ${MUTTER_EVR} (API ${MUTTER_API}). Not a distro package.
%global debug_package %{nil}

Name:           gnome-rounded-blur
Version:        ${GRB_VER}
Release:        ${GRB_REL}
Summary:        Blur.BlurEffect with corner-radius support for GNOME Shell extensions
License:        GPL-3.0-or-later
URL:            ${GRB_REPO}
Source0:        %{name}-%{version}.tar.gz

BuildRequires:  gcc
BuildRequires:  meson
BuildRequires:  ninja-build
BuildRequires:  gobject-introspection-devel
BuildRequires:  pkgconfig(glib-2.0)
BuildRequires:  pkgconfig(gobject-2.0)
BuildRequires:  pkgconfig(libmutter-${MUTTER_API})

%description
A standalone library providing Blur.BlurEffect with corner radius support for
GNOME Shell extensions -- a copy of gnome-shell's ShellBlurEffect with a corner
mask, exposed through its own GObject-Introspection namespace (gi://Blur).
Blur my Shell uses it to round the corners of its dynamic blur.

Because it links against libmutter, it is valid only for the mutter it was
built against (mutter ${MUTTER_EVR}, API ${MUTTER_API} here); the rpm ELF
dependencies on libmutter-clutter-${MUTTER_API}.so.0 / libmutter-cogl-${MUTTER_API}.so.0
enforce that.

%prep
%autosetup -n %{name}-%{version}

%build
%set_build_flags
meson setup build --prefix=%{_prefix} --libdir=%{_libdir} --buildtype=plain
meson compile -C build

%install
DESTDIR=%{buildroot} meson install -C build

%files
%license LICENSE
%doc README.md
%{_libdir}/libblur-effect-1.0.so*
%{_libdir}/girepository-1.0/Blur-1.0.typelib
%{_libdir}/pkgconfig/blur-effect-1.0.pc
%{_includedir}/blur-effect-1.0/
%{_datadir}/gir-1.0/Blur-1.0.gir

%changelog
* ${GRB_CHANGELOG_DATE} bluefin-dx-custom <build@localhost> - ${GRB_VER}-${GRB_REL}
- Built from ${GRB_TAG} against mutter ${MUTTER_EVR}
EOF

rpmbuild --define "_topdir ${TOP}" -ba "${TOP}/SPECS/gnome-rounded-blur.spec"

RPM="$(find "${TOP}/RPMS" -name 'gnome-rounded-blur-*.rpm' ! -name '*debug*' | head -1)"
[ -n "${RPM}" ] || { echo "FATAL: no gnome-rounded-blur RPM was produced"; exit 1; }
echo "built ${RPM}"

# The whole point of the rebuild: the ELF deps must name THIS image's mutter
# API. The effect pulls in mutter's clutter + cogl (libmutter-clutter-<N>.so.0,
# libmutter-cogl-<N>.so.0) rather than libmutter-<N>.so itself, so match the
# whole libmutter-* family.
rpm -qp --requires "${RPM}" | grep -qE "libmutter(-[a-z]+)?-${MUTTER_API}\.so" \
    || { echo "FATAL: built RPM does not require any libmutter*-${MUTTER_API}.so -- it did not link against this image's mutter"; exit 1; }

# --- install ----------------------------------------------------------------
dnf -y install --setopt=install_weak_deps=False "${RPM}"

# --- verify -----------------------------------------------------------------
# The typelib is the file GJS actually resolves for `gi://Blur`; the .so is what
# it dlopens.
test -f "/usr/lib64/girepository-1.0/Blur-1.0.typelib" \
    || { echo "FATAL: Blur-1.0.typelib missing after install"; exit 1; }
test -e "/usr/lib64/libblur-effect-1.0.so" \
    || { echo "FATAL: libblur-effect-1.0.so missing after install"; exit 1; }

# Check the DT_NEEDED entries, NOT ldd. mutter's clutter/cogl are PRIVATE
# libraries under /usr/lib64/mutter-<API>/, which is not on the default loader
# search path -- gnome-shell reaches them through its own DT_RPATH
# (/usr/lib64/mutter-<API>:/usr/lib64/gnome-shell), and since that is an RPATH
# (not a RUNPATH) glibc applies it to everything the process later dlopens,
# including this library. So `ldd libblur-effect-1.0.so` legitimately prints
# "libmutter-clutter-<API>.so.0 => not found" outside gnome-shell and is a
# useless check here; what must hold is that the recorded sonames carry THIS
# image's API version.
SO_REAL="$(readlink -f /usr/lib64/libblur-effect-1.0.so)"
NEEDED="$(readelf -d "${SO_REAL}" | sed -nE 's/.*\(NEEDED\).*\[(.*)\]/\1/p')"
printf 'DT_NEEDED of %s:\n%s\n' "${SO_REAL}" "${NEEDED}"
# (here-string, not printf | grep -q: see waypipe.sh for the SIGPIPE + pipefail
# race that makes the piped form fail a good build now and then.)
grep -qE "^libmutter(-[a-z]+)?-${MUTTER_API}\\.so" <<<"${NEEDED}" \
    || { echo "FATAL: ${SO_REAL} records no libmutter*-${MUTTER_API}.so dependency -- it did not link against this image's mutter"; exit 1; }
# Every mutter soname it names must be THIS API version (a stale build would mix).
if printf '%s\n' "${NEEDED}" | grep -E '^libmutter' | grep -qvE "^libmutter(-[a-z]+)?-${MUTTER_API}\\.so"; then
    echo "FATAL: ${SO_REAL} links a mutter library of a DIFFERENT API version:"
    printf '%s\n' "${NEEDED}" | grep -E '^libmutter'
    exit 1
fi
# ...and the private dir this image ships must actually contain them.
for so in $(printf '%s\n' "${NEEDED}" | grep -E '^libmutter'); do
    test -e "/usr/lib64/mutter-${MUTTER_API}/${so}" || test -e "/usr/lib64/${so}" \
        || { echo "FATAL: ${so} is required but present in neither /usr/lib64/mutter-${MUTTER_API}/ nor /usr/lib64/"; exit 1; }
done

rpm -q gnome-rounded-blur

# --- optional: hand the RPM out for a live `rpm-ostree install -A` ----------
if [ -n "${GRB_RPM_OUTDIR:-}" ]; then
    mkdir -p "${GRB_RPM_OUTDIR}"
    cp -v "${RPM}" "${GRB_RPM_OUTDIR}/"
fi

echo "gnome-rounded-blur OK: gi://Blur available for Blur my Shell (built against mutter ${MUTTER_EVR}, API ${MUTTER_API})"
cd /; rm -rf "${WORK}"
dnf clean all
echo "=== gnome-rounded-blur.sh done ==="
