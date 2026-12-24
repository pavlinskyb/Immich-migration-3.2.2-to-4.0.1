#!/usr/bin/env bash
#
# immich-upgrade.sh - upgrade a Docker Compose Immich install from v3.2.2 to
# v4.0.1, and put everything back the way it was if any step fails.
#
#   ./immich-upgrade.sh check      Run the pre-flight checks only, change nothing
#   ./immich-upgrade.sh upgrade    Back up, upgrade, verify; roll back on failure
#   ./immich-upgrade.sh rollback   Undo an upgrade: one that was interrupted
#                                  (power loss, kill -9) or one you regret
#
# Options:
#   -d, --dir DIR          Folder with docker-compose.yml and .env (default: .)
#   -b, --backup-dir DIR   Where backups go (default: DIR/immich-upgrade-backups)
#   -t, --timeout SECONDS  Max wait for Immich to become healthy (default: 1800)
#   -y, --yes              Do not ask for confirmation
#   -h, --help             Show this help
#
# Environment overrides: FROM_VERSION, TO_VERSION, SERVER_SERVICE, DB_SERVICE
#
# What is backed up: the Postgres data directory (cold copy, used for rollback),
# a pg_dump (second line of defence), .env and the compose files.
# What is NOT backed up: your photos and videos. Back up UPLOAD_LOCATION yourself.

set -uo pipefail
umask 077

FROM_VERSION="${FROM_VERSION:-v3.2.2}"
TO_VERSION="${TO_VERSION:-v4.0.1}"
SERVER_SERVICE="${SERVER_SERVICE:-immich-server}"
DB_SERVICE="${DB_SERVICE:-database}"
MIN_VCHORD="0.4"        # v4.0.1 refuses to start on anything older
STABLE_SECONDS=20       # must stay healthy this long before we call it done
MAX_RESTARTS=3          # this many container restarts means a crash loop

PROJECT_DIR="$PWD"
BACKUP_ROOT=""
TIMEOUT=1800
ASSUME_YES=0
COMMAND=""

PHASE="preflight"       # preflight -> stopped -> migrating -> completed
RUN_DIR=""
LOG_FILE=""

# A shell variable would silently override the value in .env.
unset IMMICH_VERSION

# ---------------------------------------------------------------- output ------
# Terminal writes may fail if the SSH session drops; that must not stop us.
say()  { local m; m="$(date '+%H:%M:%S') $*"; echo "$m" 2>/dev/null || true
         [[ -n $LOG_FILE ]] && echo "$m" >>"$LOG_FILE"; return 0; }
step() { say "==> $*"; }
warn() { say "WARNING: $*"; }
die()  { say "ERROR: $*"; exit 1; }
# Run a command with its output in the log file only.
quiet() { if [[ -n $LOG_FILE ]]; then "$@" >>"$LOG_FILE" 2>&1; else "$@" >/dev/null 2>&1; fi; }
usage() { sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'; }

confirm() {
  (( ASSUME_YES )) && return 0
  [[ -t 0 ]] || die "No terminal to ask for confirmation. Re-run with --yes."
  local a; read -r -p "$1 [y/N] " a
  [[ $a == [yY] || $a == [yY][eE][sS] ]]
}

# --------------------------------------------------------------- helpers ------
dc()  { docker compose "$@" </dev/null; }
cid() { dc ps -aq "$1" 2>/dev/null | head -n1; }
inspect() { docker inspect -f "$1" "$2" 2>/dev/null; }

version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]; }

# Services that use an Immich server / machine-learning image, one per line.
immich_services() {
  local s c
  while read -r s; do
    c="$(cid "$s")"; [[ -n $c ]] || continue
    [[ "$(inspect '{{.Config.Image}}' "$c")" == *immich-app/immich-* ]] && echo "$s"
  done < <(dc config --services 2>/dev/null)
}

