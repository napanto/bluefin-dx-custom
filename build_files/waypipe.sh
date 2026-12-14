#!/usr/bin/env bash
#
# waypipe.sh -- build waypipe (the Wayland "ssh -X for Wayland" proxy) from
# source and install it to /usr/bin/waypipe.
#
# Runs in its OWN build stage (see the Containerfile's `FROM ${BASE_IMAGE} AS
# waypipe-build`), NOT in the final image: it needs the whole Rust toolchain
# plus clang-libs (which drags gcc-toolset-15-gcc-c++ under /opt), and none of
# that has any business being in a shipped desktop image. The final stage takes
# exactly one file out of this stage -- the stripped binary.
#
# WHY NOT THE DISTRO PACKAGE
#   CentOS Stream <N> appstream ships waypipe 0.8.6. Waypipe gained wire-protocol
#   VERSION NEGOTIATION in 0.9 (the connection header carries a version and both
#   ends drop to min(local, remote) -- see src/main.rs "Connection remote version
#   is X, local is Y, using Z"). 0.8.6 has none of that, so against a modern peer
#   it does not fail with an error: the remote command simply runs with
#   WAYLAND_DISPLAY UNSET and nothing is logged anywhere. A silent no-op is worse
#   than a missing package, so we do not install 0.8.6 -- we build a current one.
#
# VERSION RULE -- READ BEFORE BUMPING
#   This binary must stay wire-compatible with the waypipe on the CLIENT side
#   (Arch, `pacman -Q waypipe`). Compatibility is per major.minor:
#   0.9+ negotiates, so any 0.11.z talks to any other 0.11.z, but a major/minor
#   skew is exactly the failure mode described above -- NO error message, just a
#   session with no WAYLAND_DISPLAY. So we pin the SERIES (major.minor) here and
#   let the patch level float to the newest upstream tag in it:
#
#       WAYPIPE_SERIES   the pinned major.minor. Bump it when the laptop' waypipe
#                        moves to a new major/minor, and not before.
#       WAYPIPE_VERSION  optional hard override ("v0.11.0") -- pins one exact tag
#                        and skips the resolution. For bisecting, not for CI.
#
#   Patch releases inside a series are bug fixes only and cannot change the
#   negotiated wire version, so floating them is safe and gets fixes for free.
#
# FEATURES -- deliberately NOT the upstream default set
#   Upstream defaults to lz4,zstd,dmabuf,gbmfallback,video,test_proto. We drop:
#     * video      -- hardware/software video encode of the surface stream. It wants the
#                     ffmpeg dev libraries and a shader toolchain (glslc), neither
#                     of which is a small ask on el<N>, and this link is a LAN:
#                     the plain DMABUF/shm path is already fast enough.
#     * test_proto -- builds a second binary used only by upstream's test suite.
#   We KEEP lz4 and zstd (what the client negotiates by default -- dropping them
#   would silently degrade every transfer) and dmabuf + gbmfallback (zero-copy
#   GPU buffer passing, the whole point on a GPU box).
#
# RUNTIME DEPENDENCIES in the final image
#   liblz4 and libzstd are LINKED (wrap-lz4/wrap-zstd emit rustc-link-lib), and
#   both are already in the base. libgbm is NOT linked -- wrap-gbm's bindgen run
#   uses --dynamic-loading, so it is dlopen()ed on first use, and mesa-libgbm is
#   in the base anyway. `dmabuf` goes through `ash`, which loads the Vulkan
#   loader at runtime and degrades gracefully when it is absent. The Containerfile
#   asserts all of this on the FINAL image (ldd + --version), which is where a
#   glibc/soname skew between this stage and the runtime would actually show up.
#
# NOT SELF-DISABLING (on purpose)
#   If CentOS ever ships waypipe >= WAYPIPE_SERIES this step becomes dead weight
#   and the note printed below says so -- but it deliberately does NOT print the
#   "WORKAROUND-INACTIVE:" marker, for the same reason gnome-remote-desktop.sh
#   does not: cleanup-dead-workarounds.yml can only cut a fenced block out of
#   common.sh / kernel.sh, and could never remove a whole script + its build
#   stage + the COPY that consumes it. It would just re-flag a name it can never
#   delete, every week, forever.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

