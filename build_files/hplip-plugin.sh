#!/usr/bin/env bash
#
# hplip-plugin.sh -- bake HP's proprietary HPLIP "plug-in" scan backends into the
# image, so hplip's `hpaio` SANE backend actually works for the HP devices whose
# scan path is plugin-gated (here: the Color LaserJet MFP M178-M181 / M181fw).
#
# WHY THIS EXISTS
# ---------------
# hplip classifies each device in data/models/models.dat. The M178-M181 is
# scan-type=5 (SOAPHT), and hplip's SOAPHT scan path validates HP's closed-source
# binary plug-in BEFORE it touches the device. With no plug-in installed the
# backend fails instantly and reports a thoroughly misleading error:
#
#     scanimage: open of device hpaio:/net/... failed: Error during device I/O
#
# ...even though nothing was ever sent to the printer -- an strace shows NO
# connect() to the device at all. The real failure is in plug-in init:
#
#     common/utils.c 116: unable to open /var/lib/hp/hplip.state
#     common/utils.c 166: validate_plugin_version() Failed to get Plugin version
#     common/utils.c 210: Plugin version is not matching
#     common/utils.c 281: Invalid Library hanlder pLibHandler = NULL
#
# Installing the plug-in fixes it -- verified out-of-tree before writing this
# (bwrap-shadowed /usr/share/hplip + /var/lib/hp): sane_hpaio_open() succeeds and
# every option enumerates.
#
# NOTE, deliberately: models.dat says plugin=0 for this model AND the model is
# absent from the plug-in's own plugin.spec device list -- both are misleading.
# The bb_*.so scan backends are GENERIC (per-protocol, not per-model), so the
# device list does not gate whether the .so works. Do not "simplify" this script
# away on the basis of either signal.
#
# IS IT WORTH IT? Marginal, and worth restating so this stays a conscious choice:
# sane-airscan (eSCL, already in the base) drives the same printer over an open
# protocol with no blob, and both do Flatbed+ADF / Gray+Color / up to 1200dpi.
# hpaio+plug-in adds only **Lineart mode and the 100dpi step**. Keep airscan as
# the primary path; this is strictly additive.
#
# WHAT GETS INSTALLED
# -------------------
#   * the four generic SANE scan backends from the plug-in, laid out exactly as
#     HP's own plugin.spec prescribes:
#         $HOMEDIR/scan/plugins/bb_<proto>-$ARCH.so  (+ bb_<proto>.so symlink)
#     for <proto> in soapht (what the M181fw needs), soap, marvell, escl.
#     They are ~40K each; installing all four means the state file below is not
#     lying if another HP scanner shows up later.
#   * the plug-in licence text, for provenance.
#   * a tmpfiles.d fragment that seeds /var/lib/hp/hplip.state (see below).
#
# WHY tmpfiles.d AND NOT JUST A FILE IN /var
# ------------------------------------------
# hplip reads the ABSOLUTE path /var/lib/hp/hplip.state. On bootc, /var is
# runtime state: content baked into the image's /var is only used to populate a
# FRESH install, so a file written here would never appear on this already
# deployed machine. A tmpfiles.d fragment re-asserts it on every boot instead.
# It uses `f+` (create-or-TRUNCATE) rather than `C`/`C+` so that a stale state
# file from an older hplip -- which would resurrect the exact "Plugin version is
# not matching" failure this script exists to fix -- is corrected rather than
# left in place. The image is authoritative here.
#
# NOT installed: the print/fax plug-ins and firmware blobs. No device here needs
# them. To add one, copy its plugin.spec stanza's src/trg/link into PLUGINS below.
#
# Runs for ALL variants: pure userspace, no kernel-devel, no gcc.

set -euxo pipefail

echo "=== hplip-plugin.sh: installing HP proprietary scan plug-in backends ==="