# Run a command in the DB container with PGUSER/PGDATABASE set from its own config.
db_exec() {
  # shellcheck disable=SC2016  # expanded inside the container
  docker exec -i "$DB_CID" sh -c '
    [ -n "${POSTGRES_USER_FILE:-}" ] && POSTGRES_USER="$(cat "$POSTGRES_USER_FILE")"
    [ -n "${POSTGRES_DB_FILE:-}" ] && POSTGRES_DB="$(cat "$POSTGRES_DB_FILE")"
    export PGUSER="${POSTGRES_USER:-postgres}"
    export PGDATABASE="${POSTGRES_DB:-$PGUSER}"
    exec "$@"' sh "$@"
}
db_query() { db_exec psql -XtAq -v ON_ERROR_STOP=1 -c "$1" </dev/null; }
db_counts() { db_query 'SELECT (SELECT count(*) FROM asset), (SELECT count(*) FROM "user")'; }

wait_for_db() {
  local i
  for (( i = 0; i < 60; i++ )); do
    DB_CID="$(cid "$DB_SERVICE")"
    [[ -n $DB_CID ]] && db_query 'SELECT 1' >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# Version reported by the running server, e.g. v3.2.2 (empty if not answering).
server_version() {
  local c json maj min pat
  c="$(cid "$SERVER_SERVICE")"; [[ -n $c ]] || return 1
  # shellcheck disable=SC2016
  json="$(docker exec "$c" sh -c \
    'curl -fsS -m 5 "http://${IMMICH_HOST:-localhost}:${IMMICH_PORT:-2283}/api/server/version"' \
    </dev/null 2>/dev/null)" || return 1
  maj="$(grep -oE '"major": *[0-9]+' <<<"$json" | grep -oE '[0-9]+')"
  min="$(grep -oE '"minor": *[0-9]+' <<<"$json" | grep -oE '[0-9]+')"
  pat="$(grep -oE '"patch": *[0-9]+' <<<"$json" | grep -oE '[0-9]+')"
  [[ -n $maj && -n $min && -n $pat ]] && echo "v$maj.$min.$pat"
}

# wait_for_server VERSION - healthy on VERSION, and stable for STABLE_SECONDS.
wait_for_server() {
  local want="$1" start=$SECONDS good_since=-1 c state restarts ver last=0
  while (( SECONDS - start < TIMEOUT )); do
    c="$(cid "$SERVER_SERVICE")"
    if [[ -n $c ]]; then
      state="$(inspect '{{.State.Status}}' "$c")"
      restarts="$(inspect '{{.RestartCount}}' "$c")"
      if (( ${restarts:-0} >= MAX_RESTARTS )); then
        say "Server is crash-looping ($restarts restarts). Last log lines:"; show_logs; return 1
      fi
      if [[ $state == exited || $state == dead ]]; then
        say "Server container has stopped. Last log lines:"; show_logs; return 1
      fi
      ver="$(server_version)"
      if [[ $ver == "$want" ]]; then
        (( good_since < 0 )) && good_since=$SECONDS
        (( SECONDS - good_since >= STABLE_SECONDS )) && return 0
      elif [[ -n $ver ]]; then
        say "Server answers, but as $ver instead of $want."; return 1
      else
        good_since=-1
      fi
    fi
    if (( SECONDS - last >= 60 )); then
      last=$SECONDS; say "    waiting for $want ($(( SECONDS - start ))s of max ${TIMEOUT}s)"
    fi
    sleep 3
  done
  say "Server not healthy after ${TIMEOUT}s. Last log lines:"; show_logs; return 1
}
show_logs() {
  local l; while IFS= read -r l; do say "    | $l"; done \
    < <(dc logs --no-color --no-log-prefix --tail 15 "$SERVER_SERVICE" 2>&1)
}

# The one volume or bind mount holding the Postgres data.
db_mount() {
  # shellcheck disable=SC2016
  inspect '{{range .Mounts}}{{if or (eq .Destination "/var/lib/postgresql/data") (eq .Destination "/var/lib/postgresql")}}{{if eq .Type "volume"}}{{.Name}}{{else}}{{.Source}}{{end}}{{"\n"}}{{end}}{{end}}' "$1" | sed '/^$/d'
}

