#!/bin/bash
# PID 1, and the supervisor.
#
# Upstream's image ends the container whenever the game ends: start.sh runs
# PalServer in the foreground and init.sh walks out behind it. Recovery then
# depends on the platform noticing and starting the container again — on live
# FluxOS that is the masterSlaveApps loop, a 30 second cycle gated on syncthing
# health and on FDM still pointing at this node.
#
# This entrypoint does what lloesche/valheim-server does for Valheim (supervisord
# with autorestart=true): it supervises. init.sh runs as a child in its own
# process group, and when the server ends — because the guard killed it, because
# the scheduled restart asked for it, or because it crashed on its own — the
# generation is swept and a fresh one is started, in place, in seconds, with the
# platform never involved. The container's own lifecycle is left alone.
#
# The platform is the fallback, not the mechanism: after FLUX_RESTART_MAX_ATTEMPTS
# in-place restarts inside FLUX_RESTART_WINDOW seconds, this stops trying and ends
# the container so FluxOS can rebuild it (or move it), which is the right answer to
# a server that cannot stay up. FLUX_RESTART_MODE=container skips straight to that.
# Only the restarts that say something is wrong with this container are counted;
# a world unload and the nightly reboot are not, because a rebuild costs nine
# minutes and fixes neither (flux_restart_counts_against_budget).
#
# What it does not touch: `docker stop`. A signal from the platform is honoured,
# forwarded to init.sh so upstream's own SIGTERM handler saves the world, and the
# supervisor does NOT restart anything afterwards.
#
# It also fills in ADMIN_PASSWORD from PalWorldSettings.ini when the env var is
# empty, which is the case on every server we sell. Upstream authenticates all of
# its container-side REST calls with that variable, so without this the nightly
# restart, the backups and the graceful shutdown all fail with a 401. Same fix as
# our open upstream PR #931, applied one level up so it works on any base version.

set -uo pipefail
# shellcheck source=scripts/flux-lib.sh
source /home/steam/server/flux-lib.sh

FLUX_RESTART_MODE="${FLUX_RESTART_MODE:-process}"
FLUX_RESTART_MAX_ATTEMPTS="${FLUX_RESTART_MAX_ATTEMPTS:-5}"
FLUX_RESTART_WINDOW="${FLUX_RESTART_WINDOW:-3600}"
FLUX_RESTART_BACKOFF="${FLUX_RESTART_BACKOFF:-10}"
# How long a generation may take to wind down after the container has been told to
# stop, before this ends it rather than waiting to be killed. Two values, because
# there are two very different things to wait for: a running server may be in the
# middle of the save that upstream's SIGTERM handler asks for, and gets the same 90
# seconds the scheduled restart allows it; a generation with no server in it — or
# one whose server started after the signal, which is a server that should never
# have been started — has nothing to save and only init.sh's own cleanup left.
FLUX_STOP_GRACE="${FLUX_STOP_GRACE:-90}"
FLUX_STOP_GRACE_IDLE="${FLUX_STOP_GRACE_IDLE:-30}"

# A marker left behind by a previous life of this container would be read as a
# restart that was never asked for. /tmp survives a container restart (the
# writable layer is not recreated), so clear it before anything else.
rm -f "${FLUX_RESTART_MARKER}"

# flux.log is on a container path outside every volume (see flux-lib.sh). Create it before writing
# into it and make it writable for the user init.sh runs the game as (the guard and the scheduled
# reboot may run as either). A flux-guard.log an older image left on the synced volume is moved
# into it, once.
if [ -n "${FLUX_LOG}" ] && mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null; then
  chmod 1777 "$(dirname "${FLUX_LOG}")" 2>/dev/null
  touch "${FLUX_LOG}" 2>/dev/null && chmod 0666 "${FLUX_LOG}" 2>/dev/null
fi
flux_log_migrate "${FLUX_OLD_GUARD_LOG}"
flux_banner "Palworld"

flux_log "flux-entrypoint starting (image ${FLUX_IMAGE_VERSION:-unknown}, base ${FLUX_BASE_VERSION:-unknown}, restart mode ${FLUX_RESTART_MODE})"
flux_log "$(flux_crash_dump_count) crash dump(s) on the volume from previous lives of this world"

