#!/usr/bin/env bash
#
# common.sh -- the shared "additions" applied to EVERY variant, independent of
# which kernel kernel.sh installed. Runs AFTER kernel.sh, BEFORE hid-tmff2.sh.
#
# Contains, verbatim in behavior from the original single-image Containerfile:
#   * ### PACKAGES        -- smartcard driver (COPR), U2F PAM, wheel tools, the
#                            profiling/observability suite, wireshark.
#   * ### REALTIME TOOLS  -- realtime-setup, tuna, tuned-profiles-realtime in
#                            EVERY tag (realtime-setup comes from the CentOS RT repo).
#   * ### EXTRA TOOLS     -- nicstat/tiptop pulled from Fedora 43 (not in el10/EPEL10).
#   * ### UDEV: CIE       -- the ACR122U rule is COPY'd by the Containerfile; this
#                            script just notes it (no action needed here).
#
# NOTE: perf is intentionally NOT installed here. kernel.sh owns the
# kernel-coupled userspace (perf/kernel-tools/...) so it matches the kernel.
# Adding perf here would re-introduce the mismatched el10 perf.

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

ARCH="$(arch)"
EL="$(el_version)" || { echo "FATAL: cannot derive el version"; exit 1; }
STREAM="$(centos_stream_token)" || { echo "FATAL: cannot derive centos-stream token"; exit 1; }
echo "=== common.sh: layering shared additions (arch=${ARCH} el=${EL} stream=${STREAM}) ==="

# ===========================================================================
# ### PACKAGES
# ===========================================================================
# Base uses dnf4 ("dnf"), NOT dnf5. The COPR plugin ("dnf copr") is present.

# --- COPR: ACS smartcard reader driver (CIE) -------------------------------
# Enable only for this install, then disable so it does not end up enabled on
# the final image.
dnf -y copr enable acshk/acsccid
dnf -y install --setopt=install_weak_deps=False pcsc-lite-acsccid
dnf -y copr disable acshk/acsccid

# --- Regular packages ------------------------------------------------------
dnf -y install --setopt=install_weak_deps=False \
    pam-u2f \
    linuxconsoletools \
    sysprof \
    bpftrace \
    bcc \
    bcc-tools \
    trace-cmd \
    numactl \
    sysstat \
    iproute \
    util-linux \
    wireshark

# WORKAROUND-BEGIN: mutter-pin
# ===========================================================================
# ### MUTTER PIN -- TEMPORARY workaround for the gnome-shell-49.5-100*gnomeqr crash
# ===========================================================================
# TEMPORARY WORKAROUND. REMOVAL TRIGGER: this block SELF-DISABLES (becomes a clean
# no-op) once the base's COPR gnome-shell is rebuilt off 49.5-100 (i.e. no longer
# 49.5-100*gnomeqr) OR the base moves to GNOME 50; delete it then. A future cleanup
# job can grep the "WORKAROUND-INACTIVE: mutter-pin" marker printed below to detect
# that the workaround has gone dead and the block is safe to remove.
#
# THE CRASH, precisely: GDM crash-loops to a blank screen ONLY when the STALE COPR
# gnome-shell build `gnome-shell-49.5-100*gnomeqr` runs against a mutter that
# carries the keymap patch -- i.e. mutter STRICTLY NEWER than the known-good
# 49.4-4.el<N> (49.4-6.el<N> introduced the break; 49.4-7 etc. stay broken too).
# gnome-shell -> meta_context_start in libmutter aborts via a fatal g_log. A higher
# mutter alone is NOT the fix: the stale shell breaks against 49.4-7 as well. The
# real upstream fix is the COPR REBUILDING gnome-shell off 49.5-100; until then we
# hold mutter at the last version the stale shell tolerates.
#
# So the workaround is gated behind mutter_pin_needed(), which fires ONLY for that
# exact broken combo. When it does, we DOWNGRADE mutter (+ mutter-common and any
# other installed mutter-* subpackage that must version-match) back to the
# known-good 49.4-4.el<N> and versionlock it, so the FINAL image ships -4 no matter
# what newer -N the base brought in. We do NOT touch gnome-shell -- it stays at
# 49.5-100..., which pairs fine with -4. When the combo is NOT present (base already
# at -4, shell rebuilt off 49.5-100, or GNOME 50) we skip ENTIRELY: no downgrade,
# never FATAL.
#
# Source of 49.4-4 (TRUE branch only): the enabled CentOS Stream <N> AppStream repo
# STILL CARRIES -4 (it ships -3/-4/-6 concurrently), so a plain dnf install at the
# exact -4 NEVRA downgrades cleanly with full dep resolution -- no external repo
# needed. If a future AppStream compose ever drops -4, we FALL BACK to the exact -4
# RPMs from the CentOS Stream build system (kojihub.stream.centos.org), downloaded +
# locally installed like the nicstat/llvm patterns. The el version is derived
# (never hardcoded el10).
#
# Upstream tracking: a parallel research effort may supersede this with the proper
# upstream fix (the COPR gnome-shell rebuild); this whole step should then be
# deleted -- the marker line above makes a dead instance easy to spot.