# Root shell with the DB data at /pgdata, using the DB image that is already local.
# This is why the script works without sudo and with named volumes.
in_pgdata() {
  local mode="$1"; shift
  docker run --rm -i --network none --user 0:0 --entrypoint sh \
    -v "$DB_MOUNT:/pgdata:$mode" "$DB_IMAGE_ID" -c "$@"
}

archive_pgdata() {  # archive_pgdata OUTFILE
  in_pgdata ro 'cd /pgdata && tar --numeric-owner -cf - . | gzip -1' </dev/null \
    >"$1.partial" 2>>"$LOG_FILE" || return 1
  gzip -t "$1.partial" 2>>"$LOG_FILE" || return 1
  # Read the whole listing: "grep -q" would close the pipe early.
  [[ "$(tar -tzf "$1.partial" 2>>"$LOG_FILE" | grep -cE '(^|/)PG_VERSION$')" -gt 0 ]] || return 1
  mv "$1.partial" "$1" && ( cd "$(dirname "$1")" && sha256sum "$(basename "$1")" >"$(basename "$1").sha256" )
}

set_phase() {
  PHASE="$1"
  if [[ -n $RUN_DIR ]]; then
    echo "$1" >"$RUN_DIR/phase.tmp" && mv "$RUN_DIR/phase.tmp" "$RUN_DIR/phase" && sync || return 1
  fi
}

# Saved values are read back as plain text, never executed.
save_state() { printf '%s\n' "$2" >"$RUN_DIR/state.$1" || die "Cannot write to $RUN_DIR"; }
load_state() { cat "$RUN_DIR/state.$1" 2>/dev/null; }

latest_run() {
  [[ -L $BACKUP_ROOT/latest ]] && ( cd -P "$BACKUP_ROOT/latest" 2>/dev/null && pwd )
}

# ------------------------------------------------------------- pre-flight ------
common_setup() {
  local t err
  for t in docker gzip tar sha256sum flock sort sed grep; do
    command -v "$t" >/dev/null || die "Required command not found: $t"
  done
  docker info >/dev/null 2>&1 || die "Cannot talk to Docker. Is it running, and may this user access it?"
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 ('docker compose') is required."
  cd "$PROJECT_DIR" 2>/dev/null || die "No such folder: $PROJECT_DIR"
  PROJECT_DIR="$PWD"
  [[ -f .env ]] || die "No .env in $PROJECT_DIR. Point --dir at your Immich folder."
  err="$(dc config -q 2>&1)" || die "No usable compose file in $PROJECT_DIR: $err"
  BACKUP_ROOT="${BACKUP_ROOT:-$PROJECT_DIR/immich-upgrade-backups}"
  mkdir -p "$BACKUP_ROOT" || die "Cannot create $BACKUP_ROOT"
  BACKUP_ROOT="$(cd "$BACKUP_ROOT" && pwd)"
  exec 9>"$BACKUP_ROOT/.lock"
  flock -n 9 || die "Another run of this script is in progress."
}