# This script's only product is the binary, so a prebuilt one replaces all of it.
KEY="$(prebuilt_key waypipe)"
if prebuilt_restore waypipe "${KEY}" /tmp/waypipe-out; then
    install -D -m0755 /tmp/waypipe-out/waypipe /usr/bin/waypipe
    rm -rf /tmp/waypipe-out
    /usr/bin/waypipe --version
    echo "=== waypipe.sh done (prebuilt) ==="
    exit 0
fi

EL="$(el_version)" || { echo "FATAL: cannot derive el version"; exit 1; }

WAYPIPE_REPO="https://gitlab.freedesktop.org/mstoeckl/waypipe"
WAYPIPE_SERIES="${WAYPIPE_SERIES:-0.11}"

echo "=== waypipe.sh: building waypipe ${WAYPIPE_SERIES}.x from source (el=${EL}) ==="

# The series must itself be new enough to negotiate; encode the rule rather than
# trusting a future edit to remember it.
case "${WAYPIPE_SERIES}" in
    0.[0-8]|0.[0-8].*)
        echo "FATAL: WAYPIPE_SERIES=${WAYPIPE_SERIES} predates the 0.9 wire-version negotiation; it would fail SILENTLY against a modern client"
        exit 1
        ;;
esac

# --- /opt fix (same reason as the final stage) ------------------------------
# /opt is a symlink to /var/opt on this base and clang-libs pulls in
# gcc-toolset-15-gcc-c++, which extracts under /opt/rh/... at install time.
if [ -L /opt ]; then rm -f /opt && mkdir -p /opt; fi

# --- build deps -------------------------------------------------------------
# bindgen-cli is in CRB (enabled on this base) and ships /usr/bin/bindgen, which
# is what waypipe's wrap-gbm/build.rs shells out to. Do NOT replace this with
# `cargo install bindgen-cli`: that recompiles bindgen and its whole crate tree
# on every build for a binary the distro already has. clang-libs (pulled by
# bindgen-cli) is what provides libclang AND the builtin headers under
# /usr/lib/clang/<ver>/include that gbm.h's <stddef.h> resolves against.
dnf -y install --setopt=install_weak_deps=False \
    git-core \
    rust \
    cargo \
    gcc \
    binutils \
    pkgconf-pkg-config \
    bindgen-cli \
    lz4-devel \
    libzstd-devel \
    mesa-libgbm-devel
command -v bindgen >/dev/null \
    || { echo "FATAL: bindgen not on PATH after installing bindgen-cli (wrap-gbm's build.rs shells out to it by name)"; exit 1; }

# --- point bindgen at a libclang that can find its own builtin headers -------
# bindgen-cli has NO link-time dependency on libclang (rpm -q --requires lists
# only clang-libs): it dlopen()s one at runtime through clang-sys, which walks
# the ldconfig cache and takes the highest version it finds. libclang then
# locates its builtin headers (stddef.h & co) RELATIVE TO ITS OWN .so path --
# and that is where el<N> breaks it. The distro ships the same library twice:
#
#     /usr/lib64/libclang.so.22.1               <- resource dir ../lib/clang/22  OK
#     /usr/lib64/llvm22/lib64/libclang.so.22.1  <- ../lib/clang/22 does NOT exist
#     /usr/lib64/llvm20/lib64/libclang.so.20.1  <- ditto (compat clang20-libs,
#                                                  already in the base via bcc)
#
# and only the FIRST has /usr/lib/clang/<major>/include next to it. The versioned
# llvm<N> copies are in the ldconfig cache too (llvm<N>-x86_64.conf), so an
# unpinned clang-sys happily loads one of those and every bindgen run then dies
# with the misleading "/usr/include/lz4.h:43:10: fatal error: 'stddef.h' file not
# found" -- the header is installed, libclang is just looking in a directory that
# does not exist. Hit exactly that on the first CI build of this step.
#
# So pin both halves, derived from the installed package rather than hardcoded:
# LIBCLANG_PATH makes clang-sys load the correctly-rooted .so, and CPATH puts the
# matching builtin include dir on the search path unconditionally -- belt and
# braces, because CPATH is honoured by ANY libclang that ends up loaded.
LIBCLANG_SO="$(rpm -ql clang-libs | grep -E '^/usr/lib64/libclang\.so\.[0-9.]+$' | sort -V | tail -1 || true)"
[ -n "${LIBCLANG_SO}" ] \
    || { echo "FATAL: clang-libs ships no /usr/lib64/libclang.so.<ver>; every libclang it has is under a versioned llvm<N> dir with no resource directory beside it"; exit 1; }