# hplip ships in the base, but do not assume it -- the plug-in is worthless (and
# plugin_install refuses to run) without /etc/hp/hplip.conf.
#
# libsane-hpaio is a SEPARATE package holding the actual SANE backend
# (/usr/lib64/sane/libsane-hpaio.so.1) plus /etc/sane.d/dll.d/hpaio. It is a weak
# dep of hplip, so with install_weak_deps=False it is NOT pulled in -- and then
# these plug-ins would be baked in for a backend that isn't there, with SANE
# reporting a maximally unhelpful "Invalid argument". Name it explicitly.
dnf -y install --setopt=install_weak_deps=False hplip hplip-common libsane-hpaio

HPLIP_CONF=/etc/hp/hplip.conf
test -f "${HPLIP_CONF}" \
    || { echo "FATAL: ${HPLIP_CONF} missing -- is hplip installed?"; exit 1; }

# The plug-in is version-LOCKED to hplip: utils.c compares hplip.state's version
# against [hplip]/version from hplip.conf, so take the version from that exact
# key rather than from rpm (they should agree; assert it below).
HPLIP_VER="$(awk -F= '/^\[hplip\]/{f=1;next} f&&/^version=/{print $2;exit}' "${HPLIP_CONF}" | tr -d '[:space:]')"
test -n "${HPLIP_VER}" \
    || { echo "FATAL: could not read [hplip]/version from ${HPLIP_CONF}"; exit 1; }
HPLIP_RPM_VER="$(rpm -q --qf '%{VERSION}' hplip)"
if [ "${HPLIP_VER}" != "${HPLIP_RPM_VER}" ]; then
    echo "FATAL: hplip.conf version (${HPLIP_VER}) != rpm version (${HPLIP_RPM_VER});"
    echo "       the plug-in is version-locked, refusing to guess which is right."
    exit 1
fi
echo "hplip version: ${HPLIP_VER}"

# HOMEDIR is where hplip looks for scan/plugins/ ([dirs]/home, normally
# /usr/share/hplip). Read it rather than hardcoding -- plugin.spec keys off it.
HOMEDIR="$(awk -F= '/^\[dirs\]/{f=1;next} f&&/^home=/{print $2;exit}' "${HPLIP_CONF}" | tr -d '[:space:]')"
test -n "${HOMEDIR}" && test -d "${HOMEDIR}" \
    || { echo "FATAL: [dirs]/home from ${HPLIP_CONF} ('${HOMEDIR}') is not a directory"; exit 1; }

# plugin.spec's $ARCH tokens, which are NOT uname -m spellings.
case "$(uname -m)" in
    x86_64)  PLUGIN_ARCH=x86_64 ;;
    aarch64) PLUGIN_ARCH=arm64  ;;
    i686)    PLUGIN_ARCH=x86_32 ;;
    armv7l)  PLUGIN_ARCH=arm32  ;;
    *) echo "FATAL: no HP plug-in build for arch $(uname -m)"; exit 1 ;;
esac
echo "plug-in arch token: ${PLUGIN_ARCH}"

WORK="$(mktemp -d)"; cd "${WORK}"

# --- resolve + fetch the version-matched plug-in ---------------------------
# hplip's own index; each [<version>] stanza carries the url and a checksum. We
# honour the checksum from the index (this is a downloaded proprietary blob), and
# fall back to HP's own mirror exactly as hplip's pluginhandler.py does.
PLUGIN_RUN="hplip-${HPLIP_VER}-plugin.run"
curl -fsSL --retry 3 --retry-delay 2 -o plugin.conf http://hplip.sf.net/plugin.conf \
    || { echo "FATAL: could not fetch hplip plugin.conf index"; exit 1; }

# NB: plugin.conf is served with CRLF line endings, so every rule below strips a
# trailing \r first -- without it the section match silently fails and, worse, the
# url/checksum values come back with an embedded \r.
PLUGIN_URL="$(awk -v v="[${HPLIP_VER}]" '{sub(/\r$/,"")} $0==v{f=1;next} f&&/^\[/{exit} f&&/^url *=/{sub(/^url *= */,"");print;exit}' plugin.conf)"
PLUGIN_SUM="$(awk -v v="[${HPLIP_VER}]" '{sub(/\r$/,"")} $0==v{f=1;next} f&&/^\[/{exit} f&&/^checksum *=/{sub(/^checksum *= */,"");print;exit}' plugin.conf)"
test -n "${PLUGIN_SUM}" \
    || { echo "FATAL: plugin.conf has no entry for hplip ${HPLIP_VER} -- HP has not published a matching plug-in"; exit 1; }
