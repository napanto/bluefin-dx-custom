#!/usr/bin/env bash
#
# uupd-greeter-fix.sh -- stop uupd's Flatpak module from reporting a false
# "Some System Updates Failed" every night because of GDM's greeter user.
#
# ---------------------------------------------------------------------------
# THE BUG (upstream ublue-os/uupd; unreported as of 2026-09-02)
# ---------------------------------------------------------------------------
# uupd's Flatpak module updates the system installation and then each logged-in
# user's installation. It enumerates users over D-Bus from
# org.freedesktop.login1.Manager.ListUsers (pkg/session/session.go ListUsers,
# which skips only UID 0), and then, in RunUID, turns each UID back into a name
# so it can call pkexec:
#
#     user, err := osUser.LookupId(fmt.Sprintf("%d", uid))
#     cmdArgs := []string{"/usr/bin/pkexec", "-u", user.Username}
#
# /usr/bin/uupd is a STATICALLY linked Go binary (the base downloads a pinned
# release binary), i.e. CGO_ENABLED=0. With cgo disabled Go's os/user falls back
# to its pure-Go implementation, which parses /etc/passwd and NOTHING ELSE -- no
# NSS, no nss-systemd, no systemd-userdb.
#
# GDM 50 runs its greeter as a DYNAMIC userdb user:
#
#     $ userdbctl user gdm-greeter
#      User name: gdm-greeter          UID: 60578   GID: 42 (gdm)
#      Directory: /run/gdm/home/gdm-greeter
#    Disposition: dynamic            Service: org.gnome.DisplayManager
#
# It is served by GDM's own varlink service (/run/systemd/userdb/
# org.gnome.DisplayManager) and is deliberately NOT in /etc/passwd. logind
# therefore reports uid 60578 as a logged-in user, LookupId(60578) fails, and
# RunUID returns an error before it ever execs anything -- which uupd records as
# a failed module with EMPTY stdout and stderr:
#
#   {"level":"ERROR","msg":"module_fail","output":{"Stdout":"","Failure":true,
#    "Stderr":null,"Context":"Apps for User: gdm-greeter",
#    "Cli":["/usr/bin/flatpak","update","-y"]}}
#   {"level":"ERROR","msg":"Updates finished with errors!"}
#
# An strace of the run confirms it: pkexec IS exec'd for uid 1000 and NOTHING at
# all is exec'd for uid 60578. Every real update (image, brew, system + user
# flatpaks) succeeds; the notification is purely a false positive.
#
# ---------------------------------------------------------------------------
# WHY NOT JUST ADD gdm-greeter TO /etc/passwd
# ---------------------------------------------------------------------------
# Because GDM steps over anything it finds there. daemon/gdm-dynamic-user-store.c:
#
#     already_used = g_hash_table_contains (store->by_uid, &store->next_alloc)
#                    || gdm_get_pwent_for_uid (store->next_alloc, NULL);
#
# and on a name collision it allocates the next suffixed name instead
# (username = g_strdup_printf ("%s-%lu", preferred, i) -- that is where the
# gdm-greeter-2 / uid 60579 seen on multi-seat boots comes from). A static
# gdm-greeter entry would just push the real greeter to gdm-greeter-2 and uupd
# would fail on THAT name: a treadmill, not a fix.
#
# Bind-mounting a doctored /etc/passwd into the unit's namespace is worse: uupd
# runs `bootc upgrade`, whose /etc 3-way merge would copy the doctored file into
# the next deployment for real.
#
# ---------------------------------------------------------------------------
# THE FIX
# ---------------------------------------------------------------------------
# Run uupd with its Flatpak module disabled and do the Flatpak half in a small
# wrapper that addresses exactly the users pkexec/uupd can actually address:
# those that resolve through `getent -s files passwd`, which is precisely the
# lookup Go's pure-Go os/user performs. GDM's greeter is skipped -- it is a
# tmpfs home recreated every boot and has no user installation to update.
#
# The wrapper keeps uupd's own exit status (uupd exits 0 even when a module
# fails, and the unit has Restart=on-failure + StartLimitBurst=3 -- returning
# non-zero here would trigger up to three extra full update runs), and it still
# raises uupd's own critical notification when a Flatpak update genuinely fails,
# so true positives are not lost with the false one.
#
# SELF-DISABLING: if a future base ships a cgo-enabled (dynamically linked) uupd
# its os/user goes through NSS, nss-systemd resolves the greeter, and the bug is
# gone -- the step then no-ops and leaves the stock unit alone. Grep CI for
# UUPD_GREETER_FIX_STATUS.
#
# Kernel-independent; runs for every variant.

set -euxo pipefail

UNIT=/usr/lib/systemd/system/uupd.service
UUPD=/usr/bin/uupd
WRAPPER=/usr/libexec/uupd-flatpak-wrapper
DROPIN=/usr/lib/systemd/system/uupd.service.d/50-skip-userdb-only-users.conf

echo "=== uupd-greeter-fix.sh: patching uupd's Flatpak user loop ==="

status() { echo "UUPD_GREETER_FIX_STATUS result=$1 reason=$2"; }

# --- Preconditions ---------------------------------------------------------
[ -x "${UUPD}" ] || { echo "FATAL: ${UUPD} missing -- did the base stop shipping uupd?"; exit 1; }
[ -f "${UNIT}" ] || { echo "FATAL: ${UNIT} missing -- did the base stop shipping uupd.service?"; exit 1; }