LIBCLANG_PATH="$(dirname "${LIBCLANG_SO}")"
export LIBCLANG_PATH

# (Both greps carry `|| true`: with `set -o pipefail` a no-match would abort the
# script on grep's exit status instead of reaching the explanatory FATAL below.)
CLANG_STDDEF="$(rpm -ql clang-libs | grep -E '/include/stddef\.h$' | sort -V | tail -1 || true)"
[ -n "${CLANG_STDDEF}" ] \
    || { echo "FATAL: clang-libs ships no builtin stddef.h; bindgen cannot preprocess any header without it"; exit 1; }
CLANG_BUILTIN_INC="$(dirname "${CLANG_STDDEF}")"
[ -d "${CLANG_BUILTIN_INC}" ] \
    || { echo "FATAL: clang's builtin header directory ${CLANG_BUILTIN_INC} does not exist on disk"; exit 1; }
export CPATH="${CLANG_BUILTIN_INC}"
echo "bindgen: LIBCLANG_PATH=${LIBCLANG_PATH} CPATH=${CPATH}"

# Prove it BEFORE cargo spends three minutes getting to the first build.rs: the
# failure this guards against surfaces as a clang diagnostic buried in build-script
# output, which is a miserable thing to debug from a CI log.
SMOKE="$(mktemp -d)"
printf '#include <stddef.h>\nsize_t waypipe_bindgen_smoke(void);\n' > "${SMOKE}/smoke.h"
if ! bindgen --output "${SMOKE}/smoke.rs" "${SMOKE}/smoke.h" -- -I/usr/include; then
    echo "FATAL: bindgen cannot resolve clang's builtin headers -- the wrap-lz4/wrap-zstd/wrap-gbm build scripts would all fail. Diagnostics:"
    echo "  LIBCLANG_PATH=${LIBCLANG_PATH}"
    echo "  CPATH=${CPATH}"
    ls "${CLANG_BUILTIN_INC}/stddef.h" || true
    ldconfig -p | grep -i libclang || true
    exit 1
fi
rm -rf "${SMOKE}"
echo "bindgen OK: builtin headers resolve"

# --- is this step still needed? ---------------------------------------------
# Informational only (see NOT SELF-DISABLING above). If appstream catches up,
# say so loudly in the build log so the step can be retired by hand.
DISTRO_WP="$(dnf -q repoquery --available --qf '%{version}\n' waypipe | sort -V | tail -1 || true)"
if [ -n "${DISTRO_WP}" ] \
   && [ "$(printf '%s\n%s\n' "${WAYPIPE_SERIES}.0" "${DISTRO_WP}" | sort -V | head -1)" = "${WAYPIPE_SERIES}.0" ]; then
    echo "NOTE: CentOS el${EL} now ships waypipe ${DISTRO_WP} (>= ${WAYPIPE_SERIES}); this source build is redundant and the step can be replaced with 'dnf install waypipe'"
else
    echo "el${EL} ships waypipe ${DISTRO_WP:-<none>}; too old to negotiate, building ${WAYPIPE_SERIES}.x from source"
fi

# --- resolve the tag --------------------------------------------------------
# Highest v<SERIES>.<patch> tag upstream. Pre-releases (v0.10.0-rc1 & co) are
# excluded by the anchored regex, so `sort -V` cannot hand us one.
if [ -n "${WAYPIPE_VERSION:-}" ]; then
    WAYPIPE_TAG="${WAYPIPE_VERSION}"
    echo "waypipe: using the WAYPIPE_VERSION override (${WAYPIPE_TAG}) instead of resolving ${WAYPIPE_SERIES}.x"