# Decide whether the mutter downgrade is needed. TRUE iff BOTH hold against the
# BASE rpm db (common.sh runs after the base's GNOME packages are installed):
#   1. gnome-shell %{VERSION}-%{RELEASE} matches the stale build 49.5-100*gnomeqr
#      (prefix/glob match -- the real release is e.g. 49.5-100.el10gnomeqr.el10), AND
#   2. installed mutter NEVRA is STRICTLY GREATER than the known-good 49.4-4.el${EL}
#      (it carries the keymap break). Comparison uses the rpm binary's own vercmp
#      (rpm.vercmp via "rpm --eval %{lua:...}"), so it needs nothing beyond rpm and
#      the el${EL} suffix is compared by rpm's own algorithm.
# Prints nothing; returns 0 (needed) / 1 (not needed). FATALs only if the base
# layout is so unexpected we cannot even read the versions.
mutter_pin_needed() {
    local gs m good="49.4-4.el${EL}"
    gs="$(rpm -q --qf '%{VERSION}-%{RELEASE}' gnome-shell 2>/dev/null || true)"
    m="$(rpm -q --qf '%{VERSION}-%{RELEASE}' mutter 2>/dev/null || true)"
    [ -n "${gs}" ] && [ -n "${m}" ] \
        || { echo "FATAL: cannot read gnome-shell/mutter versions (gs='${gs}' mutter='${m}') -- base layout changed"; exit 1; }
    # Condition 1: stale COPR shell?  (glob match on the VERSION-RELEASE string)
    case "${gs}" in
        49.5-100*gnomeqr*) : ;;
        *) return 1 ;;
    esac
    # Condition 2: installed mutter strictly newer than known-good 49.4-4.el${EL}?
    rpm_label_gt "${m}" "${good}"
}

# True (0) iff RPM version-release $1 is STRICTLY GREATER than $2, using the rpm
# BINARY's own vercmp (always present -- no python3-rpm dependency, which a future
# dnf5 base might not ship). Args are "%{VERSION}-%{RELEASE}" strings. FATALs if the
# compare cannot be evaluated, so a missing or broken tool can never silently
# mis-decide and skip the pin (fail loud, never ship a broken image).
rpm_label_gt() {
    local a="$1" b="$2" cmp
    cmp="$(rpm --eval "%{lua: print(rpm.vercmp('${a}', '${b}'))}" 2>/dev/null)"
    case "${cmp}" in
        1)    return 0 ;;
        0|-1) return 1 ;;
        *)    echo "FATAL: cannot compare mutter versions ('${a}' vs '${b}'): rpm.vercmp returned '${cmp}'"; exit 1 ;;
    esac
}

MUTTER_GOOD="49.4-4.el${EL}"
if ! mutter_pin_needed; then
    GS_NOW="$(rpm -q --qf '%{VERSION}-%{RELEASE}' gnome-shell 2>/dev/null || true)"
    M_NOW="$(rpm -q --qf '%{VERSION}-%{RELEASE}' mutter 2>/dev/null || true)"
    echo "WORKAROUND-INACTIVE: mutter-pin (base gnome-shell=${GS_NOW} mutter=${M_NOW}; upstream resolved, this block is safe to delete)"