cd /home/steam/server || exit 1

# Whether the operator supplied one. If they did, it wins for the life of the
# container and the ini is never consulted — same precedence as upstream PR #931.
admin_password_from_env=0
[ -n "${ADMIN_PASSWORD:-}" ] && admin_password_from_env=1

init_pid=""
init_pgid=""
guard_pid=""
terminating=0
term_game_pid=""
generation=0
crash_dumps=0
own_pgid="$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')"
declare -a restart_history=()

# shellcheck disable=SC2329  # invoked by the trap below
term_handler() {
  terminating=1
  # Which server, if any, was running when the signal landed. Only that one can be
  # in the middle of a save worth waiting for; see FLUX_STOP_GRACE.
  term_game_pid="$(flux_game_pid)"
  flux_log "signal received: stopping for good, no restart will follow"
  [ -n "${init_pid}" ] && kill -TERM "${init_pid}" 2>/dev/null
}
trap term_handler TERM INT

# Upstream authenticates all of its container-side REST calls (the graceful save
# on SIGTERM, backups, rcon.yaml) as admin:${ADMIN_PASSWORD} — the env var, which
# is empty on every server we sell, because DISABLE_GENERATE_SETTINGS=true means
# the customer's password lives in PalWorldSettings.ini instead. Filling it in
# here fixes every one of those paths at once, which is what our upstream PR #931
# does inside the image; doing it in the wrapper means it holds on any base
# version, and becomes a harmless no-op the day the PR merges.
#
# Re-read once per generation rather than once per container: a password changed
# from the dashboard then takes effect at the next restart instead of never.
resolve_admin_password() {
  local resolved=""
  [ "${admin_password_from_env}" = "1" ] && return 0
  resolved="$(flux_admin_password_from_ini)" || resolved=""
  if [ "${resolved}" != "${ADMIN_PASSWORD:-}" ]; then
    if [ -n "${resolved}" ]; then
      flux_log "ADMIN_PASSWORD is not set; using AdminPassword from ${FLUX_SETTINGS_INI} for the container's own REST calls"
    else
      flux_log "WARN no admin password in the environment or in ${FLUX_SETTINGS_INI}; the container's REST calls will be unauthorized until one is set"
    fi
  fi
  ADMIN_PASSWORD="${resolved}"
  export ADMIN_PASSWORD
}

start_generation() {
  local before="${crash_dumps}"
  generation=$((generation + 1))
  crash_dumps="$(flux_crash_dump_count)"
  if [ "${generation}" -gt 1 ] && [ "${crash_dumps}" -gt "${before}" ]; then
    flux_log "the game left $(( crash_dumps - before )) new crash dump(s) in ${FLUX_CRASH_DIR} since the last generation"
  fi
  # Counted first, then trimmed: the count above is the honest one, and the volume
  # it lands on is the customer's and is never emptied by anything else.
  flux_prune_crash_dumps
  crash_dumps="$(flux_crash_dump_count)"
  flux_mods_note

  # Before anything reads it: a server with no settings file gets one, with the
  # REST API on and an admin password, which is what everything else here depends
  # on. Done per generation rather than once, so a server that somehow lost its
  # settings gets them back on the next restart instead of staying unreachable.
  flux_seed_ini_if_missing
  resolve_admin_password

  # Give the engine somewhere to write, and keep what it leaves behind bounded.
  # Both are per generation because SteamCMD rewrites the launcher on every
  # install and UE rotates the log on every launch.
  flux_enable_engine_log
  flux_prune_engine_logs

  # The marker means "the generation running right now has been asked to stop", so a
  # generation always starts without one. Without this line a marker written in the
  # gap between generations — a cron reboot that fires while the server is already
  # down, two restarts overlapping — survives into the next generation, and the
  # deadline watcher below kills a perfectly healthy server sixty seconds after it
  # came up. Seen happening on a real server.
  rm -f "${FLUX_RESTART_MARKER}"
  flux_banner "Palworld"
  flux_log "starting the server (generation ${generation})"

  # Its own process group, so a generation can be swept whole. Without it, a
  # restart would leave supercronic, player_logging and the autopause helpers
  # behind, and the next generation would start a second copy of each.
  setsid ./init.sh "$@" &
  init_pid=$!
  init_pgid="$(ps -o pgid= -p "${init_pid}" 2>/dev/null | tr -d ' ')"
  printf '%s' "${init_pid}" >"${FLUX_INIT_PIDFILE}"

  /home/steam/server/flux-guard.sh &
  guard_pid=$!
}

