#!/usr/bin/env bash
#
# detect-dead-workarounds.sh -- decide whether a self-disabling build workaround
# has gone dead, using the IMAGE BUILD's OWN verdict as the single source of truth.
#
# The build (build_files/common.sh) already evaluates each workaround's guard. When
# a guard decides its workaround is no longer needed (upstream resolved), the build
# prints a marker line of the form:
#
#     WORKAROUND-INACTIVE: <name> (...free text...)
#
# This script is MARKER-DRIVEN and GENERIC: it greps for ANY such marker, so the
# same job covers every present and future self-disabling guard, not just the
# mutter-pin. It never re-implements the predicate; it just reads what the build
# concluded.
#
# ANTI-FLAP: a workaround is reported dead ONLY if the marker is present on the
# last N (default 2) CONSECUTIVE successful runs of the build workflow. A single
# one-off inactive build (e.g. a transient base hiccup) does not trigger removal.
#
# Inputs (env):
#   BUILD_WORKFLOW   build workflow file name to inspect      (default: build.yml)
#   BUILD_BRANCH     branch whose runs we trust               (default: main)
#   CONSECUTIVE      how many consecutive green runs required (default: 2)
#   GH_TOKEN         token for the gh CLI                      (required in CI)
#
# Outputs: writes to $GITHUB_OUTPUT when set (also echoes for local runs):
#   inactive=true|false   whether a dead workaround was confirmed
#   names=<csv>           confirmed-dead workaround names (e.g. "mutter-pin")
#   run_ids=<csv>         the build run ids that carried the markers (for the PR body)
#
# A separate "scan a log file" entry point (MODE=scan-file FILE=<path>) is provided
# so the detection regex can be unit-tested locally against sample logs without gh.

set -euo pipefail

MARKER_RE='WORKAROUND-INACTIVE:[[:space:]]+[A-Za-z0-9._-]+'

# Extract the unique set of workaround names flagged inactive in a blob of log
# text on stdin. Prints one name per line (may be empty). Pure text processing --
# no gh, no network -- so it is directly unit-testable.
extract_marker_names() {
    grep -hoE "${MARKER_RE}" \
        | sed -E 's/^WORKAROUND-INACTIVE:[[:space:]]+//' \
        | sort -u
}

# scan-file MODE: read names from a single log file (for local dry-run tests).
if [ "${MODE:-}" = "scan-file" ]; then
    [ -n "${FILE:-}" ] && [ -f "${FILE}" ] || { echo "scan-file mode needs FILE=<existing path>" >&2; exit 2; }
    extract_marker_names < "${FILE}"
    exit 0
fi

# --- CI MODE: ask gh for the build run history -----------------------------
BUILD_WORKFLOW="${BUILD_WORKFLOW:-build.yml}"
BUILD_BRANCH="${BUILD_BRANCH:-main}"
CONSECUTIVE="${CONSECUTIVE:-2}"

command -v gh >/dev/null || { echo "FATAL: gh CLI not found" >&2; exit 1; }

# Most recent successful runs of the build workflow on the trusted branch, newest
# first. We take a few extra beyond CONSECUTIVE for headroom but only the first
# CONSECUTIVE must all carry the marker.
mapfile -t RUN_IDS < <(
    gh run list \
        --workflow "${BUILD_WORKFLOW}" \
        --branch "${BUILD_BRANCH}" \
        --status success \
        --limit "$((CONSECUTIVE + 3))" \
        --json databaseId \
        --jq '.[].databaseId'
)

emit() {
    # emit <inactive> <names-csv> <run-ids-csv>
    echo "inactive=$1"
    echo "names=$2"
    echo "run_ids=$3"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        {
            echo "inactive=$1"
            echo "names=$2"
            echo "run_ids=$3"
        } >> "${GITHUB_OUTPUT}"
    fi
}

if [ "${#RUN_IDS[@]}" -lt "${CONSECUTIVE}" ]; then
    echo "Only ${#RUN_IDS[@]} successful '${BUILD_WORKFLOW}' run(s) on ${BUILD_BRANCH}; need ${CONSECUTIVE} consecutive. Not acting." >&2
    emit "false" "" ""
    exit 0
fi

# Intersect the marker name sets across the last CONSECUTIVE successful runs: a
# name counts as dead only if EVERY one of those runs flagged it. The intersection
# starts from the first run's set and is whittled down by each subsequent run.
confirmed=""
used_ids=""
idx=0
while [ "${idx}" -lt "${CONSECUTIVE}" ]; do
    rid="${RUN_IDS[${idx}]}"
    used_ids="${used_ids:+${used_ids},}${rid}"
    # gh run view --log emits the full job logs; grep the markers out of them.
    names_this="$(gh run view "${rid}" --log 2>/dev/null | extract_marker_names || true)"
    echo "run ${rid}: markers=[$(echo "${names_this}" | paste -sd, -)]" >&2

    if [ "${idx}" -eq 0 ]; then
        confirmed="${names_this}"
    else
        # Keep only names present in BOTH the running set and this run.
        confirmed="$(comm -12 \
            <(printf '%s\n' "${confirmed}" | sort -u) \
            <(printf '%s\n' "${names_this}" | sort -u))"
    fi

    # Short-circuit: empty intersection can never recover.
    if [ -z "$(printf '%s' "${confirmed}" | tr -d '[:space:]')" ]; then
        echo "No marker common to the first $((idx + 1)) run(s); nothing confirmed dead." >&2
        emit "false" "" ""
        exit 0
    fi
    idx="$((idx + 1))"
done

names_csv="$(printf '%s\n' "${confirmed}" | sed '/^$/d' | paste -sd, -)"
if [ -n "${names_csv}" ]; then
    echo "Confirmed dead across last ${CONSECUTIVE} successful runs: ${names_csv}" >&2
    emit "true" "${names_csv}" "${used_ids}"
else
    emit "false" "" ""
fi
