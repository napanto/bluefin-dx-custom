#!/usr/bin/env bash
#
# schedtoold.sh -- build & install schedtoold, a small userspace daemon that
# periodically scans /proc and runs `schedtool` on processes matching a config
# file ("automatically adjust process scheduling"). KERNEL-INDEPENDENT: it is a
# plain glibc-only C daemon (it does NOT touch the kernel build), so it runs for
# ALL variants and does NOT need the kernel-devel tree or a gcc-toolset.
#
# schedtoold is NOT packaged anywhere (not el<N>/EPEL/Fedora/brew/COPR), so we
# build it from source -- mirroring hid-tmff2.sh's clone->compile->install
# pattern. We use the `aw1cks/schedtoold` fork: it is the C port (pairs with the
# C `schedtool` CLI common.sh installs), builds cleanly with the base gcc/make,
# and bundles a systemd unit + an example config. (The other fork, kotarac, is a
# Rust rewrite that would drag in the whole cargo toolchain + crate trees.)
#
# Install layout (user wants it OUT of /usr/bin; /usr/local is a real,
# image-tracked, read-only-at-runtime dir on this base):
#   * binary -> /usr/local/bin/schedtoold
#   * system unit -> /usr/lib/systemd/system/schedtoold.service (ExecStart points
#     at /usr/local/bin/schedtoold). Shipped NOT ENABLED (no .wants symlink is
#     created at build time): schedtoold does nothing without a config, so
#     enabling it by default would ship a daemon that fails its start condition.
#     Enable it AFTER writing a config:
#       sudo cp /usr/share/schedtoold/schedtoold.conf.example /etc/schedtoold.conf
#       sudo $EDITOR /etc/schedtoold.conf      # set your scheduling rules
#       sudo systemctl enable --now schedtoold.service
#   * example config -> /usr/share/schedtoold/schedtoold.conf.example
#     (the daemon reads /etc/schedtoold.conf by default; the example is a
#     starting point -- the shipped one is NOT live).
#
# Runtime dep: the `schedtool` binary (installed by common.sh from Fedora).

set -euxo pipefail

echo "=== schedtoold.sh: building userspace schedtoold daemon (kernel-independent) ==="

# Build deps: gcc/make are already in the base; git-core to clone. No weak deps.
dnf -y install --setopt=install_weak_deps=False git-core make gcc

WORK="$(mktemp -d)"; cd "${WORK}"
git clone --depth 1 https://github.com/aw1cks/schedtoold.git
cd schedtoold

# Plain userspace build (the Makefile drives gcc -O2 -Wall). It emits a handful
# of legacy warnings (not -Werror), so the build succeeds with the base gcc.
make
test -x ./schedtoold \
    || { echo "FATAL: schedtoold binary did not build"; exit 1; }

# Smoke-test the freshly built binary BEFORE installing: -h prints usage and
# exits 0 even as non-root (it just warns about UID). Fail loudly otherwise.
./schedtoold -h >/dev/null \
    || { echo "FATAL: built schedtoold -h did not run cleanly"; exit 1; }

# --- install binary -> /usr/local/bin (NOT /usr/bin) -----------------------
install -D -m0755 ./schedtoold /usr/local/bin/schedtoold
test -x /usr/local/bin/schedtoold \
    || { echo "FATAL: /usr/local/bin/schedtoold missing after install"; exit 1; }
# Confirm it runs from its final path too.
/usr/local/bin/schedtoold -h >/dev/null \
    || { echo "FATAL: installed /usr/local/bin/schedtoold -h did not run"; exit 1; }

# --- ship the example config (NOT live) -> /usr/share/schedtoold -----------
# The daemon's default config path is /etc/schedtoold.conf; we ship the bundled
# example as a template ONLY (we do not create /etc/schedtoold.conf, so the
# service stays inert until the user writes one).
install -D -m0644 ./example/schedtoold.conf \
    /usr/share/schedtoold/schedtoold.conf.example
test -f /usr/share/schedtoold/schedtoold.conf.example \
    || { echo "FATAL: example config not installed"; exit 1; }

# --- system unit -> /usr/lib/systemd/system (shipped DISABLED) --------------
# Adapt the bundled unit to the /usr/local/bin path. It KEEPS an [Install]
# section (so the user can `systemctl enable` it directly) but we DO NOT create
# the enablement symlink at build time and do NOT run `systemctl enable` -- so
# the image ships it installed-but-DISABLED. It needs /etc/schedtoold.conf to do
# anything; the ConditionPathExists keeps even a manual `start` inert until then.
install -d -m0755 /usr/lib/systemd/system
cat > /usr/lib/systemd/system/schedtoold.service <<'EOF'
[Unit]
Description=schedtoold - automatically adjust process scheduling via schedtool
Documentation=https://github.com/aw1cks/schedtoold
# Inert until a config exists; needs the schedtool CLI (from common.sh) on PATH.
ConditionPathExists=/etc/schedtoold.conf

[Service]
Type=forking
PIDFile=/run/schedtoold.pid
User=root
ExecStart=/usr/local/bin/schedtoold -p /run/schedtoold.pid
ExecStop=/bin/kill -15 $MAINPID
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
test -f /usr/lib/systemd/system/schedtoold.service \
    || { echo "FATAL: schedtoold.service unit not installed"; exit 1; }
# Assert the unit is NOT auto-enabled: no .wants enablement symlink anywhere
# (having an [Install] section does NOT enable a unit -- only a symlink/preset
# does, and we create none).
if find /usr/lib/systemd/system /etc/systemd/system -path '*.wants/schedtoold.service' 2>/dev/null | grep -q .; then
    echo "FATAL: schedtoold.service unexpectedly enabled (WantedBy symlink present)"; exit 1
fi

echo "schedtoold OK: /usr/local/bin/schedtoold built+installed, unit shipped DISABLED, example config under /usr/share/schedtoold"
cd /; rm -rf "${WORK}"
dnf clean all
echo "=== schedtoold.sh done ==="