else
    SERIES_RE="$(printf '%s' "${WAYPIPE_SERIES}" | sed 's/\./\\./g')"
    WAYPIPE_TAG="$(git ls-remote --tags --refs "${WAYPIPE_REPO}" 2>/dev/null \
        | awk '{print $2}' | sed 's|refs/tags/||' \
        | grep -E "^v${SERIES_RE}\.[0-9]+$" \
        | sort -V | tail -1)"
fi
[ -n "${WAYPIPE_TAG}" ] \
    || { echo "FATAL: no v${WAYPIPE_SERIES}.<patch> tag found at ${WAYPIPE_REPO} (upstream retagged, or the network is down) -- refusing to silently build a different series"; exit 1; }
WAYPIPE_VER="${WAYPIPE_TAG#v}"
echo "waypipe: building ${WAYPIPE_TAG}"

# --- build ------------------------------------------------------------------
WORK="$(mktemp -d)"; cd "${WORK}"
git clone --depth 1 --branch "${WAYPIPE_TAG}" "${WAYPIPE_REPO}" src
cd src

# --locked: build exactly the dependency versions upstream tested this tag with.
cargo build --locked --release \
    --no-default-features \
    --features lz4,zstd,dmabuf,gbmfallback
test -x target/release/waypipe \
    || { echo "FATAL: waypipe binary did not build"; exit 1; }

# The release profile carries full debug info (upstream sets debug = "full"),
# which is ~10x the binary. Nothing in this image consumes it.
strip target/release/waypipe

install -D -m0755 target/release/waypipe /usr/bin/waypipe
test -x /usr/bin/waypipe \
    || { echo "FATAL: /usr/bin/waypipe missing after install"; exit 1; }

# --- verify the thing we are about to ship ----------------------------------
# `waypipe --version` prints the version on line 1 and then the compiled-in
# feature list, so one call proves BOTH that the binary runs and that the
# feature selection above actually took effect.
WP_VERSION_OUT="$(/usr/bin/waypipe --version)" \
    || { echo "FATAL: built waypipe --version did not run"; exit 1; }
echo "${WP_VERSION_OUT}"

# Match with here-strings, NOT `printf | head -1 | grep -q`: bash's stdout is
# line-buffered, so printf writes this multi-line text one line at a time, and
# a reader that quits early (head -1, grep -q) can close the pipe before the
# later lines go out. printf then dies of SIGPIPE, pipefail turns that 141 into
# a failed check, and a CORRECT build is rejected. That happened once on CI
# (2026-10-14, lts-rt, output "waypipe 0.11.2") and reproduces 4 times in 3000
# with the pipeline pinned to one CPU.
grep -qx "waypipe ${WAYPIPE_VER}" <<<"${WP_VERSION_OUT%%$'\n'*}" \
    || { echo "FATAL: built waypipe reports a different version than the tag we checked out (${WAYPIPE_TAG})"; exit 1; }

# lz4/zstd are what the client negotiates by default and dmabuf is the zero-copy
# path -- shipping a binary with any of them off would silently degrade or break
# every session, which is precisely the failure class this whole step exists to
# avoid. video is asserted OFF so an accidental default-features build (which
# would need ffmpeg + glslc) is caught here rather than by a linker error.
for feat in "lz4: true" "zstd: true" "dmabuf: true" "video: false"; do
    grep -qx "  ${feat}" <<<"${WP_VERSION_OUT}" \
        || { echo "FATAL: built waypipe does not report '${feat}' -- feature selection did not take effect"; exit 1; }
done

mkdir -p /tmp/waypipe-out && cp /usr/bin/waypipe /tmp/waypipe-out/
prebuilt_finish waypipe "${KEY}" /tmp/waypipe-out
rm -rf /tmp/waypipe-out
echo "waypipe OK: ${WAYPIPE_TAG} built, stripped and installed to /usr/bin/waypipe"
cd /; rm -rf "${WORK}"
dnf clean all
echo "=== waypipe.sh done ==="
