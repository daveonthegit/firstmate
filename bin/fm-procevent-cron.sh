#!/usr/bin/env bash
# Schedule process-event adapter: wake firstmate on a cron schedule with a
# named prompt payload.
#
# Usage:
#   fm-procevent-cron.sh arm <name> --schedule <cron-expr> --prompt <text>
#   fm-procevent-cron.sh poll <source-id> --schedule <cron-expr> --prompt <text>
#   fm-procevent-cron.sh classify <result-file>
#   fm-procevent-cron.sh terminal <result-file>
#   fm-procevent-cron.sh source-id <name>
#   fm-procevent-cron.sh retire <name>
#
# arm        Register process-event source "cron-<name>" through
#            `bin/fm-procevent.sh register`. <name> is lowercase letters,
#            digits, and dashes (at most 59 characters). <cron-expr> is a
#            plain five-field crontab expression evaluated in
#            the host's local time zone (bin/fm-procevent-cron.py owns the
#            accepted syntax). <text> is one non-empty line of at most 1000
#            characters naming what firstmate should do when woken; it is
#            stored in the registration argv, so never put a credential in it.
#            Arming records the arm time as the schedule baseline, refuses an
#            already-armed name (retire it first), and prints the next fire
#            time. The runner starts on the watcher's next reconcile.
# poll       The blocking child the generic runner executes; never run it in a
#            conversational turn. It sleeps until the next fire time after the
#            last recorded slot, records that slot, prints one `fired`
#            document, and exits. Every fire time missed while nothing was
#            polling (a sleeping host, a stopped watcher) is coalesced into ONE
#            fire reported with `late_seconds` and `missed`. The slot is
#            recorded before the document is printed, so a crash between the
#            two drops that fire instead of repeating it.
# classify   Print the captured outcome class: fired, error, or unknown.
# terminal   Exit 0 only for an error result: a fired result keeps the source
#            armed so the runner polls for the next slot, while an error ends
#            it after waking firstmate once.
# source-id  Print the canonical source id for <name>.
# retire     Retire the registration and remove the schedule baseline.
#            Idempotent. Captured results and their acknowledgements are never
#            touched.
#
# Result document (the captured result named by the wake):
#   cron: <source-id>
#   status: fired|error
#   schedule: <cron-expr>                     (fired)
#   scheduled_for: <local ISO time> (<epoch>) (fired)
#   fired_at: <local ISO time>                (fired)
#   late_seconds: <n>                         (fired)
#   missed: <n>                               (fired)
#   prompt: <text>                            (fired)
#   detail: <one line>                        (error)
#
# A schedule wake is only a wake: nothing here runs a command, and the prompt
# is firstmate's own reminder text, not authority to skip any approval.
# FM_PROCEVENT_CRON_NOW (whole epoch seconds) pins the clock for tests.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"

HELPER="$SCRIPT_DIR/fm-procevent-cron.py"
SOURCE_PREFIX=cron-
PROMPT_LIMIT=1000
# Longest single sleep, so a wall-clock jump or a host wake is noticed promptly.
SLEEP_CHUNK=30

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "${BASH_SOURCE[0]}"
  exit 2
}
die() { printf 'error: %s\n' "$1" >&2; exit 1; }

now_epoch() {
  if [ -n "${FM_PROCEVENT_CRON_NOW:-}" ]; then
    printf '%s\n' "$FM_PROCEVENT_CRON_NOW"
  else
    date +%s
  fi
}

local_iso() { date -d "@$1" +%Y-%m-%dT%H:%M:%S%z 2>/dev/null || date -r "$1" +%Y-%m-%dT%H:%M:%S%z; }

need_python() { command -v python3 >/dev/null 2>&1 || die "python3 is required for schedule evaluation"; }

valid_name() {
  local name=${1-}
  local LC_ALL=C
  [[ "$name" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] && [ "${#name}" -le 59 ]
}

source_id_for() {
  valid_name "${1-}" || die "name must be lowercase letters, digits, and single dashes, at most 59 characters: ${1-}"
  printf '%s%s\n' "$SOURCE_PREFIX" "$1"
}

valid_prompt() {
  local prompt=${1-}
  [ -n "$prompt" ] || return 1
  [ "${#prompt}" -le "$PROMPT_LIMIT" ] || return 1
  case "$prompt" in *$'\n'*|*$'\r'*) return 1 ;; esac
  return 0
}