else
    echo "--- mutter pin: forcing mutter -> ${MUTTER_GOOD} (workaround for stale gnome-shell-49.5-100*gnomeqr + mutter > 49.4-4 GDM crash) ---"

    # Enumerate the mutter-* subpackages ACTUALLY installed (the base ships just
    # `mutter` + `mutter-common`; deriving the set keeps -common and any future
    # version-matched subpackage in lockstep instead of hardcoding names).
    mapfile -t MUTTER_PKGS < <(rpm -qa --qf '%{NAME}\n' 'mutter*' | sort -u)
    [ "${#MUTTER_PKGS[@]}" -gt 0 ] \
        || { echo "FATAL: no mutter* packages installed -- base layout changed"; exit 1; }
    echo "installed mutter subpackages: ${MUTTER_PKGS[*]}"

    # Path A: pull -4 straight from the enabled repos (AppStream carries it).
    MUTTER_NEVRA=()
    for n in "${MUTTER_PKGS[@]}"; do MUTTER_NEVRA+=("${n}-${MUTTER_GOOD}"); done
    if ! dnf -y install --setopt=install_weak_deps=False --allowerasing "${MUTTER_NEVRA[@]}"; then
        # Path B (fallback): exact -4 RPMs from CentOS Stream Koji, local install.
        echo "WARN: enabled repos no longer carry mutter ${MUTTER_GOOD}; falling back to CentOS Stream Koji"
        KOJI_BASE="https://kojihub.stream.centos.org/kojifiles/packages/mutter/49.4/4.el${EL}"
        MUTTER_WORK="$(mktemp -d)"; cd "${MUTTER_WORK}"
        for n in "${MUTTER_PKGS[@]}"; do
            got=""
            for sub in "x86_64/${n}-${MUTTER_GOOD}.${ARCH}.rpm" "noarch/${n}-${MUTTER_GOOD}.noarch.rpm"; do
                f="$(basename "${sub}")"
                if curl -fsSL --retry 3 -o "${f}" "${KOJI_BASE}/${sub}" 2>/dev/null && [ -s "${f}" ]; then
                    got="${f}"; break
                fi
                rm -f "${f}"
            done
            [ -n "${got}" ] \
                || { echo "FATAL: cannot fetch ${n}-${MUTTER_GOOD} from Koji (${KOJI_BASE})"; exit 1; }
        done
        dnf -y install --setopt=install_weak_deps=False --allowerasing ./mutter*-${MUTTER_GOOD}.*.rpm \
            || rpm -Uvh --oldpackage --replacepkgs --replacefiles ./mutter*-${MUTTER_GOOD}.*.rpm \
            || { echo "FATAL: local install of mutter ${MUTTER_GOOD} RPMs failed"; exit 1; }
        cd /; rm -rf "${MUTTER_WORK}"
    fi

    # Assert EVERY installed mutter subpackage is now exactly -4 (fail loudly otherwise).
    for n in "${MUTTER_PKGS[@]}"; do
        v="$(rpm -q --qf '%{VERSION}-%{RELEASE}' "${n}" 2>/dev/null || true)"
        test "${v}" = "${MUTTER_GOOD}" \
            || { echo "FATAL: ${n} is ${v}, expected ${MUTTER_GOOD} after pin"; exit 1; }
    done

    # Versionlock so a later dnf transaction in this build can't drag mutter back to -6.
    if ensure_versionlock; then
        dnf versionlock add 'mutter' 'mutter-common' 'mutter-*' || true
    fi
    echo "mutter pin OK: all of [${MUTTER_PKGS[*]}] at ${MUTTER_GOOD}, versionlocked (TEMP workaround)"
fi
# WORKAROUND-END: mutter-pin

# ===========================================================================
# ### REALTIME TOOLS: realtime-setup, tuna (ALL variants)
# ===========================================================================
# Ship realtime-setup + tuna in EVERY tag (not just the RT kernels). `tuna` is in
# the el<N> baseos repo, but `realtime-setup` (+ tuned-profiles-realtime) lives
# only in the CentOS Stream <N> RT repo -- enable it just for this install (the RT
# kernels already pull these transitively; installing here is idempotent for them
# and adds them to the stock/hwe/vanilla tags). This does NOT drag in the RT
# kernel. The repo URL follows the base's el version (<N>-stream), never hardcoded.
cat > /etc/yum.repos.d/_centos-rt-tools.repo <<EOF
[centos-rt-tools]
name=CentOS Stream ${EL} - RT (tools)
baseurl=https://mirror.stream.centos.org/${STREAM}/RT/${ARCH}/os/
enabled=0
gpgcheck=0
EOF
dnf -y install --setopt=install_weak_deps=False --enablerepo='centos-rt-tools' \
    realtime-setup tuna tuned-profiles-realtime \
    || { echo "FATAL: cannot install realtime-setup/tuna/tuned-profiles-realtime"; exit 1; }
