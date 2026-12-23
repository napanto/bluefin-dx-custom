#!/usr/bin/env bash
#
# lib.sh -- shared helpers sourced by the per-stage build scripts.
#
# This file defines functions only; it performs NO actions when sourced.
# Every script that sources it should set its own `set -euxo pipefail`.

# --- arch / kernel derivation ------------------------------------------------

# Print the machine arch as rpm understands it (x86_64, aarch64, ...).
arch() { rpm -E '%{_arch}'; }

# --- version derivation (NEVER hardcode a release number) --------------------

# Print the el / RHEL major version of the BASE image (e.g. 10 for el10).
# Derived from `rpm -E %rhel`, cross-checked against /etc/os-release. This is the
# authoritative "what CentOS/RHEL line is the base" signal -- we ALWAYS follow the
# base (we don't upgrade CentOS before bluefin does), so every place that used to
# hardcode "el10" / "10-stream" must call this instead. FATALs if it can't resolve
# to a bare integer rather than silently mis-building.
el_version() {
    local v os
    v="$(rpm -E '%rhel' 2>/dev/null)"
    # rpm -E %rhel returns the literal "%rhel" when the macro is undefined.
    if ! printf '%s' "${v}" | grep -qE '^[0-9]+$'; then
        # Fall back to VERSION_ID from os-release (centos/rhel set this to the major).
        os="$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_ID%%.*}")"
        v="${os}"
    fi
    printf '%s' "${v}" | grep -qE '^[0-9]+$' \
        || { echo "FATAL: cannot derive el/RHEL version (rpm -E %rhel='$(rpm -E '%rhel' 2>/dev/null)', VERSION_ID unusable)" >&2; return 1; }
    printf '%s' "${v}"
}

# Print the CentOS-Stream "<N>-stream" composes token derived from el_version()
# (e.g. 10-stream). Used for the CentOS Stream RT repo URLs so they follow the
# base's el version automatically (el10 -> 10-stream, el11 -> 11-stream).
centos_stream_token() {
    local el
    el="$(el_version)" || return 1
    printf '%s-stream' "${el}"
}

# Print the LATEST STABLE (GA) Fedora release NUMBER, detected dynamically.
# We must never hardcode 43/44/... and never preempt a release that is only in
# Beta -- so we use signals that flip ONLY at GA:
#   1) https://fedoraproject.org/releases.json  -- lists shipped GA images; the
#      max integer "version" is the latest GA (Rawhide/Beta never appear here).
#   2) fallback: the Apache autoindex of .../releases/<N>/  -- a numbered dir is
#      created only at GA (Beta lives under releases/test/), so max numeric dir = GA.
# We then CROSS-CHECK that Koji actually carries an fc<N> `kernel` build (so we
# never target a release whose packages aren't published yet). FATAL otherwise.
#
# Cached in _LATEST_FEDORA for the life of the process (the network probes are slow).
_LATEST_FEDORA=""
latest_fedora() {
    if [ -n "${_LATEST_FEDORA}" ]; then printf '%s' "${_LATEST_FEDORA}"; return 0; fi
    local n="" cand

    # Signal 1: releases.json (GA-only image manifest).
    n="$(curl -fsSL --retry 3 'https://fedoraproject.org/releases.json' 2>/dev/null \
         | grep -oE '"version"[[:space:]]*:[[:space:]]*"[0-9]+"' \
         | grep -oE '[0-9]+' | sort -n | tail -1)"

    # Signal 2 (fallback): highest numeric dir under releases/ (GA-only).
    if ! printf '%s' "${n}" | grep -qE '^[0-9]+$'; then
        n="$(curl -fsSL --retry 3 'https://dl.fedoraproject.org/pub/fedora/linux/releases/' 2>/dev/null \
             | grep -oE 'href="[0-9]+/"' | grep -oE '[0-9]+' | sort -n | tail -1)"
    fi

    printf '%s' "${n}" | grep -qE '^[0-9]+$' \
        || { echo "FATAL: cannot detect latest stable Fedora release (releases.json + releases/ both failed)" >&2; return 1; }

    # Cross-check Koji actually has an fc<n> kernel build before we commit to it.
    # If not (e.g. the GA signal fired a hair before kernel sync), step DOWN to the
    # highest release that does -- never preempt, never target an empty release.
    cand="${n}"
    while [ "${cand}" -ge 40 ]; do
        if koji_has_fedora_kernel "${cand}"; then
            _LATEST_FEDORA="${cand}"; printf '%s' "${cand}"; return 0
        fi
        echo "WARN: Fedora ${cand} has no fc${cand} kernel on Koji yet; trying ${cand} - 1" >&2
        cand="$((cand - 1))"
    done
    echo "FATAL: no Fedora release with an fc<N> kernel on Koji found at/under ${n}" >&2
    return 1
}