require_capture_budget() {
  local LC_ALL=C
  local minimum=$((256 + ${#SCHEDULE} + ${#PROMPT}))
  fm_procevent_require_adapter_capture_budget "$minimum"
}

zone_fingerprint() {
  local zone=${TZ-/etc/localtime}
  zone=${zone#:}
  case "$zone" in
    /*) ;;
    '') printf 'UTC\n'; return ;;
    *) zone="${TZDIR:-/usr/share/zoneinfo}/$zone" ;;
  esac
  [ -f "$zone" ] && cksum < "$zone"
}

valid_epoch() { case "${1-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac }

read_baseline() {  # <source-id>
  local file value
  file=$(fm_procevent_cron_baseline_path "$STATE" "$1") || return 1
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  IFS= read -r value < "$file" || return 1
  valid_epoch "$value" || return 1
  printf '%s\n' "$value"
}

parse_spec() {  # sets SCHEDULE and PROMPT from --schedule/--prompt
  SCHEDULE=
  PROMPT=
  local have_schedule=0 have_prompt=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --schedule) [ "$#" -ge 2 ] || die "--schedule needs a value"; SCHEDULE=$2; have_schedule=1; shift 2 ;;
      --prompt)   [ "$#" -ge 2 ] || die "--prompt needs a value"; PROMPT=$2; have_prompt=1; shift 2 ;;
      *) usage ;;
    esac
  done
  [ "$have_schedule" -eq 1 ] || die "--schedule is required"
  [ "$have_prompt" -eq 1 ] || die "--prompt is required"
  valid_prompt "$PROMPT" || die "--prompt must be one non-empty line of at most $PROMPT_LIMIT characters"
}

emit_error() {  # <source-id> <detail>
  printf 'cron: %s\n' "$1"
  printf 'status: error\n'
  printf 'detail: %s\n' "$2"
}

cmd_arm() {
  local name=${1-} id now next
  [ -n "$name" ] || usage
  shift
  id=$(source_id_for "$name") || exit 1
  parse_spec "$@"
  require_capture_budget || return 1
  need_python
  now=$(now_epoch)
  valid_epoch "$now" || die "FM_PROCEVENT_CRON_NOW must be whole epoch seconds"
  next=$(python3 "$HELPER" next "$SCHEDULE" "$now" 2>&1) || die "${next:-invalid schedule}"
  next=$(local_iso "$next") || die "cannot format the next fire time"
  "$SCRIPT_DIR/fm-procevent.sh" register cron "$id" --baseline "$now" \
    -- "$SCRIPT_DIR/fm-procevent-cron.sh" poll "$id" --schedule "$SCHEDULE" --prompt "$PROMPT" >/dev/null || exit 1
  printf 'armed: %s\n' "$id"
  printf 'schedule: %s\n' "$SCHEDULE"
  printf 'next: %s\n' "$next"
}

cmd_poll() {
  local id=${1-} now last answer kind slot missed wait_for next_slot=0 zone cached_zone=''
  [ -n "$id" ] || usage
  shift
  fm_procevent_source_id_valid "$id" || die "source id is not path-safe: $id"
  parse_spec "$@"
  require_capture_budget || return 1
  if ! command -v python3 >/dev/null 2>&1; then
    emit_error "$id" "python3 is required for schedule evaluation"
    exit 0
  fi
  if ! last=$(read_baseline "$id"); then
    emit_error "$id" "cannot read the schedule baseline"
    exit 0
  fi
  while :; do
    now=$(now_epoch)
    if ! valid_epoch "$now"; then
      emit_error "$id" "FM_PROCEVENT_CRON_NOW must be whole epoch seconds"
      exit 0
    fi
    zone=$(zone_fingerprint 2>/dev/null) || zone=
    if [ "$now" -ge "$next_slot" ] || [ -z "$zone" ] || [ "$zone" != "$cached_zone" ]; then
      answer=$(python3 "$HELPER" due "$SCHEDULE" "$last" "$now") || {
        emit_error "$id" "schedule evaluation failed"
        exit 0
      }
      read -r kind slot missed <<EOF
$answer
EOF
    else
      kind=wait
      slot=$next_slot
    fi
    case "$kind" in
      due)
        if ! fm_procevent_cron_baseline_write "$STATE" "$id" "$slot"; then
          emit_error "$id" "cannot record the fired slot"
          exit 0
        fi
        printf 'cron: %s\n' "$id"
        printf 'status: fired\n'
        printf 'schedule: %s\n' "$SCHEDULE"
        printf 'scheduled_for: %s (%s)\n' "$(local_iso "$slot")" "$slot"
        printf 'fired_at: %s\n' "$(local_iso "$now")"
        printf 'late_seconds: %s\n' "$((now - slot))"
        printf 'missed: %s\n' "${missed:-0}"
        printf 'prompt: %s\n' "$PROMPT"
        exit 0
        ;;
      wait)
        next_slot=$slot
        cached_zone=$zone
        wait_for=$((slot - now))
        [ "$wait_for" -ge 1 ] || wait_for=1
        [ "$wait_for" -le "$SLEEP_CHUNK" ] || wait_for=$SLEEP_CHUNK
        sleep "$wait_for" || return 1
        ;;
      *)
        emit_error "$id" "schedule evaluation failed"
        exit 0
        ;;
    esac
  done
}

cmd_classify() {
  local file=${1-} status
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  status=$(awk '/^status: / { sub(/^status: /, ""); print; exit }' "$file")
  case "$status" in
    fired|error) printf '%s\n' "$status" ;;
    *) printf 'unknown\n' ;;
  esac
}

cmd_terminal() {
  local file=${1-}
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  [ "$(cmd_classify "$file")" = error ]
}

cmd_source_id() {
  [ "$#" -eq 1 ] || usage
  source_id_for "$1"
}

cmd_retire() {
  local id
  [ "$#" -eq 1 ] || usage
  id=$(source_id_for "$1") || exit 1
  "$SCRIPT_DIR/fm-procevent.sh" retire "$id" >/dev/null || exit 1
  printf 'retired: %s\n' "$id"
}

case "${1-}" in
  arm)       shift; cmd_arm "$@" ;;
  poll)      shift; cmd_poll "$@" ;;
  classify)  shift; cmd_classify "$@" ;;
  terminal)  shift; cmd_terminal "$@" ;;
  source-id) shift; cmd_source_id "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