preflight() {
  local running images db_ref vchord installed used_kb free_kb mounts s ref prev
  step "Pre-flight checks"

  prev="$(latest_run)"
  if [[ -n $prev && "$(cat "$prev/phase" 2>/dev/null)" =~ ^(stopped|migrating|rolling-back)$ ]]; then
    die "An earlier upgrade was interrupted. Run '$0 rollback' first (backup: $prev)."
  fi

  SERVER_CID="$(cid "$SERVER_SERVICE")"
  DB_CID="$(cid "$DB_SERVICE")"
  [[ -n $SERVER_CID ]] || die "Service '$SERVER_SERVICE' has no container. Start Immich first, or set SERVER_SERVICE."
  [[ -n $DB_CID ]] || die "Service '$DB_SERVICE' has no container. Set DB_SERVICE if yours is named differently; external databases are not supported."

  running="$(server_version)" || true
  [[ -n $running ]] || die "Immich does not answer. Get $FROM_VERSION running healthily before upgrading."
  [[ $running != "$TO_VERSION" ]] || die "Immich already runs $TO_VERSION. Nothing to do."
  [[ $running == "$FROM_VERSION" ]] || die "Immich runs $running, expected $FROM_VERSION. If that is intended: FROM_VERSION=$running $0 ..."
  say "    Immich $running is running"

  mapfile -t SERVICES < <(immich_services)
  [[ " ${SERVICES[*]} " == *" $SERVER_SERVICE "* ]] || die "'$SERVER_SERVICE' does not use an immich-app image."
  # Every Immich image has to follow IMMICH_VERSION, or .env would not upgrade it.
  images="$(IMMICH_VERSION="$TO_VERSION" dc config --images 2>/dev/null | grep 'immich-app/immich-')"
  if [[ -z $images ]] || grep -vqE ":${TO_VERSION//./\\.}(-[a-z0-9-]+)?\$" <<<"$images"; then
    die "The compose file does not take its image tag from \${IMMICH_VERSION}. Change the image lines to e.g. ghcr.io/immich-app/immich-server:\${IMMICH_VERSION}. Found: ${images//$'\n'/, }"
  fi
  [[ "$(grep -cE '^[[:space:]]*(export[[:space:]]+)?IMMICH_VERSION=' .env)" -le 1 ]] || die ".env sets IMMICH_VERSION more than once."

  # Catches a v4 compose file already dropped in: its pg19 image cannot open pg14 data.
  db_ref="$(inspect '{{.Config.Image}}' "$DB_CID")"
  grep -qxF "$db_ref" <<<"$(dc config --images "$DB_SERVICE" 2>/dev/null)" ||
    die "The database image in the compose file differs from the running one ($db_ref). Restore the database image line you had with $FROM_VERSION; Postgres can be upgraded separately afterwards."

  db_query 'SELECT 1' >/dev/null 2>&1 || die "Cannot query the database in '$DB_SERVICE'."
  db_counts >/dev/null 2>&1 || die "Cannot read the Immich tables in '$DB_SERVICE'."
  vchord="$(db_query "SELECT default_version FROM pg_available_extensions WHERE name = 'vchord'")"
  installed="$(db_query "SELECT extversion FROM pg_extension WHERE extname = 'vchord'")"
  if [[ -n $vchord ]]; then
    version_ge "$vchord" "$MIN_VCHORD" || die "The database image ships VectorChord $vchord; $TO_VERSION needs $MIN_VCHORD or newer. Switch to a newer image for the SAME Postgres major version, e.g. ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0, start Immich, then re-run."
    say "    VectorChord $vchord available (${installed:-not} installed)"
  else
    warn "VectorChord not found in the database image. Fine only if you use DB_VECTOR_EXTENSION=pgvector."
  fi

  mounts="$(db_mount "$DB_CID")"
  [[ -n $mounts && "$(wc -l <<<"$mounts")" -eq 1 ]] || die "Could not identify a single Postgres data mount (found: ${mounts//$'\n'/, })."
  DB_MOUNT="$mounts"
  DB_IMAGE_ID="$(inspect '{{.Image}}' "$DB_CID")"
  used_kb="$(in_pgdata ro 'du -sk /pgdata | cut -f1' </dev/null 2>/dev/null)"
  [[ $used_kb =~ ^[0-9]+$ ]] || die "Cannot read the Postgres data at $DB_MOUNT."
  free_kb="$(df -Pk "$BACKUP_ROOT" | awk 'NR==2 {print $4}')"
  # Cold copy + dump, both compressed, plus slack: 2x is a safe upper bound.
  (( free_kb > used_kb * 2 + 512000 )) || die "Not enough space in $BACKUP_ROOT: $(( free_kb / 1024 )) MB free, $(( (used_kb * 2 + 512000) / 1024 )) MB wanted."
  # The migration rewrites tables, so the database disk needs headroom too.
  free_kb="$(in_pgdata ro 'df -Pk /pgdata | awk "NR==2 {print \$4}"' </dev/null 2>/dev/null)"
  (( ${free_kb:-0} > used_kb + 512000 )) || die "Not enough space on the database disk: $(( ${free_kb:-0} / 1024 )) MB free, $(( (used_kb + 512000) / 1024 )) MB wanted."
  say "    Database: $(( used_kb / 1024 )) MB at $DB_MOUNT"

  for s in "${SERVICES[@]}"; do
    ref="$(inspect '{{.Config.Image}}' "$(cid "$s")")"; say "    $s: $ref"
  done
  say "    All checks passed"
}