# True (0) iff Fedora release $1 has at least one `kernel` build tagged .fc<$1> on
# Koji. Scans kernel version dirs high->low and returns as soon as one fc<N> build
# is seen, so it is cheap in the common case.
koji_has_fedora_kernel() {
    local rel="$1" base v rel_dir
    base="https://kojipkgs.fedoraproject.org/packages/kernel"
    for v in $(curl -fsSL --retry 3 "${base}/" 2>/dev/null \
               | grep -oE 'href="[0-9][^"]*/"' | sed 's/href="//; s|/"||' | sort -V | tac); do
        rel_dir="$(curl -fsSL --retry 2 "${base}/${v}/" 2>/dev/null \
                   | grep -oiE 'href="[^"]*\.fc'"${rel}"'/"' | head -1)"
        [ -n "${rel_dir}" ] && return 0
    done
    return 1
}

# Echo "VERSION RELEASE" of the HIGHEST `kernel` build tagged .fc<rel> on Koji --
# i.e. the current Fedora-stable kernel NEVRA (e.g. "7.0.12 201.fc44"). This is
# what the hwe variant swaps the inherited kernel for. Scans version dirs
# high->low, picks the highest fc<rel> release under the first matching version.
# FATALs if none found.
#
# Args: <fedora-release-number>  ->  echoes "<VERSION> <RELEASE>"
koji_latest_fedora_kernel_vr() {
    local rel="$1" base v r
    base="https://kojipkgs.fedoraproject.org/packages/kernel"
    for v in $(curl -fsSL --retry 3 "${base}/" 2>/dev/null \
               | grep -oE 'href="[0-9][^"]*/"' | sed 's/href="//; s|/"||' | sort -V | tac); do
        r="$(curl -fsSL --retry 2 "${base}/${v}/" 2>/dev/null \
             | grep -oiE 'href="[^"]*\.fc'"${rel}"'/"' | sed 's/href="//; s|/"||' \
             | sort -V | tail -1)"
        if [ -n "${r}" ]; then printf '%s %s\n' "${v}" "${r}"; return 0; fi
    done
    echo "FATAL: no kernel build tagged .fc${rel} found on Koji" >&2
    return 1
}

# True (0) iff Fedora $1's userspace can run on this base's glibc.
#
# The swapped kernels bring a Fedora-built perf, which needs libLLVM and
# libpython from the SAME Fedora release. A library built against a newer glibc
# than the base's cannot be loaded, and glibc is the one thing we never swap. So
# compare the GLIBC_x.y symbol versions fc<$1> llvm-libs requires with the ones
# the installed glibc provides. First hit 2026-11-03: Fedora 45 (glibc 2.44) went
# GA while el10 is on 2.39, and every Fedora-kernel variant went red.
# Returns 1 = does not fit, 2 = could not be determined (network/repo problem).
fedora_glibc_fits() {
    local rel="$1" need missing
    write_fedora_repo fxglibc "${rel}" || return 2
    need="$(dnf -q repoquery --disablerepo='*' --enablerepo='fxglibc*' \
                --latest-limit=1 --requires llvm-libs 2>/dev/null \
            | grep -oE '^lib(c|m)\.so\.6\(GLIBC_[0-9.]+\)\(64bit\)' | sort -u)"
    rm -f /etc/yum.repos.d/_fxglibc.repo
    [ -n "${need}" ] || return 2
    missing="$(comm -23 <(printf '%s\n' "${need}" | sort -u) \
                        <(rpm -q --provides glibc | sed 's/[[:space:]]*$//' | sort -u))"
    [ -z "${missing}" ] && return 0
    echo "Fedora ${rel}: base glibc $(rpm -q --qf '%{VERSION}' glibc) lacks: $(printf '%s' "${missing}" | tr '\n' ' ')" >&2
    return 1
}

# Print the newest stable Fedora release whose userspace this base can run. Use
# this (not latest_fedora) to choose where a Fedora KERNEL comes from: perf has to
# match the kernel and has to run. Nothing is lost on the kernel side, because
# Fedora and the vanilla COPR ship the same kernel version for every supported
# release (7.3.9-300.vanilla.fc44 and 7.3.9-400.vanilla.fc45 are the same 7.3.9).
# Steps down at most 2 releases (older ones are EOL) and FATALs beyond that.
_USABLE_FEDORA=""
usable_fedora() {
    if [ -n "${_USABLE_FEDORA}" ]; then printf '%s' "${_USABLE_FEDORA}"; return 0; fi
    local latest rel rc
    latest="$(latest_fedora)" || return 1
    for rel in "${latest}" "$((latest - 1))" "$((latest - 2))"; do
        rc=0; fedora_glibc_fits "${rel}" || rc=$?
        case "${rc}" in
            0) echo "usable Fedora: ${rel} (latest stable is ${latest})" >&2
               _USABLE_FEDORA="${rel}"; printf '%s' "${rel}"; return 0 ;;
            1) ;;
            *) echo "FATAL: cannot read fc${rel} llvm-libs requirements (repo unreachable or release gone)" >&2
               return 1 ;;
        esac
    done
    echo "FATAL: the userspace of Fedora ${latest}..$((latest - 2)) needs a newer glibc than this base has" >&2
    return 1
}

# Print the installed kernel NEVR as VERSION-RELEASE (e.g. 6.19.14-101.fc43).
# Derived from kernel-core so it always tracks the *actually installed* kernel,
# whichever flavor (stock / hwe / rt / vanilla) put it there.
#
# Some flavors install kernel-rt instead of the plain kernel; kernel-rt-core
# provides the same versioned tree, so try kernel-core first then kernel-rt-core.
kver_vr() {
    local k
    k="$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' kernel-core 2>/dev/null | head -1)"
    if [ -z "${k}" ] || [ "${k% *}" != "${k}" ]; then
        k="$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' kernel-rt-core 2>/dev/null | head -1)"
    fi
    [ -n "${k}" ] || { echo "FATAL: cannot derive kernel version (no kernel-core/kernel-rt-core)" >&2; return 1; }
    printf '%s' "${k}"
}