command -v tuna >/dev/null \
    || { echo "FATAL: tuna not on PATH after install"; exit 1; }
rpm -q realtime-setup tuned-profiles-realtime >/dev/null \
    || { echo "FATAL: realtime-setup/tuned-profiles-realtime not installed"; exit 1; }
rm -f /etc/yum.repos.d/_centos-rt-tools.repo

# ===========================================================================
# ### EXTRA TOOLS (Fedora-only): nicstat, tiptop, schedtool
# ===========================================================================
# Not packaged for el<N>/EPEL<N>, but exist in Fedora (latest stable, detected
# dynamically) with el<N>-satisfiable runtime deps. Download the fc<latest> RPMs
# from a DISABLED Fedora repo and install them; deps resolve from the el<N> base
# (no Fedora cascade). Fail loudly if a dep can't be satisfied.
#
# schedtool (1.3.0, glibc-only CLI) is a normal Fedora package with no el<N>/EPEL
# build; it lands at /usr/bin (correct -- do NOT relocate). It is ALSO the runtime
# dependency of schedtoold (schedtoold.sh), which shells out to `schedtool`.
FREL="$(latest_fedora)" || { echo "FATAL: cannot detect latest stable Fedora release"; exit 1; }
echo "--- extra tools from Fedora ${FREL} ---"
write_fedora_repo fxextra "${FREL}"
EXTRA_WORK="$(mktemp -d)"; cd "${EXTRA_WORK}"
dnf download -y --nogpgcheck --arch="${ARCH},noarch" \
    --disablerepo='*' --enablerepo='fxextra*' nicstat tiptop schedtool \
    || { echo "FATAL: cannot download nicstat/tiptop/schedtool from Fedora ${FREL}"; exit 1; }
dnf -y install --setopt=install_weak_deps=False ./nicstat-*.rpm ./tiptop-*.rpm ./schedtool-*.rpm
command -v nicstat >/dev/null && command -v tiptop >/dev/null && command -v schedtool >/dev/null \
    || { echo "FATAL: nicstat/tiptop/schedtool not on PATH after install"; exit 1; }
rm -f /etc/yum.repos.d/_fxextra.repo
cd /; rm -rf "${EXTRA_WORK}"

# ===========================================================================
# ### NTSYNC AUTOLOAD (ALL variants): /dev/ntsync for Wine/Proton
# ===========================================================================
# Install Fedora's `ntsync-autoload` (noarch) -- it ships a single file,
# /usr/lib/modules-load.d/ntsync.conf containing "ntsync", which autoloads the
# in-kernel ntsync driver at boot so /dev/ntsync appears for Wine/Proton.
#
# Source: it is a real Fedora package (the Fedora 44 NTSYNC change), noarch with
# NO runtime deps, so it installs cleanly on ANY base regardless of el version.
# We pull it from the same DISABLED Fedora repo pattern as the extra tools.
#
# CAVEAT (documented): the ntsync KERNEL DRIVER was mainlined in Linux 6.14. So:
#   * inert on el<N> 6.12.x kernels (stock :lts, rt :lts-rt) -- they lack
#     CONFIG_NTSYNC (verified absent, not backported), so the module won't exist
#     and /dev/ntsync won't appear. The package installs fine but does nothing.
#   * functional on :lts-hwe (now latest-Fedora 7.0.x, CONFIG_NTSYNC=m),
#     :lts-vanilla and :lts-vanilla-rt (mainline >= 6.14).
# We install it EVERYWHERE so every variant is ready the moment its kernel
# supports ntsync; it is harmless where inert.
write_fedora_repo fxntsync "${FREL}"
NT_WORK="$(mktemp -d)"; cd "${NT_WORK}"
dnf download -y --nogpgcheck --arch=noarch \
    --disablerepo='*' --enablerepo='fxntsync*' ntsync-autoload \
    || { echo "FATAL: cannot download ntsync-autoload from Fedora ${FREL}"; exit 1; }
# noarch, zero deps -> install the local RPM directly.
dnf -y install --setopt=install_weak_deps=False ./ntsync-autoload-*.noarch.rpm \
    || rpm -Uvh --nodeps ./ntsync-autoload-*.noarch.rpm \
    || { echo "FATAL: cannot install ntsync-autoload"; exit 1; }
