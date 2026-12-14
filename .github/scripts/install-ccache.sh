#!/usr/bin/env bash
# Put a static ccache binary at ./ccache/bin, next to the cache in ./ccache/cache.
# The binary is kept in the cache too. ccache only saves time: if it cannot be
# downloaded, the build goes on without it (lib.sh, enable_ccache).
set -euxo pipefail
CCACHE_VERSION="4.14.4"
CCACHE_SHA256=fd8e69ccb112308b60e4d2af96dab4f862f92118d115a10510bd6bfd8f52285b
n="ccache-${CCACHE_VERSION}-linux-x86_64-musl-static"
t="ccache/cache/${n}.tar.xz"
mkdir -p ccache/bin ccache/cache
if ! echo "${CCACHE_SHA256}  ${t}" | sha256sum -c - 2>/dev/null; then
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "${t}" \
    "https://github.com/ccache/ccache/releases/download/v${CCACHE_VERSION}/${n}.tar.xz" || true
  if ! echo "${CCACHE_SHA256}  ${t}" | sha256sum -c -; then
    rm -f "${t}"
    echo "::warning::ccache could not be downloaded; compiling without the cache"
    exit 0
  fi
fi
tar -xJf "${t}" -C "${RUNNER_TEMP}"
install -m0755 "${RUNNER_TEMP}/${n}/ccache" ccache/bin/ccache
CCACHE_DIR="${PWD}/ccache/cache" ccache/bin/ccache --zero-stats