# Print the full kernel uname-style id (matches the /usr/src/kernels/<kver> and
# /usr/lib/modules/<kver> directory names). For most kernels this is
# VERSION-RELEASE.ARCH, but some carry a uname suffix that rpm's VERSION-RELEASE
# does NOT encode -- notably CentOS kernel-rt uses "...x86_64+rt". So we derive it
# from the directory the installed kernel package actually owns under
# /usr/lib/modules (authoritative for the uname), falling back to the rpm form.
#
# Two subtleties handled here (both broke the rt-el10 build once CentOS bumped the
# kernel-rt packaging):
#   * kernel-rt-core records its module dir as "/lib/modules/<uname>" -- the LEGACY
#     path, not "/usr/lib/modules/<uname>" -- so a grep anchored on /usr/lib/modules
#     matched NOTHING and this fell through to the heuristic fallback. We match BOTH
#     "/lib/modules" and "/usr/lib/modules" (the dir is physically the same on a
#     merged-usr base).
#   * when a stock kernel and the kernel-rt kernel share the SAME VERSION-RELEASE
#     (e.g. both 6.12.0-233.el10), the bare "<base>" AND "<base>+rt" dirs can BOTH
#     exist; the fallback must NOT prefer the bare one over a real suffixed kernel.
#     We therefore prefer a SUFFIXED (e.g. +rt) module dir when one is present.
kver_full() {
    local k base full suffixed
    base="$(kver_vr).$(arch)"
    # The kernel-(rt-)core package owns the module dir; rpm may list it under either
    # /lib/modules (kernel-rt-core's current packaging) or /usr/lib/modules. Read it
    # back and prefer a +suffix uname (rt) over a bare one if both are listed.
    k="$( { rpm -ql kernel-core 2>/dev/null; rpm -ql kernel-rt-core 2>/dev/null; } \
         | grep -oE '(/usr)?/lib/modules/[^/]+' | sed -E 's|.*/lib/modules/||' | sort -u)"
    # Among the owned dirs that actually exist on disk, prefer one with a '+' suffix.
    suffixed="$(printf '%s\n' "${k}" | grep -E '\+' | while read -r d; do [ -d "/usr/lib/modules/${d}" ] && { printf '%s' "${d}"; break; }; done)"
    if [ -n "${suffixed}" ]; then printf '%s' "${suffixed}"; return 0; fi
    # else the first owned dir that exists on disk.
    while read -r d; do
        [ -n "${d}" ] && [ -d "/usr/lib/modules/${d}" ] && { printf '%s' "${d}"; return 0; }
    done <<<"${k}"
    # Fallback: prefer a +suffix dir matching base if it exists on disk (a suffixed
    # kernel wins over the bare base when both are present).
    for full in "${base}+rt" "${base}"; do
        if [ -d "/usr/lib/modules/${full}" ]; then printf '%s' "${full}"; return 0; fi
    done
    printf '%s' "${base}"
}

# --- repo helpers ------------------------------------------------------------

# Write a temporary, DISABLED Fedora <rel> Everything+updates repo pair so we can
# `dnf download` a handful of fc<rel> RPMs without letting dnf resolve the whole
# el<N> base against Fedora (no glibc/python cascade). Pass a tag prefix used both
# for the repo file name and the [section] ids, and the Fedora release number.
#
# Usage: write_fedora_repo <tag> <rel>   # e.g. write_fedora_repo f44fix 44
# Creates /etc/yum.repos.d/_<tag>.repo with sections [<tag>] and [<tag>-updates],
# both enabled=0. Remove with: rm -f /etc/yum.repos.d/_<tag>.repo
write_fedora_repo() {
    local tag="$1" rel="$2" a fed
    [ -n "${tag}" ] || { echo "FATAL: write_fedora_repo needs a tag" >&2; return 1; }
    printf '%s' "${rel}" | grep -qE '^[0-9]+$' \
        || { echo "FATAL: write_fedora_repo needs a numeric Fedora release (got '${rel}')" >&2; return 1; }
    a="$(arch)"
    fed="https://dl.fedoraproject.org/pub/fedora/linux"
    printf '%s\n' \
      "[${tag}]" "name=${tag}" "baseurl=${fed}/releases/${rel}/Everything/${a}/os/" 'enabled=0' 'gpgcheck=0' \
      "[${tag}-updates]" "name=${tag}-updates" "baseurl=${fed}/updates/${rel}/Everything/${a}/" 'enabled=0' 'gpgcheck=0' \
      > "/etc/yum.repos.d/_${tag}.repo"
}