# --------------------------------------------------------------- upgrade ------
do_upgrade() {
  preflight
  warn "This backs up the database and config, NOT your photos. Have a copy of UPLOAD_LOCATION."
  confirm "Upgrade Immich $FROM_VERSION -> $TO_VERSION now?" || die "Cancelled, nothing changed."

  RUN_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-$FROM_VERSION-to-$TO_VERSION"
  mkdir "$RUN_DIR" || die "Cannot create $RUN_DIR"
  LOG_FILE="$RUN_DIR/upgrade.log"; : >"$LOG_FILE"
  trap on_exit EXIT
  trap 'say "Interrupted."; exit 130' INT TERM
  trap '' HUP PIPE        # keep going if the SSH session drops

  # Everything a rollback needs, written before anything is touched.
  local s c f images drift i=0
  save_state from "$FROM_VERSION"; save_state to "$TO_VERSION"
  save_state db_mount "$DB_MOUNT"; save_state db_image "$DB_IMAGE_ID"
  save_state services "$(printf '%s\n' "${SERVICES[@]}")"
  for s in "${SERVICES[@]}" "$DB_SERVICE"; do
    c="$(cid "$s")"
    printf '%s\t%s\n' "$(inspect '{{.Image}}' "$c")" "$(inspect '{{.Config.Image}}' "$c")"
  done >"$RUN_DIR/state.images"
  : >"$RUN_DIR/state.files"
  while IFS= read -r f; do
    [[ -f $f ]] || continue
    i=$(( i + 1 ))
    cp -p "$f" "$RUN_DIR/config.$i" && printf '%s\t%s\n' "config.$i" "$f" >>"$RUN_DIR/state.files" ||
      die "Cannot back up $f"
  done < <(echo "$PROJECT_DIR/.env"
           inspect '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$SERVER_CID" | tr ',' '\n')

  step "Downloading $TO_VERSION images (Immich stays up)"
  IMMICH_VERSION="$TO_VERSION" quiet dc pull "${SERVICES[@]}" || die "Download failed, see $LOG_FILE"

  ln -sfn "$(basename "$RUN_DIR")" "$BACKUP_ROOT/latest"
  set_phase stopped || die "Cannot write to $RUN_DIR"
  step "Stopping Immich"
  quiet dc stop -t 60 "${SERVICES[@]}" || die "Could not stop Immich."
  BASELINE="$(db_counts)" || die "Could not count assets."
  save_state counts "$BASELINE"
  say "    $(cut -d'|' -f1 <<<"$BASELINE") assets, $(cut -d'|' -f2 <<<"$BASELINE") users"

  step "Backing up database (pg_dump)"
  db_exec pg_dump --clean --if-exists </dev/null 2>>"$LOG_FILE" | gzip >"$RUN_DIR/database.sql.gz" ||
    die "pg_dump failed."
  [[ "$(gzip -dc "$RUN_DIR/database.sql.gz" | tail -n 20 | grep -c 'PostgreSQL database dump complete')" -gt 0 ]] ||
    die "The pg_dump file is incomplete."

  step "Backing up database (cold copy)"
  quiet dc stop -t 180 "$DB_SERVICE" || die "Could not stop the database."
  [[ -z "$(in_pgdata ro 'find /pgdata -maxdepth 3 -name postmaster.pid' </dev/null)" ]] ||
    die "Postgres did not shut down cleanly."
  archive_pgdata "$RUN_DIR/pgdata.tar.gz" || die "Could not archive the Postgres data."
  say "    Verified, in $RUN_DIR"

  set_phase migrating || die "Cannot write to $RUN_DIR"
  step "Starting $TO_VERSION"
  set_env_version "$TO_VERSION" || die "Could not update .env"
  images="$(dc config --images 2>/dev/null | grep 'immich-app/immich-')"
  if [[ -z $images ]] || grep -vqE ":${TO_VERSION//./\\.}(-|\$)" <<<"$images"; then
    die ".env change had no effect on the image version."
  fi
  quiet dc up -d "${SERVICES[@]}" || die "'docker compose up' failed, see $LOG_FILE"

  step "Waiting for database migrations (can take a while on big libraries)"
  wait_for_server "$TO_VERSION" || die "$TO_VERSION did not come up."

  step "Verifying"
  verify_counts "$BASELINE" || die "Data check failed."
  drift="$(dc logs --no-color "$SERVER_SERVICE" 2>/dev/null | grep -ci 'detected schema drift')"
  (( drift == 0 )) ||
    warn "Immich reports schema drift. See: docker compose logs $SERVER_SERVICE"
  for s in "${SERVICES[@]}"; do
    [[ "$(inspect '{{.State.Status}}' "$(cid "$s")")" == running ]] || warn "Service '$s' is not running."
  done

  set_phase completed
  step "Done: Immich is running $TO_VERSION"
  say "    Backup: $RUN_DIR"
  say "    Check photos, search and faces. To go back: $0 rollback --dir $PROJECT_DIR"
}

set_env_version() {
  local tmp; tmp="$(mktemp "$RUN_DIR/env.XXXXXX")" || return 1
  if grep -qE '^[[:space:]]*(export[[:space:]]+)?IMMICH_VERSION=' .env; then
    sed -E "s/^([[:space:]]*(export[[:space:]]+)?IMMICH_VERSION=).*/\1$1/" .env >"$tmp" || return 1
  else
    { cat .env; [[ -z "$(tail -c1 .env)" ]] || echo; echo "IMMICH_VERSION=$1"; } >"$tmp" || return 1
  fi
  cat "$tmp" >.env && rm -f "$tmp"    # cat keeps owner, mode and symlinks
}

verify_counts() {  # nothing may have gone missing; new uploads are fine
  local want="$1" now
  DB_CID="$(cid "$DB_SERVICE")"
  now="$(db_counts)" || { say "Could not count assets."; return 1; }
  if (( ${now%%|*} < ${want%%|*} || ${now##*|} < ${want##*|} )); then
    say "Assets|users before: $want, now: $now"; return 1
  fi
  say "    ${now%%|*} assets, ${now##*|} users"
}

on_exit() {
  local rc=$?
  trap - EXIT
  trap '' INT TERM HUP PIPE     # a second Ctrl-C must not break the rollback
  [[ $PHASE == completed ]] && exit "$rc"
  (( rc == 0 )) && rc=1
  case "$PHASE" in
    preflight) say "Nothing was changed; Immich is still running $FROM_VERSION."; rm -f "$RUN_DIR"/env.* ;;
    stopped)
      step "Restarting $FROM_VERSION (its data was not touched)"
      if quiet dc start "$DB_SERVICE" && wait_for_db && quiet dc start "${SERVICES[@]}" &&
         wait_for_server "$FROM_VERSION"; then
        set_phase rolled-back; say "Immich is back on $FROM_VERSION."
      else
        rollback_failed
      fi ;;
    migrating)
      step "Upgrade failed - rolling back to $FROM_VERSION"
      restore || rollback_failed ;;
  esac
  exit "$rc"
}

# -------------------------------------------------------------- rollback ------
# Make sure the exact old image is what its (possibly floating) tag points to.
restore_images() {
  local id ref repo tag suffix pinned from; from="$(load_state from)"
  while IFS=$'\t' read -r id ref; do
    if ! docker image inspect "$id" >/dev/null 2>&1; then
      [[ $ref == *@sha256:* ]] && { quiet docker pull "$ref" || return 1; continue; }
      if [[ $ref == *immich-app/immich-* ]]; then
        repo="${ref%:*}"; tag="${ref##*:}"
        suffix="$(grep -oE -- '-(armnn|cuda|rocm|openvino|rknn).*$' <<<"$tag")"
        pinned="$repo:$from$suffix"
        quiet docker pull "$pinned" || return 1
        [[ $pinned == "$ref" ]] || quiet docker tag "$pinned" "$ref" || return 1
      else
        quiet docker pull "$ref" || return 1
      fi
    elif [[ $ref != *@sha256:* ]]; then
      quiet docker tag "$id" "$ref" || return 1
    fi
  done <"$RUN_DIR/state.images"
}

backup_ok() { ( cd "$RUN_DIR" && sha256sum -c --status pgdata.tar.gz.sha256 ) 2>/dev/null; }

restore() {
  local s name path from
  from="$(load_state from)"
  (( TIMEOUT >= 600 )) || TIMEOUT=600   # a short upgrade timeout must not cut this short
  DB_MOUNT="$(load_state db_mount)"; DB_IMAGE_ID="$(load_state db_image)"
  mapfile -t SERVICES < <(load_state services)
  [[ -n $from && -n $DB_MOUNT && -n $DB_IMAGE_ID && ${#SERVICES[@]} -gt 0 ]] ||
    { say "Saved state in $RUN_DIR is incomplete."; return 1; }

  # Prove the backup is good before deleting anything.
  backup_ok ||
    { say "Backup checksum does not match - the current data was left alone."; return 1; }

  for s in "${SERVICES[@]}" "$DB_SERVICE"; do
    dc logs --no-color "$s" >"$RUN_DIR/failed-$s.log" 2>&1
  done
  say "    Logs of the failed version saved as $RUN_DIR/failed-*.log"

  set_phase rolling-back || return 1
  quiet dc stop -t 60 "${SERVICES[@]}" && quiet dc stop -t 180 "$DB_SERVICE" ||
    { say "Could not stop the containers."; return 1; }
  restore_images || { say "Could not get the $from images back."; return 1; }
  docker image inspect "$DB_IMAGE_ID" >/dev/null 2>&1 ||
    DB_IMAGE_ID="$(tail -n1 "$RUN_DIR/state.images" | cut -f2)"

  say "    Restoring the Postgres data"
  in_pgdata rw 'find /pgdata -mindepth 1 -delete && tar --numeric-owner -xzpf - -C /pgdata && sync' \
    <"$RUN_DIR/pgdata.tar.gz" 2>>"$LOG_FILE" || { say "Could not restore the Postgres data."; return 1; }

  say "    Restoring .env and compose files"
  while IFS=$'\t' read -r name path; do
    cmp -s "$RUN_DIR/$name" "$path" && continue
    cp -p "$path" "$RUN_DIR/replaced-$(basename "$path")" 2>/dev/null
    cat "$RUN_DIR/$name" >"$path" || { say "Could not restore $path"; return 1; }
  done <"$RUN_DIR/state.files"
  rm -f "$RUN_DIR"/env.*

  say "    Starting $from"
  quiet dc up -d "${SERVICES[@]}" || { say "'docker compose up' failed."; return 1; }
  wait_for_server "$from" || return 1
  verify_counts "$(load_state counts)" || return 1
  set_phase rolled-back
  step "Rolled back: Immich is running $from with its original database"
  say "    Details: $LOG_FILE"
}

rollback_failed() {
  say "############################################################"
  if [[ $PHASE == stopped ]] || backup_ok; then
    say "ROLLBACK DID NOT FINISH. Your original data is intact. Files are in:"
  else
    say "ROLLBACK DID NOT FINISH: pgdata.tar.gz IS DAMAGED. Files are in:"
  fi
  say "  $RUN_DIR"
  say "Fix the cause shown above (full log: $LOG_FILE), then run:"
  say "  $0 rollback --dir '$PROJECT_DIR' --backup-dir '$BACKUP_ROOT'"
  say "It is safe to repeat. As a last resort, database.sql.gz can be"
  say "restored by hand into an empty database with $FROM_VERSION:"
  say "  https://docs.immich.app/administration/backup-and-restore"
  say "############################################################"
}

do_rollback() {
  local phase
  RUN_DIR="$(latest_run)"
  [[ -n $RUN_DIR ]] || die "No backup found in $BACKUP_ROOT."
  LOG_FILE="$RUN_DIR/rollback.log"
  phase="$(cat "$RUN_DIR/phase" 2>/dev/null)"
  FROM_VERSION="$(load_state from)"
  step "Backup $(basename "$RUN_DIR"), state: ${phase:-unknown}"
  trap 'exit 130' INT TERM; trap '' HUP PIPE

  case "$phase" in
    rolled-back) die "This upgrade has already been rolled back." ;;
    stopped)  # interrupted before the data was touched: just start again
      mapfile -t SERVICES < <(load_state services)
      quiet dc up -d "${SERVICES[@]}" && wait_for_server "$FROM_VERSION" || die "Could not start $FROM_VERSION, see $LOG_FILE"
      set_phase rolled-back; say "Immich is back on $FROM_VERSION. No data needed restoring."; return ;;
    migrating|rolling-back) confirm "Restore Immich $FROM_VERSION from this backup?" || die "Cancelled." ;;
    completed)
      backup_ok || die "The backup is damaged (pgdata.tar.gz does not match its checksum). Nothing was changed; Immich keeps running. The pg_dump in $RUN_DIR/database.sql.gz may still be usable."
      warn "Everything done in Immich since the upgrade (uploads, albums, edits) will vanish from the database."
      warn "Uploaded files stay on disk under UPLOAD_LOCATION, but Immich will no longer list them."
      confirm "Roll back to $FROM_VERSION anyway?" || die "Cancelled."
      step "Saving the current $(load_state to) database first"
      mapfile -t SERVICES < <(load_state services)
      DB_CID="$(cid "$DB_SERVICE")"; DB_MOUNT="$(load_state db_mount)"
      DB_IMAGE_ID="$(inspect '{{.Image}}' "$DB_CID")"
      [[ "$(db_mount "$DB_CID")" == "$DB_MOUNT" ]] || die "The database now lives somewhere else than when the backup was made."
      quiet dc stop -t 60 "${SERVICES[@]}" && quiet dc stop -t 180 "$DB_SERVICE" || die "Could not stop the containers."
      if ! archive_pgdata "$RUN_DIR/pgdata-before-rollback.tar.gz"; then
        quiet dc start "$DB_SERVICE"; quiet dc start "${SERVICES[@]}"
        die "Could not save the current database (disk full?). Nothing was rolled back."
      fi ;;
    *) die "Unknown state in $RUN_DIR/phase." ;;
  esac
  trap '' INT TERM
  restore || { rollback_failed; exit 1; }
}

# ------------------------------------------------------------------ main ------
main() {
  while (( $# )); do
    case "$1" in
      check|upgrade|rollback) COMMAND="$1" ;;
      -d|--dir)        PROJECT_DIR="${2:?--dir needs a value}"; shift ;;
      -b|--backup-dir) BACKUP_ROOT="${2:?--backup-dir needs a value}"; shift ;;
      -t|--timeout)    TIMEOUT="${2:?--timeout needs a value}"; shift ;;
      -y|--yes)        ASSUME_YES=1 ;;
      -h|--help)       usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  [[ -z $BACKUP_ROOT || $BACKUP_ROOT == /* ]] || BACKUP_ROOT="$PWD/$BACKUP_ROOT"
  [[ $TIMEOUT =~ ^[0-9]+$ ]] || die "--timeout must be a number of seconds."
  (( TIMEOUT >= 60 )) || die "--timeout must be at least 60 seconds."
  [[ -n $COMMAND ]] || { usage; exit 2; }
  common_setup
  case "$COMMAND" in
    check)    preflight ;;
    upgrade)  do_upgrade ;;
    rollback) do_rollback ;;
  esac
}

main "$@"
