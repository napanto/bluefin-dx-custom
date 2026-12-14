#!/usr/bin/env bash
# Put a static ccache binary at ./ccache/bin, next to the cache in ./ccache/cache.
set -euxo pipefail
CCACHE_VERSION="4.14.4"
CCACHE_SHA256=fd8e69ccb112308b60e4d2af96dab4f862f92118d115a10510bd6bfd8f52285b
n="ccache-${CCACHE_VERSION}-linux-x86_64-musl-static"
curl -fsSL --retry 3 -o "${RUNNER_TEMP}/ccache.tar.xz" \
  "https://github.com/ccache/ccache/releases/download/v${CCACHE_VERSION}/${n}.tar.xz"
echo "${CCACHE_SHA256}  ${RUNNER_TEMP}/ccache.tar.xz" | sha256sum -c -
mkdir -p ccache/bin ccache/cache
tar -xJf "${RUNNER_TEMP}/ccache.tar.xz" -C "${RUNNER_TEMP}"
install -m0755 "${RUNNER_TEMP}/${n}/ccache" ccache/bin/ccache
CCACHE_DIR="${PWD}/ccache/cache" ccache/bin/ccache --zero-stats