# Install a -devel package at exactly the version of a package the base has LOCKED.
#
# Bluefin builds from a CentOS compose, which can be days ahead of the public
# mirrors, and versionlocks some of what it takes from there (gnutls). The mirrors'
# gnutls-devel then wants an older gnutls, which the lock filters out, and every
# builddep that needs it fails (seen 2026-12-22: base -8, mirrors -7). It would fail
# the same way with the mirrors ahead of the base. So ask for the exact version: from
# the enabled repos if they have it, else from the newest compose that does. Composes
# are signed like the mirrors and stay up for about two weeks.
#
# Usage: install_locked_devel <locked package> <devel package>
install_locked_devel() {
    local pkg="$1" devel="$2" a vr top c url
    local key=/etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial-SHA256
    a="$(arch)"
    vr="$(rpm -q --qf '%{VERSION}-%{RELEASE}' "${pkg}")" \
        || { echo "FATAL: ${pkg} is not installed" >&2; return 1; }
    if [ -n "$(dnf -q repoquery "${devel}-${vr}.${a}" 2>/dev/null)" ]; then
        dnf -y install --setopt=install_weak_deps=False "${devel}-${vr}.${a}"
        return
    fi
    top="https://composes.stream.centos.org/stream-$(el_version)/production"
    for c in $(curl -fsSL --retry 3 "${top}/" \
               | grep -oE 'CentOS-Stream-[0-9]+-[0-9]{8}\.[0-9]+' | sort -Vu | tac); do
        url="${top}/${c}/compose"
        curl -fsSIL --retry 2 -o /dev/null \
            "${url}/AppStream/${a}/os/Packages/${devel}-${vr}.${a}.rpm" 2>/dev/null || continue
        echo "${devel}-${vr}: not in the enabled repos, taking it from ${c}"
        dnf -y install --setopt=install_weak_deps=False \
            --repofrompath="compose-baseos,${url}/BaseOS/${a}/os/" \
            --repofrompath="compose-appstream,${url}/AppStream/${a}/os/" \
            --setopt=compose-baseos.gpgcheck=1 --setopt="compose-baseos.gpgkey=file://${key}" \
            --setopt=compose-appstream.gpgcheck=1 --setopt="compose-appstream.gpgkey=file://${key}" \
            "${devel}-${vr}.${a}"
        return
    done
    echo "FATAL: ${devel}-${vr}, matching the base's ${pkg}, is neither in the repos nor in a compose" >&2
    return 1
}

# Download the newest fc<rel> build of each package into a directory, from Koji.
#
# The repos only tell us WHICH build is current; the file comes from Koji, because
# the copies in the repos carry a per-file IMA signature and el10's rpm cannot read
# those since 4.19.1.1-30 (2026-11-20, hardening for CVE-2026-103242: it wants all
# signatures of a package to have the same length, Fedora's vary by a byte or two).
# Such a package looks EMPTY: installing it fails, and one that was installed by an
# older rpm conflicts on /usr/lib/.build-id with whatever comes next. Koji keeps the
# same builds unsigned. It is where the hwe kernel comes from too.
#
# Usage: fedora_fetch <fedora-release> <directory> <package>...
fedora_fetch() {
    local rel="$1" dir="$2" a p n v r pa src sn sv sr f
    shift 2
    a="$(arch)"
    write_fedora_repo fxfetch "${rel}" || return 1
    for p in "$@"; do
        n=""
        read -r n v r pa src < <(dnf -q repoquery --disablerepo='*' --enablerepo='fxfetch*' \
            --arch="${a},noarch" --latest-limit=1 \
            --qf '%{name} %{version} %{release} %{arch} %{sourcerpm}' "${p}" 2>/dev/null | tail -1) || true
        [ -n "${n}" ] || { echo "fedora_fetch: no ${p} in Fedora ${rel}" >&2; return 1; }
        # Koji's path is the SOURCE package's name/version/release.
        src="${src%.src.rpm}"; sr="${src##*-}"; src="${src%-*}"; sv="${src##*-}"; sn="${src%-*}"
        f="${n}-${v}-${r}.${pa}.rpm"
        curl -fsSL --retry 3 -o "${dir}/${f}" \
            "https://kojipkgs.fedoraproject.org/packages/${sn}/${sv}/${sr}/${pa}/${f}" \
            || { echo "fedora_fetch: cannot download ${f} from Koji" >&2; return 1; }
        rpm -qpl "${dir}/${f}" 2>/dev/null | grep '^/' >/dev/null \
            || { echo "fedora_fetch: rpm cannot read ${f}" >&2; return 1; }
        echo "fedora_fetch: ${f}" >&2
    done
    rm -f /etc/yum.repos.d/_fxfetch.repo
}

