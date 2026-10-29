#!/usr/bin/env bash
#
# uupd-flatpak.sh -- take the Flatpak half of every uupd run away from uupd's own
# Flatpak module and do it in /usr/libexec/uupd-flatpak-wrapper instead. The
# stock module ends nights in "Some System Updates Failed" for three reasons that
# have nothing to do with a broken update:
#
#   1. GDM's dynamic greeter user, which uupd cannot resolve;
#   2. a remote rolled BACK by its vendor, which also blocks every update queued
#      behind it;
#   3. the per-user step, which also touches the system installation.
#
# ---------------------------------------------------------------------------
# BUG 1: GDM'S GREETER (upstream ublue-os/uupd; unreported as of 2026-09-02)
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
# Adding gdm-greeter to /etc/passwd does not work, because GDM steps over
# anything it finds there. daemon/gdm-dynamic-user-store.c:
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
# BUG 2: A ROLLED-BACK REMOTE BLOCKS EVERYTHING BEHIND IT (2026-10-02..05, 10-29)
# ---------------------------------------------------------------------------
# NVIDIA's GeForceNOW remote published com.nvidia.geforcenow 2.0.90.120 (commit
# ea5b5b79, 2026-10-27); the nightly run installed it on 10-28, and the remote
# head then went back to 2.0.89.141 (f0402391, dated 2026-09-28, the installed
# commit's own parent). flatpak refuses to deploy a commit whose timestamp is
# older than the installed one (common/flatpak-dir.c, flatpak 1.18.0):
#
#     if (new_timestamp < old_timestamp)
#       return flatpak_fail_error (error, FLATPAK_ERROR_DOWNGRADE,
#                                  "Update is older than current version");
#
# That refusal is right: nothing on the host is broken, the remote is just behind
# it. The damage comes from --noninteractive, which uupd uses for the system
# installation: its quiet transaction answers the first fatal operation error by
# returning FALSE from operation_error (app/flatpak-quiet-transaction.c), and
# that ABORTS the transaction, so every ref ordered after the rolled-back one is
# silently left un-updated. On 2026-10-29 that was Inkscape, Signal, Tor Browser
# Launcher, Wine gecko/mono and Refine, and it repeats every night until the
# vendor publishes something newer than what is installed.
#
# The wrapper recognises exactly that case -- the run's only error line is the
# FLATPAK_ERROR_DOWNGRADE message -- and never reports it as a failure. What it
# does instead depends on the remote:
#
#   FOLLOWED remotes (FOLLOW_ROLLBACKS in the wrapper; today only GeForceNOW):
#   the installed build tracks the remote's head in BOTH directions. The wrapper
#   reads the head (`flatpak remote-info -c`) and deploys exactly that commit
#   with `flatpak update --commit=<head> <ref>` -- an explicit commit is
#   flatpak's own downgrade path (common/flatpak-transaction.c passes
#   `op->commit != NULL` as allow_downgrade) -- then runs the update again for
#   everything else. When the vendor moves forward again, the next night updates
#   normally.
#
#   Every other remote keeps flatpak's downgrade protection, which exists so a
#   compromised mirror cannot replay an old, vulnerable build. There the ref is
#   HELD for this run only: masked (`flatpak mask`; flatpak_dir_check_for_update
#   then skips it and its extensions before pulling anything), the update runs
#   again so the rest goes through, and the mask is removed on exit. The next
#   night checks again, so the ref updates as soon as its remote publishes
#   anything newer than what is installed. Each mask is recorded in
#   /var/lib/uupd-flatpak-wrapper/holds BEFORE it is set, and every run first
#   releases whatever is listed there, so a run killed between mask and unmask
#   cannot freeze a ref.
#
# Any other error is a genuine failure and is reported as before.
#
# ---------------------------------------------------------------------------
# BUG 3: THE PER-USER STEP ALSO UPDATES THE SYSTEM INSTALLATION
# ---------------------------------------------------------------------------
# uupd's per-user command (see the Cli above) has no --user, so flatpak updates
# EVERY installation it can see, the system one included, as an unprivileged
# user with no polkit agent. Whenever the system step left something behind (bug
# 2), the user step pulled it again and then failed the deploy with "Flatpak
# system operation Deploy not allowed for user", and the night reported a second,
# bogus "Apps for User: <name>" failure.
#
# ---------------------------------------------------------------------------
# THE FIX
# ---------------------------------------------------------------------------
# Run uupd with its Flatpak module disabled and update Flatpaks in the wrapper:
# `--system` as root, then `--user` for each logged-in user that
# `getent -s files passwd` resolves -- precisely the lookup uupd's pure-Go
# os/user performs, so GDM's greeter (a tmpfs home recreated every boot, with no
# installation to update) is skipped. Both use --noninteractive, with the
# rollback handling above.
#
# The wrapper keeps uupd's own exit status (uupd exits 0 even when a module
# fails, and the unit has Restart=on-failure + StartLimitBurst=3 -- returning
# non-zero here would trigger up to three extra full update runs), and it still
# raises uupd's own critical notification when a Flatpak update genuinely fails,
# so true positives are not lost with the false ones.
#
# ALWAYS APPLIED. This step used to self-disable once the base shipped a
# cgo-enabled uupd, whose os/user resolves the greeter through NSS. Bugs 2 and 3
# are in the stock module however uupd is linked, so the wrapper now stays; with
# a cgo uupd the greeter skip is merely redundant.
#
# Kernel-independent; runs for every variant.