# Ends everything that belongs to the generation that just finished.
sweep_generation() {
  [ -n "${guard_pid}" ] && kill "${guard_pid}" 2>/dev/null
  guard_pid=""

  if [ -n "${init_pgid}" ] && [ "${init_pgid}" != "${own_pgid}" ]; then
    kill -TERM "-${init_pgid}" 2>/dev/null
    sleep 2
    kill -KILL "-${init_pgid}" 2>/dev/null
  else
    # setsid did not give us a group of our own; fall back to the children we
    # can name, and never signal our own group — that would take PID 1 with it.
    flux_log "WARN no separate process group for this generation; sweeping children individually"
    [ -n "${init_pid}" ] && pkill -KILL -P "${init_pid}" 2>/dev/null
  fi
  rm -f "${FLUX_INIT_PIDFILE}"
}

# Waits for the current generation to end. Returns init.sh's exit status, and
# keeps the guard alive for as long as the server is: a probe that died silently
# is a server with no protection at all.
wait_for_generation() {
  local rc marker_seen=0 forced=0 now phase last_phase=""
  local term_seen=0 term_forced=0 stop_deadline
  # Stops the moment the server process exists: from there the guard owns the
  # story, and this loop goes back to costing nothing.
  local watch_boot=1
  while kill -0 "${init_pid}" 2>/dev/null; do
    sleep 1

    # One line per transition, never per tick. This is the only thing the
    # dashboard has to parse to tell a nine minute install from a server that is
    # about to accept players.
    if [ "${watch_boot}" = "1" ]; then
      phase="$(flux_boot_phase \
        "$(flux_game_installed && printf 1 || printf 0)" \
        "$([ -n "$(flux_game_pid)" ] && printf 1 || printf 0)")"
      if [ "${phase}" != "${last_phase}" ]; then
        last_phase="${phase}"
        flux_log "phase=${phase}"
        [ "${phase}" = "loading" ] && watch_boot=0
      fi
    fi

    # A restart that was asked for has a deadline. Upstream's exit path waits on
    # child processes (backup, restore, player logging) and a wedged one would
    # leave the container up with no game in it, which is the failure this image
    # exists to end.
    if [ -f "${FLUX_RESTART_MARKER}" ]; then
      now="$(date -u +%s)"
      [ "${marker_seen}" = "0" ] && marker_seen="${now}"
      if [ $((now - marker_seen)) -ge "${FLUX_RESTART_GRACE:-60}" ]; then
        # Once. This loop ticks every second and a process can take a moment to
        # go, which used to put the same WARN in the log two and three times over
        # and read like the deadline firing repeatedly.
        if [ "${forced}" = "0" ]; then
          forced=1
          flux_log "WARN a restart was requested ${FLUX_RESTART_GRACE:-60}s ago and the server is still winding down; forcing this generation to end"
        fi
        kill -KILL "${init_pid}" 2>/dev/null
      fi
    fi

    # A stop has a deadline for the same reason a restart does, and it was missing.
    # Without one, a generation that does not take the signal keeps the container
    # alive until the platform kills it — with no line in the log to say what
    # happened, and with a game still registered in the community list on the way
    # out. Seen on 1787015974836: a container signalled one second into its life
    # sat there for 3m14s with its world still loading, because upstream's own trap
    # ran before there was a pid to kill (kill: '': not a pid or valid job spec)
    # and nothing here was ever going to stop waiting.
    if [ "${terminating}" = "1" ]; then
      now="$(date -u +%s)"
      [ "${term_seen}" = "0" ] && term_seen="${now}"
      # The full grace is for the server that was running when the signal arrived,
      # because that one may be saving. Anything else — no server, or one that only
      # started afterwards — gets the short one.
      stop_deadline="${FLUX_STOP_GRACE_IDLE}"
      if [ -n "${term_game_pid}" ] && [ "${term_game_pid}" = "$(flux_game_pid)" ]; then
        stop_deadline="${FLUX_STOP_GRACE}"
      fi
      if [ $((now - term_seen)) -ge "${stop_deadline}" ]; then
        if [ "${term_forced}" = "0" ]; then
          term_forced=1
          flux_log "WARN this container was told to stop ${stop_deadline}s ago and the generation is still winding down; ending it here rather than waiting to be killed"
        fi
        kill -KILL "${init_pid}" 2>/dev/null
      fi
    fi

    if [ -n "${guard_pid}" ] && ! kill -0 "${guard_pid}" 2>/dev/null && [ ! -f "${FLUX_RESTART_MARKER}" ]; then
      flux_log "WARN the health probe exited on its own; starting it again"
      /home/steam/server/flux-guard.sh &
      guard_pid=$!
    fi
  done
  # Collected once, after the fact: a trapped signal interrupts `wait` and makes
  # it report 128+signal instead of the child's real status.
  wait "${init_pid}"
  rc=$?
  return "${rc}"
}