# Self-disable once uupd is built with cgo: a dynamically linked binary has a
# PT_INTERP header and its os/user goes through NSS, which resolves the greeter.
if readelf -l "${UUPD}" 2>/dev/null | grep -q INTERP; then
    status skipped "uupd is dynamically linked (cgo) -- os/user uses NSS, bug is gone"
    exit 0
fi

# The whole approach hinges on this flag existing.
"${UUPD}" --help 2>&1 | grep -q -- '--disable-module-flatpak' \
    || { echo "FATAL: ${UUPD} has no --disable-module-flatpak flag"; exit 1; }

# --- Derive the wrapper's argv from the base unit --------------------------
# Read the base's ExecStart rather than hardcoding its flags, so a change to the
# stock unit (extra --disable-module-*, a different log level, ...) is inherited
# by the next nightly instead of being silently frozen at today's value.
mapfile -t EXECS < <(sed -n 's/^ExecStart=//p' "${UNIT}")
[ "${#EXECS[@]}" -eq 1 ] \
    || { echo "FATAL: expected exactly 1 ExecStart= in ${UNIT}, found ${#EXECS[@]}"; exit 1; }
case "${EXECS[0]}" in
    "${UUPD}"|"${UUPD} "*) ;;
    *) echo "FATAL: unexpected ExecStart in ${UNIT}: ${EXECS[0]}"; exit 1 ;;
esac
UUPD_ARGS="${EXECS[0]#"${UUPD}"}"

# --- The wrapper -----------------------------------------------------------
install -D -m0755 /dev/stdin "${WRAPPER}" <<'EOF'
#!/usr/bin/bash
#
# uupd-flatpak-wrapper -- run uupd with its Flatpak module disabled, then update
# Flatpaks for the system and for every logged-in user that uupd/pkexec can
# actually address. Installed by build_files/uupd-greeter-fix.sh; see that file
# for the full rationale (GDM's greeter is a systemd-userdb-only user that
# uupd's statically linked, cgo-less os/user cannot resolve).
set -uo pipefail

UUPD=/usr/bin/uupd
FLATPAK=/usr/bin/flatpak
PKEXEC=/usr/bin/pkexec
failed=()

# Match uupd's --json log shape so the journal stays greppable.
log() { printf '{"level":"%s","msg":"%s","module":"uupd-flatpak-wrapper"}\n' "$1" "$2"; }

# Logged-in, non-root UIDs. Leading whitespace in the table is fine for `read`.
uids() { loginctl list-users --no-legend | while read -r uid _; do
             [ "${uid}" = 0 ] || echo "${uid}"
         done; }

# The lookup uupd itself performs: Go's pure-Go os/user reads /etc/passwd and
# nothing else, so `-s files` is exactly the set of users it can address. Users
# that exist only in systemd-userdb (GDM's dynamic greeter) are skipped.
pwname() { getent -s files passwd "$1"; }

# 1. Everything except Flatpak, with the unit's own arguments.
"${UUPD}" "$@"
rc=$?

# 2. System installation -- uupd's "System Apps" step.
if ! "${FLATPAK}" update -y --noninteractive; then
    failed+=("System Apps")
fi

# 3. Per-user installations -- uupd's "Apps for User:" steps.
for uid in $(uids); do
    pw=$(pwname "${uid}") || {
        log INFO "skipping uid ${uid}: userdb-only user, no /etc/passwd entry"
        continue
    }
    name=${pw%%:*}
    if ! "${PKEXEC}" -u "${name}" "${FLATPAK}" update -y; then
        failed+=("Apps for User: ${name}")
    fi
done

# 4. Report genuine failures the way uupd does, then hand back uupd's own exit
#    status (it exits 0 even on module failures, and the unit is Restart=on-failure).
if [ "${#failed[@]}" -gt 0 ]; then
    msg="Systems Failed: $(IFS=,; echo "${failed[*]}")"
    log ERROR "${msg}"
    for uid in $(uids); do
        pwname "${uid}" >/dev/null || continue
        machinectl shell "${uid}@" /usr/bin/notify-send --urgency critical \
            --app-name uupd "Some System Updates Failed" "${msg}" >/dev/null 2>&1 || true
    done
fi

exit "${rc}"
EOF

bash -n "${WRAPPER}" || { echo "FATAL: ${WRAPPER} is not valid bash"; exit 1; }

# --- The drop-in -----------------------------------------------------------
install -D -m0644 /dev/stdin "${DROPIN}" <<EOF
# Installed by build_files/uupd-greeter-fix.sh -- do not edit by hand.
#
# uupd's Flatpak module fails on GDM's dynamic greeter user (a systemd-userdb
# user that uupd's cgo-less os/user cannot resolve), producing a nightly false
# "Some System Updates Failed". Disable that module and let the wrapper do the
# Flatpak half for the users pkexec can actually address.
[Service]
ExecStart=
ExecStart=${WRAPPER}${UUPD_ARGS} --disable-module-flatpak
EOF

# --- Verify ----------------------------------------------------------------
grep -q "^ExecStart=${WRAPPER}" "${DROPIN}" \
    || { echo "FATAL: drop-in did not get the wrapper ExecStart"; exit 1; }
grep -q -- '--disable-module-flatpak' "${DROPIN}" \
    || { echo "FATAL: drop-in did not get --disable-module-flatpak"; exit 1; }

echo "--- ${DROPIN} ---"
cat "${DROPIN}"
status applied "uupd is static (cgo-less); Flatpak module moved to ${WRAPPER}"
