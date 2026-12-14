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
#
# perf gets its OWN copy of the Fedora libLLVM, in a private directory that only
# perf's RUNPATH points at. The system llvm-libs is never touched. Until 2026-12
# this script swapped the system llvm-libs for the Fedora build with
# --allowerasing. That was safe only while both had the same soname: with el10 on
# LLVM 23 and Fedora 44 on 22, dnf "solves" the swap by DOWNGRADING Mesa from
# 26.3.1 to 26.1.1 (checked 2026-12-14), because Mesa 26.3 needs libLLVM.so.23.1;
# once el10 prunes the older Mesa build, it would erase the GPU drivers instead.
# The private copy also lets bcc keep the el<N> clang-libs it was built for.
#
# The Fedora release is derived from perf's own release tag: perf and its libLLVM
# must come from the SAME Fedora, the one kernel.sh picked with usable_fedora().
#
# libLLVM is not the only gap: the Fedora perf is force-installed with --nodeps,
# so its shared-library closure is never checked at install time and it grows new
# deps as the kernel line moves. resolve_perf_libs() below derives whatever ldd
# cannot resolve and satisfies it (el<N> package first, fc<rel> only as a
# fallback) instead of hardcoding one library at a time.
#
# stock/rt-el10 use the el<N> perf, which links the el<N> llvm already present
# -- nothing to add, just a perf-runs sanity check.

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
        # libLLVM must come from the SAME Fedora release the installed perf was
        # built for -- derive it from perf's own release tag, which is
        # authoritative whatever release kernel.sh ended up using.
        FREL="$(rpm -q --qf '%{RELEASE}' perf | grep -oE 'fc[0-9]+' | grep -oE '[0-9]+' || true)"
        [ -n "${FREL}" ] || { echo "FATAL: cannot derive perf's Fedora release"; exit 1; }
        PERF_LIBDIR=/usr/lib64/perf-fedora
        SYS_LLVM="$(rpm -q llvm-libs)"
        echo "--- ${FLAVOR}: private fc${FREL} libLLVM for perf in ${PERF_LIBDIR} (system keeps ${SYS_LLVM}) ---"

        write_fedora_repo flvmfix "${FREL}"
        WORK="$(mktemp -d)"; cd "${WORK}"
        dnf download -y --nogpgcheck --arch="${ARCH}" \
            --disablerepo='*' --enablerepo='flvmfix*' llvm-libs \
            || { echo "FATAL: cannot download fc${FREL} llvm-libs"; exit 1; }
        # patchelf is only a build tool: unpack it here, do not install it.
        dnf download -y --arch="${ARCH}" patchelf \
            || { echo "FATAL: cannot download patchelf"; exit 1; }
        mkdir root
        for r in ./llvm-libs-*.fc${FREL}.${ARCH}.rpm ./patchelf-*.rpm; do
            rpm2cpio "${r}" | (cd root && cpio -idm --quiet) \
                || { echo "FATAL: cannot unpack ${r}"; exit 1; }
        done
        PATCHELF="${WORK}/root/usr/bin/patchelf"

        # Everything in the perf packages that links libLLVM gets the RUNPATH.
        mapfile -t PERF_ELFS < <(
            { echo /usr/bin/perf; rpm -ql python3-perf 2>/dev/null | grep -E '\.so$' || true; } \
            | while read -r f; do
                  "${PATCHELF}" --print-needed "${f}" | grep -q '^libLLVM' && echo "${f}" || true
              done)
        [ "${#PERF_ELFS[@]}" -gt 0 ] || echo "perf does not link libLLVM any more; nothing to add"
        for f in "${PERF_ELFS[@]}"; do
            so="$("${PATCHELF}" --print-needed "${f}" | grep '^libLLVM')"
            src="$(find root -name "${so}" -type f | head -1)"
            [ -n "${src}" ] || { echo "FATAL: fc${FREL} llvm-libs does not ship ${so}, needed by ${f}"; exit 1; }
            install -D -m0755 "${src}" "${PERF_LIBDIR}/${so}"
            "${PATCHELF}" --set-rpath "${PERF_LIBDIR}" "${f}"
            ldd "${f}" | grep -F "${PERF_LIBDIR}/${so}" \
                || { echo "FATAL: ${f} does not pick up ${PERF_LIBDIR}/${so}"; exit 1; }
        done

        # The Fedora perf is installed with `rpm -Uvh --nodeps --force` (kernel.sh
        # has to: its NEVRA deps are unsatisfiable on el<N>), so NOTHING checks its
        # shared-library closure at install time -- a missing .so only shows up when
        # perf is executed. The private copy above covers libLLVM, but perf keeps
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
        # LD_BIND_NOW resolves every symbol up front, so a libLLVM that lacks a
        # target perf references fails here and not on the user's first `perf report`.
        LD_BIND_NOW=1 perf --version | grep -q "${PERF_V}" \
            || { echo "FATAL: 'perf --version' does not report ${PERF_V}"; exit 1; }

        # And nothing of the above may have moved the system LLVM.
        [ "$(rpm -q llvm-libs)" = "${SYS_LLVM}" ] \
            || { echo "FATAL: system llvm-libs changed from ${SYS_LLVM} to $(rpm -q llvm-libs)"; exit 1; }

        rm -f /etc/yum.repos.d/_flvmfix.repo
        cd /; rm -rf "${WORK}"
        echo "${FLAVOR} post OK: system ${SYS_LLVM}, perf ${PERF_V} runs on its fc${FREL} libLLVM"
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