set -euxo pipefail

UNIT=/usr/lib/systemd/system/uupd.service
UUPD=/usr/bin/uupd
WRAPPER=/usr/libexec/uupd-flatpak-wrapper
DROPIN=/usr/lib/systemd/system/uupd.service.d/50-flatpak-wrapper.conf

echo "=== uupd-flatpak.sh: moving uupd's Flatpak module into ${WRAPPER} ==="

# --- Preconditions ---------------------------------------------------------
[ -x "${UUPD}" ] || { echo "FATAL: ${UUPD} missing -- did the base stop shipping uupd?"; exit 1; }
[ -f "${UNIT}" ] || { echo "FATAL: ${UNIT} missing -- did the base stop shipping uupd.service?"; exit 1; }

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
# the system Flatpak installation and that of every logged-in user uupd/pkexec
# can actually address. A remote rolled back to a commit older than the installed
# one is followed down (FOLLOW_ROLLBACKS) or held for the run (everything else),
# never reported as a failure. Installed by build_files/uupd-flatpak.sh; see that
# file for the full rationale.
set -uo pipefail

UUPD=/usr/bin/uupd
FLATPAK=/usr/bin/flatpak
PKEXEC=/usr/bin/pkexec
# Remotes whose rollbacks are followed: the installed build tracks the remote's
# head both ways. Any other remote keeps flatpak's downgrade protection.
FOLLOW_ROLLBACKS=(GeForceNOW)
# Refs this wrapper has masked, one "<installation> <ref>" per line, written
# before the mask is set and released at the start of every run.
HOLDS=/var/lib/uupd-flatpak-wrapper/holds
# FLATPAK_ERROR_DOWNGRADE's message, which flatpak never translates: the remote's
# commit is older than the installed one.
DOWNGRADE='Update is older than current version'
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

# `flatpak <cmd>` on one installation: "system" as root, or "user:<name>" as that
# user on their own. The C locale keeps the error lines update() parses in English.
fp() {
    local inst=$1 cmd=$2
    shift 2
    case "${inst}" in
        system) LC_ALL=C.UTF-8 "${FLATPAK}" "${cmd}" --system "$@" ;;
        user:*) "${PKEXEC}" -u "${inst#user:}" /usr/bin/env LC_ALL=C.UTF-8 \
                    "${FLATPAK}" "${cmd}" --user "$@" ;;
        *)      return 1 ;;
    esac
}

