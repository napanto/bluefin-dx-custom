#!/usr/bin/env bash
#
# kernel_post.sh -- per-flavor kernel fix-ups that must run AFTER common.sh
# (i.e. after the shared packages, notably bcc/clang, are installed).
#
# Runs AFTER common.sh, BEFORE zfs.sh and hid-tmff2.sh.
#
# The `stock`, `hwe`, `vanilla` and `vanilla-rt` flavors all need this: their
# Fedora-built perf links the Fedora libLLVM symbol set (targets el<N>'s LLVM
# omits, e.g. XCore). (`stock` joined this list with the projectbluefin
# migration: the new base ships a Fedora coreos-stable kernel, so stock's perf
# is Fedora-built too -- at the BASE kernel's fc release, not necessarily the
# latest GA.) The Fedora llvm-libs swap MUST be the LAST package operation, because
# common.sh installs bcc, which drags in the el<N> clang-libs + llvm-libs.
# Swapping llvm-libs to the Fedora build last (erasing the now-unsatisfiable el<N>
# clang-libs) leaves: Fedora llvm-libs, no clang-libs, perf runnable, bcc still
# imports.
#
# The Fedora release is detected dynamically (latest stable) -- the perf and the
# llvm-libs must come from the SAME Fedora release, so kernel_post pulls the
# llvm-libs from fc<latest>, matching the kernel kernel.sh installed.
#
# rt-el10 uses the el<N> perf, which links the el<N> llvm already present --
# no swap, just a perf-runs sanity check.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

FLAVOR="${KERNEL_FLAVOR:?KERNEL_FLAVOR must be set}"
ARCH="$(arch)"
echo "=== kernel_post.sh: flavor=${FLAVOR} ==="

case "${FLAVOR}" in
    stock|hwe|vanilla|vanilla-rt)
        # perf NEVRA (the kernel version line, for the perf --version grep).
        PERF_V="$(rpm -q --qf '%{VERSION}' perf)"
        # The llvm-libs must come from the SAME Fedora release the installed perf
        # was built for -- derive it from perf's own release tag rather than
        # latest_fedora(): for hwe/vanilla* they coincide, but for stock (the
        # base's coreos-stable kernel since the projectbluefin migration) the
        # base can pin an OLDER Fedora than the current GA.
        FREL="$(rpm -q --qf '%{RELEASE}' perf | grep -oE 'fc[0-9]+' | grep -oE '[0-9]+' || true)"
        if [ -z "${FREL}" ]; then
            FREL="$(latest_fedora)" || { echo "FATAL: cannot derive perf's Fedora release"; exit 1; }
        fi
        echo "--- ${FLAVOR}: swapping llvm-libs to fc${FREL} (perf needs the Fedora LLVM symbol set) ---"

        # Download the fc<latest> llvm-libs/llvm-filesystem from a DISABLED repo.
        write_fedora_repo flvmfix "${FREL}"
        WORK="$(mktemp -d)"; cd "${WORK}"
        dnf download -y --nogpgcheck --arch="${ARCH},noarch" \
            --disablerepo='*' --enablerepo='flvmfix*' \
            llvm-libs llvm-filesystem \
            || { echo "FATAL: cannot download fc${FREL} llvm-libs"; exit 1; }

        # Swap to the Fedora llvm-libs. --allowerasing drops the el<N> clang-libs
        # that required the el<N> llvm-libs.
        dnf -y install --setopt=install_weak_deps=False --allowerasing \
            ./llvm-libs-*.fc${FREL}.${ARCH}.rpm \
            ./llvm-filesystem-*.fc${FREL}.*.rpm \
            || { echo "FATAL: fc${FREL} llvm-libs swap failed"; exit 1; }

        # Assert the Fedora llvm-libs is in place.
        L="$(rpm -q --qf '%{VERSION}-%{RELEASE}' llvm-libs)"
        case "${L}" in
            *.fc${FREL}) : ;;
            *) echo "FATAL: llvm-libs is ${L}, expected an fc${FREL} build after swap"; exit 1 ;;
        esac

        # The whole point: perf must now actually RUN and report the kernel line.
        perf --version | grep -q "${PERF_V}" \
            || { echo "FATAL: 'perf --version' does not report ${PERF_V} after llvm swap"; exit 1; }

        rm -f /etc/yum.repos.d/_flvmfix.repo
        cd /; rm -rf "${WORK}"
        echo "${FLAVOR} post OK: llvm-libs=${L}, perf runs and reports ${PERF_V}"
        ;;
    rt-el10)
        echo "--- ${FLAVOR}: no post-common kernel fix-up needed (el perf+llvm match) ---"
        # Sanity: perf should run for these too (el perf + el llvm).
        perf --version || { echo "FATAL: perf does not run for ${FLAVOR}"; exit 1; }
        ;;
    *) echo "FATAL: unknown KERNEL_FLAVOR='${FLAVOR}'"; exit 1 ;;
esac

dnf clean all || true
echo "=== kernel_post.sh done (flavor=${FLAVOR}) ==="