echo "plug-in url: ${PLUGIN_URL:-<none, will use fallback>}"

# The index's checksum was SHA-1 (40 hex) up to the 3.24.4 entry and is SHA-256
# (64 hex) from 3.25.2 on; hplip's pluginhandler.py switched from hashlib.sha1 to
# hashlib.sha256 with it. Pick the tool from the digest length, the way the
# index itself tells us. Any other length is a format we do not know: refuse,
# never skip the check.
case "${#PLUGIN_SUM}" in
    40) PLUGIN_SUMTOOL=sha1sum ;;
    64) PLUGIN_SUMTOOL=sha256sum ;;
    *) echo "FATAL: plugin.conf checksum for ${HPLIP_VER} is ${#PLUGIN_SUM} chars, neither SHA-1 nor SHA-256 -- index format changed"; exit 1 ;;
esac

if [ -n "${PLUGIN_URL}" ]; then
    curl -fsSL --retry 3 --retry-delay 2 -o "${PLUGIN_RUN}" "${PLUGIN_URL}" || rm -f "${PLUGIN_RUN}"
fi
if [ ! -s "${PLUGIN_RUN}" ]; then
    echo "primary plug-in URL failed, trying HP fallback mirror"
    curl -fsSL --retry 3 --retry-delay 2 -o "${PLUGIN_RUN}" \
        "https://developers.hp.com/sites/default/files/${PLUGIN_RUN}" \
        || { echo "FATAL: could not download ${PLUGIN_RUN} from either location"; exit 1; }
fi

echo "${PLUGIN_SUM}  ${PLUGIN_RUN}" > plugin.sum
"${PLUGIN_SUMTOOL}" -c plugin.sum \
    || { echo "FATAL: ${PLUGIN_RUN} failed its plugin.conf checksum (${PLUGIN_SUMTOOL}) -- refusing to install"; exit 1; }

# Makeself archive. --noexec: unpack ONLY, never run HP's bundled installer --
# it shells out through an su/sudo auth wrapper (class-driver=no), and its
# worker also appends unrelated backends (hp2000S1, hpgt2500) to
# /etc/sane.d/dll.conf, which we do not want in a bootc image's /etc.
sh "./${PLUGIN_RUN}" --noexec --keep --target ./plugin_files >/dev/null \
    || { echo "FATAL: could not unpack ${PLUGIN_RUN}"; exit 1; }
test -f ./plugin_files/plugin.spec \
    || { echo "FATAL: unpacked plug-in has no plugin.spec -- unexpected layout"; exit 1; }

# --- install the scan backends per plugin.spec -----------------------------
install -d -m0755 "${HOMEDIR}/scan/plugins"

PLUGINS="soapht soap marvell escl"
for proto in ${PLUGINS}; do
    src="./plugin_files/bb_${proto}-${PLUGIN_ARCH}.so"
    if [ ! -f "${src}" ]; then
        # soapht is the one this image actually needs; the rest are opportunistic.
        if [ "${proto}" = "soapht" ]; then
            echo "FATAL: ${src} missing from the plug-in -- the M181fw scan path needs it"; exit 1
        fi
        echo "note: bb_${proto}-${PLUGIN_ARCH}.so not shipped for this arch, skipping"
        continue
    fi
    install -D -m0755 "${src}" "${HOMEDIR}/scan/plugins/bb_${proto}-${PLUGIN_ARCH}.so"
    ln -sf "bb_${proto}-${PLUGIN_ARCH}.so" "${HOMEDIR}/scan/plugins/bb_${proto}.so"
    test -f "${HOMEDIR}/scan/plugins/bb_${proto}.so" \
        || { echo "FATAL: bb_${proto}.so symlink does not resolve after install"; exit 1; }
