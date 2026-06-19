#!/usr/bin/env bash
#
# lib.sh -- shared helpers sourced by the per-stage build scripts.
#
# This file defines functions only; it performs NO actions when sourced.
# Every script that sources it should set its own `set -euxo pipefail`.

# --- arch / kernel derivation ------------------------------------------------

# Print the machine arch as rpm understands it (x86_64, aarch64, ...).
arch() { rpm -E '%{_arch}'; }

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
kver_full() {
    local k base full
    base="$(kver_vr).$(arch)"
    # The kernel-(rt-)core package owns /usr/lib/modules/<uname>/. Read it back.
    k="$( { rpm -ql kernel-core 2>/dev/null; rpm -ql kernel-rt-core 2>/dev/null; } \
         | grep -oE '/usr/lib/modules/[^/]+' | sed 's|/usr/lib/modules/||' | sort -u | head -1)"
    if [ -n "${k}" ] && [ -d "/usr/lib/modules/${k}" ]; then
        printf '%s' "${k}"; return 0
    fi
    # Fallback: prefer a +suffix dir matching base if it exists on disk.
    for full in "${base}" "${base}+rt"; do
        if [ -d "/usr/lib/modules/${full}" ]; then printf '%s' "${full}"; return 0; fi
    done
    printf '%s' "${base}"
}

# --- repo helpers ------------------------------------------------------------

# Write a temporary, DISABLED Fedora 43 Everything+updates repo pair so we can
# `dnf download` a handful of fc43 RPMs without letting dnf resolve the whole
# el10 base against fc43 (no glibc/python cascade). Pass a tag prefix used both
# for the repo file name and the [section] ids.
#
# Usage: write_fedora43_repo <tag>     # e.g. write_fedora43_repo f43fix
# Creates /etc/yum.repos.d/_<tag>.repo with sections [<tag>] and [<tag>-updates],
# both enabled=0. Remove with: rm -f /etc/yum.repos.d/_<tag>.repo
write_fedora43_repo() {
    local tag="$1" a fed
    a="$(arch)"
    fed="https://dl.fedoraproject.org/pub/fedora/linux"
    printf '%s\n' \
      "[${tag}]" "name=${tag}" "baseurl=${fed}/releases/43/Everything/${a}/os/" 'enabled=0' 'gpgcheck=0' \
      "[${tag}-updates]" "name=${tag}-updates" "baseurl=${fed}/updates/43/Everything/${a}/" 'enabled=0' 'gpgcheck=0' \
      > "/etc/yum.repos.d/_${tag}.repo"
}

# Resolve & download the fc43 kernel-headers RPM whose VERSION LINE matches the
# running kernel's major.minor, into the current directory. kernel-headers is its
# OWN SRPM whose version tracks the upstream linux release line (e.g. 6.19.x),
# NOT the kernel build's NEVRA -- so it is NOT present at the kernel's Koji path,
# and the fc43 release/updates repos only carry the GA + latest-update builds
# (which can be a DIFFERENT line, e.g. 7.0.x while the kernel is 6.19.x). Pinning
# to the kernel's version line keeps headers consistent with the kernel instead
# of jumping ahead. We pick the highest 6.19.* kernel-headers fc43 build on Koji.
#
# Args: <kernel-version e.g. 6.19.14>  -> echoes the downloaded filename.
fetch_kernel_pinned_headers_fc43() {
    local kver_v="$1" a majmin base vers bestv rel f http
    a="$(arch)"
    majmin="$(printf '%s' "${kver_v}" | cut -d. -f1-2)"   # 6.19.14 -> 6.19
    base="https://kojipkgs.fedoraproject.org/packages/kernel-headers"

    # Highest kernel-headers version dir matching <majmin>.*
    vers="$(curl -fsSL --retry 3 "${base}/" 2>/dev/null \
            | grep -oiE 'href="'"${majmin}"'\.[0-9][^"]*/"' \
            | sed 's/href="//; s|/"||' | sort -V)"
    bestv="$(printf '%s\n' "${vers}" | tail -1)"
    [ -n "${bestv}" ] || { echo "FATAL: no kernel-headers build matching ${majmin}.* on Koji" >&2; return 1; }

    # Highest fc43 release under that version.
    rel="$(curl -fsSL --retry 3 "${base}/${bestv}/" 2>/dev/null \
           | grep -oiE 'href="[0-9][^"]*\.fc43/"' \
           | sed 's/href="//; s|/"||' | sort -V | tail -1)"
    [ -n "${rel}" ] || { echo "FATAL: no fc43 kernel-headers build under ${bestv} on Koji" >&2; return 1; }

    f="kernel-headers-${bestv}-${rel}.${a}.rpm"
    http="$(curl -fsSL --retry 3 -o "${f}" -w '%{http_code}' "${base}/${bestv}/${rel}/${a}/${f}" 2>/dev/null || true)"
    test -s "${f}" \
        || { echo "FATAL: cannot fetch ${f} from Koji (HTTP ${http})" >&2; return 1; }
    echo "Pinned kernel-headers to ${bestv}-${rel} (kernel line ${majmin}.x)" >&2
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