test -f /usr/lib/modules-load.d/ntsync.conf \
    || { echo "FATAL: ntsync-autoload did not ship /usr/lib/modules-load.d/ntsync.conf"; exit 1; }
grep -qx ntsync /usr/lib/modules-load.d/ntsync.conf \
    || { echo "FATAL: ntsync.conf does not request the ntsync module"; exit 1; }
rm -f /etc/yum.repos.d/_fxntsync.repo
cd /; rm -rf "${NT_WORK}"
echo "ntsync-autoload installed (inert on kernels < 6.14: el<N> 6.12 stock/rt)"

# ===========================================================================
# ### UDEV: CIE ACR122U smart-card reader
# ===========================================================================
# 99-cie-acr122u.rules is COPY'd into /usr/lib/udev/rules.d by the Containerfile
# (image-owned, NOT /etc), pairing with pcsc-lite-acsccid above. Nothing to do
# here; just assert it landed.
test -f /usr/lib/udev/rules.d/99-cie-acr122u.rules \
    || { echo "FATAL: 99-cie-acr122u.rules not present (Containerfile COPY missing)"; exit 1; }

# WORKAROUND-BEGIN: motd-fix
# ===========================================================================
# ### MOTD FIX -- repair the base's broken ublue-motd -> umotd migration
# ===========================================================================
# WORKAROUND for a half-finished migration in the base (ublue-os bluefin-dx, via
# projectbluefin/common) from the old `ublue-motd` to the new `umotd`. The base
# ships /etc/profile.d/umotd.sh as the single UNCONDITIONAL line `umotd`, so it
# ignores ~/.config/no-show-user-motd -- `ujust toggle-user-motd` (which only
# touches that file) can no longer silence the user-motd, and it prints on every
# shell. The base ALSO still ships the old /etc/profile.d/ublue-motd.sh (+
# /usr/bin/ublue-motd) even though /usr/share/ublue-os/motd/ (which ublue-motd
# sources, e.g. env.sh) was deleted, so the old hook errors if it ever runs.
#
# We operate on /etc (the image ships these files): (1) gate umotd.sh on the
# toggle file, and (2) remove the dead old hook.
#
# REMOVAL TRIGGER: drop this whole block once the base ships umotd.sh ALREADY
# gated on ~/.config/no-show-user-motd (the sed below then matches nothing), OR
# removes the dead ublue-motd.sh. The step is idempotent and SELF-DISABLING --
# if upstream fixes it first, both actions quietly become no-ops.
# Decide whether this fix is still needed by inspecting the BASE state (common.sh
# runs after the base files are in place). The workaround is INACTIVE (upstream
# resolved) iff BOTH hold:
#   1. /etc/profile.d/umotd.sh carries NO bare unconditional `umotd` line (the base
#      now ships it already gated, OR the file is gone), AND
#   2. the dead old hook /etc/profile.d/ublue-motd.sh no longer exists.
# When inactive we print the marker and do nothing; a cleanup job greps the marker
# to delete this whole fenced block. Otherwise we apply the existing fix. Either
# path is idempotent.
if ! grep -qx 'umotd' /etc/profile.d/umotd.sh 2>/dev/null && [ ! -e /etc/profile.d/ublue-motd.sh ]; then
    echo "WORKAROUND-INACTIVE: motd-fix (umotd.sh already gated/absent and ublue-motd.sh gone; upstream resolved, this block is safe to delete)"
else
    echo "--- motd fix: gating umotd.sh on no-show-user-motd, dropping dead ublue-motd.sh (workaround for base ublue-motd -> umotd migration) ---"
    # 1. Gate umotd.sh -- ONLY rewrite the bare unconditional `umotd` line; if the
    #    file is missing, or already gated (ours or an upstream fix), this matches
    #    nothing and is a no-op.
    if [ -e /etc/profile.d/umotd.sh ]; then
        # $HOME must stay literal in the rewritten line (expanded at shell login,
        # not at build time), and \& must stay literal for sed -- so single-quote it.
        # shellcheck disable=SC2016
        sed -i 's|^umotd$|[ ! -e "$HOME"/.config/no-show-user-motd ] \&\& umotd|' /etc/profile.d/umotd.sh
    fi
    # 2. Remove the broken leftover old hook (no-op if already gone).
    rm -f /etc/profile.d/ublue-motd.sh
fi
# WORKAROUND-END: motd-fix

dnf clean all
echo "=== common.sh done ==="