# True while the in-place restarts still look like recovery rather than a loop.
# $1 is 1 to charge this restart to the budget and 0 to only age the history out —
# see flux_restart_counts_against_budget for which restarts are worth charging.
within_restart_budget() {
  local record="$1" now cutoff kept=()
  now="$(date -u +%s)"
  cutoff=$((now - FLUX_RESTART_WINDOW))
  for t in "${restart_history[@]}"; do
    [ "${t}" -ge "${cutoff}" ] && kept+=("${t}")
  done
  [ "${record}" = "1" ] && kept+=("${now}")
  restart_history=("${kept[@]}")
  [ "${#restart_history[@]}" -le "${FLUX_RESTART_MAX_ATTEMPTS}" ]
}

while true; do
  start_generation "$@"
  wait_for_generation
  rc=$?

  reason=""
  # When we asked, to the second. The game answers /v1/api/stop by aborting, and
  # that abort writes a crash dump we would otherwise mistake — and prune — as this
  # world's own. See flux_drop_stop_crash_dumps.
  requested_at=0
  if [ -f "${FLUX_RESTART_MARKER}" ]; then
    reason="$(cat "${FLUX_RESTART_MARKER}" 2>/dev/null)"
    requested_at="$(stat -c %Y "${FLUX_RESTART_MARKER}" 2>/dev/null || echo 0)"
    rm -f "${FLUX_RESTART_MARKER}"
  fi

  sweep_generation
  # After the sweep: the dump is still being written while the generation ends, and
  # the guard that asked for the stop is killed by the sweep itself.
  flux_drop_stop_crash_dumps "${requested_at}"

  if [ "${terminating}" = "1" ]; then
    flux_log "stopped on request (init exited ${rc})"
    exit "${rc}"
  fi

  if [ -z "${reason}" ]; then
    reason="the server ended on its own (exit ${rc})"
  fi

  if [ "${FLUX_RESTART_MODE}" != "process" ]; then
    flux_log "container exiting on purpose: ${reason} (restart mode ${FLUX_RESTART_MODE}, reporting 42)"
    exit 42
  fi

  if flux_restart_counts_against_budget "${reason}"; then
    if ! within_restart_budget 1; then
      flux_log "${reason} — but that is ${#restart_history[@]} restarts within ${FLUX_RESTART_WINDOW}s. Something here is not fixable by restarting, so the container is ending instead and the platform can rebuild or move it (reporting 42)."
      exit 42
    fi
    budget="${#restart_history[@]}/${FLUX_RESTART_MAX_ATTEMPTS} within ${FLUX_RESTART_WINDOW}s"
  else
    within_restart_budget 0
    budget="not counted against the ${FLUX_RESTART_MAX_ATTEMPTS}-in-${FLUX_RESTART_WINDOW}s budget; a rebuilt container would not fix this"
  fi

  flux_log "${reason} — restarting the server in place (${budget}), in ${FLUX_RESTART_BACKOFF}s"
  sleep "${FLUX_RESTART_BACKOFF}"
done
