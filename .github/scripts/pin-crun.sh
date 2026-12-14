#!/usr/bin/env bash
# Pin crun's own static build and point podman at it (why: see build.yml,
# WORKAROUND runner-crun-ociversion).
set -euxo pipefail
CRUN_VERSION="1.28"
dest="${RUNNER_TEMP}/crun/crun"
mkdir -p "${RUNNER_TEMP}/crun" "${HOME}/.config/containers"
curl -fL --retry 5 --retry-all-errors --retry-delay 5 -o "${dest}" \
  "https://github.com/containers/crun/releases/download/${CRUN_VERSION}/crun-${CRUN_VERSION}-linux-amd64"
chmod +x "${dest}"
"${dest}" --version
printf '[engine]\nruntime = "crun"\n\n[engine.runtimes]\ncrun = ["%s"]\n' \
  "${dest}" > "${HOME}/.config/containers/containers.conf"
# Fail here, not 20 minutes into the build, if the override didn't take.
podman info --format '{{.Host.OCIRuntime.Path}}' | grep -qF "${dest}"
