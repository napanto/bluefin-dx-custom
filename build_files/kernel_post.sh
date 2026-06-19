#!/usr/bin/env bash
#
# kernel_post.sh -- per-flavor kernel fix-ups that must run AFTER common.sh
# (i.e. after the shared packages, notably bcc/clang, are installed).
#
# Runs AFTER common.sh, BEFORE hid-tmff2.sh.
#
# The `hwe`, `vanilla` and `vanilla-rt` flavors all need this: their fc43-built
# perf links libLLVM.so.21.1 and needs the LLVM_21.1 symbol set (XCore targets
# el10's LLVM omits). The fc43 llvm-libs swap MUST be the LAST package operation,
# because common.sh installs bcc, which drags in the el10 clang-libs + llvm-libs
# (22.x). Swapping llvm-libs to the fc43 21.1 build last (erasing the
# now-unsatisfiable el10 clang-libs) reproduces the original single-image build's
# end state exactly: fc43 llvm-libs 21.1, no clang-libs, perf runnable, bcc still
# imports.
#
# stock/rt-el10 use the el10 perf, which links the el10 llvm already present -- no
# swap, just a perf-runs sanity check.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

FLAVOR="${KERNEL_FLAVOR:?KERNEL_FLAVOR must be set}"
ARCH="$(arch)"
echo "=== kernel_post.sh: flavor=${FLAVOR} ==="

case "${FLAVOR}" in
    hwe|vanilla|vanilla-rt)
        # perf NEVRA (the kernel version line, for the perf --version grep).
        PERF_V="$(rpm -q --qf '%{VERSION}' perf)"
        echo "--- ${FLAVOR}: swapping llvm-libs to fc43 (perf needs LLVM_21.1/XCore) ---"

        # Download the fc43 llvm-libs/llvm-filesystem from a DISABLED fc43 repo.
        write_fedora43_repo f43fix
        WORK="$(mktemp -d)"; cd "${WORK}"
        dnf download -y --nogpgcheck --arch="${ARCH},noarch" \
            --disablerepo='*' --enablerepo='f43fix*' \
            llvm-libs llvm-filesystem \
            || { echo "FATAL: cannot download fc43 llvm-libs"; exit 1; }

        # Swap to fc43 llvm-libs. --allowerasing drops the el10 clang-libs that
        # required the el10 llvm-libs (exactly as the original build did).
        dnf -y install --setopt=install_weak_deps=False --allowerasing \
            ./llvm-libs-*.fc43.${ARCH}.rpm \
            ./llvm-filesystem-*.fc43.${ARCH}.rpm \
            || { echo "FATAL: fc43 llvm-libs swap failed"; exit 1; }

        # Assert fc43 llvm-libs is in place.
        L="$(rpm -q --qf '%{VERSION}-%{RELEASE}' llvm-libs)"
        case "${L}" in
            *.fc43) : ;;
            *) echo "FATAL: llvm-libs is ${L}, expected an fc43 build after swap"; exit 1 ;;
        esac

        # The whole point: perf must now actually RUN and report the kernel line.
        perf --version | grep -q "${PERF_V}" \
            || { echo "FATAL: 'perf --version' does not report ${PERF_V} after llvm swap"; exit 1; }

        rm -f /etc/yum.repos.d/_f43fix.repo
        cd /; rm -rf "${WORK}"
        echo "${FLAVOR} post OK: llvm-libs=${L}, perf runs and reports ${PERF_V}"
        ;;
    stock|rt-el10)
        echo "--- ${FLAVOR}: no post-common kernel fix-up needed (el10 perf+llvm match) ---"
        # Sanity: perf should run for these too (el10 perf + el10 llvm).
        perf --version || { echo "FATAL: perf does not run for ${FLAVOR}"; exit 1; }
        ;;
    *) echo "FATAL: unknown KERNEL_FLAVOR='${FLAVOR}'"; exit 1 ;;
esac

dnf clean all || true
echo "=== kernel_post.sh done (flavor=${FLAVOR}) ==="