# Unmask every ref in ${HOLDS}. A mask that cannot be removed is logged and
# forgotten all the same: retrying it every night would help nobody.
release_holds() {
    local inst ref
    [ -s "${HOLDS}" ] || return 0
    while read -r inst ref; do
        fp "${inst}" mask --remove "${ref}" </dev/null >/dev/null 2>&1 \
            || log WARNING "could not unmask ${ref} (${inst}); check with: flatpak mask"
    done < "${HOLDS}"
    : > "${HOLDS}"
}

# Update one installation. --noninteractive aborts the whole transaction at the
# first failing ref, so a ref whose remote was rolled back would block everything
# queued behind it: follow the rollback or hold the ref, then go again. Returns
# non-zero only on a genuine failure.
update() {
    local inst=$1 out ref remote head followed=" " rc=1
    out=$(mktemp) || return 1
    for _ in 1 2 3 4 5 6 7 8; do
        fp "${inst}" update -y --noninteractive </dev/null 2>&1 | tee "${out}"
        if [ "${PIPESTATUS[0]}" -eq 0 ]; then rc=0; break; fi
        # Only a run whose single error is the downgrade refusal is a rollback.
        [ "$(grep -cE '^(Error|error|Failed)' "${out}")" -eq 1 ] || break
        ref='' remote=''
        read -r ref remote < <(sed -n "s/^Error: Failed to update [^ ]*: While pulling \([^ ]*\) from remote \([^ ]*\): ${DOWNGRADE}\$/\1 \2/p" "${out}")
        [ -n "${ref}" ] && [ -n "${remote}" ] || break
        if [[ " ${FOLLOW_ROLLBACKS[*]} " == *" ${remote} "* ]]; then
            # Followed once this run and refused again: the --commit did not take.
            [[ "${followed}" != *" ${ref} "* ]] || break
            followed+="${ref} "
            head=$(fp "${inst}" remote-info -c "${remote}" "${ref}" </dev/null) && [ -n "${head}" ] || break
            log WARNING "following the rollback of ${ref} (${inst}) to ${remote} head ${head}"
            fp "${inst}" update -y --noninteractive --commit="${head}" "${ref}" </dev/null || break
        else
            # Already held this run and still failing: the mask did not take.
            ! grep -qxF "${inst} ${ref}" "${HOLDS}" || break
            echo "${inst} ${ref}" >> "${HOLDS}"
            fp "${inst}" mask "${ref}" </dev/null || break
            log WARNING "holding ${ref} (${inst}) for this run: ${remote} was rolled back to a commit older than the installed one"
        fi
    done
    rm -f "${out}"
    return "${rc}"
}

# 1. Everything except Flatpak, with the unit's own arguments.
"${UUPD}" "$@"
rc=$?

# Holds left behind by a run that was killed, then this run's on any exit.
mkdir -p "${HOLDS%/*}" && touch "${HOLDS}"
release_holds
trap release_holds EXIT
trap 'exit 143' INT TERM HUP

# 2. System installation -- uupd's "System Apps" step.
update system || failed+=("System Apps")

# 3. Per-user installations -- uupd's "Apps for User:" steps.
for uid in $(uids); do
    pw=$(pwname "${uid}") || {
        log INFO "skipping uid ${uid}: userdb-only user, no /etc/passwd entry"
        continue
    }
    name=${pw%%:*}
    update "user:${name}" || failed+=("Apps for User: ${name}")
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
# Installed by build_files/uupd-flatpak.sh -- do not edit by hand.
#
# uupd's Flatpak module fails on GDM's dynamic greeter user, lets one rolled-back
# remote abort every system update queued behind it, and touches the system
# installation from its per-user step. Disable it and let the wrapper do the
# Flatpak half.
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
echo "UUPD_FLATPAK_STATUS result=applied wrapper=${WRAPPER}"
