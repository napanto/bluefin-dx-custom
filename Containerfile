# syntax=docker/dockerfile:1
#
# Custom Bluefin DX bootc image for napanto -- ONE Containerfile, FIVE variants.
#
# A single, centralized set of "additions" (packages + observability tools +
# CIE/Thrustmaster udev rules + the hid-tmff2 FFB kmod) is applied to every
# variant via build_files/. The ONLY thing that differs per variant is the base
# image and the kernel handling, both passed in as build args:
#
#   BASE_IMAGE      the ublue bluefin-dx base to build on.
#   KERNEL_FLAVOR   how build_files/kernel.sh treats the kernel + the
#                   kernel-coupled userspace (perf/kernel-tools/...).
#
#   Tag                | BASE_IMAGE                                | KERNEL_FLAVOR
#   -------------------|-------------------------------------------|--------------
#   :lts               | ghcr.io/ublue-os/bluefin-dx:lts           | stock
#   :lts-rt            | ghcr.io/ublue-os/bluefin-dx:lts           | rt-el10
#   :lts-hwe           | ghcr.io/ublue-os/bluefin-dx:lts-hwe       | hwe
#   :lts-vanilla       | ghcr.io/ublue-os/bluefin-dx:lts           | vanilla
#   :lts-vanilla-rt    | ghcr.io/ublue-os/bluefin-dx:lts           | vanilla-rt
#
# Build, e.g.:
#   podman build \
#     --build-arg BASE_IMAGE=ghcr.io/ublue-os/bluefin-dx:lts-hwe \
#     --build-arg KERNEL_FLAVOR=hwe \
#     -t ghcr.io/napanto/bluefin-dx-custom:lts-hwe .

ARG BASE_IMAGE=ghcr.io/ublue-os/bluefin-dx:lts-hwe
FROM ${BASE_IMAGE}

# KERNEL_FLAVOR: stock | hwe | rt-el10 | vanilla | vanilla-rt
ARG KERNEL_FLAVOR=hwe
ENV KERNEL_FLAVOR=${KERNEL_FLAVOR}

# ============================================================================
# ### /opt FIX (build-time)
# ============================================================================
# On these bases /opt is a symlink to /var/opt (writable at runtime). Some
# packages (e.g. bcc/clang -> gcc-toolset-15) extract files under /opt/rh/... at
# BUILD time, which fails through the symlink. Replace /opt with a real dir so
# dnf can populate it; bootc re-applies /var/opt on deploy, so this is build-only.
RUN if [ -L /opt ]; then rm -f /opt && mkdir -p /opt; fi

# Bring in the centralized build scripts and the udev rules used by all variants.
COPY build_files/ /tmp/build_files/
COPY files/udev/99-thrustmaster-wheel-perms.rules /usr/lib/udev/rules.d/99-thrustmaster-wheel-perms.rules
COPY files/udev/99-thrustmaster-uaccess.rules     /usr/lib/udev/rules.d/99-thrustmaster-uaccess.rules
COPY files/udev/99-cie-acr122u.rules              /usr/lib/udev/rules.d/99-cie-acr122u.rules

# ============================================================================
# STEP 1: KERNEL -- set the FINAL kernel + matching -devel + aligned userspace.
# Must run FIRST so common.sh and hid-tmff2.sh act on the final kernel.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    chmod +x /tmp/build_files/*.sh && /tmp/build_files/kernel.sh

# ============================================================================
# STEP 2: COMMON -- the shared additions (packages + extra tools + CIE rule).
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/common.sh

# ============================================================================
# STEP 3: KERNEL POST -- per-flavor fix-ups that must run AFTER common.sh.
# (hwe: swap llvm-libs to fc43 LAST -- after bcc dragged in el10 llvm -- so perf
#  links the LLVM_21.1/XCore symbol set and actually runs. No-op otherwise.)
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/kernel_post.sh

# ============================================================================
# STEP 4: hid-tmff2 -- build the FFB kmod against the now-final kernel-devel.
# ============================================================================
RUN --mount=type=cache,target=/var/cache/dnf \
    /tmp/build_files/hid-tmff2.sh

# ============================================================================
# ### FINALIZE
# ============================================================================
# Tidy build-time logs/caches (quiets the bootc-lint var-log warning) and drop
# the build scripts, then validate the final image.
RUN rm -rf /tmp/build_files && \
    rm -f /var/log/dnf*.log /var/log/hawkey.log /var/log/dnf.librepo.log 2>/dev/null; \
    rm -rf /var/cache/dnf /var/lib/dnf/repos /var/lib/dnf/history.sqlite* 2>/dev/null; \
    true

RUN bootc container lint
