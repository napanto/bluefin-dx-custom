#!/usr/bin/env bash
#
# prebuild.sh -- compile parts of the image ahead of the image build.
#
# CI runs this in a container of the SAME base image, on its own machine, with
#   /tmp/build_files   this directory
#   /prebuilt          results; holds BASE, the digest of the base image
#   /ccache            compiler cache (optional)
# The image build then picks the results up, see "prebuilt parts" in lib.sh.
#
# Usage: KERNEL_FLAVOR=<flavor> prebuild.sh <part>...     waypipe strongswan grd zfs gpu

set -euxo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PREBUILD=1
: "${KERNEL_FLAVOR:?KERNEL_FLAVOR must be set}"
test -s /prebuilt/BASE || { echo "FATAL: /prebuilt/BASE missing"; exit 1; }

# The same preparation as at the top of the Containerfile's final stage.
if [ -L /opt ]; then rm -f /opt && mkdir -p /opt; fi
install -d -m0700 /var/roothome && install -d -m1777 /var/tmp

# The kernel-coupled parts need the variant's kernel and its headers.
case " $* " in *" zfs "*|*" gpu "*) bash "${SCRIPT_DIR}/kernel.sh" ;; esac

for part in "$@"; do
    case "${part}" in
        waypipe)    bash "${SCRIPT_DIR}/waypipe.sh" ;;
        strongswan) bash "${SCRIPT_DIR}/strongswan.sh" ;;
        grd)        bash "${SCRIPT_DIR}/gnome-remote-desktop.sh" ;;
        zfs)        bash "${SCRIPT_DIR}/zfs.sh" ;;
        gpu)        bash "${SCRIPT_DIR}/drm-sched-kthread.sh" ;;
        *) echo "FATAL: unknown part '${part}'"; exit 1 ;;
    esac
done
ls -l /prebuilt