# Resolve & download the fc<rel> kernel-headers RPM whose VERSION LINE matches the
# running kernel's major.minor, into the current directory. kernel-headers is its
# OWN SRPM whose version tracks the upstream linux release line (e.g. 7.0.x),
# NOT the kernel build's NEVRA -- so it is NOT present at the kernel's Koji path,
# and the fc<rel> release/updates repos only carry the GA + latest-update builds
# (which can be a DIFFERENT line while the kernel is on another). Pinning to the
# kernel's version line keeps headers consistent with the kernel instead of
# jumping ahead.
#
# Selection: walk the kernel-headers version dirs on Koji from highest to lowest,
# SKIP any line NEWER than the kernel's (never jump ahead), and take the first one
# that actually carries an fc<rel> build. The kernel's own <majmin>.* line wins
# when it has an fc<rel> build; when it doesn't (a new kernel line regularly lands
# on fc<rel> days before its kernel-headers build -- the top <majmin>.* dir then
# holds only fc<rel+1>/rawhide builds), we fall back to the newest OLDER line with
# an fc<rel> build, which is exactly what Fedora <rel> itself ships in that window.
#
# Args: <kernel-version e.g. 7.0.12> <fedora-release e.g. 44>
#       -> echoes the downloaded filename.
fetch_kernel_pinned_headers() {
    local kver_v="$1" rel="$2" a majmin base vers v vline bestv build f http
    printf '%s' "${rel}" | grep -qE '^[0-9]+$' \
        || { echo "FATAL: fetch_kernel_pinned_headers needs a numeric Fedora release (got '${rel}')" >&2; return 1; }
    a="$(arch)"
    majmin="$(printf '%s' "${kver_v}" | cut -d. -f1-2)"   # 7.0.12 -> 7.0
    base="https://kojipkgs.fedoraproject.org/packages/kernel-headers"

    # All kernel-headers version dirs on Koji, highest first.
    vers="$(curl -fsSL --retry 3 "${base}/" 2>/dev/null \
            | grep -oE 'href="[0-9][^"]*/"' \
            | sed 's/href="//; s|/"||' | sort -rV)"
    [ -n "${vers}" ] || { echo "FATAL: cannot list kernel-headers versions on Koji" >&2; return 1; }

    # First version at or below the kernel's line with an fc<rel> build (highest
    # fc<rel> release under it).
    bestv=""; build=""
    for v in ${vers}; do
        vline="$(printf '%s' "${v}" | cut -d. -f1-2)"
        [ "$(ver_cmp "${vline}" "${majmin}")" = "1" ] && continue   # newer line: skip
        build="$(curl -fsSL --retry 3 "${base}/${v}/" 2>/dev/null \
               | grep -oiE 'href="[0-9][^"]*\.fc'"${rel}"'/"' \
               | sed 's/href="//; s|/"||' | sort -V | tail -1)"
        if [ -n "${build}" ]; then bestv="${v}"; break; fi
        echo "WARN: no fc${rel} kernel-headers build under ${v} on Koji; trying an older version" >&2
    done
    [ -n "${bestv}" ] || { echo "FATAL: no fc${rel} kernel-headers build at/below the ${majmin} line on Koji" >&2; return 1; }
    [ "$(printf '%s' "${bestv}" | cut -d. -f1-2)" = "${majmin}" ] \
        || echo "WARN: kernel line ${majmin} has no fc${rel} kernel-headers yet; falling back to ${bestv} (what Fedora ${rel} currently ships)" >&2

    f="kernel-headers-${bestv}-${build}.${a}.rpm"
    http="$(curl -fsSL --retry 3 -o "${f}" -w '%{http_code}' "${base}/${bestv}/${build}/${a}/${f}" 2>/dev/null || true)"
    test -s "${f}" \
        || { echo "FATAL: cannot fetch ${f} from Koji (HTTP ${http})" >&2; return 1; }
    echo "Pinned kernel-headers to ${bestv}-${build} (kernel line ${majmin}.x, fc${rel})" >&2
    printf '%s' "${f}"
}

# Ensure the dnf versionlock plugin is available (used to pin swapped kernels so
# a later `dnf upgrade` inside the build can't drag them). Installs it if absent.
ensure_versionlock() {
    if ! dnf versionlock --help >/dev/null 2>&1; then
        dnf -y install --setopt=install_weak_deps=False 'python3-dnf-plugin-versionlock' 'dnf-plugins-core' \
            || dnf -y install --setopt=install_weak_deps=False 'python3-dnf-plugins-extras-versionlock' \
            || true
    fi
    dnf versionlock --help >/dev/null 2>&1
}

# --- build parallelism -------------------------------------------------------

# Print a memory-safe parallel-job count for big compiles: min(nproc,
# MemAvailable/2GiB, floor 1). Rationale: `make -j$(nproc)` on a 32-thread
# workstation spawns 32 compilers at ~0.5-1 GiB each and can OOM the whole
# machine (it froze a 32 GiB host during a local OpenZFS build, 2026-07-18);
# CI runners (4 cores / 16 GiB) are unaffected by the cap.
build_jobs() {
    local cpus mem_kb mem_jobs jobs
    cpus="$(nproc 2>/dev/null || echo 4)"
    mem_kb="$(grep -i '^MemAvailable:' /proc/meminfo 2>/dev/null | grep -oE '[0-9]+' || echo 8388608)"
    mem_jobs=$(( mem_kb / 2097152 ))   # 2 GiB per job
    [ "${mem_jobs}" -ge 1 ] || mem_jobs=1
    jobs="${cpus}"
    [ "${mem_jobs}" -lt "${jobs}" ] && jobs="${mem_jobs}"
    printf '%s' "${jobs}"
}

# --- initramfs -----------------------------------------------------------------

# Make sure the kernel can find modprobe. Kernel-initiated module loading
# (request_module: filesystems on mount, dm-crypt, nftables, crypto) execs the
# path in CONFIG_MODPROBE_PATH. Fedora kernels say /usr/bin/modprobe (merged
# sbin); el<N> has it only in /usr/sbin, and the failure is silent: boot once died
# at "unknown filesystem type 'xfs'" (2026-07-04, :lts-vanilla-rt). The base links
# the path only in its own Fedora-kernel images, not in the CentOS-kernel `lts`
# image we build on, so this has to stay for as long as we swap the kernel.
link_kernel_modprobe() {
    local kver="$1" path
    path="$(sed -nE 's/^CONFIG_MODPROBE_PATH="([^"]+)"$/\1/p' "/usr/lib/modules/${kver}/config")"
    [ -n "${path}" ] || { echo "FATAL: no CONFIG_MODPROBE_PATH in the config of ${kver}"; exit 1; }
    if [ ! -x "${path}" ]; then
        ln -sr /usr/bin/kmod "${path}"
        echo "modprobe: ${kver} expects ${path}; linked to /usr/bin/kmod"
    fi
    "${path}" --version >/dev/null || { echo "FATAL: ${path} does not run"; exit 1; }
    KERNEL_MODPROBE="${path}"
}

# Regenerate the initramfs for a swapped kernel WITH lvm support. bootc/ostree
# systems boot from an initramfs; when we replace the kernel (or a module in it) we
# must build a matching one. Force lvm + the dm/storage stack so an LVM root comes
# up, and stay --no-hostonly so the image is portable.
regen_initramfs() {
    local kver="$1" img="/usr/lib/modules/$1/initramfs.img" files
    echo "--- regenerating initramfs for ${kver} (lvm/storage) ---"
    test -d "/usr/lib/modules/${kver}" \
        || { echo "FATAL: /usr/lib/modules/${kver} missing; cannot build initramfs"; exit 1; }
    # A prebuild container only needs the kernel headers; it never boots.
    [ "${PREBUILD:-0}" = 1 ] && { echo "--- prebuild: no initramfs ---"; return 0; }
    link_kernel_modprobe "${kver}"
    dracut --force --no-hostonly --add "lvm dm" --install "${KERNEL_MODPROBE}" \
        --kver "${kver}" "${img}" \
        || { echo "FATAL: dracut failed for ${kver}"; exit 1; }
    test -s "${img}" || { echo "FATAL: initramfs.img not produced for ${kver}"; exit 1; }
    # The same modprobe path has to work inside the initramfs, directly or through
    # a merged-sbin directory link.
    files="$(lsinitrd "${img}")"
    grep -qE "( |/)${KERNEL_MODPROBE#/}( |\$)" <<<"${files}" \
        || grep -qE " usr/bin -> |( )usr/sbin -> bin" <<<"${files}" \
        || { echo "FATAL: initramfs for ${kver} has no ${KERNEL_MODPROBE}"; exit 1; }
    echo "--- initramfs OK for ${kver} ---"
}

# --- compiler cache (CI only) --------------------------------------------------

# CI bind-mounts a ccache directory at /ccache (binary + cache, see build.yml).
# These helpers make the long C builds use it. Nothing of it ends up in the image,
# and without the mount (a plain `podman build`) both helpers do nothing special.

# Put ccache in front of gcc/g++. Call AFTER ensure_kernel_gcc, which also
# prepends to PATH: ccache runs the next compiler it finds there.
enable_ccache() {
    [ -x /ccache/bin/ccache ] || return 0
    local c
    mkdir -p /ccache/links
    for c in gcc g++ cc c++; do ln -sf ../bin/ccache "/ccache/links/${c}"; done
    export CCACHE_DIR=/ccache/cache CCACHE_COMPILERCHECK=content CCACHE_MAXSIZE=1500M
    export PATH="/ccache/links:${PATH}"
    hash -r 2>/dev/null || true
    echo "ccache: on, compiler $(gcc --version | head -1)" >&2
}

# Print a fresh, empty build directory for step $1. With ccache the path must be
# the same in every build, because it is part of the compiler command line.
build_workdir() {
    if [ -x /ccache/bin/ccache ]; then
        rm -rf "/tmp/bfbuild-$1"; mkdir -p "/tmp/bfbuild-$1"; printf '/tmp/bfbuild-%s' "$1"
    else
        mktemp -d
    fi
}

# --- prebuilt parts (CI only) ----------------------------------------------------

# The long compilations can run ahead of the image build, on other machines: CI runs
# build_files/prebuild.sh there (PREBUILD=1) and mounts the results at /prebuilt when
# it builds the image. The image step uses a part only if its KEY matches: same base
# image, same scripts and patches, same kernel / source version. Otherwise, or with
# no /prebuilt at all, it compiles as usual. So a failed or stale prebuild costs time
# and never changes what ships.

# Print the key of part $1. Further arguments: versions the result depends on.
prebuilt_key() {
    local name="$1"; shift
    { echo "${name}" "$@"
      cat /prebuilt/BASE
      ( cd "${SCRIPT_DIR}" && find . -type f \( -name '*.sh' -o -name '*.patch' \) -print0 \
            | sort -z | xargs -0 sha256sum )
    } 2>/dev/null | sha256sum | cut -d' ' -f1
}

# Unpack part $1 with key $2 into directory $3. 0 = done, 1 = not available.
# A part that could not be built leaves its reason in <dir>/giveup.
prebuilt_restore() {
    local name="$1" key="$2" dir="$3"
    [ "${PREBUILD:-0}" = 1 ] && return 1
    [ -s "/prebuilt/${name}.key" ] || { echo "PREBUILT ${name}: none, building here"; return 1; }
    [ "$(cat "/prebuilt/${name}.key")" = "${key}" ] \
        || { echo "PREBUILT ${name}: stale, building here"; return 1; }
    mkdir -p "${dir}"
    tar -C "${dir}" -xf "/prebuilt/${name}.tar" \
        || { echo "PREBUILT ${name}: unreadable, building here"; rm -rf "${dir}"; return 1; }
    echo "PREBUILT ${name}: used"
}

# In a prebuild run: store directory $3 as part $1 with key $2 and end the script.
# In an image build: do nothing.
prebuilt_finish() {
    local name="$1" key="$2" dir="$3"
    [ "${PREBUILD:-0}" = 1 ] || return 0
    tar -C "${dir}" -cf "/prebuilt/${name}.tar" .
    echo "${key}" > "/prebuilt/${name}.key"
    echo "PREBUILT ${name}: stored ($(du -h "/prebuilt/${name}.tar" | cut -f1))"
    exit 0
}

# --- toolchain alignment for out-of-tree module builds -----------------------

# Print the GCC MAJOR version the installed kernel was built with, read from the
# kernel-devel tree's .config (CONFIG_GCC_VERSION, e.g. 160101 -> 16). Empty if
# the kernel wasn't built with gcc or the config can't be read.
# Args: <kver uname id>
kernel_gcc_major() {
    local kver="$1" cfg v
    cfg="/usr/src/kernels/${kver}/.config"
    [ -f "${cfg}" ] || cfg="/usr/lib/modules/${kver}/config"
    [ -f "${cfg}" ] || return 0
    v="$(grep -E '^CONFIG_GCC_VERSION=' "${cfg}" 2>/dev/null | grep -oE '[0-9]+' | head -1)"
    [ -n "${v}" ] || { v="$(grep -E '^CONFIG_CC_VERSION_TEXT=' "${cfg}" 2>/dev/null | grep -oiE 'gcc \(GCC\) [0-9]+' | grep -oE '[0-9]+' | head -1)"; printf '%s' "${v}"; return 0; }
    # CONFIG_GCC_VERSION is MMmmpp (e.g. 160101 -> major 16). Strip the last 4.
    printf '%s' "$(( v / 10000 ))"
}

# Ensure the BUILD toolchain can compile out-of-tree modules for a Fedora kernel
# that was built with a NEWER gcc than the el<N> base's default gcc. Fedora
# kernels (>= 7.0 / fc44) are built with gcc 16, but the el10 base's default gcc
# is 14 -- and the kernel's scripts/Makefile.build builds external modules with
# -Werror=attributes, so gcc 14 (which doesn't know the gcc-15+ __counted_by()
# flexible-array attribute the headers use) HARD-FAILS the build with
# "'counted_by' attribute directive ignored [-Werror=attributes]". The OpenZFS /
# hid-tmff2 source builds then fail.
#
# Fix WITHOUT a glibc cascade: use a `gcc-toolset-<N>` -- a self-contained newer
# GCC packaged for el<N> (no glibc swap). We DERIVE the kernel's gcc major and, if
# the default gcc is older, install the highest available gcc-toolset and PREPEND
# its bin to PATH so plain `gcc`/`cc`/`g++` become the newer compiler for THIS
# process and every sub-build (incl. the kmod rpmbuild). gcc-toolset-15 (GCC 15)
# already understands __counted_by(), so it satisfies a gcc-16-built kernel (the
# "compiler differs" note is only a warning, not fatal).
#
# No-op for el<N> kernels (built with the el gcc already present) or when the
# default gcc already satisfies the kernel. Best-effort: warns + returns 0 if it
# can't align (the caller's build then fails loudly if the gcc really is too old).
# Exports PATH (so callers must run it in their own shell, not a subshell).
#
# Args: <kver uname id>
ensure_kernel_gcc() {
    local kver="$1" need have ts tsmajor tsbin best
    need="$(kernel_gcc_major "${kver}")"
    have="$(gcc -dumpversion 2>/dev/null | cut -d. -f1)"
    [ -n "${need}" ] || { echo "ensure_kernel_gcc: kernel ${kver} not gcc-built or no config; leaving gcc ${have:-?}" >&2; return 0; }
    [ -n "${have}" ] || { echo "ensure_kernel_gcc: no host gcc?!" >&2; return 0; }
    if [ "${have}" -ge "${need}" ] 2>/dev/null; then
        echo "ensure_kernel_gcc: default gcc ${have} >= kernel gcc ${need}; OK" >&2
        return 0
    fi

    # Find the highest gcc-toolset-<N> whose actual compiler subpackage
    # (gcc-toolset-<N>-gcc) is installable -- querying the bare metapackage can
    # match a stub that doesn't exist as a real toolset. Match only the *-gcc rows.
    best="$(dnf -q list --available 'gcc-toolset-*-gcc' 2>/dev/null \
            | grep -oE 'gcc-toolset-[0-9]+-gcc' | grep -oE '[0-9]+' | sort -n | tail -1)"
    # Also consider an already-installed one.
    local inst
    inst="$(rpm -qa 'gcc-toolset-*-gcc' 2>/dev/null | grep -oE 'gcc-toolset-[0-9]+' | grep -oE '[0-9]+' | sort -n | tail -1)"
    [ -n "${inst}" ] && { [ -z "${best}" ] || [ "${inst}" -gt "${best}" ]; } 2>/dev/null && best="${inst}"
    [ -n "${best}" ] || { echo "WARN: no gcc-toolset available to satisfy kernel gcc ${need}; keeping gcc ${have}" >&2; return 0; }

    ts="gcc-toolset-${best}"
    if ! rpm -q "${ts}-gcc" >/dev/null 2>&1; then
        dnf -y install --setopt=install_weak_deps=False "${ts}" \
            || dnf -y install --setopt=install_weak_deps=False "${ts}-gcc" "${ts}-binutils" \
            || { echo "WARN: cannot install ${ts}; keeping gcc ${have}" >&2; return 0; }
    fi
    tsbin="/opt/rh/${ts}/root/usr/bin"
    [ -x "${tsbin}/gcc" ] || { echo "WARN: ${tsbin}/gcc missing after install; keeping gcc ${have}" >&2; return 0; }
    export PATH="${tsbin}:${PATH}"
    hash -r 2>/dev/null || true
    tsmajor="$(gcc -dumpversion 2>/dev/null | cut -d. -f1)"
    echo "ensure_kernel_gcc: kernel gcc ${need} > default gcc ${have}; using ${ts} (gcc ${tsmajor}) via PATH" >&2
    [ "${tsmajor}" -ge 15 ] 2>/dev/null \
        || echo "WARN: ${ts} gcc is ${tsmajor}; may still lack __counted_by support" >&2
    return 0
}

# --- OpenZFS version selection (NEVER hardcode a kernel ceiling) --------------

# Compare two dotted versions. Echo 0 if $1 == $2, 1 if $1 > $2, 2 if $1 < $2.
# Uses `sort -V`; only major.minor(.patch) numeric versions.
ver_cmp() {
    local a="$1" b="$2" hi
    [ "${a}" = "${b}" ] && { echo 0; return; }
    hi="$(printf '%s\n%s\n' "${a}" "${b}" | sort -V | tail -1)"
    [ "${hi}" = "${a}" ] && echo 1 || echo 2
}

# Read the Linux-Maximum field from an OpenZFS git ref's META file (e.g. "7.0").
# Args: <ref e.g. zfs-2.4.3 | master>  -> echoes the max kernel major.minor.
openzfs_linux_max() {
    local ref="$1" m
    m="$(curl -fsSL --retry 3 "https://raw.githubusercontent.com/openzfs/zfs/${ref}/META" 2>/dev/null \
         | grep -iE '^Linux-Maximum:' | grep -oE '[0-9]+\.[0-9]+' | head -1)"
    [ -n "${m}" ] || return 1
    printf '%s' "${m}"
}

# Echo the latest STABLE OpenZFS release tag (e.g. zfs-2.4.3), from the repository's
# tags. Release candidates (zfs-x.y.z-rcN) do not match, and zfs-x.y.99 only marks
# the start of a development series. Not from the GitHub API:
# anonymous API calls are limited per address, and CI runners share theirs.
openzfs_latest_stable_tag() {
    local t i
    for i in 1 2 3; do
        t="$(git ls-remote --tags --refs https://github.com/openzfs/zfs.git 'zfs-*' 2>/dev/null \
             | sed 's|.*refs/tags/||' | grep -xE 'zfs-[0-9]+\.[0-9]+\.[0-9]+' | grep -v '\.99$' \
             | sort -V | tail -1)" || true
        [ -n "${t}" ] && { printf '%s' "${t}"; return 0; }
        sleep $((i * 10))
    done
    echo "FATAL: cannot read the OpenZFS tags from GitHub" >&2
    return 1
}

# Pick the OpenZFS git ref that SUPPORTS kernel major.minor $1.
# Strategy: prefer the latest STABLE release if its Linux-Maximum >= the kernel's
# major.minor; otherwise fall back to `master` if ITS Linux-Maximum >= the kernel.
# If even master can't support the kernel, echo nothing and return 1 (caller must
# feasibility-gate: skip ZFS for that variant, do NOT fake it). Return 2 if that could
# not be determined: a network problem must not look like "ZFS is not supported".
#
# Args: <kernel-major.minor e.g. 7.0>  -> echoes a usable ref, or fails.
openzfs_ref_for_kernel() {
    local kmm="$1" stable smax mmax
    stable="$(openzfs_latest_stable_tag)" || return 2
    smax="$(openzfs_linux_max "${stable}")" \
        || { echo "FATAL: cannot read Linux-Maximum from ${stable} META" >&2; return 2; }
    # stable supports it?  kmm <= smax
    if [ "$(ver_cmp "${kmm}" "${smax}")" != "1" ]; then
        echo "OpenZFS: kernel ${kmm} <= ${stable} Linux-Maximum ${smax} -> using ${stable}" >&2
        printf '%s' "${stable}"; return 0
    fi
    # else try master.
    mmax="$(openzfs_linux_max master)" \
        || { echo "FATAL: cannot read Linux-Maximum from master META" >&2; return 2; }
    if [ "$(ver_cmp "${kmm}" "${mmax}")" != "1" ]; then
        echo "OpenZFS: kernel ${kmm} > stable max ${smax} but <= master Linux-Maximum ${mmax} -> using master" >&2
        printf '%s' master; return 0
    fi
    echo "OpenZFS: kernel ${kmm} exceeds even master Linux-Maximum ${mmax}; no supported ref" >&2
    return 1
}
