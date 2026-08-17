#!/usr/bin/env bash
#
# kernel_post.sh -- per-flavor kernel fix-ups that must run AFTER common.sh
# (i.e. after the shared packages, notably bcc/clang, are installed).
#
# Runs AFTER common.sh, BEFORE zfs.sh and hid-tmff2.sh.
#
# The `hwe`, `vanilla` and `vanilla-rt` flavors all need this: their
# Fedora-built perf links the Fedora libLLVM symbol set (targets el<N>'s LLVM
# omits, e.g. XCore). (`stock` does NOT: it enforces the CentOS el<N> kernel
# with the matching el perf, whatever kernel the base tag shipped.)
# The Fedora llvm-libs swap MUST be the LAST package operation, because
# common.sh installs bcc, which drags in the el<N> clang-libs + llvm-libs.
# Swapping llvm-libs to the Fedora build last (erasing the now-unsatisfiable el<N>
# clang-libs) leaves: Fedora llvm-libs, no clang-libs, perf runnable, bcc still
# imports.
#
# The Fedora release is detected dynamically (latest stable) -- the perf and the
# llvm-libs must come from the SAME Fedora release, so kernel_post pulls the
# llvm-libs from fc<latest>, matching the kernel kernel.sh installed.
#
# libLLVM is not the only gap: the Fedora perf is force-installed with --nodeps,
# so its shared-library closure is never checked at install time and it grows new
# deps as the kernel line moves. resolve_perf_libs() below derives whatever ldd
# cannot resolve and satisfies it (el<N> package first, fc<rel> only as a
# fallback) instead of hardcoding one library at a time.
#
# stock/rt-el10 use the el<N> perf, which links the el<N> llvm already present
# -- no swap, just a perf-runs sanity check.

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
        # The llvm-libs must come from the SAME Fedora release the installed perf
        # was built for -- derive it from perf's own release tag rather than
        # latest_fedora() (they normally coincide for hwe/vanilla*, but perf's
        # own tag is authoritative if a swap ever lands on an older release).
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

        # The Fedora perf is installed with `rpm -Uvh --nodeps --force` (kernel.sh
        # has to: its NEVRA deps are unsatisfiable on el<N>), so NOTHING checks its
        # shared-library closure at install time -- a missing .so only shows up when
        # perf is executed. The llvm swap above covers libLLVM, but perf keeps
        # growing OTHER deps as the kernel line moves: 7.2.0-359.vanilla.fc44 added
        # libbabeltrace2-ctf-writer.so.0 (CTF trace output), which el<N> packages
        # NOWHERE -- not baseos, appstream, crb or EPEL -- and the build died at the
        # `perf --version` guard below (2026-08-17, :lts-vanilla*).
        #
        # Rather than hardcode babeltrace2 and rediscover the next one the same way,
        # DERIVE the gap: ask ldd what perf cannot resolve, and satisfy each soname,
        # preferring an el<N> package when one provides it and falling back to the
        # SAME Fedora release perf itself came from. Pulling from fc${FREL} is only
        # ever a last resort, so we never shadow an el<N> library that already exists.
        # Loops because a pulled library can itself introduce a new unresolved soname.
        resolve_perf_libs() {
            local round=0 so pkg
            local -a sonames
            while [ "${round}" -lt 5 ]; do
                mapfile -t sonames < <(ldd /usr/bin/perf 2>/dev/null \
                    | awk '/not found/ {print $1}' | sort -u)
                if [ "${#sonames[@]}" -eq 0 ]; then
                    echo "perf: shared-library closure complete"
                    return 0
                fi
                echo "perf: unresolved sonames: ${sonames[*]}"
                for so in "${sonames[@]}"; do
                    # 1) an el<N> package providing it is always preferred.
                    pkg="$(dnf repoquery -q --qf '%{name}' \
                             --whatprovides "${so}()(64bit)" 2>/dev/null | sort -u | head -1)"
                    if [ -n "${pkg}" ]; then
                        echo "perf: ${so} -> el package ${pkg}"
                        dnf -y install --setopt=install_weak_deps=False "${pkg}" \
                            || { echo "FATAL: cannot install ${pkg} (provides ${so}, needed by perf)"; exit 1; }
                        continue
                    fi
                    # 2) fall back to fc${FREL}, the release perf was built for.
                    pkg="$(dnf repoquery -q --qf '%{name}' --nogpgcheck \
                             --disablerepo='*' --enablerepo='flvmfix*' \
                             --whatprovides "${so}()(64bit)" 2>/dev/null | sort -u | head -1)"
                    [ -n "${pkg}" ] \
                        || { echo "FATAL: neither el<N> nor fc${FREL} provides ${so}, which perf needs"; exit 1; }
                    echo "perf: ${so} -> fc${FREL} package ${pkg}"
                    dnf download -y --nogpgcheck --arch="${ARCH},noarch" \
                        --disablerepo='*' --enablerepo='flvmfix*' "${pkg}" \
                        || { echo "FATAL: cannot download fc${FREL} ${pkg} (provides ${so})"; exit 1; }
                    dnf -y install --setopt=install_weak_deps=False ./"${pkg}"-*.rpm \
                        || { echo "FATAL: cannot install fc${FREL} ${pkg} (provides ${so})"; exit 1; }
                done
                round=$((round + 1))
            done
            echo "FATAL: perf still has unresolved shared libraries after ${round} rounds"
            exit 1
        }
        resolve_perf_libs

        # The whole point: perf must now actually RUN and report the kernel line.
        perf --version | grep -q "${PERF_V}" \
            || { echo "FATAL: 'perf --version' does not report ${PERF_V} after llvm swap"; exit 1; }

        rm -f /etc/yum.repos.d/_flvmfix.repo
        cd /; rm -rf "${WORK}"
        echo "${FLAVOR} post OK: llvm-libs=${L}, perf runs and reports ${PERF_V}"
        ;;
    stock|rt-el10)
        echo "--- ${FLAVOR}: no post-common kernel fix-up needed (el perf+llvm match) ---"
        # Sanity: perf should run for these too (el perf + el llvm).
        perf --version || { echo "FATAL: perf does not run for ${FLAVOR}"; exit 1; }
        ;;
    *) echo "FATAL: unknown KERNEL_FLAVOR='${FLAVOR}'"; exit 1 ;;
esac

dnf clean all || true
echo "=== kernel_post.sh done (flavor=${FLAVOR}) ==="