done

# Provenance for the blob we just baked in.
for lic in ./plugin_files/license.txt ./plugin_files/*license*; do
    [ -f "${lic}" ] && install -D -m0644 "${lic}" "${HOMEDIR}/scan/plugins/LICENSE.hp-plugin" && break
done || true

# --- seed /var/lib/hp/hplip.state via tmpfiles.d ---------------------------
# Mirrors what hp-plugin writes (pluginhandler.py: installed/eula/version).
# `f+` truncates, so an hplip version bump in a later image corrects the file
# instead of leaving a stale version that re-breaks the backend.
install -d -m0755 /usr/lib/tmpfiles.d
cat > /usr/lib/tmpfiles.d/70-hplip-plugin.conf <<EOF
# Seed hplip's plug-in state file. hplip reads the absolute path
# /var/lib/hp/hplip.state, and /var is runtime state on bootc (image /var only
# populates fresh installs), so it must be re-asserted at boot. f+ = truncate,
# so a stale version from an older hplip is corrected rather than kept.
# Written by build_files/hplip-plugin.sh -- keep the version in sync with hplip.
d /var/lib/hp 0755 root root -
f+ /var/lib/hp/hplip.state 0644 root root - [plugin]\ninstalled = 1\neula = 1\nversion = ${HPLIP_VER}
EOF

# --- verify ----------------------------------------------------------------
# The soapht backend is the whole point; assert it is really there and loadable.
test -s "${HOMEDIR}/scan/plugins/bb_soapht-${PLUGIN_ARCH}.so" \
    || { echo "FATAL: bb_soapht-${PLUGIN_ARCH}.so missing after install"; exit 1; }
readelf -h "${HOMEDIR}/scan/plugins/bb_soapht-${PLUGIN_ARCH}.so" >/dev/null 2>&1 \
    || { echo "FATAL: bb_soapht-${PLUGIN_ARCH}.so is not a valid ELF object"; exit 1; }

# The plug-in is only useful if the backend that dlopen()s it is actually here.
test -e /usr/lib64/sane/libsane-hpaio.so.1 \
    || { echo "FATAL: libsane-hpaio.so.1 missing -- the hpaio SANE backend is not installed"; exit 1; }
test -s /etc/sane.d/dll.d/hpaio \
    || { echo "FATAL: /etc/sane.d/dll.d/hpaio missing -- SANE will never load hpaio"; exit 1; }

# Prove the tmpfiles fragment parses AND produces the exact content hplip wants,
# by running it against a throwaway root (catches escaping mistakes at BUILD
# time rather than as a silent no-op on the user's machine at boot).
TFROOT="$(mktemp -d)"
install -D -m0644 /usr/lib/tmpfiles.d/70-hplip-plugin.conf \
    "${TFROOT}/usr/lib/tmpfiles.d/70-hplip-plugin.conf"
systemd-tmpfiles --create --root="${TFROOT}" \
    || { echo "FATAL: 70-hplip-plugin.conf was rejected by systemd-tmpfiles"; exit 1; }
grep -qx "version = ${HPLIP_VER}" "${TFROOT}/var/lib/hp/hplip.state" \
    || { echo "FATAL: tmpfiles fragment did not render hplip.state correctly:";
         cat "${TFROOT}/var/lib/hp/hplip.state" 2>&1; exit 1; }
grep -qx "installed = 1" "${TFROOT}/var/lib/hp/hplip.state" \
    || { echo "FATAL: hplip.state missing 'installed = 1'"; exit 1; }
rm -rf "${TFROOT}"

echo "hplip plug-in OK: scan backends in ${HOMEDIR}/scan/plugins, hplip.state seeded via tmpfiles.d (hplip ${HPLIP_VER})"
ls -l "${HOMEDIR}/scan/plugins/"

cd /; rm -rf "${WORK}"
dnf clean all
echo "=== hplip-plugin.sh done ==="
